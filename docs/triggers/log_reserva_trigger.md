# Documentação da Trigger de Auditoria de Reservas (`trg_auditar_reserva`)

**Arquivos relacionados:**
- Definição da trigger e da tabela de auditoria: [`db/log_reserva_trigger.sql`](../../db/log_reserva_trigger.sql)
- Roteiro de testes e validação: [`tests/test_log_reserva_trigger.sql`](../../tests/test_log_reserva_trigger.sql)
- Schema principal do banco (`main`): [`db/curupira_schema.sql`](../../db/curupira_schema.sql)

---

## 1. Visão Geral

A trigger **`trg_auditar_reserva`** implementa a auditoria automática e imutável de todas as operações de escrita (`INSERT`, `UPDATE` e `DELETE`) realizadas na tabela **`reserva`**, registrando cada evento na tabela **`log_reserva`**.

A implementação foi estruturada para ser:
- **Compatível com `curupira_schema.sql`:** utiliza exatamente os mesmos tipos enumerados (`status_reserva_enum`, `operacao_log_enum`) e colunas definidas no modelo físico do projeto.
- **Idempotente:** pode ser aplicada tanto após `curupira_schema.sql` quanto de forma repetida em reimplantações, sem falhar caso os `ENUM`s, a tabela `log_reserva`, o índice ou a própria trigger já existam.
- **Capaz de diferenciar atualização comum de cancelamento:** como o sistema realiza cancelamento lógico via mudança de `status` (`UPDATE`), a trigger identifica especificamente a transição para `'CANCELADA'` dentro do campo `dados_snapshot`.

---

## 2. Estrutura da Tabela de Auditoria (`log_reserva`) e Tipos

O script garante dois `ENUM`s e a tabela `log_reserva`:

### 2.1. Tipos Enumerados
- **`status_reserva_enum`**: `'ATIVA'`, `'CANCELADA'`, `'CONCLUIDA'`
- **`operacao_log_enum`**: `'INSERT'`, `'UPDATE'`, `'DELETE'`

> Como `CREATE TYPE ... IF NOT EXISTS` não existe nativamente no PostgreSQL, o script utiliza um bloco `DO $$ ... $$` consultando `pg_type` para criar os tipos apenas se ainda não existirem.

### 2.2. Colunas de `log_reserva`

| Coluna | Tipo | Nulo | Padrão | Função na Auditoria |
| :--- | :--- | :--- | :--- | :--- |
| `id` | `BIGSERIAL` | `NOT NULL` (PK) | Sequência | Identificador único e ordem cronológica estrita dos eventos. |
| `reserva_id` | `INT` | `NOT NULL` | — | ID da reserva afetada (`NEW.id` no `INSERT`/`UPDATE`, `OLD.id` no `DELETE`). **Não possui `FOREIGN KEY`** propositalmente, para preservar o histórico caso a linha em `reserva` seja excluída. |
| `operacao` | `operacao_log_enum` | `NOT NULL` | — | Operação SQL executada (`'INSERT'`, `'UPDATE'` ou `'DELETE'`). |
| `status_anterior` | `status_reserva_enum` | `NULL` | — | Status da reserva antes da operação (`NULL` em `INSERT`; `OLD.status` em `UPDATE`/`DELETE`). |
| `status_novo` | `status_reserva_enum` | `NULL` | — | Status da reserva após a operação (`NEW.status` em `INSERT`/`UPDATE`; `NULL` em `DELETE`). |
| `dados_snapshot` | `JSONB` | `NULL` | — | Objeto JSONB contendo o rótulo `evento` e os retratos completos `anterior` e/ou `novo` da linha. |
| `usuario_banco` | `NAME` | `NOT NULL` | `CURRENT_USER` | Usuário PostgreSQL responsável pela sessão que executou o comando. |
| `data_hora` | `TIMESTAMPTZ` | `NOT NULL` | `NOW()` | Instante da gravação do log (preenchido pela trigger com `clock_timestamp()`). |

### 2.3. Índice de Consulta
- **`idx_log_reserva_reserva_data`** em `log_reserva (reserva_id, data_hora)`: otimiza buscas do histórico completo de uma reserva específica em ordem temporal.

---

## 3. Configuração da Trigger (`trg_auditar_reserva`)

A trigger é vinculada à tabela `reserva` da seguinte forma:

```sql
DROP TRIGGER IF EXISTS trg_auditar_reserva ON reserva;

CREATE TRIGGER trg_auditar_reserva
    AFTER INSERT OR UPDATE OR DELETE
    ON reserva
    FOR EACH ROW
    EXECUTE FUNCTION fn_auditar_reserva();
```

### Por que essas escolhas?

