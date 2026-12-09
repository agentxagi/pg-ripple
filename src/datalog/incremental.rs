//! Incremental inference for the plain path, `pg_ripple.infer` (FB-0517, item 17).
//!
//! A plain pass derives everything again from the stored rows: with the 7,903
//! asserted `depends_on` edges of production (947,174 derived rows) that is 4 s
//! after FB-0507, whether one edge or none is new.  This module lets a pass that
//! finds the stored rows exactly as the previous pass left them derive only what
//! the new rows bring.
//!
//! # What a pass remembers
//!
//! `_pg_ripple.infer_state` keeps, per rule set and per predicate its rules mention,
//! a *mark* taken when a pass found the rule set at its fixpoint: `w`, the largest
//! statement id `i` seen, and a fingerprint (count, sum of `i`, sum of
//! `s + 3o + 7g`) of the rows with `i <= w` in the predicate's main, delta and
//! `vp_rare` rows, plus a fingerprint of its tombstones.
//!
//! # Why a late commit cannot be lost
//!
//! `i` comes from a sequence, so it does not follow commit order: a row that took
//! its `i` before the previous pass and committed after sits below `w`.  The mark
//! does not trust `w`: the next pass recomputes the fingerprint of the rows with
//! `i <= w` and compares.  A late row, a deleted row (a tombstone or a physical
//! delete), a row rewritten in place or a merge that dropped duplicates changes it,
//! and the pass then falls back to the full pass.  Only when the old rows are
//! exactly as marked is "the rows with `i > w`" the set of rows no pass has seen.
//!
//! # The pass
//!
//! 1. The rule set must be plain positive Datalog (positive atoms with a constant
//!    predicate, comparisons, assignments, string built-ins) and the rules, the
//!    `datalog_max_depth` and the graph scope must hash to what the mark recorded;
//!    anything else runs the full pass.
//! 2. One scan of each predicate's stored rows checks the fingerprint of the rows with
//!    `i <= w` and counts the rows above `w`: nothing new returns at once (about 0.1 s
//!    on the 960k stored rows of the production graph, 3.5 s for the full pass).  The
//!    new rows are the first delta; a delta over [`MAX_DELTA_ROWS`] runs the full pass.
//! 3. Rounds of semi-naive evaluation: each rule gets one variant per body atom
//!    whose predicate has a delta, that atom reading the delta and the others the
//!    stored rows; the new rows of a round are the next delta.  Insertions are visible
//!    to the next statement, so the others always read everything derived so far
//!    and a derivation that needs two new rows is found.  A rule
//!    `p(x,z) :- p(x,y), p(y,z)` in one graph variable that no other rule shares its
//!    head with takes a shorter way ([`closure_candidates`]): the stored rows of `p` are
//!    closed, so a new row (u,v) adds the pairs (x,z) with a stored path x..u and a
//!    stored path v..z, and the generic variants, which feed every derived row back to
//!    join with the whole closure again, are not run.  Rows are stored in temporary
//!    tables until the pass is done, so a pass that grows past a budget
//!    ([`MAX_CANDIDATES`] candidate rows, [`MAX_NEW_ROWS`], [`MAX_ROUND_MILLIS`]) is
//!    dropped and the full pass runs, with nothing to undo.
//! 4. The marks move forward by the delta and by what the pass inserted, in the
//!    same transaction.
//!
//! A pass that runs in full records a mark only when it inserted nothing: a fixpoint.
//! A rule set that needs several full passes to converge (mutually recursive rules
//! in the plain path) therefore keeps running in full until it has, and the
//! incremental rounds, which run to the fixpoint, are exact from then on.

use std::collections::{BTreeMap, BTreeSet, HashSet};

use pgrx::prelude::*;

use super::compiler::{compile_rule_delta_variants_with, has_dedicated_vp};
use super::{BodyLiteral, Rule, Term};

/// Largest first delta, in rows over all predicates, the incremental pass takes.
const MAX_DELTA_ROWS: i64 = 50_000;
/// Rounds a pass may take before it gives up (a derivation chain this long is not a delta).
const MAX_ROUNDS: usize = 1_000;
/// Candidate rows a pass may enumerate, new or not, before the full pass is the better
/// way.  On the production graph 111 new edges enumerate 2.1 million candidates for 105k
/// new rows in 7.6 s, where the full pass derives the same rows in 3.4 s: a delta edge
/// that touches a hub joins everything that reaches it with everything it reaches, and
/// most of those pairs are stored already by another route.  The first 250,000
/// candidates take 1.7 s, the most a pass that gives up wastes.
const MAX_CANDIDATES: i64 = 250_000;
/// New rows a pass may hold (they sit in a temporary table until the pass is done).
const MAX_NEW_ROWS: i64 = 200_000;
/// Time the rounds may take before the full pass is the better way, in milliseconds
/// (checked after each round; the candidate budget bounds a round).
const MAX_ROUND_MILLIS: u128 = 2_000;
/// New rows of a closure predicate the closure step takes (see [`closure_candidates`]).
const MAX_CLOSURE_EDGES: i64 = 1_000;
/// Pairs of new rows joined through the stored closure the closure step keeps.
const MAX_CLOSURE_PAIRS: i64 = 50_000;

/// Fingerprint of a set of rows: how many, and two sums that change if one differs.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct Fp {
    cnt: i64,
    sum_i: i128,
    sum_x: i128,
}

impl Fp {
    fn add(self, o: Fp) -> Fp {
        Fp {
            cnt: self.cnt + o.cnt,
            sum_i: self.sum_i + o.sum_i,
            sum_x: self.sum_x + o.sum_x,
        }
    }
}

