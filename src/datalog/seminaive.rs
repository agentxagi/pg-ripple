//! Semi-naive evaluation engine for Datalog inference.
//!
//! # Algorithm
//!
//! For each stratum S of the rule set:
//! 1. **Seed**: run all rules once against the full VP tables to get the first
//!    round of derived triples.  Store in `_dl_delta_{pred_id}` temp tables.
//! 2. **Fixpoint loop**: on each iteration, generate one SQL variant per body
//!    atom that references a derived predicate, using the delta table for that
//!    atom and full VP tables for all others.  Terminate when no new triples.
//! 3. Materialise derived triples into `vp_rare`.

use pgrx::prelude::*;

use super::{
    Rule, Term, attach_catalog_name, check_subsumption, compile_rule_delta_variants_to,
    compile_rule_set, compile_single_rule_to, has_variable_pred, parse_rules,
};

mod var_pred;

use var_pred::run_var_pred_rule;

/// Materialise this run's derived rows for `pred_id` from `delta_table` (an
/// `(s, o, g)` temp table) into the predicate's canonical storage and update
/// the catalog triple count.
///
/// v0.130.0 VAL-207 CANON-TARGET: promoted predicates receive the rows in
/// their HTAP delta (`_pg_ripple.vp_{id}_delta`, source = 1); rare predicates
/// keep `vp_rare` (source = 1).  Both inference paths — plain and semi-naive —
/// land in the same storage, so `ON CONFLICT` deduplicates instead of
/// materialising the same logical fact twice with distinct SIDs.
///
/// The delta's `ON CONFLICT` only sees the delta, so rows the view already
/// returns (main minus tombstones, plus delta) are skipped: otherwise every pass
/// after a merge copied the merged rows back and counted them as derived.
pub(crate) fn materialise_derived_rows(pred_id: i64, delta_table: &str) -> i64 {
    let dedicated = super::compiler::has_dedicated_vp(pred_id);
    let cnt = if dedicated {
        Spi::get_one::<i64>(&format!(
            "WITH ins AS ( \
               INSERT INTO _pg_ripple.vp_{pred_id}_delta (s, o, g, source) \
               SELECT d.s, d.o, d.g, 1 FROM {delta_table} d \
               WHERE NOT EXISTS (SELECT 1 FROM _pg_ripple.vp_{pred_id} v \
                   WHERE v.s = d.s AND v.o = d.o AND v.g = d.g) \
               ON CONFLICT DO NOTHING RETURNING 1 \
             ) SELECT COUNT(*)::bigint FROM ins"
        ))
        .unwrap_or(None)
        .unwrap_or(0)
    } else {
        Spi::get_one::<i64>(&format!(
            "WITH ins AS ( \
               INSERT INTO _pg_ripple.vp_rare (p, s, o, g, source) \
               SELECT {pred_id}::bigint, s, o, g, 1 FROM {delta_table} \
               ON CONFLICT DO NOTHING RETURNING 1 \
             ) SELECT COUNT(*)::bigint FROM ins"
        ))
        .unwrap_or(None)
        .unwrap_or(0)
    };
    if cnt > 0 && dedicated {
        // The rows sit in vp_{id}_delta: the merge worker skips its cycle while
        // the shared counter says every delta is empty (item 10).
        crate::shmem::record_delta_inserts(cnt);
    }
    if cnt > 0 {
        Spi::run_with_args(
            "INSERT INTO _pg_ripple.predicates (id, table_oid, triple_count) \
             VALUES ($1, NULL, $2) \
             ON CONFLICT (id) DO UPDATE \
                 SET triple_count = _pg_ripple.predicates.triple_count + EXCLUDED.triple_count",
            &[
                pgrx::datum::DatumWithOid::from(pred_id),
                pgrx::datum::DatumWithOid::from(cnt),
            ],
        )
        .unwrap_or_else(|e| pgrx::log!("datalog cleanup: {e}"));
    }
    cnt
}

/// Run one compiled rule `INSERT` (the target is the head predicate's HTAP
/// delta) and add the rows it wrote to the shared delta counter.
///
/// The merge worker skips a cycle while `shmem::delta_is_empty()`, and the
/// counter only moved for `insert_triple` and the bulk loaders: a delta that
/// grew by inference was not merged until some counted write arrived (item 10).
/// SPI reports the rows processed for a single statement, so rule statements
/// run one at a time.
pub(crate) fn run_rule_insert(sql: &str) -> Result<(), pgrx::spi::SpiError> {
    run_rule_insert_counted(sql).map(|_| ())
}

