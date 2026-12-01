# Pendências do fork

Defeitos que já existiam antes dos PRs #35 e #36 e que os revisores desses PRs encontraram em 11 e 12/11/2026. Ficam registrados aqui porque o fork não tem issues. Cada item também tem um ticket de feedback no ValorBrain. Quando um item for corrigido, o PR do conserto apaga a seção dele.

## 2. Segfault intermitente em `sparql_federation` (`register_endpoint`)

Achado na revisão do #35.

Numa rodada da suíte completa de pg_regress na main em que o #35 se baseava (418ba29d), o servidor caiu com segfault no teste `sparql_federation`, nesta chamada:

```sql
SELECT pg_ripple.register_endpoint('http://sparql.local/view-endpoint', 'test_stream');
```

O ambiente era o PG 18.6 do pgrx, com build de debug (asserções ligadas) e sem preload. Os 41 testes que vieram depois da queda foram repetidos e deram saída idêntica. O segfault não voltou em 3 rodadas do PR nem em mais 1 da main: é intermitente. Não há core dump.

**Estado em 30/11/2026 (PR do FB-0291): causa provável corrigida; o segfault em si continua sem ser observado.**

**O que se achou.** `register_endpoint` chamava `refresh_endpoint_stats` dentro de `std::panic::catch_unwind`, para a busca das estatísticas VoID ser best-effort. O `catch_unwind` pega também o panic do pgrx que carrega um ERROR do PostgreSQL (`statement_timeout`, `pg_cancel_backend`, timeout de lock, um trigger que falha). A chamada SPI que levantou o ERROR nunca fechou relação, snapshot e TupleDesc, e o backend seguia adiante com esse estado e com o cancelamento perdido. Antes do #54/#55 o DNS bloqueante de um host `.local` (~17 s no próprio backend) abria uma janela larga para o cancelamento cair ali; sem `.local`, qualquer host real que demore responde do mesmo jeito. O reparo está em `src/federation_registry.rs`: só panic comum do Rust (payload `&str` ou `String`) continua engolido; o resto é re-levantado.