/// What a pass remembers of one predicate.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct Mark {
    w: i64,
    rows: Fp,
    tombs: Fp,
}

/// What a full pass takes before it runs, to record after it if it was at a fixpoint.
pub(crate) struct FullPass {
    rule_set: String,
    hash: String,
    marks: BTreeMap<i64, Mark>,
}

fn to_i128(text: &str) -> i128 {
    text.trim().parse::<i128>().unwrap_or(0)
}

/// The aggregates of a fingerprint, as one text: `count|sum(i)|sum(s)|sum(o)|sum(g)|max(i)`
/// (plus a field the caller adds).  Three plain sums instead of one sum of a combination
/// of the three: a 64-bit sum is accumulated in 128 bits and costs a fifth of a
/// `numeric` sum over the same 850k rows.
pub(super) const FP_AGGREGATES: &str = "count(*), coalesce(sum(i), 0), coalesce(sum(s), 0), \
                             coalesce(sum(o), 0), coalesce(sum(g), 0), coalesce(max(i), 0)";

/// `(fingerprint, max(i), the field after the sixth if any)` of the text a query over
/// [`FP_AGGREGATES`] returned.
fn parse_fp(text: &str) -> (Fp, i64, i64) {
    let mut parts = text.split('|').map(to_i128);
    let mut next = || parts.next().unwrap_or(0);
    let cnt = next() as i64;
    let sum_i = next();
    let (sum_s, sum_o, sum_g) = (next(), next(), next());
    let max_i = next() as i64;
    let extra = next() as i64;
    let sum_x = sum_s + 3 * sum_o + 7 * sum_g;
    (Fp { cnt, sum_i, sum_x }, max_i, extra)
}

/// `count|sum_i|sum_x|max_i` of `source`, a query that selects `s, o, g, i`.
fn fingerprint(source: &str) -> (Fp, i64) {
    let sql = format!("SELECT concat_ws('|', {FP_AGGREGATES}) FROM ({source}) r");
    let text = Spi::get_one::<String>(&sql)
        .unwrap_or_else(|e| pgrx::error!("incremental inference: fingerprint failed: {e}"))
        .unwrap_or_default();
    let (fp, max_i, _) = parse_fp(&text);
    (fp, max_i)
}

/// In one scan of `p`'s stored rows: the fingerprint of those with `i <= w` and how many
/// have `i > w`.
fn scan_around(p: i64, w: i64) -> Option<(Fp, i64)> {
    let rows = physical_rows(p)?;
    let sql = format!(
        "SELECT concat_ws('|', count(*) FILTER (WHERE i <= {w}), \
                coalesce(sum(i) FILTER (WHERE i <= {w}), 0), \
                coalesce(sum(s) FILTER (WHERE i <= {w}), 0), \
                coalesce(sum(o) FILTER (WHERE i <= {w}), 0), \
                coalesce(sum(g) FILTER (WHERE i <= {w}), 0), 0, \
                count(*) FILTER (WHERE i > {w})) \
         FROM ({rows}) r"
    );
    let text = Spi::get_one::<String>(&sql)
        .unwrap_or_else(|e| pgrx::error!("incremental inference: fingerprint failed: {e}"))
        .unwrap_or_default();
    let (fp, _, newer) = parse_fp(&text);
    Some((fp, newer))
}

fn table_exists(name: &str) -> bool {
    Spi::get_one_with_args::<bool>(
        "SELECT to_regclass($1) IS NOT NULL",
        &[pgrx::datum::DatumWithOid::from(name)],
    )
    .ok()
    .flatten()
    .unwrap_or(false)
}

/// Every stored row of `p` (`s, o, g, i`), as the physical tables hold them: no
/// dedup and no tombstone filter, which is what a fingerprint and a delta need.
/// `None` when the predicate's tables are not the HTAP triple.
fn physical_rows(p: i64) -> Option<String> {
    let rare = format!("SELECT s, o, g, i FROM _pg_ripple.vp_rare WHERE p = {p}");
    if !has_dedicated_vp(p) {
        return Some(rare);
    }
    let main = format!("_pg_ripple.vp_{p}_main");
    let delta = format!("_pg_ripple.vp_{p}_delta");
    let tombs = format!("_pg_ripple.vp_{p}_tombstones");
    if !(table_exists(&main) && table_exists(&delta) && table_exists(&tombs)) {
        return None;
    }
    Some(format!(
        "SELECT s, o, g, i FROM {main} UNION ALL SELECT s, o, g, i FROM {delta} UNION ALL {rare}"
    ))
}

/// The rows of `p` the rule bodies read, as plain tables a small delta can probe by
/// index: the main table, the delta, the `vp_rare` rows and, for a predicate the pass
/// derives into, the rows derived so far (`_dl_acc_{p}`, written to the delta only when
/// the pass is done).  The predicate's view would sort all of them to drop duplicates on
/// every read, and an anti-join against the tombstones in the expression would hide the
/// join key from the planner (a hash anti-join over the whole main table per variant):
/// a pass over tombstones runs in full.
fn read_expr(p: i64, derived: bool) -> String {
    let rare = format!("SELECT s, o, g FROM _pg_ripple.vp_rare WHERE p = {p}");
    let acc = if derived {
        format!(" UNION ALL SELECT s, o, g FROM _dl_acc_{p}")
    } else {
        String::new()
    };
    if !has_dedicated_vp(p) {
        return format!("({rare}{acc})");
    }
    format!(
        "(SELECT s, o, g FROM _pg_ripple.vp_{p}_main \
          UNION ALL SELECT s, o, g FROM _pg_ripple.vp_{p}_delta \
          UNION ALL {rare}{acc})"
    )
}

