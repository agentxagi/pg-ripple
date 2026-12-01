//! pg_tests for FB-0446 (view SQL), FB-0447 (errors inside SPI that are not swallowed).
//!
//! The pg_regress suite has no preload, no pg_trickle and no way to call the writeback
//! queue drain, which only the background worker runs: these cases are called from
//! inside the backend.

#[pgrx::pg_schema]
// A16-CQ: test helper — unwrap/expect are acceptable in test-only code.
#[allow(clippy::unwrap_used, clippy::expect_used)]
mod tests_p3 {
    use pgrx::prelude::*;

    // ── pg_subxact::try_in_subxact ───────────────────────────────────────────

    #[pg_test]
    fn subxact_releases_a_unit_that_succeeds() {
        Spi::run("CREATE TEMP TABLE fb0447_a (x int)").unwrap();
        let r = crate::pg_subxact::try_in_subxact(|| {
            Spi::run("INSERT INTO fb0447_a VALUES (1)").unwrap();
            7
        });
        assert_eq!(r, Ok(7));
        assert_eq!(
            Spi::get_one::<i64>("SELECT count(*) FROM fb0447_a").unwrap(),
            Some(1)
        );
    }

    #[pg_test]
    fn subxact_rolls_back_a_unit_that_fails_in_postgres() {
        Spi::run("CREATE TEMP TABLE fb0447_b (x int)").unwrap();
        // The INSERT runs, then a SQL error raised from C inside SPI.
        let r = crate::pg_subxact::try_in_subxact(|| {
            Spi::run("INSERT INTO fb0447_b VALUES (1)").unwrap();
            Spi::run("SELECT 1 / 0").unwrap();
        });
        let msg = r.expect_err("the division by zero must come back as Err");
        assert!(msg.contains("division by zero"), "got: {msg}");
        // Nothing the failed unit wrote survives, and SPI works afterwards.
        assert_eq!(
            Spi::get_one::<i64>("SELECT count(*) FROM fb0447_b").unwrap(),
            Some(0)
        );
        Spi::run("INSERT INTO fb0447_b VALUES (2)").unwrap();
        assert_eq!(
            Spi::get_one::<i64>("SELECT count(*) FROM fb0447_b").unwrap(),
            Some(1)
        );
    }

    #[pg_test]
    fn subxact_rolls_back_a_unit_that_fails_in_rust() {
        Spi::run("CREATE TEMP TABLE fb0447_c (x int)").unwrap();
        let r = crate::pg_subxact::try_in_subxact(|| {
            Spi::run("INSERT INTO fb0447_c VALUES (1)").unwrap();
            pgrx::error!("fb0447 rust error");
        });
        let msg = r.expect_err("a pgrx error must come back as Err");
        assert!(msg.contains("fb0447 rust error"), "got: {msg}");
        assert_eq!(
            Spi::get_one::<i64>("SELECT count(*) FROM fb0447_c").unwrap(),
            Some(0)
        );
    }

    // SET LOCAL statement_timeout does not reach a statement already running
    // inside the pg_test, so the cancel is the backend cancelling itself: it
    // is raised at the first interrupt check of the pg_sleep that follows.
    #[pg_test]
    #[should_panic(expected = "canceling statement")]
    fn subxact_does_not_swallow_a_cancel() {
        let _ = crate::pg_subxact::try_in_subxact(|| {
            Spi::run("SELECT pg_cancel_backend(pg_backend_pid()), pg_sleep(2)").unwrap();
        });
    }

    // ── json writeback queue drain (only the background worker calls it) ────

    /// A target table whose rows can be made to fail or to stall by their value, and a
    /// mapping with one queue row per name in `names`.
    fn json_writeback_setup(names: &[&str]) {
        Spi::run("CREATE TABLE public.fb0447_target (contact_id text PRIMARY KEY, full_name text)")
            .unwrap();
        Spi::run(
            "CREATE FUNCTION public.fb0447_guard() RETURNS trigger LANGUAGE plpgsql AS $$ \
             BEGIN \
               IF NEW.full_name = 'Boom' THEN RAISE EXCEPTION 'fb0447 boom'; END IF; \
               IF NEW.full_name = 'Cancel' THEN \
                 PERFORM pg_cancel_backend(pg_backend_pid()); PERFORM pg_sleep(2); \
               END IF; \
               RETURN NEW; \
             END $$",
        )
        .unwrap();
        Spi::run(
            "CREATE TRIGGER fb0447_guard BEFORE INSERT OR UPDATE ON public.fb0447_target \
             FOR EACH ROW EXECUTE FUNCTION public.fb0447_guard()",
        )
        .unwrap();
        Spi::run(
            "SELECT pg_ripple.register_json_mapping('fb0447_map', \
               '{\"contact_id\": \"http://fb0447.test/id\", \
                 \"full_name\": \"http://fb0447.test/name\"}'::jsonb)",
        )
        .unwrap();
        Spi::run(
            "UPDATE _pg_ripple.json_mappings \
             SET writeback_table = 'fb0447_target', writeback_schema = 'public', \
                 writeback_key_columns = ARRAY['contact_id'], \
                 writeback_conflict_policy = 'replace' \
             WHERE name = 'fb0447_map'",
        )
        .unwrap();
        for (i, name) in names.iter().enumerate() {
            let iri = format!("https://fb0447.test/c{i}");
            Spi::run(&format!(
                "SELECT pg_ripple.ingest_json(\
                   '{{\"contact_id\": \"c{i}\", \"full_name\": \"{name}\"}}'::jsonb, \
                   '{iri}', 'fb0447_map')"
            ))
            .unwrap();
            Spi::run(&format!(
                "INSERT INTO _pg_ripple.json_writeback_queue (mapping_name, subject_id, operation) \
                 VALUES ('fb0447_map', pg_ripple.encode_term('{iri}', 0::int2), 'upsert')"
            ))
            .unwrap();
        }
    }

