//! Incremental derivation provenance recording for `pg_ripple.infer` when
//! `pg_ripple.record_derivations = on`.
//!
//! Keeps `incremental.rs` under the Q13-04 file-size limit while giving the
//! incremental inference path exact provenance parity with the full plain path
//! (`seminaive.rs`):
//!
//! - Newly inserted inferred rows of a head predicate `h` are captured via
//!   `RETURNING i, s, o, g` into a per-pass temp table `_dl_ins_{h}`.
//! - For single-rule head predicates (`heads_count == 1`), only `_dl_ins_{h}`
//!   can yield new `(derived_sid, rule_name)` rows because the initial `rd=1`
//!   full pass already recorded provenance for all previously stored rows.
//! - For shared-head predicates (`heads_count > 1`), `_dl_touched_{h}` also
//!   captures delta-derived candidates that already existed in storage so a
//!   second rule deriving an existing inferred triple still records its proof.

use std::collections::{BTreeMap, BTreeSet};

use pgrx::prelude::*;

use super::incremental::FP_AGGREGATES;
use super::{Rule, Term};

/// Drop every temporary table the incremental pass (and its derivation tracking) may create.
pub(crate) fn drop_temp_tables(preds: &BTreeSet<i64>) {
    for p in preds {
        for prefix in [
            "_dl_raw",
            "_dl_in",
            "_dl_cand",
            "_dl_nx",
            "_dl_acc",
            "_dl_cd",
            "_dl_ct",
            "_dl_ctl",
            "_dl_ins",
            "_dl_touched",
        ] {
            Spi::run(&format!("DROP TABLE IF EXISTS {prefix}_{p}"))
                .unwrap_or_else(|e| pgrx::error!("incremental inference cleanup error: {e}"));
        }
    }
}

/// Prepare derivation tracking for an incremental pass.
/// Returns `(record_derivations_enabled, shared_head_predicates)`.
pub(crate) fn prepare_pass(rules: &[Rule]) -> (bool, BTreeSet<i64>) {
    if !crate::RECORD_DERIVATIONS.get() {
        return (false, BTreeSet::new());
    }
    let shared = shared_head_predicates(rules);
    for &h in &shared {
        create_touched_table(h);
    }
    (true, shared)
}

/// Insert `_dl_acc_{pred_id}` into `_pg_ripple.vp_{pred_id}_delta` (`source = 1`),
/// capturing `(i, s, o, g)` into `_dl_ins_{pred_id}` when `record_derivs` is true,
/// and return the `FP_AGGREGATES` fingerprint text.
pub(crate) fn insert_delta_rows(pred_id: i64, record_derivs: bool) -> String {
    if record_derivs {
        return insert_and_capture(pred_id);
    }
    Spi::get_one::<String>(&format!(
        "WITH ins AS ( \
           INSERT INTO _pg_ripple.vp_{pred_id}_delta (s, o, g, source) \
           SELECT s, o, g, 1 FROM _dl_acc_{pred_id} ON CONFLICT DO NOTHING RETURNING s, o, g, i \
         ) SELECT concat_ws('|', {FP_AGGREGATES}) FROM ins"
    ))
    .unwrap_or_else(|e| pgrx::error!("incremental inference: insert failed: {e}"))
    .unwrap_or_else(|| pgrx::error!("incremental inference: empty fingerprint on insert"))
}

/// Head predicates that appear as the head of 2+ rules in `rules`.
pub(crate) fn shared_head_predicates(rules: &[Rule]) -> BTreeSet<i64> {
    let mut counts: BTreeMap<i64, usize> = BTreeMap::new();
    for rule in rules {
        if let Some(Term::Const(id)) = rule.head.as_ref().map(|h| &h.p) {
            *counts.entry(*id).or_insert(0) += 1;
        }
    }
    counts
        .into_iter()
        .filter_map(|(id, n)| (n > 1).then_some(id))
        .collect()
}

/// Create the candidate-tracking temp table for a shared-head predicate.
pub(crate) fn create_touched_table(pred_id: i64) {
    Spi::run(&format!(
        "CREATE TEMP TABLE _dl_touched_{pred_id} \
         (s BIGINT NOT NULL, o BIGINT NOT NULL, g BIGINT NOT NULL DEFAULT 0, UNIQUE (s, o, g)) \
         ON COMMIT DROP"
    ))
    .unwrap_or_else(|e| pgrx::error!("incremental derivations: create touched table failed: {e}"));
}

/// Record delta-derived candidates for a shared-head predicate before dedup.
pub(crate) fn capture_touched(pred_id: i64) {
    Spi::run(&format!(
        "INSERT INTO _dl_touched_{pred_id} (s, o, g) \
         SELECT s, o, g FROM _dl_cand_{pred_id} ON CONFLICT DO NOTHING"
    ))
    .unwrap_or_else(|e| pgrx::error!("incremental derivations: capture touched failed: {e}"));
}

