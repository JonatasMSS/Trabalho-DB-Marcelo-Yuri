# Documentação das Funções de Reserva (`criar_reserva` e `cancelar_reserva`)

**Arquivos relacionados:**
- Definição das funções PL/pgSQL: [`db/reserva_functions.sql`](../../db/reserva_functions.sql)
- Roteiro de testes e validação de atomicidade: [`tests/test_reserva_functions.sql`](../../tests/test_reserva_functions.sql)
- Schema principal e constraint de conflito (`ex_reserva_sem_conflito`): [`db/curupira_schema.sql`](../../db/curupira_schema.sql)
- Trigger de auditoria em `log_reserva`: [`db/log_reserva_trigger.sql`](../../db/log_reserva_trigger.sql) e [`docs/triggers/log_reserva_trigger.md`](../triggers/log_reserva_trigger.md)

---

## 1. Visão Geral

As funções **`criar_reserva(...)`** e **`cancelar_reserva(...)`** compõem a interface transacional da camada de dados (Frente A — núcleo PostgreSQL) para criação e cancelamento lógico de agendamentos na tabela **`reserva`**.

Elas foram projetadas para:
- **Consolidar validações e mensagens legíveis no SGBD:** entradas inválidas, referências inexistentes, regras de elegibilidade/capacidade e estados inválidos de cancelamento disparam `RAISE EXCEPTION` com mensagens claras em português, `ERRCODE` (`SQLSTATE`) padronizado e `HINT` orientativo para a camada cliente (Frente B).
- **Garantir conflito de horário exclusivamente via constraint:** `criar_reserva(...)` **não** faz `SELECT` prévio para verificar disponibilidade; a inserção atômica confia na constraint `ex_reserva_sem_conflito` (`EXCLUDE USING gist`) do PostgreSQL, eliminando condições de corrida (*TOCTOU*).
- **Assegurar atomicidade sem persistência parcial:** tanto a criação/cancelamento em `reserva` quanto o registro automático na tabela de auditoria `log_reserva` (via trigger `trg_auditar_reserva`) executam na mesma transação. Qualquer falha desfaz tudo integralmente.

---

## 2. Contrato de Assinaturas (Acordo Frente A ↔ Frente B)

### 2.1. `criar_reserva`

São disponibilizadas duas assinaturas sem ambiguidade (6 e 5 parâmetros), ambas retornando a linha recém-inserida do tipo composto **`reserva`**:

| Assinatura | Parâmetros | Retorno | Uso recomendado |
| :--- | :--- | :--- | :--- |
| **Principal (6 args)** | `(p_usuario_id INT, p_sala_id INT, p_inicio TIMESTAMPTZ, p_fim TIMESTAMPTZ, p_qtd_participantes INT, p_finalidade TEXT)` | `reserva` | Clientes Python (`psycopg`), que enviam `datetime` com fuso diretamente sem precisar montar `Range`. |
| **Sobrecarga `TSTZRANGE` (5 args)** | `(p_usuario_id INT, p_sala_id INT, p_periodo TSTZRANGE, p_qtd_participantes INT, p_finalidade TEXT)` | `reserva` | Chamadas SQL que já manipulam intervalos `tstzrange` (`[inicio, fim)`). Delega para a assinatura principal após validar o range. |

> **Convenção de intervalo:** A função principal constrói `tstzrange(p_inicio, p_fim, '[)')` (fechado no início, aberto no fim). Isso permite reservas consecutivas adjacentes na mesma sala (ex.: `14:00–16:00` e `16:00–18:00`) sem gerar falso conflito na borda. A sobrecarga `TSTZRANGE` extrai `lower(p_periodo)` e `upper(p_periodo)`, normalizando qualquer intervalo informado (como `[]` ou `()`) para o padrão `[)`.

**Exemplo de chamada SQL:**
```sql
SELECT *
FROM criar_reserva(
    p_usuario_id        => 1,
    p_sala_id           => 3,
    p_inicio            => '2026-12-20 14:00:00-03'::timestamptz,
    p_fim               => '2026-12-20 16:00:00-03'::timestamptz,
    p_qtd_participantes => 15,
    p_finalidade        => 'Seminário de Banco de Dados'
);
```

### 2.2. `cancelar_reserva`

```sql
cancelar_reserva(
    p_reserva_id INT,
    p_usuario_id INT DEFAULT NULL
) RETURNS reserva
```