    #[pg_test]
    fn drain_records_a_failing_row_and_goes_on() {
        // c0 fails inside the target table's trigger (an ERROR raised from C inside
        // SPI); c1 is fine and must still be written.
        json_writeback_setup(&["Boom", "Fine"]);
        crate::json_mapping::drain_json_writeback_queue();

        let failed: Option<String> = Spi::get_one(
            "SELECT error FROM _pg_ripple.json_writeback_queue q \
             JOIN _pg_ripple.dictionary d ON d.id = q.subject_id \
             WHERE d.value = 'https://fb0447.test/c0'",
        )
        .unwrap();
        assert!(
            failed.as_deref().is_some_and(|e| e.contains("fb0447 boom")),
            "the failing row records its error, got: {failed:?}"
        );
        let ok: Option<bool> = Spi::get_one(
            "SELECT q.error IS NULL AND q.processed_at IS NOT NULL \
             FROM _pg_ripple.json_writeback_queue q \
             JOIN _pg_ripple.dictionary d ON d.id = q.subject_id \
             WHERE d.value = 'https://fb0447.test/c1'",
        )
        .unwrap();
        assert_eq!(
            ok,
            Some(true),
            "the row after the failing one was processed"
        );
        assert_eq!(
            Spi::get_one::<i64>("SELECT count(*) FROM public.fb0447_target").unwrap(),
            Some(1),
            "only the row that did not fail is in the target table"
        );
    }

    #[pg_test]
    #[should_panic(expected = "canceling statement")]
    fn drain_does_not_swallow_a_cancel() {
        // c0 cancels the backend from inside the target table's trigger.
        json_writeback_setup(&["Cancel", "Fine"]);
        crate::json_mapping::drain_json_writeback_queue();
    }

    // ── SHACL-SPARQL constraint ─────────────────────────────────────────────

    fn run_sparql_constraint(query: &str) -> Vec<crate::shacl::Violation> {
        let focus = crate::dictionary::encode("http://fb0447.test/node", 0);
        let args = crate::shacl::constraints::ConstraintArgs {
            focus,
            count: 0,
            path_id: 0,
            graph_id: 0,
            shape_iri: "http://fb0447.test/shape",
            path_iri: "http://fb0447.test/p",
            all_shapes: &[],
        };
        let mut violations = Vec::new();
        crate::shacl::constraints::sparql_constraint::check_sparql_constraint(
            query,
            None,
            &args,
            &mut violations,
        );
        violations
    }

    #[pg_test]
    fn sparql_constraint_failure_is_skipped_cleanly() {
        crate::storage::insert_triple(
            "<http://fb0447.test/node>",
            "<http://fb0447.test/p>",
            "\"abc\"",
            0,
        );
        // A trigger on the dictionary makes one term fail to be written: an ERROR
        // raised from C inside the SPI call that runs the constraint query.
        Spi::run(
            "CREATE FUNCTION public.fb0447_dict_guard() RETURNS trigger LANGUAGE plpgsql AS $$ \
             BEGIN \
               IF NEW.value LIKE '%fb0447-boom' THEN RAISE EXCEPTION 'fb0447 dict boom'; END IF; \
               RETURN NEW; \
             END $$",
        )
        .unwrap();
        Spi::run(
            "CREATE TRIGGER fb0447_dict_guard BEFORE INSERT ON _pg_ripple.dictionary \
             FOR EACH ROW EXECUTE FUNCTION public.fb0447_dict_guard()",
        )
        .unwrap();

        // The failing query is skipped with a warning, as a parse error is ...
        assert!(
            run_sparql_constraint(
                "SELECT ?x WHERE { $this <http://fb0447.test/p> ?v . \
                 BIND(CONCAT(?v, \"fb0447-boom\") AS ?x) }"
            )
            .is_empty()
        );
        assert!(
            run_sparql_constraint("SELECT ?v WHERE { $this <http://fb0447.test/p> ").is_empty()
        );
        // ... and the call after it works: it needs the same trigger machinery that
        // the failed one left behind half-closed.
        assert_eq!(
            run_sparql_constraint(
                "SELECT ?x WHERE { $this <http://fb0447.test/p> ?v . \
                 BIND(CONCAT(?v, \"fb0447-fine\") AS ?x) }"
            )
            .len(),
            1
        );
    }

