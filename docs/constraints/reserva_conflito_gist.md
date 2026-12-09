# Prevenção de Conflito de Reservas (`EXCLUDE USING gist`)

**Arquivos relacionados:**
- Schema principal e constraints: [`db/curupira_schema.sql`](../../db/curupira_schema.sql)
- Roteiro de testes automatizados: [`tests/test_reserva_conflito.sql`](../../tests/test_reserva_conflito.sql)

---

## 1. Objetivo

Garantir **diretamente no PostgreSQL** que duas reservas ativas nunca se sobreponham na mesma sala, independentemente de qual cliente ou sessão concorrente faça o `INSERT` ou `UPDATE`.

---

## 2. Como Funciona no Banco

### 2.1. Extensão `btree_gist`
```sql
CREATE EXTENSION IF NOT EXISTS btree_gist;
```
O índice **GiST** suporta nativamente operadores de intervalo (`tstzrange` com `&&`), mas não suporta igualdade (`=`) para tipos escalares como `INT` (`sala_id`). A extensão `btree_gist` adiciona suporte a tipos escalares dentro do GiST, permitindo combinar `sala_id` e `periodo` na mesma constraint.

### 2.2. Constraint `ex_reserva_sem_conflito`
```sql
CONSTRAINT ex_reserva_sem_conflito
    EXCLUDE USING gist (
        sala_id WITH =,
        periodo WITH &&
    ) WHERE (status = 'ATIVA')
```
* **`sala_id WITH =`:** avalia conflito apenas entre reservas da mesma sala.
* **`periodo WITH &&`:** detecta qualquer sobreposição (interseção não vazia) entre dois intervalos `tstzrange`.
* **`WHERE (status = 'ATIVA')`:** índice/exclusão parcial — apenas reservas ativas bloqueiam a sala. Reservas `'CANCELADA'` ou `'CONCLUIDA'` permanecem no histórico sem impedir novos agendamentos no mesmo horário.
* **Proteção em `UPDATE` e concorrência:** além de `INSERT`, impede mover uma reserva ativa para um horário ocupado ou reativar uma reserva cancelada em conflito. Em transações simultâneas, o índice GiST serializa o conflito atomicamente.

### 2.3. Validação do Período (`ck_reserva_periodo_valido`)
```sql
CONSTRAINT ck_reserva_periodo_valido
    CHECK (
        NOT isempty(periodo)
        AND NOT lower_inf(periodo)
        AND NOT upper_inf(periodo)
        AND isfinite(lower(periodo))
        AND isfinite(upper(periodo))
        AND lower_inc(periodo)
        AND NOT upper_inc(periodo)
        AND lower(periodo) < upper(periodo)
    )
```
* **`NOT isempty(periodo)` e `lower(periodo) < upper(periodo)`:** impede intervalos vazios ou com duração nula/invertida.
* **`NOT lower_inf(periodo)`, `NOT upper_inf(periodo)`, `isfinite(lower(periodo))` e `isfinite(upper(periodo))`:** impede limites abertos (`NULL`) e timestamps literais `±infinity`, que de outra forma passariam no `CHECK` porque comparações com `NULL` retornam `UNKNOWN` e `lower_inf` só detecta limites abertos do range.
* **`lower_inc(periodo) AND NOT upper_inc(periodo)`:** padroniza o intervalo como semiaberto **`[início, fim)`**. Como `tstzrange` é um tipo contínuo (sem normalização automática de bordas), exigir `[)` garante que horários adjacentes (`[14:00, 16:00)` e `[16:00, 18:00)`) nunca compartilhem o instante de fronteira (`16:00`).

---

## 3. Cenários e Erros Esperados

| Cenário | Resultado | Código SQLSTATE / Constraint |
| :--- | :--- | :--- |
| Sobreposição na mesma sala (`INSERT` ou `UPDATE` ativo) | Bloqueado | `23P01` (`exclusion_violation`) / `ex_reserva_sem_conflito` |
| Reativar reserva cancelada em horário já ocupado | Bloqueado | `23P01` (`exclusion_violation`) / `ex_reserva_sem_conflito` |
| Horários adjacentes na mesma sala (`[14:00, 16:00)` e `[16:00, 18:00)`) | Permitido | — |
| Mesmo horário em salas diferentes | Permitido | — |
| Cancelar reserva e criar nova no mesmo horário | Permitido | — |
| Período vazio, sem limite (`NULL`/`infinity`) ou fechado `[]` | Bloqueado | `23514` (`check_violation`) / `ck_reserva_periodo_valido` |
| Início maior que fim | Bloqueado | `22000` (`data_exception`) |

> Os códigos `23P01` e `23514` (junto do nome da constraint) permitem que functions como `criar_reserva(...)` capturem o erro e retornem mensagens amigáveis via `RAISE EXCEPTION`.

---

## 4. Como Executar os Testes

O roteiro [`tests/test_reserva_conflito.sql`](../../tests/test_reserva_conflito.sql) roda em uma transação com `ROLLBACK` ao final (não altera os dados do banco).

**Windows (`cmd /c` no PowerShell ou Prompt — preserva UTF-8):**
```powershell
cmd /c "docker compose exec -T db psql -U postgres -d trabalho_db -v ON_ERROR_STOP=1 < tests\test_reserva_conflito.sql"
```

**Bash:**
```bash
docker compose exec -T db psql -U postgres -d trabalho_db -v ON_ERROR_STOP=1 < tests/test_reserva_conflito.sql
```