| Parâmetro | Tipo | Obrigatório | Comportamento |
| :--- | :--- | :--- | :--- |
| `p_reserva_id` | `INT` | Sim | Identificador da reserva a cancelar. |
| `p_usuario_id` | `INT` | Não (`NULL`) | Quando omitido (`NULL`), cancela diretamente pelo `p_reserva_id`. Quando informado, exige que o usuário exista, esteja ativo (`ativo = TRUE`) e seja o titular (`reserva.usuario_id = p_usuario_id`) ou possua perfil `'ADMIN'`. |

**Exemplos de chamada SQL:**
```sql
-- Cancelamento direto por ID
SELECT * FROM cancelar_reserva(10);

-- Cancelamento validando solicitante (titular ou ADMIN)
SELECT * FROM cancelar_reserva(p_reserva_id => 10, p_usuario_id => 1);
```

---

## 3. Catálogo de Erros (`RAISE EXCEPTION` e `SQLSTATE`)

Todas as falhas utilizam `RAISE EXCEPTION` com mensagens legíveis e `SQLSTATE` determinístico, permitindo que a aplicação Python (Frente B) traduza facilmente os erros do banco para respostas HTTP/CLI:

| Função | Cenário de Erro | `SQLSTATE` | Condição PostgreSQL | `CONSTRAINT` / Detalhe |
| :--- | :--- | :--- | :--- | :--- |
| `criar_reserva` | Parâmetros nulos, IDs `<= 0`, `inicio >= fim`, limites infinitos, `qtd_participantes <= 0`, `finalidade` vazia ou `> 200` chars, `TSTZRANGE` vazio/infinito | `22023` | `invalid_parameter_value` | Mensagem indica exatamente qual parâmetro falhou. |
| `criar_reserva` | `usuario_id` ou `sala_id` não existe | `23503` | `foreign_key_violation` | `fk_reserva_usuario` ou `fk_reserva_sala`. |
| `criar_reserva` | Usuário inativo (`ativo = FALSE`), sala inativa (`ativa = FALSE`) ou `qtd_participantes > sala.capacidade` | `23514` | `check_violation` | Mensagem informa nome/código e limite da sala. |
| `criar_reserva` | **Conflito de horário na mesma sala com outra reserva `ATIVA`** | **`23P01`** | **`exclusion_violation`** | **`ex_reserva_sem_conflito`** (capturada após `INSERT` atômico e relançada com mensagem legível). |
| `criar_reserva` | Regras adicionais de trigger (duração máxima do `tipo_sala` ou limite de 3 ativas futuras por usuário, quando `regras_negocio_reserva_triggers.sql` estiver instalado) | `P0001` | `raise_exception` | Mensagem original da trigger propagada sem alteração. |
| `cancelar_reserva` | `reserva_id` ou `usuario_id` nulo / `<= 0` | `22023` | `invalid_parameter_value` | — |
| `cancelar_reserva` | Reserva inexistente (`id` não encontrado) | **`P0002`** | **`no_data_found`** | `"Reserva não encontrada: não existe reserva cadastrada com id=..."` |
| `cancelar_reserva` | `p_usuario_id` informado não existe | `23503` | `foreign_key_violation` | `fk_reserva_usuario` |
| `cancelar_reserva` | `p_usuario_id` informado está inativo (`ativo = FALSE`, inclusive `'ADMIN'`) | `23514` | `check_violation` | `"Regra de elegibilidade violada: o usuário ... está inativo e não pode cancelar reservas."` |
| `cancelar_reserva` | Solicitante não é o titular nem `'ADMIN'` | `42501` | `insufficient_privilege` | — |
| `cancelar_reserva` | **Reserva já `CANCELADA` ou já `CONCLUIDA`** | **`55000`** | **`object_not_in_prerequisite_state`** | `"Cancelamento inválido: a reserva id=... já está com status CANCELADA..."` |

---

## 4. Fluxo Interno e Decisões Arquiteturais

### 4.1. Fluxo de `criar_reserva` e Garantia de Conflito pela Constraint

