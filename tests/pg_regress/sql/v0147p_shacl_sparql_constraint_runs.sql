-- pg_regress test: sh:sparql runs, on the node shape and inside sh:property
--
-- FB-0459.  A sh:sparql constraint was stored and never run by SQL: validate() only
-- dispatched constraints of property shapes, a sh:sparql inside sh:property [ ... ]
-- was not read at all (the shape listed no constraint), and the parser kept the
-- quotes of the string literal, so the query would have started with a quote.
-- Now the query runs once per focus node with $this bound, a row it returns is a
-- violation, and the property-level and the SHACL-SPARQL blank-node forms
-- (sh:select, sh:message) are read.

-- Deterministic library load (v0145 pattern).
SET client_min_messages TO error;
CREATE EXTENSION IF NOT EXISTS pg_ripple;
SELECT pg_ripple.triple_count() >= 0 AS library_loaded;
SET search_path TO pg_ripple, public;

-- Two people (one under 18) and two items (one with a negative price).  The
-- property-level query holds a ';' of its own (property-list shorthand), which the Turtle
-- reader must keep.
SELECT pg_ripple.load_ntriples(
  E'<http://v0147p.test/p1> <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://v0147p.test/Person> .\n' ||
  E'<http://v0147p.test/p1> <http://v0147p.test/age> "10"^^<http://www.w3.org/2001/XMLSchema#integer> .\n' ||
  E'<http://v0147p.test/p2> <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://v0147p.test/Person> .\n' ||
  E'<http://v0147p.test/p2> <http://v0147p.test/age> "30"^^<http://www.w3.org/2001/XMLSchema#integer> .\n' ||
  E'<http://v0147p.test/i1> <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://v0147p.test/Item> .\n' ||
  E'<http://v0147p.test/i1> <http://v0147p.test/price> "-5"^^<http://www.w3.org/2001/XMLSchema#integer> .\n' ||
  E'<http://v0147p.test/i2> <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://v0147p.test/Item> .\n' ||
  E'<http://v0147p.test/i2> <http://v0147p.test/price> "7"^^<http://www.w3.org/2001/XMLSchema#integer> .\n'
) AS triples_loaded;

SELECT pg_ripple.load_shacl($SHACL$
@prefix sh: <http://www.w3.org/ns/shacl#> .
@prefix ex: <http://v0147p.test/> .

ex:AdultShape a sh:NodeShape ;
    sh:targetClass ex:Person ;
    sh:sparql "SELECT ?v WHERE { $this <http://v0147p.test/age> ?v . FILTER(?v < 18) }" .

ex:PriceShape a sh:NodeShape ;
    sh:targetClass ex:Item ;
    sh:property [
        sh:path ex:price ;
        sh:sparql [
            sh:select "SELECT ?x WHERE { $this a <http://v0147p.test/Item> ; <http://v0147p.test/price> ?x . FILTER(?x < 0) }" ;
            sh:message "price must not be negative"
        ]
    ] .
$SHACL$) AS shapes_loaded;

-- The property shape keeps its sh:sparql constraint (it listed none before).
SELECT count(*) AS price_shape_constraints
FROM _pg_ripple.shacl_shapes s
WHERE s.shape_iri = 'http://v0147p.test/PriceShape'
  AND s.shape_json::text LIKE '%SparqlConstraint%';
SELECT count(*) AS adult_shape_constraints
FROM _pg_ripple.shacl_shapes s
WHERE s.shape_iri = 'http://v0147p.test/AdultShape'
  AND s.shape_json::text LIKE '%SparqlConstraint%';

-- Each shape reports the focus node whose query returns a row, and only that one.
SELECT v->>'focusNode' AS focus, v->>'shapeIRI' AS shape, v->>'constraint' AS constraint,
       v->>'path' AS path, v->>'message' AS message
FROM jsonb_array_elements(pg_ripple.validate()->'violations') v
WHERE v->>'shapeIRI' LIKE 'http://v0147p.test/%'
ORDER BY 1, 2;

SELECT (pg_ripple.validate()->>'conforms')::boolean AS conforms_with_violations;

-- Fix both and validate again: no violation left from these shapes.
SELECT pg_ripple.insert_triple('<http://v0147p.test/p1>', '<http://v0147p.test/age>', '"20"^^<http://www.w3.org/2001/XMLSchema#integer>') >= 0 AS age_added;
SELECT pg_ripple.sparql_update('DELETE DATA { <http://v0147p.test/p1> <http://v0147p.test/age> "10"^^<http://www.w3.org/2001/XMLSchema#integer> . <http://v0147p.test/i1> <http://v0147p.test/price> "-5"^^<http://www.w3.org/2001/XMLSchema#integer> }') >= 0 AS bad_values_removed;
SELECT count(*) AS violations_after
FROM jsonb_array_elements(pg_ripple.validate()->'violations') v
WHERE v->>'shapeIRI' LIKE 'http://v0147p.test/%';

-- Clean up.
SELECT pg_ripple.drop_shape('http://v0147p.test/AdultShape') >= 0 AS adult_dropped;
SELECT pg_ripple.drop_shape('http://v0147p.test/PriceShape') >= 0 AS price_dropped;
