//! `sh:SPARQLConstraintComponent` — SHACL-SPARQL custom constraint checker (v0.53.0).
//!
//! Executes a user-authored SPARQL SELECT query as a validation rule.
//! The query must use `$this` as the focus-node variable.  Any non-empty
//! result set constitutes a constraint violation.
//!
//! ## W3C SHACL-SPARQL specification
//!
//! <https://www.w3.org/TR/shacl-af/#sparql-constraints>

use super::{ConstraintArgs, Violation};

/// Bind `$this` to `focus_iri` in a SHACL-SPARQL SELECT query.
///
/// - When `$this` only appears in the query body (`SELECT ?v WHERE { $this ... }`),
///   substitutes `<focus_iri>` directly.
/// - When `$this` also appears in the `SELECT` projection (`SELECT $this WHERE { ... }`,
///   standard W3C SHACL-SPARQL syntax), rewrites `$this` in the projection to `?this`,
///   substitutes `$this` in the body with `<focus_iri>`, and injects
///   `BIND(<focus_iri> AS ?this)` inside the outer `WHERE { ... }` block so the
///   resulting query is valid SPARQL 1.1.
pub(crate) fn bind_focus_node(sparql_query: &str, focus_iri: &str) -> String {
    let iri_token = format!("<{focus_iri}>");
    if let Some(brace_pos) = sparql_query.find('{') {
        let header = &sparql_query[..brace_pos];
        if header.contains("$this") {
            let new_header = header.replace("$this", "?this");
            let body = &sparql_query[brace_pos + 1..];
            let new_body = body.replace("$this", &iri_token);
            return format!("{new_header}{{ BIND({iri_token} AS ?this) . {new_body}");
        }
    }
    sparql_query.replace("$this", &iri_token)
}

/// Check a `sh:SPARQLConstraintComponent` constraint.
///
/// The `sparql_query` must be a complete SPARQL SELECT query.  The focus-node
/// IRI is substituted for the `$this` variable before execution.
///
/// Any rows returned by the query are decoded into `Violation` structs.
pub(crate) fn check_sparql_constraint(
    sparql_query: &str,
    message: Option<&str>,
    args: &ConstraintArgs,
    violations: &mut Vec<Violation>,
) {
    let focus_iri =
        crate::dictionary::decode(args.focus).unwrap_or_else(|| format!("_id_{}", args.focus));

    // Substitute `$this` with the focus-node IRI (preserving valid SELECT syntax).
    let bound_query = bind_focus_node(sparql_query, &focus_iri);

    // Execute the bound SPARQL query via the SPARQL engine.  A query that cannot
    // run must not stop the validation, so it runs in a subtransaction: its
    // failure rolls back whatever it held open instead of leaving it behind
    // (FB-0447); a cancel or a statement_timeout still ends the statement.
    let rows = crate::pg_subxact::try_in_subxact(|| crate::sparql::sparql(&bound_query));

    let rows = match rows {
        Ok(r) => r,
        Err(_) => {
            pgrx::warning!(
                "SHACL-SPARQL constraint query execution failed (PT481); \
                 shape={}, focus={}",
                args.shape_iri,
                focus_iri
            );
            return;
        }
    };

    if rows.is_empty() {
        // Query returned no results — constraint satisfied.
        return;
    }

    // Any returned rows constitute a violation.
    for row in &rows {
        let value_str = row
            .0
            .as_object()
            .and_then(|o| o.values().next())
            .and_then(|v| v.as_str())
            .map(|s| s.to_owned());

        violations.push(Violation {
            focus_node: focus_iri.clone(),
            shape_iri: args.shape_iri.to_owned(),
            path: (!args.path_iri.is_empty()).then(|| args.path_iri.to_owned()),
            constraint: "sh:SPARQLConstraintComponent".to_owned(),
            message: message
                .map(|m| m.to_owned())
                .unwrap_or_else(|| format!("SHACL-SPARQL constraint violated for <{}>", focus_iri)),
            severity: "Violation".to_owned(),
            sh_value: value_str,
            sh_source_constraint_component: Some(
                "http://www.w3.org/ns/shacl#SPARQLConstraintComponent".to_owned(),
            ),
        });
    }
}