```mermaid
flowchart TD
    A["Chamada criar_reserva(...)"] --> B["1. Validação de entradas<br/>IDs > 0, início < fim finitos,<br/>qtd > 0, finalidade 1..200 chars"]
    B -->|Inválido| E1["RAISE EXCEPTION (22023)"]
    B -->|OK| C["2. Consulta usuário e sala<br/>Existem? ativo/ativa = TRUE?<br/>qtd_participantes <= capacidade?"]
    C -->|Inexistente| E2["RAISE EXCEPTION (23503)"]
    C -->|Inativo / Capacidade| E3["RAISE EXCEPTION (23514)"]
    C -->|OK| D["3. Subtransação: INSERT INTO reserva<br/>(status = 'ATIVA', periodo = [inicio, fim))"]
    D -->|Triggers BEFORE INSERT| T["Regras de negócio<br/>(se instaladas) -> P0001 se violar"]
    D -->|Constraint ex_reserva_sem_conflito| E4["exclusion_violation (23P01)<br/>Relança RAISE EXCEPTION legível"]
    D -->|Sucesso| F["Trigger AFTER INSERT: trg_auditar_reserva<br/>grava CRIACAO em log_reserva"]
    F --> G["Retorna registro completo de reserva"]
```

**Por que não verificar conflito com `SELECT` antes do `INSERT`?**
1. Em concorrência (`READ COMMITTED`), duas sessões simultâneas poderiam executar `SELECT ... WHERE sala_id = 3 AND periodo && ...`, ambas encontrarem zero conflitos e tentarem inserir ao mesmo tempo.
2. Delegar a exclusividade mútua à constraint **`ex_reserva_sem_conflito`** (`EXCLUDE USING gist (sala_id WITH =, periodo WITH &&) WHERE (status = 'ATIVA')`) faz o próprio índice GiST do PostgreSQL arbitrar a concorrência de forma atômica.
3. Mesmo que a constraint falhe, o bloco `BEGIN ... INSERT ... EXCEPTION WHEN exclusion_violation` usa uma **subtransação** interna do PL/pgSQL: o `INSERT` abortado é desfeito antes do disparo da trigger `AFTER INSERT` (`trg_auditar_reserva`), e a função relança `RAISE EXCEPTION` mantendo `SQLSTATE = '23P01'` e `CONSTRAINT = 'ex_reserva_sem_conflito'`.

### 4.2. Fluxo de `cancelar_reserva`

```mermaid
flowchart TD
    A["Chamada cancelar_reserva(p_reserva_id, p_usuario_id)"] --> B["1. Valida parâmetros<br/>reserva_id > 0 e usuario_id > 0 (se informado)"]
    B -->|Inválido| E1["RAISE EXCEPTION (22023)"]
    B -->|OK| C["2. SELECT * FROM reserva WHERE id = p_reserva_id FOR UPDATE"]
    C -->|NOT FOUND| E2["RAISE EXCEPTION (P0002)<br/>Reserva não encontrada"]
    C -->|Encontrada| D{"p_usuario_id informado?"}
    D -->|Sim| D1["Verifica existência, ativo = TRUE<br/>e se é titular ou ADMIN"]
    D1 -->|Inativo / Sem permissão| E3["RAISE EXCEPTION (23514 / 42501)"]
    D1 -->|OK| F{"status atual?"}
    D -->|Não| F
    F -->|CANCELADA| E4["RAISE EXCEPTION (55000)<br/>Reserva já está CANCELADA"]
    F -->|CONCLUIDA| E5["RAISE EXCEPTION (55000)<br/>Reserva CONCLUIDA não pode ser cancelada"]
    F -->|ATIVA| G["UPDATE reserva SET status = 'CANCELADA',<br/>atualizado_em = clock_timestamp()"]
    G --> H["Trigger AFTER UPDATE: trg_auditar_reserva<br/>grava CANCELAMENTO em log_reserva"]
    H --> I["Retorna registro atualizado de reserva"]
```

- **Uso de `SELECT ... FOR UPDATE`:** serializa tentativas simultâneas de cancelar a mesma reserva. Se duas sessões chamarem `cancelar_reserva(10)` ao mesmo tempo, a primeira conclui a alteração para `'CANCELADA'` e a segunda, ao obter o lock após o `COMMIT` da primeira, lê `status = 'CANCELADA'` e falha com a mensagem clara de reserva já cancelada (sem gerar segundo evento `'CANCELAMENTO'` em `log_reserva`).
- **Liberação automática da agenda:** como `ex_reserva_sem_conflito` possui predicado parcial `WHERE (status = 'ATIVA')`, assim que o cancelamento é confirmado o mesmo horário volta a aceitar novas reservas.

---

## 5. Integração com Auditoria (`log_reserva`) e Regras de Negócio