/// The rows of `p` the predicate's view returns, for the "already stored" test of an
/// insert (no tombstones: see [`read_expr`]).
fn visible_expr(p: i64) -> String {
    format!(
        "(SELECT s, o, g FROM _pg_ripple.vp_{p}_main \
          UNION ALL SELECT s, o, g FROM _pg_ripple.vp_{p}_delta)"
    )
}

fn tombstone_fp(p: i64) -> Fp {
    let tombs = format!("_pg_ripple.vp_{p}_tombstones");
    if !has_dedicated_vp(p) || !table_exists(&tombs) {
        return Fp::default();
    }
    fingerprint(&format!("SELECT s, o, g, i FROM {tombs}")).0
}

/// Which rule sets this pass can handle, and the predicates their rules mention.
/// `None` when a rule needs the full pass: negation, aggregates, temporal filters, a
/// weight, a variable predicate, or a predicate id a temp-table name cannot carry.
fn mentioned_predicates(rules: &[Rule]) -> Option<BTreeSet<i64>> {
    let mut preds = BTreeSet::new();
    let mut take = |t: &Term| match t {
        Term::Const(id) if *id > 0 => {
            preds.insert(*id);
            true
        }
        _ => false,
    };
    for rule in rules {
        if rule.weight.is_some() {
            return None;
        }
        let head = rule.head.as_ref()?;
        if !take(&head.p) {
            return None;
        }
        for lit in &rule.body {
            match lit {
                BodyLiteral::Positive(atom) => {
                    if !take(&atom.p) {
                        return None;
                    }
                }
                BodyLiteral::Compare(..)
                | BodyLiteral::Assign(..)
                | BodyLiteral::StringBuiltin(_) => {}
                BodyLiteral::Negated(_)
                | BodyLiteral::Aggregate(_)
                | BodyLiteral::TemporalFilter(_) => return None,
            }
        }
    }
    (!preds.is_empty()).then_some(preds)
}

/// Rules, depth bound, graph scope and derivation-recording flag, hashed: the mark is
/// only good for the same ones.  Toggling `record_derivations` from off to on changes the
/// hash so one full pass populates `_pg_ripple.derivations` before subsequent passes run
/// incrementally.
fn rules_hash(rule_set: &str) -> String {
    let scope = crate::RULE_GRAPH_SCOPE
        .get()
        .as_ref()
        .and_then(|c| c.to_str().ok())
        .unwrap_or("all")
        .to_owned();
    let rd = i32::from(crate::RECORD_DERIVATIONS.get());
    let settings = format!("{}:{}:rd={}", crate::DATALOG_MAX_DEPTH.get(), scope, rd);
    Spi::get_one_with_args::<String>(
        "SELECT md5(coalesce(string_agg(id::text || ':' || rule_text, E'\\n' ORDER BY id), '') \
                    || '|' || $2) \
           FROM _pg_ripple.rules WHERE rule_set = $1 AND active = true",
        &[
            pgrx::datum::DatumWithOid::from(rule_set),
            pgrx::datum::DatumWithOid::from(settings.as_str()),
        ],
    )
    .ok()
    .flatten()
    .unwrap_or_default()
}

/// Serialize the passes of one rule set: two passes over the same marks would both
/// take the same delta.  The lock goes with the transaction.
pub(crate) fn lock_rule_set(rule_set: &str) {
    Spi::run_with_args(
        "SELECT pg_advisory_xact_lock(hashtext('pg_ripple.infer:' || $1))",
        &[pgrx::datum::DatumWithOid::from(rule_set)],
    )
    .unwrap_or_else(|e| pgrx::error!("infer lock error: {e}"));
}

/// The state table, created once.  `false` when it is missing and this role may not
/// create it (the full pass then runs, as it always did).
fn state_table_ready() -> bool {
    if table_exists("_pg_ripple.infer_state") {
        return true;
    }
    let may_create =
        Spi::get_one::<bool>("SELECT has_schema_privilege(current_user, '_pg_ripple', 'CREATE')")
            .ok()
            .flatten()
            .unwrap_or(false);
    if !may_create {
        return false;
    }
    Spi::run("SELECT pg_advisory_xact_lock(hashtext('pg_ripple.infer_state ddl'))")
        .unwrap_or_else(|e| pgrx::error!("infer_state lock error: {e}"));
    Spi::run(
        "CREATE TABLE IF NOT EXISTS _pg_ripple.infer_state ( \
             rule_set  TEXT   NOT NULL, \
             pred      BIGINT NOT NULL, \
             rules_hash TEXT  NOT NULL, \
             w         BIGINT NOT NULL, \
             cnt       BIGINT NOT NULL, \
             sum_i     TEXT   NOT NULL, \
             sum_x     TEXT   NOT NULL, \
             tcnt      BIGINT NOT NULL, \
             tsum_i    TEXT   NOT NULL, \
             tsum_x    TEXT   NOT NULL, \
             PRIMARY KEY (rule_set, pred) \
         )",
    )
    .unwrap_or_else(|e| pgrx::error!("infer_state creation error: {e}"));
    true
}