/// [`run_rule_insert`] that also returns how many rows the statement wrote.
pub(crate) fn run_rule_insert_counted(sql: &str) -> Result<usize, pgrx::spi::SpiError> {
    let rows = Spi::connect_mut(|client| client.update(sql, None, &[]).map(|t| t.len()))?;
    if rows > 0 {
        crate::shmem::record_delta_inserts(rows as i64);
    }
    Ok(rows)
}

/// Remove eliminated rules, dropping exactly one rule instance per returned
/// text.  `check_subsumption` reports the `rule_text` of each eliminated rule
/// occurrence, so a genuinely duplicated rule keeps its first copy here — a
/// plain text-set filter removed every copy at once and silently disabled the
/// rule entirely (v0.129.0).
fn filter_subsumed(all_rules: &[Rule], eliminated: &[String]) -> Vec<Rule> {
    let mut to_drop: std::collections::HashMap<&str, usize> = std::collections::HashMap::new();
    for text in eliminated {
        *to_drop.entry(text.as_str()).or_insert(0) += 1;
    }
    all_rules
        .iter()
        .filter(|r| match to_drop.get_mut(r.rule_text.as_str()) {
            Some(count) if *count > 0 => {
                *count -= 1;
                false
            }
            _ => true,
        })
        .cloned()
        .collect()
}

// ─── Main semi-naive inference entry point ───────────────────────────────────

