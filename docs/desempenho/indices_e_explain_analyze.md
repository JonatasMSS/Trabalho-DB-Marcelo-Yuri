# Desempenho: Dois Índices Adicionais e Comparação `EXPLAIN ANALYZE` (Issue #13)

**Arquivos relacionados:**
- Criação dos dois índices adicionais: [`db/indices_desempenho.sql`](../../db/indices_desempenho.sql)
- Roteiro reproduzível de medição `EXPLAIN (ANALYZE, BUFFERS)`: [`db/benchmark_indices_explain.sql`](../../db/benchmark_indices_explain.sql)
- Validação automatizada dos índices e planos: [`db/test_indices_desempenho.sql`](../../db/test_indices_desempenho.sql)
- Views operacionais alvo: [`db/views_reserva.sql`](../../db/views_reserva.sql) e [`docs/views/views_reserva.md`](../views/views_reserva.md)
- Seed reproduzível (12.065 reservas): [`db/seed.sql`](../../db/seed.sql) e [`docs/dados/seed_e_amostras.md`](../dados/seed_e_amostras.md)

---

## 1. Ambiente, Dados e Metodologia de Medição

Todas as medições **ANTES** e **DEPOIS** foram executadas sobre exatamente os **mesmos dados**, o **mesmo banco** e os **mesmos parâmetros**, após aquecimento de cache (*warm-up*) para reduzir distorções de leitura fria:

