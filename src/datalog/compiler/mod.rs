//! SQL compiler for Datalog rules.
//!
//! Each Datalog rule is compiled to one or more SQL statements:
//!
//! - **Non-recursive rules** → `INSERT … SELECT … ON CONFLICT DO NOTHING`
//! - **Recursive rules**     → `WITH RECURSIVE … UNION … INSERT … SELECT` (set semantics, no CYCLE)
//! - **Negation** → `NOT EXISTS (…)` in the WHERE clause (small tables) or
//!   `LEFT JOIN … IS NULL` anti-join form (large tables, v0.29.0)
//! - **Constraint rules**    → `SELECT EXISTS (…) AS violated`
//! - **On-demand CTEs**      → `WITH RECURSIVE cte AS (…)` prepended to SPARQL SQL
//!
//! # Integer joins everywhere
//!
//! All IRI and literal constants in rules are dictionary-encoded (`i64`)
//! at parse time.  The SQL generator never emits string comparisons.
//!
//! # v0.29.0 optimizations
//!
//! - **Cost-based body atom reordering**: positive body atoms are sorted by ascending
//!   estimated VP-table cardinality (`_pg_ripple.predicates.triple_count`) before SQL
//!   generation.  Controlled by `pg_ripple.datalog_cost_reorder` (default: true).
//! - **Anti-join negation**: negated body atoms with VP-table row count ≥
//!   `pg_ripple.datalog_antijoin_threshold` compile to `LEFT JOIN … IS NULL` for
//!   better index utilisation (default threshold: 1000).
//! - **Predicate-filter pushdown**: arithmetic/comparison guards are moved into the
//!   `JOIN … ON` clause of the atom that first binds all the guard's variables,
//!   enabling the PostgreSQL planner to apply index scans early.

// v0.90.0 CQ-02 / M15-13 v0.96.0: split sub-modules
// Q15-01: internal API field; kept for public API surface or future extension consumers.
#[allow(dead_code)]
pub mod builtins;
// Q15-01: internal API field; kept for public API surface or future extension consumers.
#[allow(dead_code)]
pub mod prob;
pub mod shacl_rules;
pub mod sql;

pub use shacl_rules::compile_constraint_check;
pub use sql::{
    compile_aggregate_rule, compile_on_demand_cte, compile_rule_delta_variants_to,
    compile_rule_delta_variants_with,
};

mod rule;

pub use rule::{compile_rule_set, compile_single_rule_to};

use crate::datalog::{ArithOp, Atom, BodyLiteral, Rule, StringBuiltin, Term};
use pgrx::datum::DatumWithOid;

// ─── Helpers ──────────────────────────────────────────────────────────────────

/// Format a SQL-safe integer literal from a Term::Const.
pub(super) fn const_sql(id: i64) -> String {
    id.to_string()
}

/// Render a term in SQL: `?var` → alias column reference; `Const(n)` → integer literal.
/// `alias` is the table alias for this atom's join position (e.g. "t0", "t1").
#[allow(dead_code)] // used by compile_rule_delta_variants and compile_single_rule_to
pub(super) fn render_term_col(term: &Term, alias: &str, col: &str) -> String {
    match term {
        Term::Var(v) => format!("{alias}_{v}"), // resolved later as bound column
        Term::Const(id) => const_sql(*id),
        Term::Wildcard => format!("{alias}.{col}"),
        Term::DefaultGraph => "0".to_owned(),
    }
}

/// Check whether a term is a variable.
#[allow(dead_code)] // used in conditional logic and future optimizations
pub(super) fn is_var(term: &Term) -> bool {
    matches!(term, Term::Var(_))
}

/// Derive the VP table name for a predicate constant.
/// Used for INSERT targets (assumes dedicated HTAP tables exist).
pub(super) fn vp_table(pred_id: i64) -> String {
    // Use _pg_ripple.vp_{id} (the view that unions main and delta).
    format!("_pg_ripple.vp_{pred_id}")
}