/// Execute on-demand materialization using semi-naive evaluation.
/// Returns `(total_triples_derived, iteration_count)`.
pub fn run_inference_seminaive(rule_set_name: &str) -> (i64, i32) {
    super::ensure_catalog();

    let parallel_workers = crate::DATALOG_PARALLEL_WORKERS.get() as usize;
    let sequence_batch = crate::DATALOG_SEQUENCE_BATCH.get();
    if parallel_workers > 1 {
        Spi::connect(|client| {
            let _ =
                super::parallel::preallocate_sid_ranges(client, parallel_workers, sequence_batch);
        });
    }

    let rule_rows: Vec<(String, i32, bool, Option<String>)> = {
        // VAL-208: carry the catalog rule name (annotation-free text loses
        // the @name label on reparse).
        let sql = "SELECT rule_text, stratum, is_recursive, name \
                   FROM _pg_ripple.rules \
                   WHERE rule_set = $1 AND active = true \
                   ORDER BY stratum, id";
        Spi::connect(|client| {
            client
                .select(sql, None, &[pgrx::datum::DatumWithOid::from(rule_set_name)])
                .unwrap_or_else(|e| pgrx::error!("rule select SPI error: {e}"))
                .map(|row| {
                    let text: String = row.get::<String>(1).ok().flatten().unwrap_or_default();
                    let stratum: i32 = row.get::<i32>(2).ok().flatten().unwrap_or(0);
                    let recursive: bool = row.get::<bool>(3).ok().flatten().unwrap_or(false);
                    let name: Option<String> = row.get::<String>(4).ok().flatten();
                    (text, stratum, recursive, name)
                })
                .collect::<Vec<_>>()
        })
    };

    if rule_rows.is_empty() {
        return (0, 0);
    }

    let mut all_rules: Vec<Rule> = Vec::new();
    for (rule_text, _stratum, _recursive, catalog_name) in &rule_rows {
        match parse_rules(rule_text, rule_set_name) {
            Ok(mut rs) => {
                attach_catalog_name(&mut rs.rules, catalog_name.as_deref());
                all_rules.extend(rs.rules);
            }
            Err(e) => pgrx::warning!("rule parse error during semi-naive inference: {e}"),
        }
    }

    if all_rules.is_empty() {
        return (0, 0);
    }

    let all_rules = if crate::SAMEAS_REASONING.get() {
        let sameas_map = super::rewrite::compute_sameas_map();
        super::rewrite::apply_sameas_to_rules(&all_rules, &sameas_map)
    } else {
        all_rules
    };

    let derived_pred_ids: std::collections::HashSet<i64> = all_rules
        .iter()
        .filter_map(|r| {
            r.head.as_ref().and_then(|h| {
                if let Term::Const(id) = &h.p {
                    Some(*id)
                } else {
                    None
                }
            })
        })
        .collect();

    let eliminated_rules = check_subsumption(&all_rules);
    let active_rules: Vec<Rule> = if eliminated_rules.is_empty() {
        all_rules.clone()
    } else {
        filter_subsumed(&all_rules, &eliminated_rules)
    };

    for &pred_id in &derived_pred_ids {
        Spi::run_with_args(&format!("DROP TABLE IF EXISTS _dl_delta_{pred_id}"), &[])
            .unwrap_or_else(|e| pgrx::log!("datalog cleanup: {e}"));
        Spi::run_with_args(
            &format!(
                "CREATE TEMP TABLE _dl_delta_{pred_id} \
                 (s BIGINT NOT NULL, o BIGINT NOT NULL, g BIGINT NOT NULL DEFAULT 0, \
                  UNIQUE (s, o, g))"
            ),
            &[],
        )
        .unwrap_or_else(|e| pgrx::error!("semi-naive: create delta temp table error: {e}"));
    }

    for rule in &active_rules {
        let Some(head_atom) = &rule.head else {
            continue;
        };
        let head_pred = match &head_atom.p {
            Term::Const(id) => *id,
            _ => continue,
        };
        if !derived_pred_ids.contains(&head_pred) {
            continue;
        }
        let target = format!("_dl_delta_{head_pred}");
        match compile_single_rule_to(rule, &target) {
            Ok(sql) => {
                if let Err(e) = Spi::run_with_args(&sql, &[]) {
                    pgrx::warning!("semi-naive seed SQL error: {e}: SQL={sql}");
                }
            }
            Err(e) => pgrx::warning!("semi-naive rule compile error: {e}"),
        }
    }
    // v0.51.0 (S3-4): parallel::execute_with_savepoint() is available for
    // per-group SAVEPOINT isolation; wiring deferred to maintain test stability.

    let delta_index_threshold = crate::DELTA_INDEX_THRESHOLD.get() as i64;
    if delta_index_threshold > 0 {
        for &pred_id in &derived_pred_ids {
            let row_cnt = Spi::get_one::<i64>(&format!("SELECT count(*) FROM _dl_delta_{pred_id}"))
                .unwrap_or(None)
                .unwrap_or(0);
            if row_cnt >= delta_index_threshold {
                let idx_name = format!("_dl_delta_{pred_id}_so_idx");
                Spi::run_with_args(&format!("DROP INDEX IF EXISTS {idx_name}"), &[])
                    .unwrap_or_else(|e| pgrx::log!("datalog cleanup: {e}"));
                Spi::run_with_args(
                    &format!("CREATE INDEX {idx_name} ON _dl_delta_{pred_id} (s, o)"),
                    &[],
                )
                .unwrap_or_else(|e| pgrx::log!("datalog cleanup: {e}"));
            }
        }
    }

    let mut iteration_count = 1i32;
    let max_iterations = 10_000i32;

    loop {
        if iteration_count >= max_iterations {
            pgrx::warning!(
                "semi-naive inference: reached max iteration limit ({max_iterations}); \
                 possible infinite derivation chain in rule set '{rule_set_name}'"
            );
            break;
        }
        iteration_count += 1;

        for &pred_id in &derived_pred_ids {
            Spi::run_with_args(
                &format!("DROP TABLE IF EXISTS _dl_delta_new_{pred_id}"),
                &[],
            )
            .unwrap_or_else(|e| pgrx::log!("datalog cleanup: {e}"));
            Spi::run_with_args(
                &format!(
                    "CREATE TEMP TABLE _dl_delta_new_{pred_id} \
                     (s BIGINT NOT NULL, o BIGINT NOT NULL, g BIGINT NOT NULL DEFAULT 0, \
                      UNIQUE (s, o, g))"
                ),
                &[],
            )
            .unwrap_or_else(|e| pgrx::error!("semi-naive: create delta_new error: {e}"));
        }

        let mut new_this_iter = 0i64;
        let delta_fn = |pred_id: i64| -> String { format!("_dl_delta_{pred_id}") };
        let new_delta_fn = |pred_id: i64| -> String { format!("_dl_delta_new_{pred_id}") };

        for rule in &active_rules {
            let Some(head_atom) = &rule.head else {
                continue;
            };
            let head_pred = match &head_atom.p {
                Term::Const(id) => *id,
                _ => continue,
            };
            if !derived_pred_ids.contains(&head_pred) {
                continue;
            }

            match compile_rule_delta_variants_to(
                rule,
                &derived_pred_ids,
                &delta_fn,
                Some(&new_delta_fn),
            ) {
                Ok(variant_sqls) => {
                    for sql in &variant_sqls {
                        if let Err(e) = Spi::run_with_args(sql, &[]) {
                            pgrx::warning!("semi-naive variant SQL error: {e}: SQL={sql}");
                        }
                    }
                }
                Err(e) => pgrx::warning!("semi-naive compile error: {e}"),
            }
        }

        for &pred_id in &derived_pred_ids {
            let cnt = Spi::get_one::<i64>(&format!(
                "SELECT count(*) FROM _dl_delta_new_{pred_id} n \
                 WHERE NOT EXISTS ( \
                     SELECT 1 FROM _dl_delta_{pred_id} d \
                     WHERE d.s = n.s AND d.o = n.o AND d.g = n.g \
                 )"
            ))
            .unwrap_or(None)
            .unwrap_or(0);
            new_this_iter += cnt;
        }

        for &pred_id in &derived_pred_ids {
            Spi::run_with_args(
                &format!(
                    "INSERT INTO _dl_delta_{pred_id} (s, o, g) \
                     SELECT s, o, g FROM _dl_delta_new_{pred_id} ON CONFLICT DO NOTHING"
                ),
                &[],
            )
            .unwrap_or_else(|e| pgrx::log!("datalog cleanup: {e}"));
            Spi::run_with_args(
                &format!("DROP TABLE IF EXISTS _dl_delta_new_{pred_id}"),
                &[],
            )
            .unwrap_or_else(|e| pgrx::log!("datalog cleanup: {e}"));
        }

        if new_this_iter == 0 {
            break;
        }
    }

    let mut total_derived: i64 = 0;
    for &pred_id in &derived_pred_ids {
        // v0.129.0 CONFLICT-03: materialise as inferred (source = 1) so that
        // rule_conflicts('runtime'), DRed retraction and justify() can tell
        // derived rows apart from asserted ones. ON CONFLICT DO NOTHING keeps
        // an asserted (source = 0) row intact when the same triple was also
        // derivable.
        // v0.130.0 VAL-207: materialisation targets the predicate's canonical
        // storage (promoted delta instead of an unconditional vp_rare copy).
        let cnt = materialise_derived_rows(pred_id, &format!("_dl_delta_{pred_id}"));
        total_derived += cnt;
    }

    // v0.100.0 PROOF-TREE-01: record derivation provenance when record_derivations = on.
    // Delta tables are still live here (dropped further below), so we can use them
    // to filter to only newly-derived rows.
    if crate::RECORD_DERIVATIONS.get() && total_derived > 0 {
        let targets_fn = |pred_id: i64| -> Option<super::derivations::DerivationTargets> {
            Some(super::derivations::DerivationTargets {
                delta_table: format!("_dl_delta_{pred_id}"),
                // v0.130.0 VAL-207: resolve SIDs where the run materialised
                // them — the promoted delta, or vp_rare for rare predicates.
                sid_source: super::derivations::canonical_sid_source(pred_id),
            })
        };
        for rule in &active_rules {
            super::derivations::record_rule_derivations_with_targets(
                rule,
                rule_set_name,
                &targets_fn,
            );
        }
    }

    // v0.87.0 PROB-DATALOG-01: propagate confidence scores when probabilistic_datalog = on.
    if crate::PROBABILISTIC_DATALOG.get() {
        for rule in &active_rules {
            let rule_weight = rule.weight.unwrap_or(1.0);
            let Some(head_atom) = &rule.head else {
                continue;
            };
            let head_pred = match &head_atom.p {
                Term::Const(id) => *id,
                _ => continue,
            };
            if !derived_pred_ids.contains(&head_pred) {
                continue;
            }
            // Insert confidence rows for all newly-derived SIDs using noisy-OR merge.
            // Confidence = rule_weight * COALESCE(body atom confidence, 1.0) ... (conjunction).
            // ON CONFLICT implements noisy-OR: 1 - (1-existing) * (1-new).
            let conf_sql = format!(
                "INSERT INTO _pg_ripple.confidence (statement_id, confidence, model) \
                 SELECT vp.i, \
                   LEAST(1.0, {rule_weight}::float8), \
                   'datalog' \
                 FROM _pg_ripple.vp_rare vp \
                 WHERE vp.p = {head_pred}::bigint AND vp.source = 1 \
                 ON CONFLICT (statement_id, model) DO UPDATE \
                   SET confidence = 1.0 - \
                     (1.0 - EXCLUDED.confidence) * \
                     (1.0 - _pg_ripple.confidence.confidence)"
            );
            if let Err(e) = Spi::run_with_args(&conf_sql, &[]) {
                pgrx::warning!("probabilistic confidence insert error: {e}");
            }
        }
    }

    // JOURNAL-DATALOG-01: collect affected graph IDs from delta tables before
    // dropping them, then record writes for CONSTRUCT writeback rules (CF-D fix).
    if total_derived > 0 {
        let mut affected_graphs: std::collections::HashSet<i64> = std::collections::HashSet::new();
        for &pred_id in &derived_pred_ids {
            let rows = Spi::connect(|client| {
                client
                    .select(
                        &format!("SELECT DISTINCT g FROM _dl_delta_{pred_id}"),
                        None,
                        &[],
                    )
                    .unwrap_or_else(|_| {
                        pgrx::error!("DISTINCT g query failed on _dl_delta_{pred_id}")
                    })
                    .map(|row| row.get::<i64>(1).ok().flatten())
                    .collect::<Vec<_>>()
            });
            for g in rows.into_iter().flatten() {
                affected_graphs.insert(g);
            }
        }
        for g in affected_graphs {
            crate::storage::mutation_journal::record_write(g);
        }
        crate::storage::mutation_journal::flush();
    }

    for &pred_id in &derived_pred_ids {
        Spi::run_with_args(&format!("DROP TABLE IF EXISTS _dl_delta_{pred_id}"), &[])
            .unwrap_or_else(|e| pgrx::log!("datalog cleanup: {e}"));
        Spi::run_with_args(
            &format!("DROP TABLE IF EXISTS _dl_delta_new_{pred_id}"),
            &[],
        )
        .unwrap_or_else(|e| pgrx::log!("datalog cleanup: {e}"));
    }

    (total_derived, iteration_count)
}