1. **Momento `AFTER`:**
   - Executa **após** a gravação da linha e após quaisquer triggers `BEFORE` ou geração de valores padrão (`id` via `SERIAL`, `status = 'ATIVA'`, `criado_em`, `atualizado_em`).
   - Se uma constraint da tabela `reserva` falhar (como `ck_reserva_periodo_valido`, `ck_reserva_participantes`, `FOREIGN KEY` ou a exclusão temporal `ex_reserva_sem_conflito`), a operação é abortada antes mesmo de a trigger registrar o log.
2. **Eventos `INSERT OR UPDATE OR DELETE`:**
   - Uma única trigger centraliza todo o ciclo de vida da reserva (criação, edição, cancelamento por status e remoção física).
3. **Granularidade `FOR EACH ROW`:**
   - Garante que a função `fn_auditar_reserva()` seja invocada **uma vez para cada linha** modificada — essencial caso um `UPDATE` ou `DELETE` com `WHERE` amplo afete múltiplas reservas de uma só vez.

---

## 4. Funcionamento Passo a Passo de `fn_auditar_reserva()`

```mermaid
flowchart TD
    A["Evento DML em reserva (INSERT / UPDATE / DELETE)"] --> B{"Qual é TG_OP?"}

    B -->|INSERT| C["reserva_id = NEW.id<br/>operacao = 'INSERT'<br/>status_anterior = NULL<br/>status_novo = NEW.status<br/>evento = 'CRIACAO'<br/>snapshot = evento + novo"]

    B -->|UPDATE| D["reserva_id = NEW.id<br/>operacao = 'UPDATE'<br/>status_anterior = OLD.status<br/>status_novo = NEW.status"]
    D --> E{"OLD.status != 'CANCELADA'<br/>e NEW.status = 'CANCELADA'?"}
    E -->|Sim| F["evento = 'CANCELAMENTO'"]
    E -->|Não| G["evento = 'ATUALIZACAO'"]
    F --> H["snapshot = evento + anterior + novo"]
    G --> H

    B -->|DELETE| I["reserva_id = OLD.id<br/>operacao = 'DELETE'<br/>status_anterior = OLD.status<br/>status_novo = NULL<br/>evento = 'EXCLUSAO'<br/>snapshot = evento + anterior"]

    C --> J["INSERT INTO log_reserva<br/>com CURRENT_USER e clock_timestamp()"]
    H --> J
    I --> J
    J --> K["RETURN NULL"]
```

### 4.1. Caso `TG_OP = 'INSERT'` (Criação de reserva)
Quando uma nova reserva é inserida:
- `v_reserva_id` recebe `NEW.id`.
- `v_operacao` recebe `'INSERT'`.
- `v_status_anterior` recebe `NULL` (não existia registro prévio).
- `v_status_novo` recebe `NEW.status` (normalmente `'ATIVA'`).
- `v_snapshot` monta o JSONB com `to_jsonb(NEW)`:
  ```json
  {
    "evento": "CRIACAO",
    "novo": {
      "id": 1,
      "usuario_id": 10,
      "sala_id": 3,
      "periodo": "[\"2026-12-10 17:00:00+00\",\"2026-12-10 19:00:00+00\")",
      "qtd_participantes": 15,
      "finalidade": "Reunião inicial de projeto",
      "status": "ATIVA",
      "criado_em": "2026-12-05T14:40:00+00:00",
      "atualizado_em": "2026-12-05T14:40:00+00:00"
    }
  }
  ```

### 4.2. Caso `TG_OP = 'UPDATE'` (Atualização comum e Cancelamento)
Quando uma reserva existente é atualizada:
- `v_reserva_id` recebe `NEW.id`.
- `v_operacao` recebe `'UPDATE'`.
- `v_status_anterior` recebe `OLD.status` e `v_status_novo` recebe `NEW.status`.
- **Detecção de cancelamento por mudança de status:**
  ```sql
  IF OLD.status IS DISTINCT FROM 'CANCELADA'::status_reserva_enum
     AND NEW.status = 'CANCELADA'::status_reserva_enum THEN
      v_evento := 'CANCELAMENTO';
  ELSE
      v_evento := 'ATUALIZACAO';
  END IF;
  ```
  - O uso de `IS DISTINCT FROM` trata com segurança qualquer comparação com `NULL` e garante que **apenas a transição de entrada para `'CANCELADA'`** seja classificada como `'CANCELAMENTO'`.
  - Se uma reserva já cancelada tiver outro campo editado (permanecendo `'CANCELADA'`), o evento registrado será `'ATUALIZACAO'`, sem gerar falso cancelamento duplicado.
- `v_snapshot` registra tanto o estado anterior quanto o novo (`'anterior': to_jsonb(OLD)`, `'novo': to_jsonb(NEW)`), permitindo comparar qualquer campo alterado (`finalidade`, `periodo`, `qtd_participantes`, `sala_id`, `status`, etc.).