/// Return a SQL table expression for READING triples of `pred_id`.
///
/// For predicates with dedicated HTAP tables (`predicates.table_oid IS NOT NULL`),
/// returns a UNION ALL of the dedicated view and any remaining `vp_rare` entries
/// (rare triples are not moved to the dedicated tables until a full merge/promotion).
/// For rare predicates (no dedicated table), returns a filtered `vp_rare` subquery.
///
/// This function uses SPI and must be called from within a PostgreSQL backend context.
pub fn vp_read_expr_pub(pred_id: i64) -> String {
    vp_read_expr(pred_id)
}

pub(super) fn vp_read_expr(pred_id: i64) -> String {
    if has_dedicated_vp(pred_id) {
        // Union dedicated view with any un-promoted vp_rare rows so that both
        // existing data (still in vp_rare) and newly derived data (in the delta
        // table) are visible to the rule body.
        format!(
            "(SELECT s, o, g FROM _pg_ripple.vp_{pred_id} \
              UNION ALL \
              SELECT s, o, g FROM _pg_ripple.vp_rare WHERE p = {pred_id})"
        )
    } else {
        // Pure rare predicate: all data lives in vp_rare.
        format!("(SELECT s, o, g FROM _pg_ripple.vp_rare WHERE p = {pred_id})")
    }
}

/// Every stored row of `pred_id` with its provenance: `(s, o, g, source, in_view)`.
///
/// `source` is 0 for asserted rows and 1 for derived ones; `in_view` tells the rows
/// the predicate's view returns (main minus tombstones, plus delta) from the
/// `vp_rare` rows read next to them, so a caller can skip exactly what
/// [`skip_visible`] skips.
pub(super) fn vp_read_rows_expr(pred_id: i64) -> String {
    if has_dedicated_vp(pred_id) {
        format!(
            "SELECT s, o, g, source, true AS in_view FROM _pg_ripple.vp_{pred_id} \
             UNION ALL \
             SELECT s, o, g, source, false FROM _pg_ripple.vp_rare WHERE p = {pred_id}"
        )
    } else {
        format!(
            "SELECT s, o, g, source, false AS in_view FROM _pg_ripple.vp_rare WHERE p = {pred_id}"
        )
    }
}

/// Wrap the SELECT of a plain-path insert (`mark_inferred`, target: the head's
/// HTAP delta) so it skips the rows the head's view already returns.  The delta's
/// `ON CONFLICT` only sees the delta, so every pass after a merge copied the
/// merged rows back (24 k rows per pass on one production predicate, a merge
/// cycle per pass).  The view is main minus tombstones plus delta: a deleted but
/// still derivable row is not in it and is rederived.  Asserted rows left in
/// `vp_rare` are not in it either and are copied as before.
pub(super) fn skip_visible(select_sql: String, head_pred: i64, mark_inferred: bool) -> String {
    if !mark_inferred {
        return select_sql;
    }
    format!(
        "SELECT * FROM (\n{select_sql}\n) AS ins(s, o, g, source)\n\
         WHERE NOT EXISTS (SELECT 1 FROM {view} v \
         WHERE v.s = ins.s AND v.o = ins.o AND v.g = ins.g)",
        view = vp_table(head_pred)
    )
}

/// Does `pred_id` have a dedicated HTAP VP table (`predicates.table_oid`)?
/// Single SPI probe shared by every read-expression builder.
pub(crate) fn has_dedicated_vp(pred_id: i64) -> bool {
    pgrx::Spi::get_one_with_args::<i64>(
        "SELECT table_oid::bigint FROM _pg_ripple.predicates \
         WHERE id = $1 AND table_oid IS NOT NULL",
        &[DatumWithOid::from(pred_id)],
    )
    .ok()
    .flatten()
    .is_some()
}

