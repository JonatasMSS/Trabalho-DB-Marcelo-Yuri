# Documentação de Segurança e Role de Acesso Mínimo (`app_reservas`)

**Arquivos relacionados:**
- Script idempotente de criação da role e endurecimento de permissões: [`db/role_app_reservas.sql`](../../db/role_app_reservas.sql)
- Roteiro de testes automatizados (negativos e positivos): [`tests/test_role_app_reservas.sql`](../../tests/test_role_app_reservas.sql)
- Schema base e auditoria: [`db/curupira_schema.sql`](../../db/curupira_schema.sql) e [`db/log_reserva_trigger.sql`](../../db/log_reserva_trigger.sql)

---

## 1. Visão Geral

A role **`app_reservas`** implementa o princípio do **menor privilégio (*least privilege*)** para a camada de aplicação (Issue #12) no PostgreSQL.

Em vez de conectar a aplicação com o superusuário `postgres`, a role `app_reservas` possui apenas:
- `CONNECT` no banco de dados (sem `TEMP` e sem `CREATE`);
- `USAGE` no schema `public` (sem `CREATE`);
- `SELECT` exclusivo nas **views** e **materialized views** necessárias;
- `EXECUTE` exclusivo nas **functions de aplicação** (`criar_reserva`, `cancelar_reserva`, `taxa_ocupacao`).

Todo acesso direto às 7 tabelas base (`usuario`, `tipo_sala`, `sala`, `recurso`, `sala_recurso`, `reserva`, `log_reserva`), às sequences, às funções subjacentes/triggers, às rotinas administrativas de `REFRESH` e ao pseudo-papel `PUBLIC` é explicitamente negado.

---

## 2. Matriz de Permissões

### 2.1. Atributos da Role e Privilégios de Infraestrutura

| Escopo / Objeto | `PUBLIC` | `app_reservas` | Observação |
| :--- | :--- | :--- | :--- |
| **Atributos de role** | — | `LOGIN`, `NOSUPERUSER`, `NOCREATEDB`, `NOCREATEROLE`, `NOINHERIT`, `NOREPLICATION`, `NOBYPASSRLS` | Sem superusuário nem herança de grupos; `search_path` da sessão fixado em `pg_catalog, public, pg_temp`. |
| **Banco (`current_database()`)** | Nenhum (`REVOKE ALL`) | `CONNECT` apenas | Sem `CREATE` e sem `TEMP` (impede criação de tabelas temporárias). |
| **Schema `public`** | Nenhum (`REVOKE ALL`) | `USAGE` apenas | Sem `CREATE` (impede criação de objetos ou shadowing no schema). |
| **`ALTER DEFAULT PRIVILEGES`** | `REVOKE ALL` (tabelas, sequences, funções) | `REVOKE ALL` (tabelas, sequences, funções) | Evita que novos objetos criados por `postgres` herdem `EXECUTE`/`SELECT` via `PUBLIC`. |

### 2.2. Tabelas, Sequences, Views e Materialized Views

| Objeto | Tipo | `PUBLIC` | `app_reservas` | Comportamento esperado |
| :--- | :--- | :--- | :--- | :--- |
| `usuario`, `tipo_sala`, `sala`, `recurso`, `sala_recurso`, `reserva`, `log_reserva` | Tabelas base | Negado | **Negado** | `SELECT`, `INSERT`, `UPDATE`, `DELETE`, `TRUNCATE`, `REFERENCES`, `TRIGGER` falham com `SQLSTATE 42501`. |
| `*_id_seq` (todas as sequences em `public`) | Sequences | Negado | **Negado** | `nextval()` / `currval()` falham com `SQLSTATE 42501`. |
| `v_agenda_dia` (Issue #7) | View | Negado | **`SELECT`** | Lê agenda sem acesso às tabelas base (`security_invoker = false`). |
| `v_reservas_usuario` (Issue #7) | View | Negado | **`SELECT`** | Lê histórico de reservas por usuário via owner da view. |
| Materialized view mensal (Issue #9) | Materialized View | Negado | **`SELECT` apenas** | Leitura permitida; `REFRESH MATERIALIZED VIEW` é **negado** (`42501`, exige ownership). |

### 2.3. Funções e Procedures

| Objeto | Tipo | `PUBLIC` | `app_reservas` | Modo de Segurança |
| :--- | :--- | :--- | :--- | :--- |
| `criar_reserva(...)` (6 e 5 args — Issue #6) | Function (app) | Negado | **`EXECUTE`** | **`SECURITY DEFINER`** + `SET search_path = pg_catalog, public, pg_temp` |
| `cancelar_reserva(...)` (Issue #6) | Function (app) | Negado | **`EXECUTE`** | **`SECURITY DEFINER`** + `SET search_path = pg_catalog, public, pg_temp` |
| `taxa_ocupacao(...)` (Issue #9) | Function (app) | Negado | **`EXECUTE`** | **`SECURITY DEFINER`** + `SET search_path = pg_catalog, public, pg_temp` |
| `fn_auditar_reserva()` (Issue #4) | Trigger function | Negado | **Negado** | `SECURITY INVOKER` + `search_path` seguro; executa apenas via trigger sob `postgres`. |
| `fn_validar_*` (Issue #5) | Trigger functions | Negado | **Negado** | `SECURITY INVOKER` + `search_path` seguro; executam apenas via trigger sob `postgres`. |
| Rotinas de `REFRESH` / admin (Issue #9) | Functions / Procedures | Negado | **Negado** | Chamada direta por `app_reservas` falha com `SQLSTATE 42501`. |

---

## 3. Decisões Arquiteturais de Segurança

### 3.1. Revisão do pseudo-papel `PUBLIC` e `USAGE` no schema

Por padrão no PostgreSQL, o grupo implícito `PUBLIC` recebe `USAGE` no schema `public`, `CONNECT` e `TEMP` no banco de dados e `EXECUTE` automático em toda função recém-criada. Sem revisar `PUBLIC`:
- Qualquer função auxiliar, de trigger ou rotina administrativa de `REFRESH` criada posteriormente poderia ser executada por `app_reservas` por herança implícita de `PUBLIC`.
- A permissão `TEMP` no banco permitiria criar tabelas/funções em `pg_temp`.

O script `db/role_app_reservas.sql` revoga explicitamente todos esses padrões de `PUBLIC`, concede apenas `CONNECT` no banco e `USAGE` no schema `public` para `app_reservas`, e aplica `ALTER DEFAULT PRIVILEGES` para impedir exposição acidental de objetos futuros.

### 3.2. Por que `SECURITY DEFINER` com `search_path` seguro nas functions da aplicação

Como `app_reservas` não possui nenhum privilégio sobre as tabelas `usuario`, `sala`, `tipo_sala`, `reserva` e `log_reserva` (nem sobre `reserva_id_seq` / `log_reserva_id_seq`), funções criadas como `SECURITY INVOKER` falhariam com `permission denied` ao tentar ler ou gravar nessas tabelas.

Ao promover apenas as functions de entrada da aplicação (`criar_reserva`, `cancelar_reserva` e `taxa_ocupacao`) para **`SECURITY DEFINER`**:
1. A execução passa a usar os privilégios do proprietário da função (`postgres`), mantendo as tabelas base completamente fechadas para SQL ad-hoc da aplicação.
2. O parâmetro **`SET search_path = pg_catalog, public, pg_temp`** impede ataques de *search_path hijacking* (onde objetos em outro schema ou em `pg_temp` poderiam mascarar tabelas/funções esperadas). Colocar `pg_catalog` primeiro e `pg_temp` por último segue a recomendação oficial do PostgreSQL para funções `SECURITY DEFINER`.
3. As **trigger functions** (`fn_auditar_reserva`, `fn_validar_*`) permanecem como **`SECURITY INVOKER`**: quando disparadas a partir de `criar_reserva`/`cancelar_reserva`, o usuário corrente já é o proprietário (`postgres`), evitando ampliar desnecessariamente o número de objetos `SECURITY DEFINER`.

> **Observação sobre auditoria (`log_reserva.usuario_banco`):** como `criar_reserva` e `cancelar_reserva` rodam como `SECURITY DEFINER` pertencentes a `postgres`, `CURRENT_USER` dentro de `fn_auditar_reserva()` será `'postgres'`, enquanto `SESSION_USER` da conexão permanece `'app_reservas'`.

### 3.3. Por que views funcionam sem acesso às tabelas e `REFRESH` continua negado

- **Views (`v_agenda_dia`, `v_reservas_usuario`):** no PostgreSQL, views têm `security_invoker = false` por padrão, o que faz o acesso às tabelas subjacentes ocorrer com os privilégios do *owner* da view (`postgres`). Assim, `GRANT SELECT` na view permite consultar a agenda e o histórico sem abrir `SELECT` em `reserva`, `usuario` ou `sala`.
- **Materialized Views (Issue #9):** `GRANT SELECT` libera apenas leitura do conteúdo materializado. O comando `REFRESH MATERIALIZED VIEW` exige que o executor seja o **proprietário (*owner*)** da materialized view (ou superusuário), portanto é bloqueado nativamente para `app_reservas` (`must be owner of materialized view`, `SQLSTATE 42501`).

---

## 4. Ordem de Aplicação e Reexecução Idempotente

O script [`db/role_app_reservas.sql`](../../db/role_app_reservas.sql) é **idempotente** e verifica dinamicamente quais objetos já foram criados no schema `public`. Caso alguma view ou função opcional (Issues #6, #7 ou #9) ainda não exista no momento da execução, ele emite um `NOTICE` informativo e aplica todas as proteções possíveis imediatamente.

Após mesclar novos objetos (ex.: Issue #9), basta reexecutar `db/role_app_reservas.sql` como `postgres` para aplicar automaticamente `SECURITY DEFINER`, `search_path`, revogação de `PUBLIC` e `GRANT SELECT`/`EXECUTE`.

### Credencial de conexão da aplicação (desenvolvimento)

Para a aplicação Python (Issue #12) conectar como `app_reservas` em ambiente local Docker (já configurado em `.env.example`):

```text
APP_DATABASE_URL=postgresql://app_reservas:app_reservas_dev@localhost:5432/trabalho_db
```

> **Nota:** `DATABASE_URL` permanece disponível para scripts/testes administrativos com a role `postgres`, enquanto `app/db.py` prioriza `APP_DATABASE_URL`. Em ambiente de produção, altere a senha após aplicar o script com `ALTER ROLE app_reservas WITH PASSWORD '<senha-forte>';`.

---

## 5. Como Executar e Validar via Docker (Windows `cmd /c` — preserva UTF-8)

```powershell
# 1. Subir o PostgreSQL (caso ainda não esteja rodando)
if (-not (Test-Path .env)) { Copy-Item .env.example .env }
docker compose up -d

# 2. Aplicar os scripts de banco (na ordem)
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db\curupira_schema.sql"
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db\log_reserva_trigger.sql"
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db\regras_negocio_reserva_triggers.sql"
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db\reserva_functions.sql"
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db\views_reserva.sql"
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db\taxa_ocupacao.sql"

# 3. Criar/atualizar a role app_reservas e aplicar o endurecimento de permissões
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db\role_app_reservas.sql"

# 4. Executar o roteiro de testes de segurança (roda em BEGIN ... ROLLBACK)
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < tests\test_role_app_reservas.sql"
```

### Cobertura do roteiro [`tests/test_role_app_reservas.sql`](../../tests/test_role_app_reservas.sql)

1. **Auditoria de catálogo:** valida atributos de `app_reservas`, revogação de `PUBLIC` no banco/schema/tabelas/sequences/funções, `USAGE` exclusivo no schema `public`, ausência de privilégios em tabelas e sequences, `SECURITY DEFINER` + `search_path` seguro nas functions da aplicação e bloqueio de `EXECUTE` nas funções subjacentes/administrativas.
2. **Provas negativas em runtime (`42501`):** sob `SET LOCAL ROLE app_reservas`, comprova que falham `SELECT` em `reserva`/`usuario`/`log_reserva`, `INSERT`/`UPDATE`/`DELETE` diretos em `reserva` e `log_reserva`, `nextval('reserva_id_seq')`, `CREATE TABLE` em `public`, `CREATE TEMP TABLE` e `REFRESH MATERIALIZED VIEW`.
3. **Provas positivas das quatro operações:** quando instalados no banco, executa sob `app_reservas`:
   - `criar_reserva(...)` (assinaturas de 6 e 5 parâmetros) e `cancelar_reserva(...)` (Issue #6);
   - `SELECT` em `v_agenda_dia` e `v_reservas_usuario` (Issue #7);
   - `taxa_ocupacao(...)` e `SELECT` na materialized view mensal (Issue #9).
