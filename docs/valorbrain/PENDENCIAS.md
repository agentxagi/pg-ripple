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

## 12. Tendência de desempenho real (merge worker com preload, hybrid com pgvector, bidi): reescrever se precisarmos

O workflow `Performance Trend` saiu no PR #41 (23/11/2026). Ele nunca passou e, quando passou a rodar até o fim, não media nada: os quatro scripts pgbench de `benchmarks/` não parseiam (`\set` com string em `merge_throughput.sql`, `hybrid_search.sql` e `bidi_relay_throughput.sql`; `\echo` do psql em `insert_throughput.sql`), e o erro sumia no `| tee` sem pipefail.

- Para medir de verdade: scripts pgbench válidos, cluster com `shared_preload_libraries = pg_ripple` (sem isso o merge worker não roda), pgvector e embeddings carregados para o hybrid, mapeamento JSON registrado para o bidi, build `--release` e mais de uma transação por medida.
- Antes de reescrever, decidir se um runner compartilhado do GitHub dá número estável o bastante para um portão de 10 %.