/// Like [`vp_read_expr`] but also projects the statement id `i`, so callers can
/// resolve SIDs of matching rows (derivation recording, justification).
///
/// Reads the same storages rule bodies read: for promoted predicates the
/// dedicated view (main − tombstones ∪ delta) UNIONed with any remaining
/// `vp_rare` rows; for rare predicates, `vp_rare` alone.
pub(crate) fn vp_sid_read_expr(pred_id: i64) -> String {
    if has_dedicated_vp(pred_id) {
        format!(
            "(SELECT s, o, g, i FROM _pg_ripple.vp_{pred_id} \
              UNION ALL \
              SELECT s, o, g, i FROM _pg_ripple.vp_rare WHERE p = {pred_id})"
        )
    } else {
        format!("(SELECT s, o, g, i FROM _pg_ripple.vp_rare WHERE p = {pred_id})")
    }
}

// ─── v0.29.0: Cost-based reordering & anti-join helpers ──────────────────────

/// Return `true` if the rule has any variable predicate (in head or body).
/// Used to detect rules that need runtime predicate variable instantiation.
pub fn has_variable_pred(rule: &Rule) -> bool {
    if rule
        .head
        .as_ref()
        .is_some_and(|h| matches!(&h.p, Term::Var(_)))
    {
        return true;
    }
    for lit in &rule.body {
        let atom = match lit {
            BodyLiteral::Positive(a) | BodyLiteral::Negated(a) => a,
            _ => continue,
        };
        if matches!(&atom.p, Term::Var(_)) {
            return true;
        }
    }
    false
}

/// Estimate the cardinality of a predicate's VP table.
///
/// Returns the `triple_count` from `_pg_ripple.predicates`, or 0 when the
/// predicate is not in the catalog (e.g., a newly derived predicate).
/// Used to sort body atoms by ascending estimated cardinality (v0.29.0).
pub(super) fn estimate_pred_cardinality(pred_id: i64) -> i64 {
    pgrx::Spi::get_one_with_args::<i64>(
        "SELECT triple_count FROM _pg_ripple.predicates WHERE id = $1",
        &[DatumWithOid::from(pred_id)],
    )
    .ok()
    .flatten()
    .unwrap_or(0)
}

/// Sort positive body atoms from a rule by ascending estimated VP-table cardinality.
///
/// Atoms with bound constants (s or o is `Term::Const`) get a synthetic lower
/// cardinality because a constant filter dramatically reduces the result set.
/// Returns a `Vec` of references in cost-ascending order.
///
/// Called only when `pg_ripple.datalog_cost_reorder = true`.
pub(super) fn cost_order_atoms(rule: &Rule) -> Vec<&Atom> {
    let mut atoms: Vec<&Atom> = rule
        .body
        .iter()
        .filter_map(|lit| {
            if let BodyLiteral::Positive(a) = lit {
                Some(a)
            } else {
                None
            }
        })
        .collect();

    atoms.sort_by_key(|atom| {
        let base = match &atom.p {
            Term::Const(id) => estimate_pred_cardinality(*id),
            _ => i64::MAX, // variable predicate: put last
        };
        // Atoms with one or two bound positions are highly selective.
        let has_bound_s = !matches!(&atom.s, Term::Var(_) | Term::Wildcard);
        let has_bound_o = !matches!(&atom.o, Term::Var(_) | Term::Wildcard);
        // DL-COST-GUC-01 (v0.83.0): read divisors from GUCs instead of hardcoded values.
        let divisor: i64 = match (has_bound_s, has_bound_o) {
            (true, true) => crate::DATALOG_COST_BOUND_SO_DIVISOR.get() as i64,
            (true, false) | (false, true) => crate::DATALOG_COST_BOUND_S_DIVISOR.get() as i64,
            (false, false) => 1,
        };
        base / divisor.max(1)
    });

    atoms
}