**O que se reproduziu** (cópia relocável do PG 18.7 da produção e PG 18.6 do pgrx com asserções, as duas em `/dev/shm` com `pg_ctl -c`; a produção não foi tocada):
- Caso determinístico, o teste `v0147j_register_endpoint_stats_error` (um trigger que levanta erro em `_pg_ripple.endpoint_stats`). Com o código da main: no PG 18.7 sem asserções a chamada termina "com sucesso" e o COMMIT imprime `resource was not closed` (relação, TupleDesc, snapshot), `transaction left non-empty SPI stack` e `snapshot still active`; no PG 18.6 com asserções o backend aborta no COMMIT (`TRAP: failed Assert("afterTriggers.query_depth == -1")`, `trigger.c:5298`, signal 6, `CommitTransaction` -> `AfterTriggerFireDeferred`).
- Caso sem trigger, só com cancelamento e `statement_timeout` (main ac738ccc sem a correção, PG 18.6 com asserções, 10 sessões em laço contra `register_endpoint` com hosts 127.0.0.1, `.local`, `.test` e `.invalid`, `statement_timeout` de 1, 4 ou 12 s e `pg_cancel_backend` a cada 2 a 6 s, 2,5 min): 25.155 sessões, 11 erros engolidos (`resource was not closed: relation "endpoint_stats"`) e uma queda: `TRAP: failed Assert("in_progress_list_len == 0 || !isCommit")` (`relcache.c:3238`, signal 6) no COMMIT de `register_endpoint('http://127.0.0.1:19998/...')`, com core e backtrace `CommitTransaction` -> `AtEOXact_RelationCache`. O cancelamento caiu no meio da montagem do descritor de uma relação (a SPI do upsert em `endpoint_stats`) e o erro foi engolido; num PG sem asserções a lista em andamento do relcache ficaria suja em vez de abortar.
- Build de release de 25/11 (b438d3db, antes do #54/#55) com `.local` e a mesma carga, 12 sessões em laço por 35 min, PG 18.7 da produção com preload, `.local` com o DNS de 10 a 17 s no próprio backend: 2.649 sessões (1.333 com host `.local`), 1.020 rodadas de `pg_cancel_backend` e `statement_timeout` de 1, 4 ou 12 s; 10 erros engolidos com `resource was not closed`, nenhuma queda.
- A produção de hoje (6907cff4, main depois do #54/#55), 4 sessões em laço por 30 min: 22.921 sessões e 904 rodadas de cancelamento, zero erro engolido e zero queda. O #54/#55 tirou `.local` e `.test` do caminho do refresh; um host real lento continuava com a janela aberta até esta correção.
- Com a correção, a mesma carga no PG 18.6 com asserções (mesma carga, 10 sessões, 12 min): 268.236 sessões, 541 cancelamentos e timeouts entregues como erro ao chamador, zero erro engolido, zero aviso de recurso, zero queda. O teste determinístico passa: o ERROR chega ao chamador, o registro é desfeito, e o backend segue sem avisos.

**O que não se reproduziu:** o SIGSEGV da revisão do #35 (sem trigger e sem cancelamento conhecido naquela rodada). Num PG sem asserções o estado corrompido seguiria silencioso depois do primeiro erro engolido, e um segfault mais adiante é uma forma plausível dele, mas não foi observada. Como não se sabe qual ERROR ocorreu na máquina da revisão, FB-0377 fecha como "causa provável corrigida, queda original não reproduzida" (decisão do dono), não como reproduzida.

**Evidência da produção** (só leitura): nenhum `terminated by signal 11` nos logs do PG 18 de 23 a 30/11/2026. Os únicos eventos de sinal são dois `signal 6` do `pg_trickle scheduler`, em 29/11 às 16:53:55 e 16:54:18, que deixaram `/var/lib/postgresql/18/main/core` (13,7 GB, 29/11 16:54).

**Como capturar o core em produção sem mudar nada no host:**
- O postmaster do `postgresql@18-main` já roda com `Max core file size unlimited` (`/proc/<pid>/limits`, `LimitCORE=infinity` na unidade) e `kernel.core_pattern` é `core`: um segfault de backend deixa `core` no diretório de dados e o log registra `terminated by signal 11`. Não falta habilitar nada.
- O nome sem PID faz a queda seguinte sobrescrever o arquivo, e o `core` atual (13,7 GB, do `pg_trickle`) ocupa o disco. Depois de uma queda: copiar o `core` para fora do diretório de dados antes de qualquer reinício, e guardar o `pg_ripple.so` exato (sha256 em `deploy/pg_ripple-builds.tsv`).
- Ler com `gdb -batch -ex 'bt full' /usr/lib/postgresql/18/bin/postgres <core>` (o `gdb` está instalado; `coredumpctl` e `valgrind` não).
- Mudanças que dependem do dono e que não fiz: `kernel.core_pattern` com PID e diretório próprio (por exemplo `/var/crash/core.%e.%p.%t`) para um core não apagar o anterior, e `coredump_filter` sem memória compartilhada para o core não pesar o `shared_buffers` inteiro.

**Mesma classe em outros pontos (FB-0447, corrigido):** `std::panic::catch_unwind` em volta de código que chama SPI em `src/shacl/constraints/sparql_constraint.rs`, `src/json_mapping.rs` (fila de writeback) e `src/uncertain_knowledge_api/bayesian.rs` (duas vezes). Como cada um segue adiante depois de uma falha (restrição que não roda, linha da fila, triple de um lote), re-levantar tudo teria travado a fila de writeback na primeira linha ruim e abortado o lote inteiro. Cada unidade roda agora numa subtransação (`src/pg_subxact.rs`, o protocolo do `BEGIN ... EXCEPTION` do PL/pgSQL): a falha desfaz o que a unidade abriu e o próximo item roda; cancelamento, `statement_timeout`, desligamento e falha de assert saem pela subtransação e seguem para cima. Testes: `v0147m_bulk_update_confidence_error` (regress) e `src/p3_fixes_tests.rs` (a fila de writeback só é chamada pelo background worker, e a restrição SPARQL só por chamada direta, ver §13).

## 12. Tendência de desempenho real (merge worker com preload, hybrid com pgvector, bidi): reescrever se precisarmos

O workflow `Performance Trend` saiu no PR #41 (23/11/2026). Ele nunca passou e, quando passou a rodar até o fim, não media nada: os quatro scripts pgbench de `benchmarks/` não parseiam (`\set` com string em `merge_throughput.sql`, `hybrid_search.sql` e `bidi_relay_throughput.sql`; `\echo` do psql em `insert_throughput.sql`), e o erro sumia no `| tee` sem pipefail.

- Para medir de verdade: scripts pgbench válidos, cluster com `shared_preload_libraries = pg_ripple` (sem isso o merge worker não roda), pgvector e embeddings carregados para o hybrid, mapeamento JSON registrado para o bidi, build `--release` e mais de uma transação por medida.
- Antes de reescrever, decidir se um runner compartilhado do GitHub dá número estável o bastante para um portão de 10 %.

## 13. `sh:sparql` do SHACL nunca executa por SQL (FB-0459)

Achado em 1/12/2026 ao testar o FB-0447. `check_sparql_constraint` (`src/shacl/constraints/sparql_constraint.rs`) só é alcançada por chamada direta de teste: `load_shacl` com `sh:sparql` na forma de nó grava a restrição, mas `validate()` só despacha restrições na validação de propriedade (`src/shacl/validator/property.rs:146`); dentro de `sh:property [ ... ]` o `sh:sparql` não é lido (`constraints: []`); e `src/shacl/parser.rs:407` guarda a consulta sem tirar as aspas do literal, de modo que ela começa com aspas e o `spargebra` a recusa (PT481). O tratamento de erro desse ponto está corrigido (FB-0447); a funcionalidade, não.

## 14. Escritores em `vp_rare` sem catálogo, e `vacuum_vp_rare()` quebrada (FB-0460, FB-0461)

Achados em 1/12/2026 ao corrigir o FB-0439 (a regra CONSTRUCT passou a registrar o predicado e manter o contador, e a tradução passou a ler predicado sem linha no catálogo como raro).
- `pg_ripple.vacuum_vp_rare()` (`src/citus/shard_pruning.rs:449`) apaga as linhas dos predicados sem contador vivo com um `DELETE ... RETURNING` rodado por `select` (somente leitura) e termina em `ERROR: DELETE is not allowed in a non-volatile function` sempre que há um predicado assim. Quando for consertada, vai apagar linhas vivas dos escritores abaixo.
- Pela leitura do código, mais dois escritores gravam em `vp_rare` sem registrar o predicado nem manter `triple_count`: `src/datalog/lattice.rs:361` (cabeça de regra lattice com predicado novo) e `src/entity_resolution.rs:495` e `:645` (`owl:sameAs`). Não reproduzi com dados. As linhas já são achadas por consulta com predicado ligado, mas a promoção a tabela própria não dispara para elas.

## 15. Consulta só de leitura que ainda grava no dicionário (resto do FB-0441, FB-0462)

O FB-0441 tirou a escrita de literal novo do extremo de caminho, das comparações de `FILTER` contra um termo que já está no dicionário (variável ligada direto a coluna de padrão de tripla) e de `VALUES` em transação só de leitura. Em transação de escrita, o literal de `VALUES` continua ganhando id: a célula também é dado (`SELECT (GROUP_CONCAT(?o) AS ?g) { VALUES ?o { "1"@en } }` devolve o literal; os quatro testes `GROUP_CONCAT` ASK do W3C quebraram na primeira versão deste PR), então o dicionário ainda cresce com literal novo de `VALUES`. Numa varredura com `BEGIN READ ONLY` seguem gravando: termos que vão para o resultado (`BIND("novo" AS ?x)`, `IF`, `CONCAT`, `REPLACE`, `STR` e as funções que devolvem termo, via `pg_ripple.encode_term` no SQL gerado; agregados que criam termo, em `src/sparql/translate/group.rs`); comparação com termo calculado (`FILTER(LANG(?o) = "zz")`, agregado, `BIND`, sub-select: o lado calculado grava o termo ao avaliar a linha e o literal tem de ter o mesmo id; a leitura só vale quando o outro lado é coluna de padrão de tripla); e IRI que não está no dicionário como ponta de caminho (`<novo> p+ ?o`, `?s p* <novo>`, em `ground_term_sql_for_path`, que emite `encode_term`). Esses termos precisam de id para voltar no resultado; a saída é separar o que só casa do que volta, ou devolver o valor sem id, e não cabe numa correção pontual.
