//! Unit tests for the SHACL Turtle parser and `sh:sparql` constraint binding (FB-0459).

use super::ShapeConstraint;
use super::constraints::sparql_constraint::bind_focus_node;
use super::parser::{extract_string_literal, parse_shacl_turtle};

#[test]
fn extract_string_literal_handles_short_long_and_escaped_quotes() {
    assert_eq!(extract_string_literal("\"hello\"").unwrap(), "hello");
    assert_eq!(extract_string_literal("'hello'").unwrap(), "hello");
    assert_eq!(
        extract_string_literal("\"\"\"SELECT ?v WHERE {\n  $this <p> ?v\n}\"\"\"").unwrap(),
        "SELECT ?v WHERE {\n  $this <p> ?v\n}"
    );
    assert_eq!(
        extract_string_literal("'''SELECT ?v WHERE { $this <p> \"ok\" }'''").unwrap(),
        "SELECT ?v WHERE { $this <p> \"ok\" }"
    );
    assert_eq!(
        extract_string_literal(r#""SELECT ?v WHERE { $this <p> \"lit\" }""#).unwrap(),
        r#"SELECT ?v WHERE { $this <p> "lit" }"#
    );
}

#[test]
fn parse_node_shape_sh_sparql_direct_literal_strips_quotes_and_prepends_prefixes() {
    let ttl = r#"
@prefix sh: <http://www.w3.org/ns/shacl#> .
@prefix ex: <http://example.org/> .

ex:BadPropShape
    a sh:NodeShape ;
    sh:targetClass ex:Person ;
    sh:sparql "SELECT ?v WHERE { $this ex:badProp ?v }" .
"#;
    let shapes = parse_shacl_turtle(ttl).unwrap();
    assert_eq!(shapes.len(), 1);
    assert_eq!(shapes[0].constraints.len(), 1);
    match &shapes[0].constraints[0] {
        ShapeConstraint::SparqlConstraint {
            sparql_query,
            message,
        } => {
            assert!(!sparql_query.starts_with('"'));
            assert!(sparql_query.contains("PREFIX ex: <http://example.org/>"));
            assert!(sparql_query.contains("SELECT ?v WHERE { $this ex:badProp ?v }"));
            assert!(message.is_none());
        }
        other => panic!("expected SparqlConstraint, got {other:?}"),
    }
}

#[test]
fn parse_node_shape_sh_sparql_blank_node_and_internal_punctuation() {
    let ttl = r#"
@prefix sh: <http://www.w3.org/ns/shacl#> .
@prefix ex: <http://example.org/> .

ex:BlankSparqlShape
    a sh:NodeShape ;
    sh:targetClass ex:Order ;
    sh:sparql [
        a sh:SPARQLConstraint ;
        sh:message "Order total mismatch" ;
        sh:select """
SELECT $this ?v WHERE {
    $this ex:a ?v ;
          ex:b ?w .
    FILTER(?v != ?w)
}
"""
    ] .
"#;
    let shapes = parse_shacl_turtle(ttl).unwrap();
    assert_eq!(shapes.len(), 1);
    assert_eq!(shapes[0].constraints.len(), 1);
    match &shapes[0].constraints[0] {
        ShapeConstraint::SparqlConstraint {
            sparql_query,
            message,
        } => {
            assert_eq!(message.as_deref(), Some("Order total mismatch"));
            assert!(sparql_query.contains("PREFIX ex: <http://example.org/>"));
            assert!(sparql_query.contains("$this ex:a ?v ;"));
            assert!(sparql_query.contains("FILTER(?v != ?w)"));
        }
        other => panic!("expected SparqlConstraint, got {other:?}"),
    }
}

#[test]
fn parse_property_shape_sh_sparql_extracts_constraint() {
    let ttl = r#"
@prefix sh: <http://www.w3.org/ns/shacl#> .
@prefix ex: <http://example.org/> .

ex:PropSparqlShape
    a sh:NodeShape ;
    sh:targetClass ex:Item ;
    sh:property [
        sh:path ex:price ;
        sh:sparql "SELECT ?v WHERE { $this ex:price ?v . FILTER(?v < 0) }"
    ] .
"#;
    let shapes = parse_shacl_turtle(ttl).unwrap();
    assert_eq!(shapes.len(), 1);
    assert_eq!(shapes[0].properties.len(), 1);
    let ps = &shapes[0].properties[0];
    assert_eq!(ps.path_iri, "http://example.org/price");
    assert_eq!(ps.constraints.len(), 1);
    match &ps.constraints[0] {
        ShapeConstraint::SparqlConstraint { sparql_query, .. } => {
            assert!(!sparql_query.starts_with('"'));
            assert!(sparql_query.contains("PREFIX ex: <http://example.org/>"));
            assert!(sparql_query.contains("FILTER(?v < 0)"));
        }
        other => panic!("expected property SparqlConstraint, got {other:?}"),
    }
}

#[test]
fn bind_focus_node_preserves_valid_sparql_for_select_this_and_body_only() {
    let body_only = bind_focus_node(
        "SELECT ?v WHERE { $this <http://ex.org/p> ?v }",
        "http://ex.org/n1",
    );
    assert_eq!(
        body_only,
        "SELECT ?v WHERE { <http://ex.org/n1> <http://ex.org/p> ?v }"
    );

    let select_this = bind_focus_node(
        "SELECT $this ?v WHERE { $this <http://ex.org/p> ?v }",
        "http://ex.org/n1",
    );
    assert!(select_this.starts_with("SELECT ?this ?v WHERE { BIND(<http://ex.org/n1> AS ?this) ."));
    assert!(select_this.contains("<http://ex.org/n1> <http://ex.org/p> ?v"));
    assert!(!select_this.contains("$this"));
}
