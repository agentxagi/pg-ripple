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


## 9. O `v0147d` não roda duas vezes no mesmo banco

Achado na revisão do #37.

Na suíte, cada teste roda uma vez num banco novo, então nada quebra hoje. Mas, ao contrário do `v0147g` e do `v0147h`, o `v0147d` não passa numa segunda rodada no mesmo banco, o que atrapalha quem repete o teste para medir. A causa não foi investigada.

## 12. Tendência de desempenho real (merge worker com preload, hybrid com pgvector, bidi): reescrever se precisarmos

O workflow `Performance Trend` saiu no PR #41 (23/11/2026). Ele nunca passou e, quando passou a rodar até o fim, não media nada: os quatro scripts pgbench de `benchmarks/` não parseiam (`\set` com string em `merge_throughput.sql`, `hybrid_search.sql` e `bidi_relay_throughput.sql`; `\echo` do psql em `insert_throughput.sql`), e o erro sumia no `| tee` sem pipefail.

- Para medir de verdade: scripts pgbench válidos, cluster com `shared_preload_libraries = pg_ripple` (sem isso o merge worker não roda), pgvector e embeddings carregados para o hybrid, mapeamento JSON registrado para o bidi, build `--release` e mais de uma transação por medida.
- Antes de reescrever, decidir se um runner compartilhado do GitHub dá número estável o bastante para um portão de 10 %.