fn load_marks(rule_set: &str) -> Option<(String, BTreeMap<i64, Mark>)> {
    Spi::connect(|client| {
        let rows = client
            .select(
                "SELECT pred, rules_hash, w, cnt, sum_i, sum_x, tcnt, tsum_i, tsum_x \
                   FROM _pg_ripple.infer_state WHERE rule_set = $1",
                None,
                &[pgrx::datum::DatumWithOid::from(rule_set)],
            )
            .unwrap_or_else(|e| pgrx::error!("infer_state read error: {e}"));
        let mut hash = String::new();
        let mut marks = BTreeMap::new();
        for row in rows {
            let pred = row.get::<i64>(1).ok().flatten()?;
            hash = row.get::<String>(2).ok().flatten()?;
            let w = row.get::<i64>(3).ok().flatten()?;
            let cnt = row.get::<i64>(4).ok().flatten()?;
            let sum_i = to_i128(&row.get::<String>(5).ok().flatten()?);
            let sum_x = to_i128(&row.get::<String>(6).ok().flatten()?);
            let tcnt = row.get::<i64>(7).ok().flatten()?;
            let tsum_i = to_i128(&row.get::<String>(8).ok().flatten()?);
            let tsum_x = to_i128(&row.get::<String>(9).ok().flatten()?);
            marks.insert(
                pred,
                Mark {
                    w,
                    rows: Fp { cnt, sum_i, sum_x },
                    tombs: Fp {
                        cnt: tcnt,
                        sum_i: tsum_i,
                        sum_x: tsum_x,
                    },
                },
            );
        }
        (!marks.is_empty()).then_some((hash, marks))
    })
}

fn save_marks(rule_set: &str, hash: &str, marks: &BTreeMap<i64, Mark>) {
    Spi::run_with_args(
        "DELETE FROM _pg_ripple.infer_state WHERE rule_set = $1",
        &[pgrx::datum::DatumWithOid::from(rule_set)],
    )
    .unwrap_or_else(|e| pgrx::error!("infer_state delete error: {e}"));
    for (pred, m) in marks {
        Spi::run_with_args(
            "INSERT INTO _pg_ripple.infer_state \
                 (rule_set, pred, rules_hash, w, cnt, sum_i, sum_x, tcnt, tsum_i, tsum_x) \
             VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)",
            &[
                pgrx::datum::DatumWithOid::from(rule_set),
                pgrx::datum::DatumWithOid::from(*pred),
                pgrx::datum::DatumWithOid::from(hash),
                pgrx::datum::DatumWithOid::from(m.w),
                pgrx::datum::DatumWithOid::from(m.rows.cnt),
                pgrx::datum::DatumWithOid::from(m.rows.sum_i.to_string().as_str()),
                pgrx::datum::DatumWithOid::from(m.rows.sum_x.to_string().as_str()),
                pgrx::datum::DatumWithOid::from(m.tombs.cnt),
                pgrx::datum::DatumWithOid::from(m.tombs.sum_i.to_string().as_str()),
                pgrx::datum::DatumWithOid::from(m.tombs.sum_x.to_string().as_str()),
            ],
        )
        .unwrap_or_else(|e| pgrx::error!("infer_state write error: {e}"));
    }
}

/// Forget a rule set's marks: the next pass runs in full.
fn forget(rule_set: &str) {
    if table_exists("_pg_ripple.infer_state") {
        Spi::run_with_args(
            "DELETE FROM _pg_ripple.infer_state WHERE rule_set = $1",
            &[pgrx::datum::DatumWithOid::from(rule_set)],
        )
        .unwrap_or_else(|e| pgrx::error!("infer_state delete error: {e}"));
    }
}

/// Before a full pass: the marks the rule set would have, taken now.  `None` when the
/// rule set is not one the incremental pass handles.
pub(crate) fn begin_full(rule_set: &str, rules: &[Rule]) -> Option<FullPass> {
    if !crate::INFER_INCREMENTAL.get() {
        forget(rule_set);
        return None;
    }
    let preds = match mentioned_predicates(rules) {
        Some(p) if crate::DATALOG_MAX_DEPTH.get() == 0 => p,
        _ => {
            forget(rule_set);
            return None;
        }
    };
    if !state_table_ready() {
        return None;
    }
    let mut marks = BTreeMap::new();
    for p in preds {
        let rows = physical_rows(p)?;
        let (fp, w) = fingerprint(&rows);
        marks.insert(
            p,
            Mark {
                w,
                rows: fp,
                tombs: tombstone_fp(p),
            },
        );
    }
    Some(FullPass {
        rule_set: rule_set.to_owned(),
        hash: rules_hash(rule_set),
        marks,
    })
}

impl FullPass {
    /// After a full pass: a pass that inserted nothing found the fixpoint, and the marks
    /// taken before it describe the rows it left.  Otherwise the next pass runs in full.
    pub(crate) fn finish(self, inserted: usize) {
        if inserted == 0 {
            save_marks(&self.rule_set, &self.hash, &self.marks);
        } else {
            forget(&self.rule_set);
        }
    }
}

fn drop_temp(preds: &BTreeSet<i64>) {
    super::incremental_derivations::drop_temp_tables(preds);
}