/// Compute the SQL condition string for an anti-join `LEFT JOIN … ON` clause.
///
/// Equivalent semantics to `build_not_exists_conds` but generates conditions
/// suitable for a `JOIN … ON` expression (with table alias prefixes).
pub(super) fn build_antijoin_on_cond(aj_alias: &str, atom: &Atom, var_map: &VarMap) -> String {
    let mut conds = Vec::new();
    if let Term::Var(v) = &atom.s {
        if let Some(ref_col) = var_map.col_ref(v) {
            conds.push(format!("{aj_alias}.s = {ref_col}"));
        }
    } else if let Term::Const(c) = &atom.s {
        conds.push(format!("{aj_alias}.s = {}", const_sql(*c)));
    }
    if let Term::Var(v) = &atom.o {
        if let Some(ref_col) = var_map.col_ref(v) {
            conds.push(format!("{aj_alias}.o = {ref_col}"));
        }
    } else if let Term::Const(c) = &atom.o {
        conds.push(format!("{aj_alias}.o = {}", const_sql(*c)));
    }
    if conds.is_empty() {
        "TRUE".to_owned()
    } else {
        conds.join(" AND ")
    }
}

/// Return true if all variables referenced by a guard literal are present in var_map.
///
/// Used to decide whether a Compare or Assign guard can be pushed down into
/// the most recent JOIN's ON clause (v0.29.0 filter pushdown).
pub(super) fn guard_fully_bound(guard: &BodyLiteral, var_map: &VarMap) -> bool {
    let check_term = |t: &Term| -> bool {
        match t {
            Term::Var(v) => var_map.col_ref(v).is_some(),
            _ => true,
        }
    };
    match guard {
        BodyLiteral::Compare(lhs, _, rhs) => check_term(lhs) && check_term(rhs),
        BodyLiteral::Assign(_var, lhs, _, rhs) => {
            // The var being assigned is allowed to be unbound here (it's being introduced).
            check_term(lhs) && check_term(rhs)
        }
        BodyLiteral::StringBuiltin(sb) => match sb {
            StringBuiltin::Strlen(t, _, r) => check_term(t) && check_term(r),
            StringBuiltin::Regex(t, _) => check_term(t),
            // v0.109.0 NS-RL:
            StringBuiltin::TrigramSimilarity(a, b, _, r) => {
                check_term(a) && check_term(b) && check_term(r)
            }
            StringBuiltin::Levenshtein(a, b, _, r) => {
                check_term(a) && check_term(b) && check_term(r)
            }
            StringBuiltin::Soundex(s, _, r) => check_term(s) && check_term(r),
            StringBuiltin::Metaphone(s, _, _, r) => check_term(s) && check_term(r),
            StringBuiltin::JaroWinkler(a, b, _, r) => {
                check_term(a) && check_term(b) && check_term(r)
            }
            // v0.111.0 PPRL Bloom-filter
            StringBuiltin::DiceSimilarity(a, b, _, r) => {
                check_term(a) && check_term(b) && check_term(r)
            }
        },
        _ => false,
    }
}

