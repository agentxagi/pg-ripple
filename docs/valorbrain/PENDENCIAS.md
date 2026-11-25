# Pendências do fork

Defeitos que já existiam antes dos PRs #35 e #36 e que os revisores desses PRs encontraram em 11 e 12/11/2026. Ficam registrados aqui porque o fork não tem issues. Cada item também tem um ticket de feedback no ValorBrain. Quando um item for corrigido, o PR do conserto apaga a seção dele.

## 2. Segfault intermitente em `sparql_federation` (`register_endpoint`)

Achado na revisão do #35.

Numa rodada da suíte completa de pg_regress na main em que o #35 se baseava (418ba29d), o servidor caiu com segfault no teste `sparql_federation`, nesta chamada:

```sql
SELECT pg_ripple.register_endpoint('http://sparql.local/view-endpoint', 'test_stream');
```

O ambiente era o PG 18.6 do pgrx, com build de debug e sem preload. Os 41 testes que vieram depois da queda foram repetidos e deram saída idêntica. O segfault não voltou em 3 rodadas do PR nem em mais 1 da main: é intermitente. Não há core dump.

**Para reproduzir:** repetir `sparql_federation`, junto com os testes que vêm antes dele na ordem da suíte, em laço e com `ulimit -c unlimited` no postmaster, até capturar o core. Outra opção é rodar sob valgrind ou ASan. Por enquanto, a chamada acima é o único ponto conhecido.

**Tentativa de reprodução (25/11/2026, 1 h): não reproduziu.** PG 18.6 privado do pgrx (cópia em `/dev/shm`), build de debug da main, sem preload, postmaster iniciado com `pg_ctl -c` (core ilimitado, conferido em `/proc/<pid>/limits`), `max_connections` padrão, vários laços em paralelo contra o mesmo cluster, um banco por laço:
- 264 execuções de `sparql_federation` sozinho, cada uma num banco novo com `CREATE EXTENSION`;
- 104 execuções da suíte inteira até `sparql_federation` (186 testes, em ordem alfabética), cada uma num banco novo;
- nenhuma queda: zero "terminated by signal" no log do servidor e nenhum arquivo `core` no diretório de dados. Cada suíte falhou 1 a 3 testes por rodada, sempre de outras áreas (`setup_wipe`, `plan_cache_rls`, `shacl_complex_path`, `serialization`, `shacl_af_rule_execution`, `shacl_advanced`, `security_erase_subject`), efeito do ambiente de teste e da concorrência entre bancos no mesmo cluster; nunca `sparql_federation`, e isso não conta como reprodução.

O que a leitura do código e as medições mostraram:
- `register_endpoint(url, view)` sem `graph_iri` faz DNS **bloqueante no próprio backend**: `check_private_ip` (que resolve o host antes de gravar) e depois `refresh_endpoint_stats`, que faz duas consultas HTTP de VoID com `ureq` 2.12 (a resolução roda na thread principal; o `ureq` só cria thread no caminho SOCKS). Com um host `*.local` a resolução passa pelo `mdns4_minimal` do `/etc/nsswitch.conf` e a chamada leva **cerca de 17 s** neste host (0,04 s com `sparql.test`); é a maior parte dos 30 s do `sparql_federation`. Durante esse tempo o backend fica dentro de `getaddrinfo` e do módulo NSS de mDNS.
- Uma rajada de `SIGUSR1` (um sinal a cada 20 ms) sobre o backend durante essa chamada não derrubou nada.
- `refresh_endpoint_stats` roda dentro de `std::panic::catch_unwind`; se algum ERROR do PostgreSQL virasse panic ali e fosse engolido, o estado de erro do backend ficaria sujo e a queda poderia aparecer mais tarde, mas não achei caminho que gere ERROR nessa função (as falhas de HTTP viram `Err` de `String`).

