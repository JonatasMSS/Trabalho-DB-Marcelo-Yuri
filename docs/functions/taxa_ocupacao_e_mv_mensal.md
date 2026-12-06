# Documentação de `taxa_ocupacao(sala, mes)`, Materialized View Mensal e Rotina de `REFRESH` (Issue #9)

**Arquivos relacionados:**
- Definição SQL (funções, materialized view, índices e rotina de refresh): [`db/taxa_ocupacao.sql`](../../db/taxa_ocupacao.sql)
- Script administrativo de atualização agendável/sob demanda: [`db/refresh_mv_ocupacao_mensal.sql`](../../db/refresh_mv_ocupacao_mensal.sql)
- Roteiro de testes automatizados (seed + casos-limite): [`db/test_taxa_ocupacao.sql`](../../db/test_taxa_ocupacao.sql)
- Schema principal: [`db/curupira_schema.sql`](../../db/curupira_schema.sql)
- Seed reproduzível e amostras de ocupação: [`docs/dados/seed_e_amostras.md`](../dados/seed_e_amostras.md)

---

## 1. Visão Geral

Este módulo implementa a camada de cálculo e consolidação mensal da **taxa de ocupação por sala** do sistema **Curupira**, composta por:

1. **`taxa_ocupacao(p_sala_id INT, p_mes DATE)`** — função SQL/PLpgSQL que calcula em tempo real o percentual de ocupação mensal de uma sala específica.
2. **`mv_ocupacao_mensal`** — *Materialized View* mensal com o consolidado de todas as salas por mês, otimizada com índices para consultas analíticas e rankings sem reprocessar toda a tabela `reserva`.
3. **`fn_atualizar_mv_ocupacao_mensal(p_concorrente BOOLEAN DEFAULT TRUE)`** e [`db/refresh_mv_ocupacao_mensal.sql`](../../db/refresh_mv_ocupacao_mensal.sql) — rotina administrativa exclusiva de owner/admin para atualizar a materialized view (com suporte a `REFRESH MATERIALIZED VIEW CONCURRENTLY`).

---

## 2. Fórmula, Período e Fuso Horário

### 2.1. Convenção de Período e Fuso Horário

O PostgreSQL armazena `reserva.periodo` (`TSTZRANGE`) internamente em **UTC**. Para evitar deslocamentos de dia ou virada de mês quando a sessão estiver em UTC (padrão de containers Docker), todas as janelas mensais são fixadas no fuso institucional **`America/Sao_Paulo`**:

- **Normalização do mês (`p_mes`):** qualquer `DATE` informado (ex.: `'2026-11-01'` ou `'2026-11-19'`) é normalizado para o 1º dia do mês via `date_trunc('month', p_mes::TIMESTAMP)::DATE`.
- **Janela mensal (`fn_janela_mes_local(p_mes)`):** intervalo semiaberto `TSTZRANGE` `[inicio, fim)` cobrindo exatamente o mês civil no fuso local:
  ```sql
  tstzrange(
      (inicio_mes::TIMESTAMP AT TIME ZONE 'America/Sao_Paulo'),
      (((inicio_mes + INTERVAL '1 month')::DATE)::TIMESTAMP AT TIME ZONE 'America/Sao_Paulo'),
      '[)'
  )
  ```
- **Recorte na virada de mês:** reservas que interceptam o mês (`r.periodo && janela_mes`) têm sua duração calculada sobre a **interseção exata** `r.periodo * janela_mes`.
  - Uma reserva das `22:00-03` às `23:30-03` do último dia do mês (`01:00+00`–`02:30+00` do dia 1º em UTC) é contabilizada **100% no mês local correto**, mesmo sob `SET TIME ZONE 'UTC'`.
  - Uma reserva que cruza a meia-noite local (ex.: `31/03 23:00-03` até `01/04 01:00-03`) credita exatamente `1,00 h` ao mês de março e `1,00 h` ao mês de abril, sem dupla contagem.

### 2.2. Fórmula da Taxa de Ocupação

$$\text{taxa\_ocupacao}(s, m) = \text{ROUND}\!\left(\frac{\text{horas\_ocupadas}(s, m)}{\text{horas\_disponiveis}(m)} \times 100,\; 2\right)$$