/// Compile a guard literal (Compare, Assign, StringBuiltin) to a SQL string
/// suitable for inclusion in a WHERE or JOIN ON clause.
pub(super) fn compile_guard_sql(guard: &BodyLiteral, var_map: &VarMap) -> Option<String> {
    match guard {
        BodyLiteral::Compare(lhs, op, rhs) => {
            let l = render_comparison_term(lhs, var_map);
            let r = render_comparison_term(rhs, var_map);
            Some(format!("{l} {} {r}", compare_op_sql(op)))
        }
        BodyLiteral::Assign(var, lhs, op, rhs) => {
            let l = render_comparison_term(lhs, var_map);
            let r_raw = render_comparison_term(rhs, var_map);
            let r = if matches!(op, ArithOp::Div) {
                format!("NULLIF({r_raw}, 0)")
            } else {
                r_raw
            };
            let col_expr = format!("({l} {} {r})", arith_op_sql(op));
            // Bind the computed variable so downstream code can reference it.
            // We return None here because Assign is handled separately (needs var_map mutation).
            let _ = (var, col_expr); // suppress unused warning
            None
        }
        BodyLiteral::StringBuiltin(sb) => match sb {
            StringBuiltin::Strlen(term, op, rhs_term) => {
                let col = render_comparison_term(term, var_map);
                let r = render_comparison_term(rhs_term, var_map);
                Some(format!("LENGTH({col}::text) {} {r}", compare_op_sql(op)))
            }
            StringBuiltin::Regex(term, pattern) => {
                let col = render_comparison_term(term, var_map);
                let escaped = pattern.replace('\'', "''");
                Some(format!("{col}::text ~ '{escaped}'"))
            }
            // v0.109.0 NS-RL string similarity built-ins
            StringBuiltin::TrigramSimilarity(a_term, b_term, op, rhs_term) => {
                let a_col = render_comparison_term(a_term, var_map);
                let b_col = render_comparison_term(b_term, var_map);
                let r = render_comparison_term(rhs_term, var_map);
                Some(format!(
                    "pg_ripple._fuzzy_match_guard({a_col}::text, {b_col}::text) {} {r}",
                    compare_op_sql(op)
                ))
            }
            StringBuiltin::Levenshtein(a_term, b_term, op, rhs_term) => {
                let a_col = render_comparison_term(a_term, var_map);
                let b_col = render_comparison_term(b_term, var_map);
                let r = render_comparison_term(rhs_term, var_map);
                Some(format!(
                    "levenshtein({a_col}::text, {b_col}::text) {} {r}",
                    compare_op_sql(op)
                ))
            }
            StringBuiltin::Soundex(s_term, op, rhs_term) => {
                let s_col = render_comparison_term(s_term, var_map);
                let r = render_comparison_term(rhs_term, var_map);
                Some(format!(
                    "soundex({s_col}::text) {} {r}::text",
                    compare_op_sql(op)
                ))
            }
            StringBuiltin::Metaphone(s_term, maxlen, op, rhs_term) => {
                let s_col = render_comparison_term(s_term, var_map);
                let r = render_comparison_term(rhs_term, var_map);
                Some(format!(
                    "metaphone({s_col}::text, {maxlen}) {} {r}::text",
                    compare_op_sql(op)
                ))
            }
            StringBuiltin::JaroWinkler(a_term, b_term, op, rhs_term) => {
                let a_col = render_comparison_term(a_term, var_map);
                let b_col = render_comparison_term(b_term, var_map);
                let r = render_comparison_term(rhs_term, var_map);
                Some(format!(
                    "jarowinkler({a_col}::text, {b_col}::text) {} {r}",
                    compare_op_sql(op)
                ))
            }
            // v0.111.0 PPRL Bloom-filter
            StringBuiltin::DiceSimilarity(a_term, b_term, op, rhs_term) => {
                let a_col = render_comparison_term(a_term, var_map);
                let b_col = render_comparison_term(b_term, var_map);
                let r = render_comparison_term(rhs_term, var_map);
                Some(format!(
                    "pg_ripple.dice_similarity({a_col}::text, {b_col}::text) {} {r}",
                    compare_op_sql(op)
                ))
            }
        },
        _ => None,
    }
}

// ─── Variable map ─────────────────────────────────────────────────────────────

/// Variable→(alias, column) mapping built while iterating body atoms.
#[derive(Default)]
pub(crate) struct VarMap {
    bindings: Vec<(String, String, String)>, // (var_name, alias, col)
}

impl VarMap {
    fn bind(&mut self, var: &str, alias: &str, col: &str) {
        // Only record first binding; subsequent are join conditions.
        if !self.bindings.iter().any(|(v, _, _)| v == var) {
            self.bindings
                .push((var.to_owned(), alias.to_owned(), col.to_owned()));
        }
    }

    /// Return `alias.col` for a variable, or just `alias` if `col` is empty
    /// (used for computed expressions bound via Assign).
    fn col_ref(&self, var: &str) -> Option<String> {
        self.bindings
            .iter()
            .find(|(v, _, _)| v == var)
            .map(|(_, a, c)| {
                if c.is_empty() {
                    a.clone()
                } else {
                    format!("{a}.{c}")
                }
            })
    }
}

// ─── v0.107.0 sequential operator helpers ─────────────────────────────────────

