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

## 12. Tendência de desempenho real (merge worker com preload, hybrid com pgvector, bidi): reescrever se precisarmos

O workflow `Performance Trend` saiu no PR #41 (23/11/2026). Ele nunca passou e, quando passou a rodar até o fim, não media nada: os quatro scripts pgbench de `benchmarks/` não parseiam (`\set` com string em `merge_throughput.sql`, `hybrid_search.sql` e `bidi_relay_throughput.sql`; `\echo` do psql em `insert_throughput.sql`), e o erro sumia no `| tee` sem pipefail.

- Para medir de verdade: scripts pgbench válidos, cluster com `shared_preload_libraries = pg_ripple` (sem isso o merge worker não roda), pgvector e embeddings carregados para o hybrid, mapeamento JSON registrado para o bidi, build `--release` e mais de uma transação por medida.
- Antes de reescrever, decidir se um runner compartilhado do GitHub dá número estável o bastante para um portão de 10 %.