| Componente | Definição | Regra de Negócio |
| :--- | :--- | :--- |
| **Numerador (`horas_ocupadas`)** | $\sum \frac{\text{EXTRACT(EPOCH FROM } \text{upper}(r.\text{periodo} * J_m) - \text{lower}(r.\text{periodo} * J_m))}{3600}$ | Soma apenas reservas da sala `s` com **`status IN ('ATIVA', 'CONCLUIDA')`** (`status <> 'CANCELADA'`). Reservas **`CANCELADA`** não entram na ocupação. |
| **Denominador (`horas_disponiveis`)** | $12 \times \left|\{ d \in [m,\; m+1\text{ mês}) \mid \text{ISODOW}(d) \le 6 \}\right|$ | Grade operacional institucional definida no modelo/seed: **12 horas disponíveis por dia útil/letivo (segunda a sábado)**, correspondendo aos 3 macro-blocos de 4h (`08:00–12:00`, `13:00–17:00`, `17:00–21:00`). |
| **Escala e retorno** | `NUMERIC` arredondado a 2 casas decimais (`0.00` a `100.00`) | Representa o percentual (`%`). Mês sem reservas ou apenas com reservas canceladas retorna **`0.00`** (nunca `NULL`). |

Exemplos do denominador (`fn_horas_disponiveis_mes`):
- **Novembro/2026 (`2026-11`):** 30 dias − 5 domingos = 25 dias seg–sáb × 12h = **`300.00` horas**.
- **Dezembro/2026 (`2026-12`):** 31 dias − 4 domingos = 27 dias seg–sáb × 12h = **`324.00` horas**.
- **Fevereiro/2026 (`2026-02`):** 28 dias − 4 domingos = 24 dias seg–sáb × 12h = **`288.00` horas**.

### 2.3. Garantia de Coerência entre `taxa_ocupacao` e `mv_ocupacao_mensal`

Tanto `taxa_ocupacao(p_sala_id, p_mes)` quanto `mv_ocupacao_mensal` compartilham exatamente:
1. As funções auxiliares `fn_janela_mes_local(DATE)` e `fn_horas_disponiveis_mes(DATE)` (fonte única de verdade).
2. O filtro `status <> 'CANCELADA'` e o recorte via operador de interseção `r.periodo * janela_mes`.
3. O cálculo percentual sobre `horas_ocupadas_exatas` **sem arredondamento intermediário**, eliminando desvios de `0,01%` em durações fracionárias (como 20 ou 40 minutos).

Como resultado, após cada execução da rotina de `REFRESH`, para **100% das linhas** de `mv_ocupacao_mensal`:

```sql
mv_ocupacao_mensal.taxa_ocupacao_pct = taxa_ocupacao(mv_ocupacao_mensal.sala_id, mv_ocupacao_mensal.mes_referencia)
```

---

## 3. Contrato dos Objetos SQL

### 3.1. Função `taxa_ocupacao(p_sala_id INT, p_mes DATE)`

- **Retorno:** escalar `NUMERIC` (percentual com 2 casas decimais, compatível com `SELECT taxa_ocupacao(1, DATE '2026-11-01')` e `SELECT * FROM taxa_ocupacao(%s::int, %s::date)` usado pela CLI/Web).
- **Salas inativas:** aceitas para consulta histórica (`sala.ativa = FALSE` não impede apuração de meses passados).
- **Validações e `SQLSTATE`:**

| Cenário | `SQLSTATE` | Condição PostgreSQL |
| :--- | :--- | :--- |
| `p_sala_id` nulo ou `<= 0` | `22023` | `invalid_parameter_value` |
| `p_mes` nulo ou `±infinity` | `22023` | `invalid_parameter_value` |
| `p_sala_id` não cadastrado em `sala` | `P0002` | `no_data_found` |

### 3.2. Materialized View `mv_ocupacao_mensal`

A view materializa a grade completa **todas as salas × todos os meses contíguos** entre o menor e o maior mês presentes em `reserva`, pré-agregando `reserva` por `(mes_referencia, sala_id)` antes do `LEFT JOIN` para manter o refresh rápido (~90 ms sobre 12.065 reservas). Dessa forma, salas sem reservas em determinado mês (ex.: `AUD-02` em `2026-11`) e meses apenas com cancelamentos aparecem explicitamente com `0.00%`.