| Item | Valor observado |
| :--- | :--- |
| **SGBD** | PostgreSQL `16.16` (`postgres:16-alpine` em Docker) |
| **Banco** | `trabalho_db` |
| **Massa de dados (Seed Issue #8)** | **12.065 reservas** (`10.033 CONCLUIDA`, `1.830 CANCELADA`, `202 ATIVA`), **150 usuários**, **24 salas**, **5 tipos de sala**, **12.120 logs** |
| **Tamanho do heap (`reserva`)** | `1.544 kB` (**193 páginas** de 8 KB) |
| **Índices em `reserva` ANTES** | Apenas `reserva_pkey` (`288 kB`) e `ex_reserva_sem_conflito` (`24 kB`) — total `312 kB` *(ambos de constraint: PK e EXCLUDE)* |
| **Índices em `reserva` DEPOIS** | + `idx_reserva_sala_periodo_validas_gist` (`936 kB`) e `idx_reserva_usuario_inicio` (`384 kB`) — total `1.632 kB` |
| **Coleta de estatísticas** | `ANALYZE reserva;` executado imediatamente após a criação dos índices |
| **Repetição de tempos** | Plano completo capturado com `EXPLAIN (ANALYZE, BUFFERS)` + **mediana e média de 5 execuções** aquecidas via `EXPLAIN (ANALYZE, FORMAT JSON)` |

---

## 2. Justificativa dos Dois Índices Adicionais

Os dois índices criados em [`db/indices_desempenho.sql`](../../db/indices_desempenho.sql) são **índices adicionais explícitos** voltados a padrões reais de consulta do sistema Curupira — **não contabilizam** índices implícitos de `PRIMARY KEY`, `UNIQUE` ou `EXCLUDE`.

### 2.1. Índice 1 — `idx_reserva_sala_periodo_validas_gist` (GiST parcial composto)

```sql
CREATE INDEX IF NOT EXISTS idx_reserva_sala_periodo_validas_gist
    ON reserva USING gist (sala_id, periodo)
    WHERE status <> 'CANCELADA'::status_reserva_enum;
```

- **Arquitetura:** Índice **GiST parcial composto** usando a extensão `btree_gist` (já habilitada em `db/curupira_schema.sql`), combinando igualdade escalar (`sala_id = ...`) e sobreposição de intervalos temporais (`periodo && tstzrange(...)`), restrito a reservas efetivas (`status <> 'CANCELADA'`).
- **Consultas beneficiadas:**
  1. Consultas de agenda por sala e janela temporal em **`v_agenda_dia`** (que embute `WHERE r.status <> 'CANCELADA'`).
  2. Cálculo de ocupação mensal em **`taxa_ocupacao(p_sala_id, p_mes)`** (Issue #9), que também filtra `r.sala_id = p_sala_id AND r.status <> 'CANCELADA' AND r.periodo && janela_mes`.
- **Por que `ex_reserva_sem_conflito` não resolve:** A constraint `EXCLUDE USING gist (sala_id WITH =, periodo WITH &&) WHERE (status = 'ATIVA')` cobre **apenas** reservas `'ATIVA'` (202 linhas = 1,67% da tabela). Como a agenda histórica e a taxa de ocupação precisam incluir reservas `'CONCLUIDA'` (`status <> 'CANCELADA'`, 10.235 linhas = 84,8%), o planejador **não pode** usar `ex_reserva_sem_conflito` e cai em `Seq Scan` sobre toda a tabela `reserva`.

### 2.2. Índice 2 — `idx_reserva_usuario_inicio` (B-tree composto com expressão funcional)

```sql
CREATE INDEX IF NOT EXISTS idx_reserva_usuario_inicio
    ON reserva (usuario_id, lower(periodo) DESC);
```

- **Arquitetura:** Índice **B-tree composto com expressão funcional e ordenação descendente** (`usuario_id` + `lower(periodo) DESC`).
- **Consultas beneficiadas:** Listagem do histórico de reservas por solicitante em **`v_reservas_usuario`** (`WHERE usuario_id = ... ORDER BY inicio DESC [LIMIT N]`), onde a view expõe `lower(r.periodo) AS inicio`.
- **Por que os índices existentes não resolvem:**
  1. O PostgreSQL **não cria índice automático em chaves estrangeiras** (`fk_reserva_usuario`), fazendo com que todo filtro por `usuario_id` varra as 12.065 linhas (~0,65% de seletividade por usuário).
  2. O índice parcial `idx_reserva_usuario_ativas` (instalado por `db/regras_negocio_reserva_triggers.sql`) possui predicado `WHERE status = 'ATIVA'`, sendo inutilizável para o histórico completo (`ATIVA`, `CONCLUIDA` e `CANCELADA`).
  3. Incluir `lower(periodo) DESC` na segunda chave do índice fornece as linhas já na ordem pedida por `ORDER BY inicio DESC`, **eliminando o nó `Sort`** e permitindo parada antecipada (*early stop*) em consultas paginadas com `LIMIT`.

---

## 3. Resumo Comparativo (Antes vs. Depois)

![Comparação EXPLAIN ANALYZE antes e depois dos dois índices](comparacao_explain_analyze.svg)

| Métrica | Consulta 1 (`v_agenda_dia` — `LAB-101`, `2026-11`) | Consulta 2 (`v_reservas_usuario` — `usuario_id=1`, `LIMIT 20`) | Controle (Consulta 2 **sem `LIMIT`**) |
| :--- | :--- | :--- | :--- |
| **Índice utilizado** | `idx_reserva_sala_periodo_validas_gist` | `idx_reserva_usuario_inicio` | `idx_reserva_usuario_inicio` |
| **Acesso em `reserva` (Antes → Depois)** | `Seq Scan` → `Bitmap Index Scan` + `Bitmap Heap Scan` | `Seq Scan` + `Sort (top-N heapsort)` → `Index Scan` (**sem `Sort`**) | `Seq Scan` + `Sort` → `Bitmap Index Scan` + `Bitmap Heap Scan` + `Sort` |
| **Linhas retornadas (consistência)** | `50` → **`50`** *(idênticas)* | `20` → **`20`** *(idênticas)* | `79` → **`79`** *(idênticas)* |
| **Linhas descartadas em `reserva`** | `11.259` → **`0`** (**-100%**) | `11.986` → **`0`** (**-100%**) | `11.986` → **`0`** (**-100%**) |
| **Custo estimado total** | `388,79` → **`104,79`** (**-73,0%**) | `355,90` → **`74,18`** (**-79,2%**) | `356,43` → **`166,72`** (**-53,2%**) |
| **Buffers lidos em `reserva`** | `193` → **`15`** (**-92,2%**) | `193` → **`18`** (**-90,7%**) | `193` → **`67`** (**-65,3%**) |
| **Buffers totais da query** | `298` → **`120`** (**-59,7%**) | `198` → **`52`** (**-73,7%**) | `198` → **`72`** (**-63,6%**) |
| **Tempo no nó `reserva` (plano capturado)** | `1,188 ms` → **`0,050 ms`** (**23,8× mais rápido**) | `0,452 ms` → **`0,023 ms`** (**19,7× mais rápido**) | `0,442 ms` → **`0,099 ms`** (**4,5× mais rápido**) |
| **Mediana de 5 execuções (tempo total)** | `1,397 ms` → **`0,195 ms`** (**7,2× / -86,0%**) | `0,592 ms` → **`0,171 ms`** (**3,5× / -71,1%**) | `0,540 ms` → **`0,239 ms`** (**2,3× / -55,7%**) |
| **Média de 5 execuções (tempo total)** | `1,426 ms` → **`0,301 ms`** (**4,7× / -78,9%**) | `0,617 ms` → **`0,201 ms`** (**3,1× / -67,4%**) | `0,547 ms` → **`0,269 ms`** (**2,0× / -50,8%**) |

---

## 4. Consulta 1 — Agenda Mensal por Sala e Janela Temporal (`v_agenda_dia`)

### 4.1. SQL executado (parâmetros fixos)

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT
    reserva_id,
    sala_codigo,
    data_local,
    inicio,
    fim,
    usuario_nome,
    qtd_participantes,
    finalidade,
    status
FROM v_agenda_dia
WHERE sala_codigo = 'LAB-101'
  AND periodo && tstzrange(
      '2026-11-01 00:00:00-03'::TIMESTAMPTZ,
      '2026-12-01 00:00:00-03'::TIMESTAMPTZ,
      '[)'
  )
ORDER BY inicio ASC;
```

### 4.2. Plano `EXPLAIN (ANALYZE, BUFFERS)` — ANTES dos índices

```text
 Sort  (cost=388.70..388.79 rows=34 width=91) (actual time=2.151..2.155 rows=50 loops=1)
   Sort Key: (lower(r.periodo))
   Sort Method: quicksort  Memory: 30kB
   Buffers: shared hit=298
   ->  Nested Loop  (cost=1.46..387.84 rows=34 width=91) (actual time=1.774..2.119 rows=50 loops=1)
         Buffers: shared hit=295
         ->  Nested Loop  (cost=1.31..381.04 rows=34 width=82) (actual time=0.985..1.279 rows=50 loops=1)
               Join Filter: (ts.id = s.tipo_sala_id)
               Rows Removed by Join Filter: 50
               Buffers: shared hit=195
               ->  Hash Join  (cost=1.31..377.78 rows=34 width=86) (actual time=0.976..1.257 rows=50 loops=1)
                     Hash Cond: (r.sala_id = s.id)
                     Buffers: shared hit=194
                     ->  Seq Scan on reserva r  (cost=0.00..373.98 rows=805 width=79) (actual time=0.943..1.188 rows=806 loops=1)
                           Filter: ((status <> 'CANCELADA'::status_reserva_enum) AND (periodo && '["2026-11-01 03:00:00+00","2026-12-01 03:00:00+00")'::tstzrange))
                           Rows Removed by Filter: 11259
                           Buffers: shared hit=193
                     ->  Hash  (cost=1.30..1.30 rows=1 width=15) (actual time=0.013..0.013 rows=1 loops=1)
                           Buckets: 1024  Batches: 1  Memory Usage: 9kB
                           Buffers: shared hit=1
                           ->  Seq Scan on sala s  (cost=0.00..1.30 rows=1 width=15) (actual time=0.006..0.007 rows=1 loops=1)
                                 Filter: ((codigo)::text = 'LAB-101'::text)
                                 Rows Removed by Filter: 23
                                 Buffers: shared hit=1
               ->  Materialize  (cost=0.00..1.07 rows=5 width=4) (actual time=0.000..0.000 rows=2 loops=50)
                     Buffers: shared hit=1
                     ->  Seq Scan on tipo_sala ts  (cost=0.00..1.05 rows=5 width=4) (actual time=0.003..0.003 rows=2 loops=1)
                           Buffers: shared hit=1
         ->  Index Scan using usuario_pkey on usuario u  (cost=0.14..0.19 rows=1 width=19) (actual time=0.001..0.001 rows=1 loops=50)
               Index Cond: (id = r.usuario_id)
               Buffers: shared hit=100
 Planning:
   Buffers: shared hit=237
 Planning Time: 1.230 ms
 Execution Time: 2.220 ms
```

*5 execuções aquecidas (ms): `{1.749, 1.397, 1.517, 1.260, 1.207}` — mediana **`1,397 ms`**, média **`1,426 ms`**.*

### 4.3. Plano `EXPLAIN (ANALYZE, BUFFERS)` — DEPOIS dos índices

```text
 Sort  (cost=104.71..104.79 rows=34 width=91) (actual time=0.461..0.463 rows=50 loops=1)
   Sort Key: (lower(r.periodo))
   Sort Method: quicksort  Memory: 30kB
   Buffers: shared hit=120
   ->  Nested Loop  (cost=5.88..103.84 rows=34 width=91) (actual time=0.174..0.253 rows=50 loops=1)
         Buffers: shared hit=117
         ->  Hash Join  (cost=5.74..97.05 rows=34 width=82) (actual time=0.066..0.096 rows=50 loops=1)
               Hash Cond: (s.tipo_sala_id = ts.id)
               Buffers: shared hit=17
               ->  Nested Loop  (cost=4.62..95.77 rows=34 width=86) (actual time=0.038..0.062 rows=50 loops=1)
                     Buffers: shared hit=16
                     ->  Seq Scan on sala s  (cost=0.00..1.30 rows=1 width=15) (actual time=0.004..0.005 rows=1 loops=1)
                           Filter: ((codigo)::text = 'LAB-101'::text)
                           Rows Removed by Filter: 23
                           Buffers: shared hit=1
                     ->  Bitmap Heap Scan on reserva r  (cost=4.62..94.13 rows=34 width=79) (actual time=0.032..0.050 rows=50 loops=1)
                           Recheck Cond: ((s.id = sala_id) AND (periodo && '["2026-11-01 03:00:00+00","2026-12-01 03:00:00+00")'::tstzrange) AND (status <> 'CANCELADA'::status_reserva_enum))
                           Heap Blocks: exact=13
                           Buffers: shared hit=15
                           ->  Bitmap Index Scan on idx_reserva_sala_periodo_validas_gist  (cost=0.00..4.62 rows=34 width=0) (actual time=0.028..0.028 rows=50 loops=1)
                                 Index Cond: ((sala_id = s.id) AND (periodo && '["2026-11-01 03:00:00+00","2026-12-01 03:00:00+00")'::tstzrange))
                                 Buffers: shared hit=2
               ->  Hash  (cost=1.05..1.05 rows=5 width=4) (actual time=0.015..0.015 rows=5 loops=1)
                     Buckets: 1024  Batches: 1  Memory Usage: 9kB
                     Buffers: shared hit=1
                     ->  Seq Scan on tipo_sala ts  (cost=0.00..1.05 rows=5 width=4) (actual time=0.004..0.004 rows=5 loops=1)
                           Buffers: shared hit=1
         ->  Index Scan using usuario_pkey on usuario u  (cost=0.14..0.19 rows=1 width=19) (actual time=0.001..0.001 rows=1 loops=50)
               Index Cond: (id = r.usuario_id)
               Buffers: shared hit=100
 Planning:
   Buffers: shared hit=236 read=3
 Planning Time: 1.567 ms
 Execution Time: 0.907 ms
```

*5 execuções aquecidas (ms): `{0.741, 0.201, 0.184, 0.195, 0.185}` — mediana **`0,195 ms`**, média **`0,301 ms`**.*

### 4.4. Análise técnica e benefício colateral em `taxa_ocupacao`

- **Mudança estrutural no plano:** Antes, o PostgreSQL lia todas as **193 páginas** de `reserva` (`Seq Scan`), descartava **11.259 linhas** para reter 806 do mês e só então fazia `Hash Join` com `sala` para chegar às 50 reservas da `LAB-101`. Depois, o planejador inverte a estratégia: localiza `LAB-101` (1 linha) e consulta diretamente o GiST parcial (`Bitmap Index Scan on idx_reserva_sala_periodo_validas_gist`), lendo apenas **2 páginas do índice + 13 páginas exatas do heap = 15 buffers** (-92,2% em `reserva`, zero linhas descartadas).
- **Por que `Sort` permanece:** Índices GiST não fornecem ordenação total por `lower(periodo)`, então o PostgreSQL ordena em RAM apenas as 50 linhas resultantes (`30 kB`, ~0,002 ms).
- **Ganho adicional em `taxa_ocupacao(p_sala_id, p_mes)` (Issue #9):** Ao testar a agregação de horas ocupadas da função `taxa_ocupacao` para `sala_id = 9` (`LAB-101`) em `2026-11`, o planejador foi ainda além e executou um **`Index Only Scan`** sobre `idx_reserva_sala_periodo_validas_gist` com **`Heap Fetches: 0`** (custo total **`9,97`**, sem tocar no heap da tabela `reserva`, já que `periodo` reside diretamente nas folhas do índice GiST):

```text
 Aggregate  (cost=9.96..9.97 rows=1 width=32) (actual time=0.483..0.483 rows=1 loops=1)
   Buffers: shared hit=33
   ->  Index Only Scan using idx_reserva_sala_periodo_validas_gist on reserva r  (cost=0.28..9.12 rows=42 width=22) (actual time=0.452..0.454 rows=50 loops=1)
         Index Cond: ((sala_id = 9) AND (periodo && '["2026-11-01 03:00:00+00","2026-12-01 03:00:00+00")'::tstzrange))
         Heap Fetches: 0
         Buffers: shared hit=33
 Execution Time: 0.531 ms
```

---

## 5. Consulta 2 — Histórico Recente de Reservas por Usuário (`v_reservas_usuario`)

### 5.1. SQL executado (parâmetros fixos)

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT
    reserva_id,
    sala_codigo,
    sala_nome,
    data_local,
    inicio,
    fim,
    status,
    finalidade
FROM v_reservas_usuario
WHERE usuario_id = 1
ORDER BY inicio DESC
LIMIT 20;
```

### 5.2. Plano `EXPLAIN (ANALYZE, BUFFERS)` — ANTES dos índices

```text
 Limit  (cost=355.85..355.90 rows=20 width=97) (actual time=0.611..0.616 rows=20 loops=1)
   Buffers: shared hit=198
   ->  Sort  (cost=355.85..356.04 rows=79 width=97) (actual time=0.610..0.613 rows=20 loops=1)
         Sort Key: (lower(r.periodo)) DESC
         Sort Method: top-N heapsort  Memory: 31kB
         Buffers: shared hit=198
         ->  Hash Join  (cost=2.65..353.74 rows=79 width=97) (actual time=0.065..0.585 rows=79 loops=1)
               Hash Cond: (s.tipo_sala_id = ts.id)
               Buffers: shared hit=198
               ->  Hash Join  (cost=1.54..351.26 rows=79 width=103) (actual time=0.038..0.521 rows=79 loops=1)
                     Hash Cond: (r.sala_id = s.id)
                     Buffers: shared hit=197
                     ->  Nested Loop  (cost=0.00..349.48 rows=79 width=71) (actual time=0.011..0.472 rows=79 loops=1)
                           Buffers: shared hit=196
                           ->  Seq Scan on usuario u  (cost=0.00..4.88 rows=1 width=4) (actual time=0.005..0.011 rows=1 loops=1)
                                 Filter: (id = 1)
                                 Rows Removed by Filter: 149
                                 Buffers: shared hit=3
                           ->  Seq Scan on reserva r  (cost=0.00..343.81 rows=79 width=75) (actual time=0.004..0.452 rows=79 loops=1)
                                 Filter: (usuario_id = 1)
                                 Rows Removed by Filter: 11986
                                 Buffers: shared hit=193
                     ->  Hash  (cost=1.24..1.24 rows=24 width=40) (actual time=0.015..0.015 rows=24 loops=1)
                           Buckets: 1024  Batches: 1  Memory Usage: 10kB
                           Buffers: shared hit=1
                           ->  Seq Scan on sala s  (cost=0.00..1.24 rows=24 width=40) (actual time=0.006..0.007 rows=24 loops=1)
                                 Buffers: shared hit=1
               ->  Hash  (cost=1.05..1.05 rows=5 width=4) (actual time=0.012..0.012 rows=5 loops=1)
                     Buckets: 1024  Batches: 1  Memory Usage: 9kB
                     Buffers: shared hit=1
                     ->  Seq Scan on tipo_sala ts  (cost=0.00..1.05 rows=5 width=4) (actual time=0.006..0.007 rows=5 loops=1)
                           Buffers: shared hit=1
 Planning:
   Buffers: shared hit=20
 Planning Time: 1.462 ms
 Execution Time: 0.703 ms
```

*5 execuções aquecidas (ms): `{0.908, 0.490, 0.592, 0.461, 0.632}` — mediana **`0,592 ms`**, média **`0,617 ms`**.*

### 5.3. Plano `EXPLAIN (ANALYZE, BUFFERS)` — DEPOIS dos índices

```text
 Limit  (cost=0.43..74.18 rows=20 width=97) (actual time=0.045..0.105 rows=20 loops=1)
   Buffers: shared hit=52
   ->  Nested Loop  (cost=0.43..291.75 rows=79 width=97) (actual time=0.044..0.103 rows=20 loops=1)
         Join Filter: (ts.id = s.tipo_sala_id)
         Rows Removed by Join Filter: 19
         Buffers: shared hit=52
         ->  Nested Loop  (cost=0.43..284.58 rows=79 width=103) (actual time=0.032..0.079 rows=20 loops=1)
               Buffers: shared hit=51
               ->  Nested Loop  (cost=0.29..275.51 rows=79 width=71) (actual time=0.022..0.046 rows=20 loops=1)
                     Buffers: shared hit=21
                     ->  Index Scan using idx_reserva_usuario_inicio on reserva r  (cost=0.29..269.64 rows=79 width=75) (actual time=0.011..0.023 rows=20 loops=1)
                           Index Cond: (usuario_id = 1)
                           Buffers: shared hit=18
                     ->  Materialize  (cost=0.00..4.88 rows=1 width=4) (actual time=0.001..0.001 rows=1 loops=20)
                           Buffers: shared hit=3
                           ->  Seq Scan on usuario u  (cost=0.00..4.88 rows=1 width=4) (actual time=0.005..0.011 rows=1 loops=1)
                                 Filter: (id = 1)
                                 Rows Removed by Filter: 149
                                 Buffers: shared hit=3
               ->  Memoize  (cost=0.15..0.32 rows=1 width=40) (actual time=0.001..0.001 rows=1 loops=20)
                     Cache Key: r.sala_id
                     Cache Mode: logical
                     Hits: 5  Misses: 15  Evictions: 0  Overflows: 0  Memory Usage: 3kB
                     Buffers: shared hit=30
                     ->  Index Scan using sala_pkey on sala s  (cost=0.14..0.31 rows=1 width=40) (actual time=0.001..0.001 rows=1 loops=15)
                           Index Cond: (id = r.sala_id)
                           Buffers: shared hit=30
         ->  Materialize  (cost=0.00..1.07 rows=5 width=4) (actual time=0.000..0.000 rows=2 loops=20)
               Buffers: shared hit=1
               ->  Seq Scan on tipo_sala ts  (cost=0.00..1.05 rows=5 width=4) (actual time=0.001..0.002 rows=4 loops=1)
                     Buffers: shared hit=1
 Planning:
   Buffers: shared hit=20
 Planning Time: 0.362 ms
 Execution Time: 0.170 ms
```

*5 execuções aquecidas (ms): `{0.183, 0.171, 0.145, 0.122, 0.382}` — mediana **`0,171 ms`**, média **`0,201 ms`**.*

### 5.4. Análise técnica

- **Eliminação completa de `Seq Scan` e de `Sort`:** Antes, o banco lia as **193 páginas** de `reserva`, descartava **11.986 tuplas** e ordenava as 79 linhas restantes com `top-N heapsort` (`31 kB`) antes de entregar 20 linhas. Com `idx_reserva_usuario_inicio`, o nó `Index Scan` percorre apenas as 20 primeiras entradas já ordenadas por `lower(periodo) DESC` (**parada antecipada no `LIMIT 20`**), lendo **18 buffers** em `reserva` (-90,7%) e eliminando o nó `Sort`.
- **Aproveitamento de `Memoize` no PostgreSQL 16:** Como o plano passou a fluir de forma incremental (*pipelined*) sob o `Limit`, o planejador substituiu o `Hash Join` com `sala` por `Nested Loop + Memoize` (`Hits: 5, Misses: 15`), evitando buscas repetidas em `sala_pkey` para salas recorrentes do mesmo usuário.

---

## 6. Análise Crítica e Ressalvas do Planejador e Cache

Para interpretar corretamente um experimento de `EXPLAIN ANALYZE`, é essencial registrar as **ressalvas técnicas** que explicam tanto os números obtidos quanto os limites de cada índice:

### 6.1. Cache quente (`shared hit`) e escala da massa de teste
- Com 12.065 linhas, o heap completo de `reserva` ocupa apenas **`1.544 kB` (193 páginas de 8 KB)** e cabe inteiramente em memória (`shared_buffers` do PostgreSQL e page cache do SO).
- Por isso, todos os acessos aparecem como **`Buffers: shared hit`** (sem `shared read` de disco), mantendo os tempos absolutos na faixa de `0,17 ms` a `2,22 ms` e sujeitos a pequenas oscilações de agendamento de CPU (por exemplo, a primeira execução após criar o índice na Q1 levou `0,741 ms` e as quatro seguintes estabilizaram em `0,184–0,201 ms`).
- **Conclusão metodológica:** Em bases pequenas que cabem em RAM, os indicadores mais confiáveis e determinísticos são a **mudança do plano de execução**, a queda de **`Rows Removed by Filter`** (`11.259 → 0` e `11.986 → 0`) e a redução de **`Buffers` tocados em `reserva`** (`-92,2%` e `-90,7%`). Em cenários de produção com milhões de reservas e leitura em disco (`shared read`), essa redução de ~91% de páginas lidas se traduz em ganhos de latência de dezenas ou centenas de vezes.

### 6.2. Correlação física vs. `LIMIT` (`Index Scan` vs. `Bitmap Heap Scan`)
Como experimento de controle em [`db/benchmark_indices_explain.sql`](../../db/benchmark_indices_explain.sql), reexecutamos a Consulta 2 **sem `LIMIT 20`** (retornando todas as 79 reservas do usuário `id = 1`). Observe a decisão do planejador **DEPOIS** dos índices:

```text
 Sort  (cost=166.52..166.72 rows=79 width=97) (actual time=0.241..0.245 rows=79 loops=1)
   Sort Key: (lower(r.periodo)) DESC
   Sort Method: quicksort  Memory: 35kB
   Buffers: shared hit=72
   ->  Hash Join  (cost=7.55..164.03 rows=79 width=97) (actual time=0.075..0.208 rows=79 loops=1)
         ...
         ->  Bitmap Heap Scan on reserva r  (cost=4.90..154.10 rows=79 width=75) (actual time=0.022..0.099 rows=79 loops=1)
               Recheck Cond: (usuario_id = 1)
               Heap Blocks: exact=65
               Buffers: shared hit=67
               ->  Bitmap Index Scan on idx_reserva_usuario_inicio  (cost=0.00..4.88 rows=79 width=0) (actual time=0.013..0.013 rows=79 loops=1)
                     Index Cond: (usuario_id = 1)
                     Buffers: shared hit=2
 Execution Time: 0.342 ms
```

- **Por que o planejador trocou `Index Scan` por `Bitmap Heap Scan + Sort` sem `LIMIT`?**
  O seed insere reservas em ordem cronológica, e os usuários são sorteados ao longo dos 12 meses. Logo, há **baixa correlação física** entre `usuario_id` e a ordem das páginas no heap: as 79 reservas do usuário 1 estão espalhadas em **65 páginas físicas distintas** (`Heap Blocks: exact=65`).
  - **Com `LIMIT 20`:** o `Index Scan` vence porque lê apenas ~18 blocos na ordem final e interrompe a execução sem `Sort`.
  - **Sem `LIMIT`:** como precisaria visitar todos os 65 blocos de qualquer maneira, o planejador prefere `Bitmap Index Scan` + `Bitmap Heap Scan` (ordenando os blocos por endereço físico para minimizar I/O aleatório) seguido de um `quicksort` barato em 35 kB na memória — ainda reduzindo buffers em `reserva` de `193 → 67` (**-65,3%**) e mediana de tempo de `0,540 ms → 0,239 ms` (**2,3×**).

### 6.3. Quando o planejador ignora índices deliberadamente (seletividade e tabelas pequenas)
- **Tabelas pequenas:** Mesmo com `sala_codigo_key` (UNIQUE) e `usuario_pkey` (PK), os planos mostram `Seq Scan on sala` (24 linhas, **1 página**) e `Seq Scan on usuario` (150 linhas, **3 páginas**). Ler 1–3 páginas sequencialmente custa menos do que percorrer páginas de índice + heap.
- **Consultas de baixa seletividade / agregação global:** Em consultas que precisam percorrer quase toda a tabela `reserva` — como `SELECT status, COUNT(*) FROM reserva GROUP BY status` (`Seq Scan on reserva`, `193 buffers`) ou as consultas analíticas agregadas da Issue #10 (Q2, Q4 e Q5, que processam 83%–100% das 12.065 reservas) — o planejador **corretamente mantém `Seq Scan`**, pois varrer >20%–30% da tabela por índice custaria mais caro em leituras aleatórias do que uma leitura sequencial única.

### 6.4. Dependência de estatísticas (`ANALYZE`), predicados parciais e expressões
- **Estatísticas de expressão (`ANALYZE reserva;`):** Índices funcionais como `lower(periodo)` requerem `ANALYZE` para que o PostgreSQL colete histogramas e valores mais comuns da expressão; sem estatísticas atualizadas, o planejador pode subestimar ou superestimar o ganho do índice.
- **Correspondência sintática/lógica:**
  - `idx_reserva_sala_periodo_validas_gist` só é elegível quando o `WHERE` da consulta implica `status <> 'CANCELADA'` (por exemplo, `status <> 'CANCELADA'`, `status = 'CONCLUIDA'` ou `status IN ('ATIVA', 'CONCLUIDA')`).
  - `idx_reserva_usuario_inicio` só elimina o `Sort` quando a ordenação usa a mesma expressão indexada (`lower(periodo)` — exposta como `inicio` em `v_reservas_usuario`). Se a consulta ordenar por `(lower(periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE`, a expressão difere e o `Sort` retorna.

### 6.5. Trade-off de escrita e armazenamento
- O espaço total de índices em `reserva` cresceu de **`312 kB` para `1.632 kB`** (`+936 kB` do GiST parcial e `+384 kB` do B-tree composto, frente a `1.544 kB` do heap).
- Cada `INSERT`, `UPDATE` ou `DELETE` em `reserva` tem um custo adicional de manutenção nos índices (mitigado no GiST parcial porque reservas `CANCELADA` não entram nele, e porque alterações apenas de `finalidade` podem se beneficiar de *HOT updates* quando nenhuma coluna indexada muda). Como o sistema de reservas é predominantemente voltado à leitura (consultas frequentes de agenda e histórico por usuário), o ganho de leitura compensa amplamente o custo em escrita.

---

## 7. Como Reproduzir e Validar via Docker

### Comandos (PowerShell — Windows)

```powershell
# 1. (Opcional) Medir ANTES (caso os índices ainda não tenham sido criados)
Get-Content db/benchmark_indices_explain.sql -Raw -Encoding UTF8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db

# 2. Criar os dois índices adicionais + ANALYZE reserva
Get-Content db/indices_desempenho.sql -Raw -Encoding UTF8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db

# 3. Medir DEPOIS com exatamente os mesmos dados e parâmetros
Get-Content db/benchmark_indices_explain.sql -Raw -Encoding UTF8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db

# 4. Executar asserções automatizadas (valida existência, tipo, não-constraint, uso no plano e equivalência de resultados)
Get-Content db/test_indices_desempenho.sql -Raw -Encoding UTF8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db
```

### Comandos (Bash — Linux/macOS)

```bash
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db/benchmark_indices_explain.sql
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db/indices_desempenho.sql
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db/benchmark_indices_explain.sql
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db/test_indices_desempenho.sql
```

### Resultado da validação automatizada (`db/test_indices_desempenho.sql`)

```text
BEGIN
NOTICE:  OK [Issue #13]: dois índices adicionais validados (GiST parcial + B-tree funcional).
NOTICE:  OK [Consulta 1]: 50 linhas idênticas e uso confirmado de idx_reserva_sala_periodo_validas_gist.
NOTICE:  OK [Consulta 2]: 20 linhas idênticas, uso confirmado de idx_reserva_usuario_inicio e nó Sort eliminado.
DO
ROLLBACK
```

> Também validado em banco isolado contendo simultaneamente `db/curupira_schema.sql`, `db/log_reserva_trigger.sql`, `db/regras_negocio_reserva_triggers.sql` (com `idx_reserva_usuario_ativas`), `db/reserva_functions.sql`, `db/views_reserva.sql`, `db/seed.sql` e `db/indices_desempenho.sql`, além da regressão completa de `db/test_views_reserva.sql` e `db/test_reserva_conflito.sql` sem falhas.