Hipóteses sem confirmação: o módulo NSS de mDNS/avahi da máquina da revisão (neste host o `libnss_mdns*` está instalado mas não há `avahi-daemon` rodando, então o plugin acaba devolvendo sem resposta depois dos ~17 s; com um avahi respondendo o caminho pode ser outro); o `catch_unwind` acima. **Próximo passo sugerido:** repetir o laço na máquina em que a queda apareceu, com `pg_ctl -c` e `coredumpctl`/`gdb` no core. Para tirar o mDNS do caminho (e cortar uns 17 s do teste) basta trocar `sparql.local` por um host `.test` em `tests/pg_regress/sql/sparql_federation.sql`; não fiz porque muda o teste sem ter provado que a causa é essa.

## 4. Instalação nova: o apply worker cai com FATAL por falta de `_pg_ripple.cdc_lsn_watermark`

Achado na revisão do #36.

A tabela `_pg_ripple.cdc_lsn_watermark` só é criada em dois lugares:
- no script de atualização `sql/pg_ripple--0.80.0--0.81.0.sql`;
- em `cdc::initialize_cdc_schema()`, que só é chamada por `storage::initialize_schema()`, e essa função não é chamada por ninguém hoje (`#[allow(dead_code)]`).

O SQL de instalação da 0.141.0 não cria a tabela. Um banco que passou pela 0.81, como o da produção, tem a tabela; um `CREATE EXTENSION` novo não tem.

Com `pg_ripple.replication_enabled = on`, o apply worker lógico (`src/replication.rs:208-216`) grava o watermark a cada lote, por `cdc::update_lsn_watermark`. Sem a tabela, o `INSERT` falha com "relation does not exist", e o ERROR dentro de `BackgroundWorker::transaction` derruba o trabalhador com FATAL.

**Reprodução:**
1. Cluster novo com `shared_preload_libraries = pg_ripple`, `pg_ripple.replication_enabled = on` e `pg_ripple.worker_database` apontando para o banco.
2. `CREATE EXTENSION pg_ripple`.
3. Inserir linhas em `_pg_ripple.replication_status`.
4. O log mostra o FATAL do apply worker.

A sonda do revisor contorna o problema criando a tabela à mão:

```sql
CREATE TABLE IF NOT EXISTS _pg_ripple.cdc_lsn_watermark (
  slot_name TEXT PRIMARY KEY, last_lsn PG_LSN NOT NULL, updated_at TIMESTAMPTZ NOT NULL DEFAULT now());
```

**Conserto provável:** criar a tabela no SQL de instalação (`extension_sql!`) e também numa migração idempotente, para quem instalou direto numa versão que não tem a tabela.

## 5. Tombstone de predicado que só teve delete nunca é aplicado; `drop_graph` repetido dobra tombstones