| Coluna | Tipo | Descrição |
| :--- | :--- | :--- |
| `mes_referencia` | `DATE` | Primeiro dia do mês calendário (`YYYY-MM-01`). |
| `mes_label` | `TEXT` | Rótulo formatado `'YYYY-MM'`. |
| `sala_id` | `INT` | Identificador da sala (`sala.id`). |
| `sala_codigo` | `VARCHAR(20)` | Código único da sala (ex.: `LAB-101`). |
| `sala_nome` | `VARCHAR(100)` | Nome descritivo da sala. |
| `bloco` | `VARCHAR(50)` | Bloco/prédio da sala. |
| `tipo_sala` | `VARCHAR(60)` | Categoria (`tipo_sala.nome`). |
| `capacidade` | `INT` | Capacidade física da sala. |
| `sala_ativa` | `BOOLEAN` | Status cadastral atual da sala (`sala.ativa`). |
| `qtd_reservas_validas` | `BIGINT` | Quantidade de reservas `'ATIVA'` + `'CONCLUIDA'` no mês. |
| `qtd_reservas_ativas` | `BIGINT` | Quantidade de reservas `'ATIVA'` no mês. |
| `qtd_reservas_concluidas` | `BIGINT` | Quantidade de reservas `'CONCLUIDA'` no mês. |
| `qtd_reservas_canceladas` | `BIGINT` | Quantidade de reservas `'CANCELADA'` (informativo; não entra na taxa). |
| `horas_ocupadas` | `NUMERIC` | Soma das horas válidas recortadas ao mês (`ROUND(..., 2)`). |
| `horas_disponiveis` | `NUMERIC` | Denominador operacional do mês (`12h × dias seg-sáb`, `ROUND(..., 2)`). |
| `taxa_ocupacao_pct` | `NUMERIC` | Taxa percentual (`0.00`..`100.00`), idêntica a `taxa_ocupacao(sala_id, mes_referencia)`. |

**Índices da Materialized View:**
- `ux_mv_ocupacao_mensal_sala_mes` (`UNIQUE` em `(sala_id, mes_referencia)`) — requisito obrigatório do PostgreSQL para `REFRESH MATERIALIZED VIEW CONCURRENTLY` e consultas pontuais.
- `idx_mv_ocupacao_mensal_mes_taxa` (`BTREE` em `(mes_referencia, taxa_ocupacao_pct DESC)`) — acelera rankings mensais e filtros por mês.

---

## 4. Rotina Administrativa de `REFRESH` e Segurança

A materialized view armazena um snapshot físico em disco: novas reservas ou cancelamentos aparecem imediatamente em `taxa_ocupacao(...)`, mas só passam a constar em `mv_ocupacao_mensal` após o `REFRESH`.

### 4.1. Função `fn_atualizar_mv_ocupacao_mensal(p_concorrente BOOLEAN DEFAULT TRUE)`

- Executa `REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_ocupacao_mensal` por padrão (não bloqueia leituras `SELECT` concorrentes da aplicação).
- Faz fallback automático para refresh `FULL` caso a MV ainda não tenha sido populada (`ispopulated = FALSE`) ou quando chamada com `p_concorrente => FALSE`.
- Retorna telemetria da execução (`materialized_view`, `modo`, `total_linhas`, `duracao_ms`, `atualizado_em`) e registra `RAISE NOTICE`.

### 4.2. Modelo de Privilégios (Integração com `app_reservas` — Issue #11)

- `fn_atualizar_mv_ocupacao_mensal` é definida como **`SECURITY INVOKER`** e tem `EXECUTE` revogado de `PUBLIC` já em [`db/taxa_ocupacao.sql`](../../db/taxa_ocupacao.sql).
- Ao aplicar `db/role_app_reservas.sql`:
  - `app_reservas` recebe **`EXECUTE`** apenas em `taxa_ocupacao(INT, DATE)` (promovida para `SECURITY DEFINER` com `SET search_path = pg_catalog, public, pg_temp`) e **`SELECT`** em `mv_ocupacao_mensal`.
  - `app_reservas` **não** possui permissão para executar `fn_atualizar_mv_ocupacao_mensal`, `fn_horas_disponiveis_mes`, `fn_janela_mes_local` nem `REFRESH MATERIALIZED VIEW mv_ocupacao_mensal` (`SQLSTATE 42501`).