/// Like `run_inference_seminaive` but also returns subsumption and parallel statistics.
/// Returns `(total_derived, iterations, eliminated_rule_texts, parallel_groups, max_concurrent)`.
pub fn run_inference_seminaive_full(rule_set_name: &str) -> (i64, i32, Vec<String>, usize, usize) {
    super::ensure_catalog();

    let rule_rows: Vec<(String, i32, bool, Option<String>)> = {
        // VAL-208: carry the catalog rule name (annotation-free text loses
        // the @name label on reparse).
        let sql = "SELECT rule_text, stratum, is_recursive, name \
                   FROM _pg_ripple.rules \
                   WHERE rule_set = $1 AND active = true \
                   ORDER BY stratum, id";
        Spi::connect(|client| {
            client
                .select(sql, None, &[pgrx::datum::DatumWithOid::from(rule_set_name)])
                .unwrap_or_else(|e| pgrx::error!("rule select SPI error: {e}"))
                .map(|row| {
                    let text: String = row.get::<String>(1).ok().flatten().unwrap_or_default();
                    let stratum: i32 = row.get::<i32>(2).ok().flatten().unwrap_or(0);
                    let recursive: bool = row.get::<bool>(3).ok().flatten().unwrap_or(false);
                    let name: Option<String> = row.get::<String>(4).ok().flatten();
                    (text, stratum, recursive, name)
                })
                .collect::<Vec<_>>()
        })
    };

    if rule_rows.is_empty() {
        return (0, 0, vec![], 0, 0);
    }

    let mut all_rules: Vec<Rule> = Vec::new();
    for (rule_text, _stratum, _recursive, catalog_name) in &rule_rows {
        match parse_rules(rule_text, rule_set_name) {
            Ok(mut rs) => {
                attach_catalog_name(&mut rs.rules, catalog_name.as_deref());
                all_rules.extend(rs.rules);
            }
            Err(e) => pgrx::warning!("rule parse error during full semi-naive inference: {e}"),
        }
    }

    let parallel_workers = crate::DATALOG_PARALLEL_WORKERS.get();
    let analysis = super::parallel::partition_into_parallel_groups(&all_rules, parallel_workers);
    let parallel_groups = analysis.parallel_groups;
    let max_concurrent = analysis.max_concurrent;

    let eliminated = check_subsumption(&all_rules);
    let (derived, iters) = run_inference_seminaive(rule_set_name);
    (derived, iters, eliminated, parallel_groups, max_concurrent)
}