/// Resolve a predicate IRI or `<IRI>` string to its dictionary integer id.
/// Returns 0 when the predicate is not in the dictionary (new predicate that has
/// no triples yet — safe to return 0 because the EXISTS subquery will just yield
/// false for an unknown predicate).
fn resolve_predicate_id(pred: &str) -> i64 {
    let iri = if pred.starts_with('<') && pred.ends_with('>') {
        &pred[1..pred.len() - 1]
    } else if pred.starts_with("ex:") || pred.contains(':') {
        // attempt dictionary lookup for prefixed form
        pred
    } else {
        pred
    };
    crate::dictionary::lookup_iri(iri).unwrap_or(0)
}

/// Resolve a SEQUENCE argument token to a SQL expression usable in a WHERE clause.
///
/// - `?varName` → the column reference from `var_map` if bound, else `TRUE`
/// - `<IRI>` or `prefix:local` → dictionary-encoded integer constant
/// - `'literal'` → 0 (best-effort; literals not in scope for sequence subjects)
fn resolve_term_ref(tok: &str, var_map: &VarMap) -> String {
    let tok = tok.trim();
    if let Some(var) = tok.strip_prefix('?') {
        if let Some(col) = var_map.col_ref(var) {
            return format!("TRUE AND e1.s = {col}"); // placeholder: binding to e1.s
        }
        // Variable not yet bound — skip the condition.
        return "TRUE".to_owned();
    }
    // IRI or prefixed name — encode to dictionary id.
    let id = resolve_predicate_id(tok);
    format!("TRUE AND e1.s = {id}")
}

pub(super) fn is_recursive_rule(rule: &Rule, head_pred: i64) -> bool {
    for lit in &rule.body {
        if let BodyLiteral::Positive(atom) = lit
            && let Term::Const(p) = &atom.p
            && *p == head_pred
        {
            return true;
        }
    }
    false
}

/// Whether two graph terms of one rule stand for the same graph: the same variable,
/// both the default graph, or the same constant.
fn same_graph(a: &Term, b: &Term) -> bool {
    match (a, b) {
        (Term::Var(x), Term::Var(y)) => x == y,
        (Term::Const(x), Term::Const(y)) => x == y,
        (Term::DefaultGraph, Term::DefaultGraph) => true,
        _ => false,
    }
}

/// The recursive rules `sql::compile_recursive_rule` computes: a transitive closure,
/// `p(x,z) :- a(x,y), b(y,z)` with `p` as `a`, as `b` or as both, one graph, every
/// subject and object a distinct variable and no other literal in the body.  That
/// compiler reads only the predicates of the atoms: the constants of an atom, the
/// positions of its variables, a comparison or a negation do not reach the SQL.  Any
/// other rule that mentions its head predicate in the body (a symmetric rule, a rule
/// with a constant, `?x a <C> :- ?x a <D>`) is compiled as an ordinary rule over the
/// stored rows (FB-0510).
pub(super) fn is_closure_rule(rule: &Rule, head_pred: i64) -> bool {
    let Some(head) = &rule.head else {
        return false;
    };
    let (Term::Var(x), Term::Var(z)) = (&head.s, &head.o) else {
        return false;
    };
    let [BodyLiteral::Positive(a), BodyLiteral::Positive(b)] = rule.body.as_slice() else {
        return false;
    };
    let (Term::Var(ax), Term::Var(ay), Term::Const(pa)) = (&a.s, &a.o, &a.p) else {
        return false;
    };
    let (Term::Var(by), Term::Var(bz), Term::Const(pb)) = (&b.s, &b.o, &b.p) else {
        return false;
    };
    let chained = ax == x && bz == z && ay == by && x != z && x != ay && ay != z;
    let one_graph = same_graph(&head.g, &a.g) && same_graph(&a.g, &b.g);
    chained && one_graph && (*pa == head_pred || *pb == head_pred)
}

// ─── Compile recursive rule ────────────────────────────────────────────────
// (See sql.rs for compile_recursive_rule implementation)

// v0.122.0 H17-02: helpers extracted to helpers.rs
pub(super) mod helpers;
pub(crate) use helpers::{
    arith_op_sql, build_join_cond, build_not_exists_conds, compare_op_sql, head_g_select_expr,
    render_comparison_term,
};