> **Importante:** sempre que [`db/taxa_ocupacao.sql`](../../db/taxa_ocupacao.sql) for reaplicado (recriando `mv_ocupacao_mensal` ou substituindo `taxa_ocupacao`), reexecute `db/role_app_reservas.sql` para restaurar `SECURITY DEFINER` e os `GRANT`s mínimos da role `app_reservas`.

---

## 5. Exemplos de Uso e Execução via Docker

### 5.1. Consultas SQL

```sql
-- 1. Taxa de ocupação em tempo real de uma sala em um mês (aceita qualquer dia do mês)
SELECT taxa_ocupacao(9, DATE '2026-11-01') AS taxa_lab_101_nov;

-- 2. Ranking mensal pré-calculado na materialized view
SELECT
    mes_label,
    sala_codigo,
    tipo_sala,
    qtd_reservas_validas,
    qtd_reservas_canceladas,
    horas_ocupadas,
    horas_disponiveis,
    taxa_ocupacao_pct
FROM mv_ocupacao_mensal
WHERE mes_referencia = DATE '2026-11-01'
ORDER BY taxa_ocupacao_pct DESC, sala_codigo ASC;

-- 3. Atualização administrativa (somente role owner/admin, ex.: postgres)
SELECT * FROM fn_atualizar_mv_ocupacao_mensal(p_concorrente => TRUE);
```

### 5.2. Comandos via Docker (PowerShell — Windows)

```powershell
# 1. Instalar funções, materialized view, índices e rotina administrativa de REFRESH
Get-Content db/taxa_ocupacao.sql -Raw -Encoding UTF8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db

# 2. Executar o script administrativo de REFRESH (pode ser agendado via cron / Task Scheduler)
Get-Content db/refresh_mv_ocupacao_mensal.sql -Raw -Encoding UTF8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db

# 3. Executar a suíte completa de testes (seed + casos-limite em ROLLBACK)
Get-Content db/test_taxa_ocupacao.sql -Raw -Encoding UTF8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db
```

### 5.3. Comandos via Docker (Bash — Linux/macOS)

```bash
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db/taxa_ocupacao.sql
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db/refresh_mv_ocupacao_mensal.sql
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db/test_taxa_ocupacao.sql
```

---

## 6. Validações e Evidências Executadas

A suíte [`db/test_taxa_ocupacao.sql`](../../db/test_taxa_ocupacao.sql) foi executada sobre `trabalho_db` (`postgres:16-alpine`) contendo o seed completo de **12.065 reservas** (24 salas, 13 meses), validando:

1. **Coerência 100% sobre o seed:** `312` linhas em `mv_ocupacao_mensal` (`24 salas × 13 meses`) com **0 divergências** em relação a `taxa_ocupacao(sala_id, mes_referencia)`.
   - `LAB-101` em `2026-11`: `50` válidas, `11` canceladas, `93.00 h / 300.00 h` = **`31.00%`** (função e MV idênticas).
   - `AUD-02` em `2026-11` (caso-limite mês vazio no seed): `0` válidas, `0.00 h / 300.00 h` = **`0.00%`** (presente na MV e na função).
2. **Desempenho:**
   - `REFRESH MATERIALIZED VIEW CONCURRENTLY` via `fn_atualizar_mv_ocupacao_mensal(TRUE)`: **~91 ms** sobre 12.065 reservas.
   - Leitura mensal de todas as salas via `mv_ocupacao_mensal` (usando `idx_mv_ocupacao_mensal_mes_taxa`): **~0,10 ms**.
3. **Casos-limite em transação isolada (`BEGIN ... ROLLBACK`):**
   - Mês vazio (dentro e fora do horizonte de `reserva`, e com data no meio do mês) retornando `0.00%`.
   - Reservas canceladas descartadas do cálculo (incluindo sala contendo exclusivamente cancelamentos = `0.00%`).
   - Múltiplas salas simultâneas (ativas e inativa com histórico concluído).
   - Fuso `America/Sao_Paulo` sob `SET LOCAL TIME ZONE 'UTC'` e recorte exato na virada de mês (`23:00-03` às `01:00-03`).
   - Ciclo completo de `REFRESH` (divergência esperada entre função em tempo real e snapshot da MV antes do refresh; sincronização exata após `CONCURRENTLY` e `FULL`).
   - Tratamento de entradas inválidas (`22023`) e sala inexistente (`P0002`).