// ─── Basic inference (non-semi-naive path) ───────────────────────────────────

/// Execute on-demand materialization using the simple (non-semi-naive) path.
pub fn run_inference(rule_set_name: &str) -> i64 {
    super::ensure_catalog();
    // One pass per rule set at a time: the incremental marks are read and moved by it.
    super::incremental::lock_rule_set(rule_set_name);

    let rules_sql = "SELECT rule_text, stratum, is_recursive, name \
                     FROM _pg_ripple.rules \
                     WHERE rule_set = $1 AND active = true \
                     ORDER BY stratum, id";

    let rule_rows = Spi::connect(|client| {
        client
            .select(
                rules_sql,
                None,
                &[pgrx::datum::DatumWithOid::from(rule_set_name)],
            )
            .unwrap_or_else(|e| pgrx::error!("rule select SPI error: {e}"))
            .map(|row| {
                let text: String = row.get::<String>(1).ok().flatten().unwrap_or_default();
                let stratum: i32 = row.get::<i32>(2).ok().flatten().unwrap_or(0);
                let recursive: bool = row.get::<bool>(3).ok().flatten().unwrap_or(false);
                let name: Option<String> = row.get::<String>(4).ok().flatten();
                (text, stratum, recursive, name)
            })
            .collect::<Vec<_>>()
    });

    if crate::SAMEAS_REASONING.get() {
        let _ = super::rewrite::compute_sameas_map();
    }

    // Parse all rules upfront so provenance recording can attribute each
    // derived fact to its rule after the SQL batch executes (VAL-207).
    let mut all_rules: Vec<Rule> = Vec::new();
    for (rule_text, _stratum, _recursive, catalog_name) in &rule_rows {
        match parse_rules(rule_text, rule_set_name) {
            Ok(mut rs) => {
                attach_catalog_name(&mut rs.rules, catalog_name.as_deref());
                all_rules.extend(rs.rules);
            }
            Err(e) => pgrx::warning!("rule parse error during inference: {e}"),
        }
    }

    // FB-0517: when the rows the previous pass saw are as it left them, derive only what
    // the rows added since bring.  `None`: run the full pass below.
    if let Some(done) = super::incremental::try_incremental(rule_set_name, &all_rules) {
        return done;
    }
    let full_pass = super::incremental::begin_full(rule_set_name, &all_rules);
    let mut inserted_rows = 0usize;

    let mut total_derived = 0i64;
    // P13-05 (v0.85.0): batch rule SQL statements in groups of 100 before sending to SPI,
    // reducing peak memory and SPI round-trip overhead for large rule sets.
    let mut sql_batch: Vec<String> = Vec::with_capacity(100);

    let flush_batch = |batch: &mut Vec<String>, derived: &mut i64, inserted: &mut usize| {
        if batch.is_empty() {
            return;
        }
        for sql in batch.iter() {
            match run_rule_insert_counted(sql) {
                Ok(n) => {
                    *derived += 1;
                    *inserted += n;
                }
                Err(e) => pgrx::warning!("inference SQL error: {e}: SQL={sql}"),
            }
        }
        batch.clear();
    };

    for rule in &all_rules {
        if has_variable_pred(rule) {
            flush_batch(&mut sql_batch, &mut total_derived, &mut inserted_rows);
            total_derived += run_var_pred_rule(rule);
        } else {
            match compile_rule_set(std::slice::from_ref(rule)) {
                Ok(sqls) => {
                    for sql in sqls {
                        sql_batch.push(sql);
                        if sql_batch.len() >= 100 {
                            flush_batch(&mut sql_batch, &mut total_derived, &mut inserted_rows);
                        }
                    }
                }
                Err(e) => pgrx::warning!("rule compile error: {e}"),
            }
        }
    }
    flush_batch(&mut sql_batch, &mut total_derived, &mut inserted_rows);

    // v0.130.0 PROOF-TREE-02 (VAL-207 option A): record derivation provenance
    // from the plain path too — the production write path (`infer`) gains the
    // same proof trees the semi-naive fixpoint already writes.
    if crate::RECORD_DERIVATIONS.get() && total_derived > 0 {
        let targets_fn = |pred_id: i64| -> Option<super::derivations::DerivationTargets> {
            let delta = format!("_pg_ripple.vp_{pred_id}_delta");
            let exists = Spi::get_one_with_args::<bool>(
                "SELECT to_regclass($1::text) IS NOT NULL",
                &[pgrx::datum::DatumWithOid::from(delta.clone())],
            )
            .ok()
            .flatten()
            .unwrap_or(false);
            if !exists {
                return None;
            }
            // Filter: rows this path materialised carry source = 1
            // (compile_single_rule marks inferred); user-asserted delta rows
            // stay source = 0.
            Some(super::derivations::DerivationTargets {
                delta_table: format!("(SELECT s, o, g FROM {delta} WHERE source = 1)"),
                sid_source: format!("(SELECT i, s, o, g FROM {delta} WHERE source = 1)"),
            })
        };
        for rule in &all_rules {
            super::derivations::record_rule_derivations_with_targets(
                rule,
                rule_set_name,
                &targets_fn,
            );
        }
    }

    if let Some(full) = full_pass {
        full.finish(inserted_rows);
    }

    // JOURNAL-DATALOG-01: flush mutation journal so CONSTRUCT writeback fires
    // after simple (non-seminaive) inference (CF-D fix).
    if total_derived > 0 {
        let graph_rows = Spi::connect(|client| {
            client
                .select("SELECT DISTINCT g FROM _pg_ripple.vp_rare", None, &[])
                .unwrap_or_else(|e| pgrx::error!("run_inference: graph query failed: {e}"))
                .map(|row| row.get::<i64>(1).ok().flatten())
                .collect::<Vec<_>>()
        });
        for g in graph_rows.into_iter().flatten() {
            crate::storage::mutation_journal::record_write(g);
        }
        crate::storage::mutation_journal::flush();
    }
    total_derived
}