1. **Auditoria (#4):**
   - `criar_reserva(...)` dispara `trg_auditar_reserva` (`AFTER INSERT`), gravando em `log_reserva` `operacao = 'INSERT'`, `status_anterior = NULL`, `status_novo = 'ATIVA'` e `dados_snapshot ->> 'evento' = 'CRIACAO'`.
   - `cancelar_reserva(...)` dispara `trg_auditar_reserva` (`AFTER UPDATE`), gravando em `log_reserva` `operacao = 'UPDATE'`, `status_anterior = 'ATIVA'`, `status_novo = 'CANCELADA'` e `dados_snapshot ->> 'evento' = 'CANCELAMENTO'`.
   - Em qualquer falha de validação, regra de negócio ou conflito `23P01`, **nenhum registro é inserido em `log_reserva`**.
2. **Regras de negócio (#5):**
   - Caso as triggers de [`regras_negocio_reserva_triggers.sql`](../../db/regras_negocio_reserva_triggers.sql) estejam instaladas, elas executam no `BEFORE INSERT`/`BEFORE UPDATE` disparado pelas funções, preservando a checagem de duração máxima (`tipo_sala.duracao_maxima_horas`) e limite de 3 reservas ativas futuras por usuário — e ignorando cancelamentos (`NEW.status <> 'ATIVA'`).

---

## 6. Transação Implícita da Função/Chamada vs. Transação Explícita no Cliente

No PostgreSQL, **funções (`CREATE FUNCTION`) sempre executam dentro da transação do chamador** — não podem executar `COMMIT` ou `ROLLBACK` próprios. Existem dois modos de uso pelo cliente:

### 6.1. Transação Implícita (chamada isolada em modo `autocommit`)

Quando o cliente executa **uma única instrução** fora de um bloco `BEGIN ... COMMIT` (por exemplo, no `psql` direto ou em `psycopg` com `autocommit=True`):

```sql
SELECT * FROM criar_reserva(1, 3, '2026-12-20 14:00-03', '2026-12-20 16:00-03', 10, 'Aula');
```

O PostgreSQL envolve automaticamente essa chamada em uma **transação implícita**:
- **Se concluir sem erros:** o `INSERT` em `reserva` e o `INSERT` de auditoria em `log_reserva` (trigger `AFTER INSERT`) são confirmados juntos (`COMMIT` implícito).
- **Se ocorrer qualquer `RAISE EXCEPTION` ou violação de constraint (`ex_reserva_sem_conflito`):** o PostgreSQL executa **`ROLLBACK` implícito** de toda a instrução. Nada permanece gravado em `reserva` nem em `log_reserva`.

> **Atenção sobre `BEGIN ... EXCEPTION` interno:** o bloco `BEGIN ... EXCEPTION WHEN exclusion_violation` dentro de `criar_reserva` cria apenas uma **subtransação** (*savepoint* interno) para traduzir o erro `23P01` em mensagem legível; ao relançar `RAISE EXCEPTION`, a transação do chamador continua sendo abortada normalmente.

### 6.2. Transação Explícita no Cliente (`BEGIN ... COMMIT / ROLLBACK`)

Quando o cliente precisa executar **múltiplas operações de forma atômica** (por exemplo, cancelar uma reserva antiga e criar uma nova, ou criar duas reservas interdependentes), ele deve abrir uma **transação explícita**:

#### Exemplo em SQL (`psql`)
```sql
BEGIN;
    SELECT * FROM cancelar_reserva(10, 1);
    SELECT * FROM criar_reserva(1, 3, '2026-12-20 16:00-03', '2026-12-20 18:00-03', 10, 'Reagendamento');
COMMIT;
-- Se a 2ª chamada falhar (ex.: conflito 23P01), o cliente executa ROLLBACK
-- e o cancelamento da reserva 10 (bem como seu log em log_reserva) também é desfeito.
```

#### Exemplo em Python (`psycopg` 3.x — `requirements.txt`)
No `psycopg` (versão `3.2.3`), `psycopg.connect(DATABASE_URL)` inicia com **`autocommit=False`** por padrão: a transação permanece aberta até `conn.commit()` ou `conn.rollback()` (ou encerramento do bloco `with conn.transaction():`).

```python
import os
import psycopg
from psycopg.errors import ExclusionViolation, RaiseException

DATABASE_URL = os.environ["DATABASE_URL"]

# Exemplo A: Transação explícita composta (tudo-ou-nada)
with psycopg.connect(DATABASE_URL) as conn:
    with conn.transaction():
        # Se criar_reserva falhar, cancelar_reserva e seu log sofrem ROLLBACK automático
        cancelada = conn.execute(
            "SELECT * FROM cancelar_reserva(%s, %s)",
            (10, 1),
        ).fetchone()
        nova = conn.execute(
            "SELECT * FROM criar_reserva(%s, %s, %s, %s, %s, %s)",
            (1, 3, "2026-12-20 16:00-03", "2026-12-20 18:00-03", 10, "Reagendamento"),
        ).fetchone()

# Exemplo B: Chamada unitária com autocommit=True (transação implícita no PostgreSQL)
with psycopg.connect(DATABASE_URL, autocommit=True) as conn:
    try:
        reserva = conn.execute(
            "SELECT * FROM criar_reserva(%s, %s, %s, %s, %s, %s)",
            (1, 3, "2026-12-20 14:00-03", "2026-12-20 16:00-03", 10, "Seminário"),
        ).fetchone()
    except ExclusionViolation as err:
        # SQLSTATE 23P01: conflito garantido por ex_reserva_sem_conflito, sem persistência parcial
        print("Conflito:", err.diag.message_primary)
```

> **Armadilha comum no `psycopg`:** se abrir conexão com `autocommit=False` (padrão) e chamar `criar_reserva(...)` **sem** `conn.commit()` ou `with conn.transaction():`, ao fechar a conexão o PostgreSQL executa `ROLLBACK` e a reserva não será persistida. Use `with conn.transaction():` para transações explícitas ou `autocommit=True` para chamadas unitárias com transação implícita.

---

## 7. Roteiro de Testes e Execução via Docker

O arquivo [`tests/test_reserva_functions.sql`](../../tests/test_reserva_functions.sql) executa tudo dentro de uma transação isolada com `ROLLBACK` ao final (sem sujar o banco):

1. **Criação com sucesso:** valida a assinatura de 6 parâmetros e a sobrecarga `TSTZRANGE` (5 parâmetros) em horários adjacentes `[14:00, 16:00)` e `[16:00, 18:00)`, conferindo o evento `'CRIACAO'` em `log_reserva`.
2. **Conflito via constraint:** tenta sobrepor `[15:00, 17:00)` e confirma `SQLSTATE = '23P01'`, `CONSTRAINT_NAME = 'ex_reserva_sem_conflito'` e zero registros parciais.
3. **Validações de entrada e entidades:** testa IDs inválidos, `inicio >= fim`, `qtd_participantes <= 0`, `finalidade` vazia/`> 200` caracteres, `TSTZRANGE` vazio, usuário/sala inexistentes ou inativos e excesso de capacidade.
4. **Cancelamento, erros e auditoria:** testa bloqueio de usuário não titular (`42501`), cancelamento válido pelo titular com conferência de `'CANCELAMENTO'` em `log_reserva`, erros para reserva já cancelada (`55000`), inexistente (`P0002`), ID inválido (`22023`) e concluída (`55000`), reocupação do horário após cancelamento e cancelamento por `'ADMIN'`.
5. **Atomicidade composta sem persistência parcial:** executa um passo válido seguido de uma falha na mesma subtransação e valida que tanto a 1ª reserva quanto seu registro em `log_reserva` foram revertidos integralmente.

### Como executar via Docker (Windows `cmd /c` — preserva UTF-8)

```powershell
# 1. Subir o PostgreSQL (caso ainda não esteja rodando)
if (-not (Test-Path .env)) { Copy-Item .env.example .env }
docker compose up -d

# 2. Garantir schema base e trigger de auditoria aplicados
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db\curupira_schema.sql"
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db\log_reserva_trigger.sql"

# 3. Instalar as funções `criar_reserva` e `cancelar_reserva`
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db\reserva_functions.sql"

# 4. Executar o roteiro de testes
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < tests\test_reserva_functions.sql"
```

> **Atenção na ordem com `db/role_app_reservas.sql`:** este script define `criar_reserva` e `cancelar_reserva` com `SECURITY INVOKER` (padrão). O endurecimento com `SECURITY DEFINER`, `SET search_path` e `GRANT EXECUTE` para `app_reservas` é aplicado por `db/role_app_reservas.sql`. Sempre que `db/reserva_functions.sql` for reaplicado (`CREATE OR REPLACE FUNCTION`), reexecute `db/role_app_reservas.sql` em seguida para restaurar as permissões da role da aplicação.