/// The two join settings the rounds turn off, so that a small delta is joined with the
/// stored rows by index probes: left to itself the planner merge-joins the delta with a
/// sorted scan of the whole main table (1.6 s for 2,613 delta rows on the production
/// graph) because it takes the fan-out of a hub for a few rows.
fn set_joins(on: Option<(String, String)>) -> (String, String) {
    let read = |name: &str| {
        Spi::get_one::<String>(&format!("SELECT current_setting('{name}')"))
            .ok()
            .flatten()
            .unwrap_or_else(|| "on".to_owned())
    };
    let before = (read("enable_mergejoin"), read("enable_hashjoin"));
    let (m, h) = on.unwrap_or_else(|| ("off".to_owned(), "off".to_owned()));
    for (name, value) in [("enable_mergejoin", m), ("enable_hashjoin", h)] {
        Spi::run_with_args(
            "SELECT set_config($1, $2, true)",
            &[
                pgrx::datum::DatumWithOid::from(name),
                pgrx::datum::DatumWithOid::from(value.as_str()),
            ],
        )
        .unwrap_or_else(|e| pgrx::error!("incremental inference: set_config failed: {e}"));
    }
    before
}

/// A variant compiled as `INSERT INTO <target> (s, o, g) <select> ON CONFLICT DO NOTHING`,
/// rewritten to write into `_dl_cand_{head}` the first `limit` rows of the select and to
/// return how many rows the select produced (at most `limit`).  `None` if the compiler's
/// text is not that shape.
fn capped_variant(sql: &str, head_pred: i64, limit: i64) -> Option<String> {
    let body = sql.strip_suffix("\nON CONFLICT DO NOTHING")?;
    let (first, select) = body.split_once('\n')?;
    if !(first.starts_with("INSERT INTO ") && first.ends_with(" (s, o, g)")) {
        return None;
    }
    Some(format!(
        "WITH q(s, o, g) AS ({select} LIMIT {limit}), \
              ins AS (INSERT INTO _dl_cand_{head_pred} (s, o, g) SELECT s, o, g FROM q \
                      ON CONFLICT DO NOTHING) \
         SELECT count(*)::bigint FROM q"
    ))
}

fn nonempty(table: &str) -> bool {
    Spi::get_one::<bool>(&format!("SELECT EXISTS (SELECT 1 FROM {table})"))
        .ok()
        .flatten()
        .unwrap_or(false)
}

/// The predicate a rule closes, when the rule is `p(x,z) :- p(x,y), p(y,z)` in one graph
/// variable and no other rule of the set derives `p`: the new rows of `p` then reach
/// the closure through [`closure_candidates`], not through the generic variants.
fn closure_rule(rule: &Rule, rules: &[Rule]) -> Option<i64> {
    let head = rule.head.as_ref()?;
    let (Term::Const(p), Term::Var(x), Term::Var(z), Term::Var(g)) =
        (&head.p, &head.s, &head.o, &head.g)
    else {
        return None;
    };
    let [BodyLiteral::Positive(a), BodyLiteral::Positive(b)] = rule.body.as_slice() else {
        return None;
    };
    let (Term::Const(pa), Term::Var(ax), Term::Var(ay), Term::Var(ag)) = (&a.p, &a.s, &a.o, &a.g)
    else {
        return None;
    };
    let (Term::Const(pb), Term::Var(by), Term::Var(bz), Term::Var(bg)) = (&b.p, &b.s, &b.o, &b.g)
    else {
        return None;
    };
    let shape = pa == p && pb == p && ax == x && bz == z && ay == by && ag == g && bg == g;
    let distinct = x != z && x != ay && ay != z;
    let heads_p = rules
        .iter()
        .filter(|r| matches!(r.head.as_ref().map(|h| &h.p), Some(Term::Const(id)) if id == p))
        .count();
    (shape && distinct && heads_p == 1).then_some(*p)
}

