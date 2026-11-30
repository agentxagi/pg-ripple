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

**Mesma classe em outros pontos (não mexi):** `std::panic::catch_unwind` em volta de código que chama SPI em `src/shacl/constraints/sparql_constraint.rs:33`, `src/json_mapping.rs:1209` e `src/uncertain_knowledge_api/bayesian.rs:477` e `:532`. O mesmo reparo (re-levantar o que não é panic comum) vale para eles; cada um precisa do seu teste.

## 12. Tendência de desempenho real (merge worker com preload, hybrid com pgvector, bidi): reescrever se precisarmos

O workflow `Performance Trend` saiu no PR #41 (23/11/2026). Ele nunca passou e, quando passou a rodar até o fim, não media nada: os quatro scripts pgbench de `benchmarks/` não parseiam (`\set` com string em `merge_throughput.sql`, `hybrid_search.sql` e `bidi_relay_throughput.sql`; `\echo` do psql em `insert_throughput.sql`), e o erro sumia no `| tee` sem pipefail.

- Para medir de verdade: scripts pgbench válidos, cluster com `shared_preload_libraries = pg_ripple` (sem isso o merge worker não roda), pgvector e embeddings carregados para o hybrid, mapeamento JSON registrado para o bidi, build `--release` e mais de uma transação por medida.
- Antes de reescrever, decidir se um runner compartilhado do GitHub dá número estável o bastante para um portão de 10 %.

## 13. Views CONSTRUCT congelam o SQL com IRI que ainda não existe (FB-0291, item 4)

`create_construct_view` (`src/views/construct.rs:35`) traduz o CONSTRUCT uma vez, na criação, com `sqlgen::translate_select`, e guarda o SQL em `_pg_ripple.construct_views.generated_sql` e na definição da stream table do pg_trickle. O tradutor consulta IRIs só para leitura: sujeito, objeto, predicado ou grafo que ainda não está no dicionário vira `FALSE` (ou uma tabela VP vazia) nesse SQL, e o aviso `TranslatedSelect.saw_unknown_iri`, que o cache de planos usa, é ignorado ali. Uma view criada antes da carga fica vazia mesmo depois de o IRI existir. Literais não sofrem disso: desde o #29 viram uma consulta que roda com a view (`Ctx::literal_id_sql`).

Regras CONSTRUCT (`create_construct_rule`) não têm o problema: `compile_construct_to_inserts` roda de novo em cada `refresh_construct_rule` e em cada execução incremental (`src/construct_rules/mod.rs:167`, `:365` e `:467`). Conferido na cópia da produção: regra sobre predicado ainda inexistente, carga depois, `refresh_construct_rule` deriva o triple.

Não corrigi neste PR, porque cada saída muda o contrato de criação da view e eu não consegui prová-las de ponta a ponta aqui:
- Codificar (inserir) o IRI no dicionário ao criar a view, com o `Ctx` em modo de escrita: o SQL guardado já leva o id definitivo. Escreve no dicionário em DDL, e um predicado novo cairia em `vp_rare`; falta decidir o que acontece quando ele ganhar tabela dedicada.
- Gerar SQL que resolve o IRI quando a view roda, como nos literais (`dictionary::lookup_sql`): serve para sujeito, objeto e grafo, não para predicado, que escolhe a tabela VP na tradução.
- Só avisar (`WARNING`) na criação quando `saw_unknown_iri`: barato, mas não corrige e muda a saída dos testes que criam views antes de carregar dados.

A prova de ponta a ponta precisa do pg_trickle: na cópia da produção (pg_trickle 0.81, que o pg_ripple avisa ser mais novo que o testado, 0.68.0) `create_construct_view` falhou com `stream table not found` por outro motivo, então o caso não foi reproduzido pela API. O que está dito acima sobre a view vem da leitura do código.

## 14. Triple derivada por regra CONSTRUCT com predicado novo não é achada por predicado ligado (FB-0439)

Achado de passagem em 30/11/2026, na cópia da produção (pg_ripple 6907cff4, com preload). Depois de `load_ntriples('<a> <p1> <b> .')` e `create_construct_rule('r5', 'CONSTRUCT { ?s <q-novo> ?o } WHERE { ?s <p1> ?o }', 'http://t/out')`, a regra deriva 1 triple. `GRAPH <http://t/out> { ?s <q-novo> ?o }` devolve 0 linhas, mesmo em conexão nova; `GRAPH <http://t/out> { ?s ?p ?o }` devolve a linha. O triple está em `_pg_ripple.vp_rare`, mas `_pg_ripple.predicates` não tem linha para `q-novo`. Hipótese sem confirmação: `src/construct_rules/delta.rs` (`INSERT INTO _pg_ripple.vp_rare`) não registra o predicado no catálogo.