### 4.3. Caso `TG_OP = 'DELETE'` (Exclusão física)
Quando uma linha é removida da tabela `reserva`:
- `v_reserva_id` recebe `OLD.id` (pois `NEW` é `NULL` no `DELETE`).
- `v_operacao` recebe `'DELETE'`.
- `v_status_anterior` recebe `OLD.status` e `v_status_novo` recebe `NULL`.
- `v_snapshot` registra `'evento': 'EXCLUSAO'` e `'anterior': to_jsonb(OLD)`.
- Como `log_reserva.reserva_id` não possui chave estrangeira apontando para `reserva(id)`, o registro de auditoria permanece preservado após a remoção da reserva.

### 4.4. Gravação do instante (`clock_timestamp()` vs `NOW()`) e atomicidade
- Ao inserir em `log_reserva`, a função grava `data_hora` com **`clock_timestamp()`** em vez de `NOW()`.
  - No PostgreSQL, `NOW()` retorna o timestamp do **início da transação**, o que faria múltiplos comandos dentro de uma mesma transação (`BEGIN ... COMMIT`) receberem exatamente o mesmo horário.
  - `clock_timestamp()` retorna o horário real do relógio no momento da execução da trigger, garantindo ordenação temporal fiel entre operações sequenciais na mesma transação.
- A inserção em `log_reserva` ocorre na **mesma transação** da operação em `reserva`: se ocorrer `ROLLBACK`, tanto a alteração em `reserva` quanto o registro em `log_reserva` são desfeitos atomicamente.
- Ao final, a função executa `RETURN NULL;` (padrão esperado para triggers `AFTER`).

---

## 5. Exemplos de Consulta ao Histórico (`log_reserva`)

### Consultar a linha do tempo de uma reserva específica
```sql
SELECT
    id,
    operacao,
    status_anterior,
    status_novo,
    dados_snapshot ->> 'evento' AS evento,
    dados_snapshot -> 'anterior' ->> 'finalidade' AS finalidade_anterior,
    dados_snapshot -> 'novo' ->> 'finalidade' AS finalidade_nova,
    usuario_banco,
    data_hora
FROM log_reserva
WHERE reserva_id = 1
ORDER BY id ASC;
```

### Listar apenas cancelamentos registrados
```sql
SELECT
    id,
    reserva_id,
    status_anterior,
    status_novo,
    dados_snapshot -> 'novo' ->> 'finalidade' AS finalidade,
    usuario_banco,
    data_hora
FROM log_reserva
WHERE operacao = 'UPDATE'
  AND dados_snapshot ->> 'evento' = 'CANCELAMENTO'
ORDER BY data_hora DESC;
```

---

## 6. Roteiro de Testes e Validação

O arquivo [`tests/test_log_reserva_trigger.sql`](../../tests/test_log_reserva_trigger.sql) valida todo o ciclo dentro de uma transação com `ROLLBACK` ao final (sem poluir o banco):

1. Cria massa temporária mínima (`usuario`, `tipo_sala`, `sala`) para satisfazer as chaves estrangeiras e `CHECK`s de `reserva`.
2. Executa um **`INSERT`** em `reserva` (status `'ATIVA'`) $\rightarrow$ espera evento `'CRIACAO'`.
3. Executa um **`UPDATE`** alterando `finalidade` e `qtd_participantes` $\rightarrow$ espera evento `'ATUALIZACAO'` com snapshots `anterior` e `novo`.
4. Executa um **`UPDATE`** mudando `status` para `'CANCELADA'` $\rightarrow$ espera evento `'CANCELAMENTO'` com `status_anterior = 'ATIVA'` e `status_novo = 'CANCELADA'`.
5. Executa um **`DELETE`** na reserva $\rightarrow$ comprova que o log permanece intacto com evento `'EXCLUSAO'`.
6. Executa um `SELECT` de conferência visual e um bloco `DO $$ ... $$` com asserções rígidas (`RAISE EXCEPTION` em caso de qualquer divergência).

### Como executar via Docker (Windows `cmd /c` — preserva UTF-8)

```powershell
# 1. Subir o PostgreSQL (caso ainda não esteja rodando)
if (-not (Test-Path .env)) { Copy-Item .env.example .env }
docker compose up -d

# 2. Garantir que o schema principal esteja aplicado
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db\curupira_schema.sql"

# 3. Instalar a trigger e a tabela log_reserva
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db\log_reserva_trigger.sql"

# 4. Rodar o roteiro de testes
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < tests\test_log_reserva_trigger.sql"
```

*(Em Bash / Linux / macOS / Git Bash, basta usar `docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < <arquivo.sql>`.)*