/// The closure rule `p(x,z) :- p(x,y), p(y,z)` for the first delta of `p`, without the
/// generic variants.  The stored rows of `p` (`i <= w`) are closed under the rule: the
/// previous pass ended at a fixpoint.  A new row (u,v) therefore adds exactly the pairs
/// (x,z) with a stored path x..u and a stored path v..z, and a path through several new
/// rows is a pair of the closure of the new rows over the stored ones.  Generic variants
/// find the same rows, but feed every row they derive back as a delta that joins with
/// the whole closure again: on the production graph 10 new edges enumerate over a
/// million candidates for the 2,715 that this step does.
///
/// Stores the pairs the stored rows lack (`_dl_acc_{p}` and `_dl_nx_{p}`, as the
/// accumulate step of a round does) and returns how many candidate pairs it enumerated;
/// `None` when the delta is not one this step should take (too many new rows, too wide
/// a closure) and the full pass is better.
fn closure_candidates(p: i64, w: i64, full: &str, room: i64) -> Option<i64> {
    let rows = physical_rows(p)?;
    // New rows already derived by the stored closure add nothing.
    Spi::run(&format!(
        "CREATE TEMP TABLE _dl_cd_{p} ON COMMIT DROP AS \
         SELECT d.s, d.o, d.g FROM _dl_in_{p} d \
          WHERE NOT EXISTS (SELECT 1 FROM ({rows}) r \
                             WHERE r.s = d.s AND r.o = d.o AND r.g = d.g AND r.i <= {w})"
    ))
    .unwrap_or_else(|e| pgrx::error!("incremental inference: closure delta failed: {e}"));
    let edges = Spi::get_one::<i64>(&format!("SELECT count(*) FROM _dl_cd_{p}"))
        .ok()
        .flatten()
        .unwrap_or(0);
    if edges == 0 {
        return Some(0);
    }
    if edges > MAX_CLOSURE_EDGES {
        return None;
    }
    for name in ["_dl_ct", "_dl_ctl"] {
        Spi::run(&format!(
            "CREATE TEMP TABLE {name}_{p} (s BIGINT NOT NULL, o BIGINT NOT NULL, \
             g BIGINT NOT NULL, UNIQUE (s, o, g)) ON COMMIT DROP"
        ))
        .unwrap_or_else(|e| pgrx::error!("incremental inference: temp table failed: {e}"));
        Spi::run(&format!(
            "INSERT INTO {name}_{p} SELECT s, o, g FROM _dl_cd_{p}"
        ))
        .unwrap_or_else(|e| pgrx::error!("incremental inference: temp fill failed: {e}"));
    }
    Spi::run(&format!("ANALYZE _dl_cd_{p}"))
        .unwrap_or_else(|e| pgrx::error!("incremental inference: analyze failed: {e}"));

    // The closure of the new rows over the stored ones: (u,v) and (u2,v2) new, with a
    // stored path v..u2 (or v = u2), make (u,v2).  Semi-naive: only the pairs found in
    // the last step join again.
    for _ in 0..MAX_CLOSURE_EDGES {
        let found = Spi::get_one::<i64>(&format!(
            "WITH new AS ( \
               INSERT INTO _dl_ct_{p} (s, o, g) \
               SELECT DISTINCT l.s, d.o, l.g FROM _dl_ctl_{p} l JOIN _dl_cd_{p} d ON d.g = l.g \
                  AND (d.s = l.o OR EXISTS (SELECT 1 FROM {full} f \
                                             WHERE f.s = l.o AND f.o = d.s AND f.g = l.g)) \
               ON CONFLICT DO NOTHING RETURNING s, o, g), \
             clr AS (DELETE FROM _dl_ctl_{p} RETURNING 1), \
             nxt AS (INSERT INTO _dl_ctl_{p} (s, o, g) SELECT s, o, g FROM new RETURNING 1) \
             SELECT count(*)::bigint FROM nxt"
        ))
        .unwrap_or_else(|e| pgrx::error!("incremental inference: closure step failed: {e}"))
        .unwrap_or(0);
        if found == 0 {
            break;
        }
        let pairs = Spi::get_one::<i64>(&format!("SELECT count(*) FROM _dl_ct_{p}"))
            .ok()
            .flatten()
            .unwrap_or(0);
        if pairs > MAX_CLOSURE_PAIRS {
            return None;
        }
    }

    // Everything that reaches u (or u itself), against everything v reaches (or v itself).
    // The pairs the stored rows already have are dropped here and the rest are stored
    // as new rows in the same statement: on a graph with hubs the product is mostly
    // pairs that exist (by another route), and writing them to a table with a unique
    // index first costs three times what finding them does.
    let produced = Spi::get_one::<i64>(&format!(
        "WITH q(s, o, g) AS ( \
           SELECT a.s, b.o, t.g FROM _dl_ct_{p} t \
             CROSS JOIN LATERAL (SELECT t.s AS s UNION ALL \
                                 SELECT f.s FROM {full} f WHERE f.o = t.s AND f.g = t.g) a \
             CROSS JOIN LATERAL (SELECT t.o AS o UNION ALL \
                                 SELECT f.o FROM {full} f WHERE f.s = t.o AND f.g = t.g) b \
           LIMIT {limit}), \
         ins AS ( \
           INSERT INTO _dl_acc_{p} (s, o, g) \
           SELECT DISTINCT q.s, q.o, q.g FROM q \
            WHERE NOT EXISTS (SELECT 1 FROM {vis} v \
                               WHERE v.s = q.s AND v.o = q.o AND v.g = q.g) \
           ON CONFLICT DO NOTHING RETURNING s, o, g), \
         nx AS (INSERT INTO _dl_nx_{p} (s, o, g) SELECT s, o, g FROM ins) \
         SELECT count(*)::bigint FROM q",
        limit = room + 1,
        vis = visible_expr(p)
    ))
    .unwrap_or_else(|e| pgrx::error!("incremental inference: closure product failed: {e}"))
    .unwrap_or(0);
    Some(produced)
}