Visto ao escrever o `v0147h` (#37).

- `merge_all` (`src/storage/merge.rs:802`) só faz merge de predicado com linha no delta. Um predicado que só recebeu deletes fica com os tombstones e com as linhas mortas no main até a próxima inserção; a view continua na forma com `LEFT JOIN` nos tombstones.
- Um segundo `drop_graph` do mesmo grafo grava tombstone de novo para as linhas já marcadas: no teste, 930 tombstones para 465 linhas.

**Reprodução:** carregar triplas num grafo, rodar `compact()`, depois `drop_graph` duas vezes e `compact()`. O main continua com as linhas, `vp_{id}_tombstones` fica com o dobro e o `compact()` não as aplica.

## 6. `construct_rules/retract.rs:77` grava tombstone sem reconstruir a view

Achado na revisão do #37. Não foi reproduzido.

O caminho de retração do CONSTRUCT grava em `vp_{id}_tombstones` sem chamar `rebuild_htap_view`. Se o predicado estava sem tombstones, a view fica na forma sem o `LEFT JOIN` e continua devolvendo a linha apagada. Isso quebra a premissa do anti-join do #37 quando o mesmo predicado é alvo de CONSTRUCT e cabeça de regra Datalog: a passada pula uma linha que deveria rederivar.

## 9. O `v0147d` não roda duas vezes no mesmo banco

Achado na revisão do #37.

Na suíte, cada teste roda uma vez num banco novo, então nada quebra hoje. Mas, ao contrário do `v0147g` e do `v0147h`, o `v0147d` não passa numa segunda rodada no mesmo banco, o que atrapalha quem repete o teste para medir. A causa não foi investigada.

## 10. Depois de um restart, delta não vazio só é mergeado quando chega uma escrita nova

Visto na segunda janela de módulos (12/11/2026, main 68011562).

- O ciclo do trabalhador sai logo no começo quando `shmem::delta_is_empty()` dá verdadeiro (`src/worker.rs:540`). Essa função só olha o contador em memória `TOTAL_DELTA_ROWS` (`src/shmem.rs:247-268`), que zera no restart e só sobe em `record_delta_inserts`. Quem chama `record_delta_inserts` é o `insert_triple` e as cargas em lote (`src/storage/ops/mod.rs:130`, `241`, `339`, `510`; `src/storage/ops/dedup.rs:159`).
- A inferência não incrementa o contador. O INSERT do caminho simples (`compile_single_rule`, `src/datalog/compiler/rule.rs:46`) e a materialização do semi-naive (`materialise_derived_rows`, `src/datalog/seminaive.rs:37`) gravam no `vp_{id}_delta` por SQL e não chamam `record_delta_inserts`. Um delta que só cresce por inferência só é mergeado quando chega alguma escrita contada, e cada merge zera o contador de novo (`src/worker.rs:714`, `src/storage/merge.rs:965`).
- **Medição:** depois do restart das 12:27, o contador estava em 0 com 41.259 linhas no `vp_534_delta`. O trabalhador releu o `merge_threshold` no SIGHUP, mas não olhou as tabelas. Às 12:36 o motor gravou 22 triplas, o contador saiu de 0, e o ciclo seguinte fez o merge (41.259 → 0 linhas no delta, fecho igual).
- **Conserto sugerido:** no primeiro ciclo depois de subir e depois de um SIGHUP, avaliar os deltas uma vez sem depender do contador, ou iniciar o contador com uma contagem limitada das tabelas de delta. Além disso, fazer a inferência chamar `record_delta_inserts` com o número de linhas gravadas.

## 11. Roteiro de janela: o modo `limite-padrao` precisa de uma pré-condição sobre o contador

Visto na mesma janela.

- Na primeira tentativa, o `limite-padrao` do roteiro (`/var/backups/janela-modulos-2026-11b/janela.sh`) falhou com "o trabalhador não leu o valor novo". Nesse caso a mensagem está errada: o trabalhador releu o limite (logou o SIGHUP), mas o ciclo saiu cedo porque o contador estava zerado (item 10).
- Para a próxima janela:
  - exigir `pg_ripple.stats()->>'unmerged_delta_rows' > 0` antes do RESET; é o mesmo contador (`src/stats_admin.rs:354`);
  - trocar a mensagem por uma que separe "não releu o limite" de "não havia escrita contada".

## 12. Tendência de desempenho real (merge worker com preload, hybrid com pgvector, bidi): reescrever se precisarmos

O workflow `Performance Trend` saiu no PR #41 (23/11/2026). Ele nunca passou e, quando passou a rodar até o fim, não media nada: os quatro scripts pgbench de `benchmarks/` não parseiam (`\set` com string em `merge_throughput.sql`, `hybrid_search.sql` e `bidi_relay_throughput.sql`; `\echo` do psql em `insert_throughput.sql`), e o erro sumia no `| tee` sem pipefail.

- Para medir de verdade: scripts pgbench válidos, cluster com `shared_preload_libraries = pg_ripple` (sem isso o merge worker não roda), pgvector e embeddings carregados para o hybrid, mapeamento JSON registrado para o bidi, build `--release` e mais de uma transação por medida.
- Antes de reescrever, decidir se um runner compartilhado do GitHub dá número estável o bastante para um portão de 10 %.