/// Insert `_dl_acc_{pred_id}` into `_pg_ripple.vp_{pred_id}_delta` (`source = 1`),
/// capture the newly inserted `(i, s, o, g)` rows into `_dl_ins_{pred_id}`, and
/// return the `FP_AGGREGATES` fingerprint string of the inserted rows.
pub(crate) fn insert_and_capture(pred_id: i64) -> String {
    Spi::run(&format!("DROP TABLE IF EXISTS _dl_ins_{pred_id}"))
        .unwrap_or_else(|e| pgrx::error!("incremental derivations: drop ins table failed: {e}"));
    Spi::run(&format!(
        "CREATE TEMP TABLE _dl_ins_{pred_id} \
         (i BIGINT NOT NULL, s BIGINT NOT NULL, o BIGINT NOT NULL, g BIGINT NOT NULL) \
         ON COMMIT DROP"
    ))
    .unwrap_or_else(|e| pgrx::error!("incremental derivations: create ins table failed: {e}"));

    let text = Spi::get_one::<String>(&format!(
        "WITH ins AS ( \
           INSERT INTO _pg_ripple.vp_{pred_id}_delta (s, o, g, source) \
           SELECT s, o, g, 1 FROM _dl_acc_{pred_id} ON CONFLICT DO NOTHING RETURNING i, s, o, g \
         ), cap AS ( \
           INSERT INTO _dl_ins_{pred_id} (i, s, o, g) SELECT i, s, o, g FROM ins RETURNING i, s, o, g \
         ) SELECT concat_ws('|', {FP_AGGREGATES}) FROM cap"
    ))
    .unwrap_or_else(|e| pgrx::error!("incremental derivations: insert/capture failed: {e}"))
    .unwrap_or_else(|| pgrx::error!("incremental derivations: empty fingerprint on insert"));

    Spi::run(&format!("CREATE INDEX ON _dl_ins_{pred_id} (s, o)"))
        .unwrap_or_else(|e| pgrx::error!("incremental derivations: index ins table failed: {e}"));
    text
}

fn table_has_rows(name: &str) -> bool {
    Spi::get_one::<bool>(&format!("SELECT EXISTS (SELECT 1 FROM {name})"))
        .unwrap_or_else(|e| pgrx::error!("incremental derivations: exists check failed: {e}"))
        .unwrap_or(false)
}

/// Record derivations strictly for rows derived/touched during this incremental pass.
pub(crate) fn record_incremental_derivations(
    rule_set: &str,
    rules: &[Rule],
    inserted_counts: &BTreeMap<i64, i64>,
    shared_heads: &BTreeSet<i64>,
) {
    if !crate::RECORD_DERIVATIONS.get() {
        return;
    }

    let mut active_single: BTreeSet<i64> = BTreeSet::new();
    let mut active_shared: BTreeSet<i64> = BTreeSet::new();

    for (&pred_id, &cnt) in inserted_counts {
        if cnt > 0 {
            let ins_tbl = format!("_dl_ins_{pred_id}");
            Spi::run(&format!("ANALYZE {ins_tbl}"))
                .unwrap_or_else(|e| pgrx::log!("incremental derivations analyze: {e}"));
            if shared_heads.contains(&pred_id) {
                active_shared.insert(pred_id);
            } else {
                active_single.insert(pred_id);
            }
        }
    }
    for &pred_id in shared_heads {
        let touched_tbl = format!("_dl_touched_{pred_id}");
        if table_has_rows(&touched_tbl) {
            Spi::run(&format!("ANALYZE {touched_tbl}"))
                .unwrap_or_else(|e| pgrx::log!("incremental derivations analyze: {e}"));
            active_shared.insert(pred_id);
        }
    }

    if active_single.is_empty() && active_shared.is_empty() {
        return;
    }

    let targets_fn = |pred_id: i64| -> Option<super::derivations::DerivationTargets> {
        if active_single.contains(&pred_id) {
            let ins_tbl = format!("_dl_ins_{pred_id}");
            return Some(super::derivations::DerivationTargets {
                delta_table: ins_tbl.clone(),
                sid_source: format!("(SELECT i, s, o, g FROM {ins_tbl})"),
            });
        }
        if active_shared.contains(&pred_id) {
            let touched_tbl = format!("_dl_touched_{pred_id}");
            let has_ins = inserted_counts.get(&pred_id).copied().unwrap_or(0) > 0;
            let delta_table = if has_ins {
                format!(
                    "(SELECT s, o, g FROM _dl_ins_{pred_id} UNION SELECT s, o, g FROM {touched_tbl})"
                )
            } else {
                touched_tbl
            };
            // Resolve derived_sid from canonical delta storage (source = 1), matching
            // the plain full path in seminaive.rs.
            return Some(super::derivations::DerivationTargets {
                delta_table,
                sid_source: format!(
                    "(SELECT i, s, o, g FROM _pg_ripple.vp_{pred_id}_delta WHERE source = 1)"
                ),
            });
        }
        None
    };

    for rule in rules {
        super::derivations::record_rule_derivations_with_targets(rule, rule_set, &targets_fn);
    }
}