// ─── Inner semi-naive helper (used by coordinator) ───────────────────────────

/// Run semi-naive inference over a specific set of rules and materialise results.
pub(crate) fn run_seminaive_inner(rules: &[Rule], rule_set_name: &str) -> (i64, i32) {
    let derived_pred_ids: std::collections::HashSet<i64> = rules
        .iter()
        .filter_map(|r| {
            r.head.as_ref().and_then(|h| {
                if let Term::Const(id) = &h.p {
                    Some(*id)
                } else {
                    None
                }
            })
        })
        .collect();

    if derived_pred_ids.is_empty() {
        return (0, 0);
    }

    for &pred_id in &derived_pred_ids {
        Spi::run_with_args(&format!("DROP TABLE IF EXISTS _dl_delta_{pred_id}"), &[])
            .unwrap_or_else(|e| pgrx::log!("datalog cleanup: {e}"));
        Spi::run_with_args(
            &format!("CREATE TEMP TABLE _dl_delta_{pred_id} \
                 (s BIGINT NOT NULL, o BIGINT NOT NULL, g BIGINT NOT NULL DEFAULT 0, UNIQUE (s, o, g))"),
            &[],
        )
        .unwrap_or_else(|e| pgrx::error!("run_seminaive_inner: delta table error: {e}"));
    }

    for rule in rules {
        let Some(head_atom) = &rule.head else {
            continue;
        };
        let head_pred = match &head_atom.p {
            Term::Const(id) => *id,
            _ => continue,
        };
        if !derived_pred_ids.contains(&head_pred) {
            continue;
        }
        let target = format!("_dl_delta_{head_pred}");
        match compile_single_rule_to(rule, &target) {
            Ok(sql) => {
                if let Err(e) = Spi::run_with_args(&sql, &[]) {
                    pgrx::warning!("run_seminaive_inner: seed SQL error: {e}");
                }
            }
            Err(e) => pgrx::warning!("run_seminaive_inner: seed compile error: {e}"),
        }
    }

    let mut iteration_count = 1i32;
    loop {
        if iteration_count >= 10_000 {
            pgrx::warning!(
                "run_seminaive_inner: max iterations reached for rule_set '{rule_set_name}'"
            );
            break;
        }
        iteration_count += 1;

        for &pred_id in &derived_pred_ids {
            Spi::run_with_args(
                &format!("DROP TABLE IF EXISTS _dl_delta_new_{pred_id}"),
                &[],
            )
            .unwrap_or_else(|e| pgrx::log!("datalog cleanup: {e}"));
            Spi::run_with_args(
                &format!("CREATE TEMP TABLE _dl_delta_new_{pred_id} \
                     (s BIGINT NOT NULL, o BIGINT NOT NULL, g BIGINT NOT NULL DEFAULT 0, UNIQUE (s, o, g))"),
                &[],
            )
            .unwrap_or_else(|e| pgrx::error!("run_seminaive_inner: delta_new error: {e}"));
        }

        let mut new_this_iter = 0i64;
        let delta_fn = |pred_id: i64| -> String { format!("_dl_delta_{pred_id}") };
        let new_delta_fn = |pred_id: i64| -> String { format!("_dl_delta_new_{pred_id}") };

        for rule in rules {
            let Some(head_atom) = &rule.head else {
                continue;
            };
            let head_pred = match &head_atom.p {
                Term::Const(id) => *id,
                _ => continue,
            };
            if !derived_pred_ids.contains(&head_pred) {
                continue;
            }
            match compile_rule_delta_variants_to(
                rule,
                &derived_pred_ids,
                &delta_fn,
                Some(&new_delta_fn),
            ) {
                Ok(sqls) => {
                    for sql in &sqls {
                        if let Err(e) = Spi::run_with_args(sql, &[]) {
                            pgrx::warning!("run_seminaive_inner: variant SQL error: {e}");
                        }
                    }
                }
                Err(e) => pgrx::warning!("run_seminaive_inner: compile error: {e}"),
            }
        }

        for &pred_id in &derived_pred_ids {
            let cnt = Spi::get_one::<i64>(&format!(
                "SELECT count(*) FROM _dl_delta_new_{pred_id} n \
                 WHERE NOT EXISTS (SELECT 1 FROM _dl_delta_{pred_id} d WHERE d.s=n.s AND d.o=n.o AND d.g=n.g)"
            )).unwrap_or(None).unwrap_or(0);
            new_this_iter += cnt;
        }

        for &pred_id in &derived_pred_ids {
            Spi::run_with_args(
                &format!(
                    "INSERT INTO _dl_delta_{pred_id} (s,o,g) SELECT s,o,g FROM _dl_delta_new_{pred_id} ON CONFLICT DO NOTHING"
                ),
                &[],
            ).unwrap_or_else(|e| pgrx::log!("datalog cleanup: {e}"));
            Spi::run_with_args(
                &format!("DROP TABLE IF EXISTS _dl_delta_new_{pred_id}"),
                &[],
            )
            .unwrap_or_else(|e| pgrx::log!("datalog cleanup: {e}"));
        }

        if new_this_iter == 0 {
            break;
        }
    }

    let mut total: i64 = 0;
    for &pred_id in &derived_pred_ids {
        // v0.129.0 CONFLICT-03: materialise as inferred (source = 1); see the
        // matching comment in run_inference_seminaive.
        // v0.130.0 VAL-207: canonical storage (promoted delta when dedicated).
        let cnt = materialise_derived_rows(pred_id, &format!("_dl_delta_{pred_id}"));
        total += cnt;
    }

    for &pred_id in &derived_pred_ids {
        Spi::run_with_args(&format!("DROP TABLE IF EXISTS _dl_delta_{pred_id}"), &[])
            .unwrap_or_else(|e| pgrx::log!("datalog cleanup: {e}"));
        Spi::run_with_args(
            &format!("DROP TABLE IF EXISTS _dl_delta_new_{pred_id}"),
            &[],
        )
        .unwrap_or_else(|e| pgrx::log!("datalog cleanup: {e}"));
    }

    (total, iteration_count)
}