/// The incremental pass.  `Some(n)` when it ran (or found nothing to do), `None` when
/// the full pass has to run.  Nothing is written before it knows which.
pub(crate) fn try_incremental(rule_set: &str, rules: &[Rule]) -> Option<i64> {
    if !crate::INFER_INCREMENTAL.get() || crate::DATALOG_MAX_DEPTH.get() != 0 {
        return None;
    }
    let preds = mentioned_predicates(rules)?;
    if !table_exists("_pg_ripple.infer_state") {
        return None;
    }
    let (hash, marks) = load_marks(rule_set)?;
    if hash != rules_hash(rule_set) || marks.keys().copied().collect::<BTreeSet<_>>() != preds {
        pgrx::debug1!(
            "incremental inference: full pass instead (the rules are not the marked ones)"
        );
        return None;
    }

    // The rows below each mark are as they were left, and the rows above them are the
    // first delta.  One scan of each predicate answers both; a pass with nothing new
    // creates no table.
    let mut pending = 0i64;
    for (p, mark) in &marks {
        let (old, newer) = scan_around(*p, mark.w)?;
        let tombs = tombstone_fp(*p);
        if old != mark.rows || tombs != mark.tombs || tombs.cnt != 0 {
            pgrx::debug1!(
                "incremental inference: full pass instead (the stored rows of predicate {p} \
                 are not the marked ones)"
            );
            return None;
        }
        pending += newer;
    }
    if pending == 0 {
        return Some(rules.len() as i64);
    }
    if pending > MAX_DELTA_ROWS {
        pgrx::debug1!("incremental inference: full pass instead ({pending} new rows)");
        return None;
    }
    drop_temp(&preds);
    let mut raw: BTreeMap<i64, (Fp, i64)> = BTreeMap::new();
    for (p, mark) in &marks {
        let rows = physical_rows(*p)?;
        Spi::run(&format!(
            "CREATE TEMP TABLE _dl_raw_{p} ON COMMIT DROP AS \
             SELECT s, o, g, i FROM ({rows}) r WHERE i > {}",
            mark.w
        ))
        .unwrap_or_else(|e| pgrx::error!("incremental inference: delta read failed: {e}"));
        raw.insert(
            *p,
            fingerprint(&format!("SELECT s, o, g, i FROM _dl_raw_{p}")),
        );
    }

    let heads: BTreeSet<i64> = rules
        .iter()
        .filter_map(|r| match r.head.as_ref().map(|h| &h.p) {
            Some(Term::Const(id)) => Some(*id),
            _ => None,
        })
        .collect();
    for h in &heads {
        if !has_dedicated_vp(*h) {
            crate::storage::merge::ensure_htap_tables(*h);
        }
    }

    for p in &preds {
        let heads_it = heads.contains(p);
        for name in ["_dl_in", "_dl_cand", "_dl_nx", "_dl_acc"] {
            let derived_only = name != "_dl_in";
            if derived_only && !heads_it {
                continue;
            }
            Spi::run(&format!(
                "CREATE TEMP TABLE {name}_{p} (s BIGINT NOT NULL, o BIGINT NOT NULL, \
                 g BIGINT NOT NULL DEFAULT 0, UNIQUE (s, o, g)) ON COMMIT DROP"
            ))
            .unwrap_or_else(|e| pgrx::error!("incremental inference: temp table failed: {e}"));
        }
        if heads_it {
            Spi::run(&format!("CREATE INDEX ON _dl_acc_{p} (o, s)"))
                .unwrap_or_else(|e| pgrx::error!("incremental inference: temp index failed: {e}"));
        }
        Spi::run(&format!(
            "INSERT INTO _dl_in_{p} SELECT DISTINCT s, o, g FROM _dl_raw_{p} ON CONFLICT DO NOTHING"
        ))
        .unwrap_or_else(|e| pgrx::error!("incremental inference: delta fill failed: {e}"));
    }

    let (record_derivs, shared_heads) = super::incremental_derivations::prepare_pass(rules);

    let closure_of: Vec<Option<i64>> = rules.iter().map(|r| closure_rule(r, rules)).collect();
    let delta_name = |p: i64| format!("_dl_in_{p}");
    let cand_name = |p: i64| format!("_dl_cand_{p}");
    let full_name = |p: i64| read_expr(p, heads.contains(&p));
    let mut candidates = 0i64;

    // Rounds.  Nothing reaches the stored rows until the last one: a pass that grows past
    // its budget is dropped and the full pass runs.
    let started = std::time::Instant::now();
    let joins_before = set_joins(None);
    let give_up = |preds: &BTreeSet<i64>, joins: (String, String), why: &str| {
        pgrx::debug1!(
            "incremental inference: full pass instead ({why}) after {} ms",
            started.elapsed().as_millis()
        );
        set_joins(Some(joins));
        drop_temp(preds);
    };
    let mut round = 0usize;
    loop {
        let mut live: HashSet<i64> = HashSet::new();
        for p in &preds {
            if nonempty(&format!("_dl_in_{p}")) {
                Spi::run(&format!("ANALYZE _dl_in_{p}"))
                    .unwrap_or_else(|e| pgrx::error!("incremental inference: analyze failed: {e}"));
                live.insert(*p);
            }
        }
        if live.is_empty() {
            break;
        }
        round += 1;
        if round > MAX_ROUNDS {
            pgrx::error!("incremental inference did not converge in {MAX_ROUNDS} rounds");
        }
        let round_started = std::time::Instant::now();

        for (idx, rule) in rules.iter().enumerate() {
            if let Some(p) = closure_of[idx] {
                // The closure rule runs once, on the first delta: what it derives is
                // already closed, and no other rule derives `p`.
                if round == 1 && live.contains(&p) {
                    let w = marks.get(&p).map_or(0, |m| m.w);
                    let room = MAX_CANDIDATES - candidates;
                    let closure_started = std::time::Instant::now();
                    let produced = closure_candidates(p, w, &full_name(p), room);
                    pgrx::debug1!(
                        "incremental inference: closure of predicate {p}: {produced:?} candidates, {} ms",
                        closure_started.elapsed().as_millis()
                    );
                    let Some(produced) = produced else {
                        give_up(&preds, joins_before, "closure step");
                        return None;
                    };
                    candidates += produced;
                    if candidates > MAX_CANDIDATES {
                        give_up(&preds, joins_before, "candidates");
                        return None;
                    }
                }
                continue;
            }
            let variants = compile_rule_delta_variants_with(
                rule,
                &live,
                &delta_name,
                Some(&cand_name),
                &full_name,
            )
            .unwrap_or_else(|e| pgrx::error!("incremental inference: rule compile error: {e}"));
            let Some(Term::Const(head_pred)) = rule.head.as_ref().map(|h| h.p.clone()) else {
                give_up(&preds, joins_before, "rule head");
                return None;
            };
            for sql in variants {
                // The rows a variant produces are counted, and it stops one past the rows
                // the pass may still produce: a delta that touches a hub would otherwise
                // run one statement for minutes.
                let room = MAX_CANDIDATES - candidates;
                let Some(capped) = capped_variant(&sql, head_pred, room + 1) else {
                    give_up(&preds, joins_before, "variant shape");
                    return None;
                };
                let produced = Spi::get_one::<i64>(&capped)
                    .unwrap_or_else(|e| pgrx::error!("incremental inference: variant failed: {e}"))
                    .unwrap_or(0);
                candidates += produced;
                if candidates > MAX_CANDIDATES {
                    give_up(&preds, joins_before, "candidates");
                    return None;
                }
            }
        }

        let rules_ms = round_started.elapsed().as_millis();
        for h in &heads {
            if !nonempty(&format!("_dl_cand_{h}")) {
                continue;
            }
            if record_derivs && shared_heads.contains(h) {
                super::incremental_derivations::capture_touched(*h);
            }
            Spi::run(&format!(
                "WITH ins AS ( \
                   INSERT INTO _dl_acc_{h} (s, o, g) \
                   SELECT c.s, c.o, c.g FROM _dl_cand_{h} c \
                   WHERE NOT EXISTS (SELECT 1 FROM {vis} v \
                                      WHERE v.s = c.s AND v.o = c.o AND v.g = c.g) \
                   ON CONFLICT DO NOTHING RETURNING s, o, g \
                 ) INSERT INTO _dl_nx_{h} (s, o, g) SELECT s, o, g FROM ins",
                vis = visible_expr(*h)
            ))
            .unwrap_or_else(|e| pgrx::error!("incremental inference: accumulate failed: {e}"));
            Spi::run(&format!("TRUNCATE _dl_cand_{h}"))
                .unwrap_or_else(|e| pgrx::error!("incremental inference: truncate failed: {e}"));
        }
        let mut new_rows = 0i64;
        for h in &heads {
            new_rows += Spi::get_one::<i64>(&format!("SELECT count(*) FROM _dl_acc_{h}"))
                .ok()
                .flatten()
                .unwrap_or(0);
        }
        if new_rows > MAX_NEW_ROWS {
            give_up(&preds, joins_before, "new rows");
            return None;
        }

        pgrx::debug1!(
            "incremental inference: round {round}: rules {rules_ms} ms, then {} ms to store, \
             {new_rows} new rows so far",
            round_started.elapsed().as_millis() - rules_ms
        );
        if started.elapsed().as_millis() > MAX_ROUND_MILLIS {
            give_up(&preds, joins_before, "time");
            return None;
        }

        // The next delta of each predicate is what this round added to it.
        for p in &preds {
            Spi::run(&format!("TRUNCATE _dl_in_{p}"))
                .unwrap_or_else(|e| pgrx::error!("incremental inference: truncate failed: {e}"));
            if heads.contains(p) {
                Spi::run(&format!(
                    "INSERT INTO _dl_in_{p} SELECT s, o, g FROM _dl_nx_{p} ON CONFLICT DO NOTHING"
                ))
                .unwrap_or_else(|e| pgrx::error!("incremental inference: next delta failed: {e}"));
                Spi::run(&format!("TRUNCATE _dl_nx_{p}")).unwrap_or_else(|e| {
                    pgrx::error!("incremental inference: truncate failed: {e}")
                });
            }
        }
    }

    // Done and inside the budget: the derived rows go to the delta tables, and the marks
    // move past them and past the delta.
    set_joins(Some(joins_before));
    let store_started = std::time::Instant::now();
    let mut inserted: BTreeMap<i64, (Fp, i64)> = BTreeMap::new();
    let mut touched_graphs: BTreeSet<i64> = BTreeSet::new();
    let mut total_inserted = 0i64;
    for h in &heads {
        if !nonempty(&format!("_dl_acc_{h}")) {
            continue;
        }
        let graphs = Spi::connect(|client| {
            client
                .select(&format!("SELECT DISTINCT g FROM _dl_acc_{h}"), None, &[])
                .map(|rows| {
                    rows.map(|r| r.get::<i64>(1).ok().flatten())
                        .collect::<Vec<_>>()
                })
        })
        .unwrap_or_else(|e| pgrx::error!("incremental inference: graph read failed: {e}"));
        touched_graphs.extend(graphs.into_iter().flatten());
        let text = super::incremental_derivations::insert_delta_rows(*h, record_derivs);
        let (fp, max_i, _) = parse_fp(&text);
        let cnt = fp.cnt;
        total_inserted += cnt;
        inserted.insert(*h, (fp, max_i));
    }

    if record_derivs {
        let counts: BTreeMap<i64, i64> = inserted.iter().map(|(h, (fp, _))| (*h, fp.cnt)).collect();
        super::incremental_derivations::record_incremental_derivations(
            rule_set,
            rules,
            &counts,
            &shared_heads,
        );
    }

    let mut next = marks.clone();
    for (p, mark) in next.iter_mut() {
        let (raw_fp, raw_max) = raw.get(p).copied().unwrap_or_default();
        let (ins_fp, ins_max) = inserted.get(p).copied().unwrap_or_default();
        mark.w = mark.w.max(raw_max).max(ins_max);
        mark.rows = mark.rows.add(raw_fp).add(ins_fp);
    }
    save_marks(rule_set, &hash, &next);

    if total_inserted > 0 {
        crate::shmem::record_delta_inserts(total_inserted);
        for g in touched_graphs {
            crate::storage::mutation_journal::record_write(g);
        }
        crate::storage::mutation_journal::flush();
    }
    pgrx::debug1!(
        "incremental inference: {total_inserted} rows in {round} rounds, {candidates} candidates, \
         {} ms ({} ms to store)",
        started.elapsed().as_millis(),
        store_started.elapsed().as_millis()
    );
    drop_temp(&preds);
    Some(rules.len() as i64)
}