    #[pg_test]
    #[should_panic(expected = "canceling statement")]
    fn sparql_constraint_does_not_swallow_a_cancel() {
        crate::storage::insert_triple(
            "<http://fb0447.test/node>",
            "<http://fb0447.test/p>",
            "\"abc\"",
            0,
        );
        // The dictionary trigger cancels the backend from inside the SPI call that
        // runs the constraint query.
        Spi::run(
            "CREATE FUNCTION public.fb0447_dict_cancel() RETURNS trigger LANGUAGE plpgsql AS $$ \
             BEGIN \
               IF NEW.value LIKE '%fb0447-cancel' THEN \
                 PERFORM pg_cancel_backend(pg_backend_pid()); PERFORM pg_sleep(2); \
               END IF; \
               RETURN NEW; \
             END $$",
        )
        .unwrap();
        Spi::run(
            "CREATE TRIGGER fb0447_dict_cancel BEFORE INSERT ON _pg_ripple.dictionary \
             FOR EACH ROW EXECUTE FUNCTION public.fb0447_dict_cancel()",
        )
        .unwrap();
        let _ = run_sparql_constraint(
            "SELECT ?x WHERE { $this <http://fb0447.test/p> ?v . \
             BIND(CONCAT(?v, \"fb0447-cancel\") AS ?x) }",
        );
    }

    // ── SQL stored in a view definition (FB-0446) ───────────────────────────

    fn select_pattern(q: &str) -> spargebra::algebra::GraphPattern {
        match spargebra::SparqlParser::new().parse_query(q).unwrap() {
            spargebra::Query::Select { pattern, .. } => pattern,
            spargebra::Query::Ask { pattern, .. } => pattern,
            _ => panic!("not a SELECT or ASK"),
        }
    }

    fn dictionary_size() -> i64 {
        Spi::get_one::<i64>("SELECT count(*) FROM _pg_ripple.dictionary")
            .unwrap()
            .unwrap()
    }

    fn rows_of(sql: &str) -> i64 {
        Spi::get_one::<i64>(&format!("SELECT count(*) FROM ({sql}) t"))
            .unwrap()
            .unwrap()
    }

    #[pg_test]
    fn view_sql_matches_iris_stored_after_it_was_made() {
        let pattern =
            select_pattern("SELECT ?o WHERE { <http://fb0446.test/s> <http://fb0446.test/p> ?o }");
        // The IRIs are not in the dictionary: the stored SQL is made now.
        let sql = crate::sparql::sqlgen::translate_select_for_view(&pattern).sql;
        crate::storage::insert_triple(
            "<http://fb0446.test/s>",
            "<http://fb0446.test/p>",
            "<http://fb0446.test/o>",
            0,
        );
        assert_eq!(
            rows_of(&sql),
            1,
            "the view SQL must see the triple stored later"
        );
    }

    #[pg_test]
    fn view_sql_matches_a_path_and_a_literal_stored_after_it_was_made() {
        let path = select_pattern(
            "SELECT ?o WHERE { <http://fb0446.test/ps> <http://fb0446.test/pp>+ ?o }",
        );
        let lit =
            select_pattern("SELECT ?s WHERE { ?s <http://fb0446.test/lp> \"fb0446 new literal\" }");
        let ask = select_pattern(
            "ASK { <http://fb0446.test/as> <http://fb0446.test/ap> <http://fb0446.test/ao> }",
        );
        let path_sql = crate::sparql::sqlgen::translate_select_for_view(&path).sql;
        let lit_sql = crate::sparql::sqlgen::translate_select_for_view(&lit).sql;
        let ask_sql = crate::sparql::sqlgen::translate_ask_for_view(&ask);
        crate::storage::insert_triple(
            "<http://fb0446.test/ps>",
            "<http://fb0446.test/pp>",
            "<http://fb0446.test/po>",
            0,
        );
        crate::storage::insert_triple(
            "<http://fb0446.test/ls>",
            "<http://fb0446.test/lp>",
            "\"fb0446 new literal\"",
            0,
        );
        crate::storage::insert_triple(
            "<http://fb0446.test/as>",
            "<http://fb0446.test/ap>",
            "<http://fb0446.test/ao>",
            0,
        );
        assert_eq!(rows_of(&path_sql), 1, "path");
        assert_eq!(rows_of(&lit_sql), 1, "literal");
        assert_eq!(
            Spi::get_one::<bool>(&ask_sql).unwrap(),
            Some(true),
            "ASK: {ask_sql}"
        );
    }

    #[pg_test]
    fn query_translation_does_not_write_the_dictionary() {
        let before = dictionary_size();
        let pattern = select_pattern(
            "SELECT ?o WHERE { <http://fb0446.test/q-s> <http://fb0446.test/q-p> \"fb0446 q\" }",
        );
        let _ = crate::sparql::sqlgen::translate_select(&pattern, None);
        assert_eq!(
            dictionary_size(),
            before,
            "a query never writes the dictionary"
        );
    }
}
