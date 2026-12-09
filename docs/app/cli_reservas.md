# Documentação da Interface Mínima CLI e Web HTML (`app`)

**Arquivos relacionados:**
- Camada de acesso SQL explícito (sem ORM): [`app/db.py`](../../app/db.py)
- Interface de linha de comando (`argparse`): [`app/cli.py`](../../app/cli.py) e [`app/__main__.py`](../../app/__main__.py)
- Servidor HTTP mínimo e página HTML: [`app/web.py`](../../app/web.py) e [`app/index.html`](../../app/index.html)
- Testes unitários e de integração: [`tests/test_cli_reservas.py`](../../tests/test_cli_reservas.py)
- Dependências Python: [`requirements.txt`](../../requirements.txt)

---

## 1. Visão Geral e Princípios

A aplicação (`python -m app`) oferece **interface CLI** e **interface web HTML mínima** (`python -m app web`, usando apenas `http.server` da biblioteca padrão do Python) para as **quatro operações** do sistema de reservas de salas:

| Operação | Subcomando | Objeto SQL utilizado | Tipo de acesso |
| :--- | :--- | :--- | :--- |
| **Agenda de sala/dia** | `agenda` | `SELECT ... FROM v_agenda_dia WHERE ... AND periodo && tstzrange(...)` | Leitura em view (usando índice GiST) |
| **Criar reserva** | `criar` | `SELECT ... FROM criar_reserva(...)` | Chamada de function |
| **Cancelar reserva** | `cancelar` | `SELECT ... FROM cancelar_reserva(...)` | Chamada de function |
| **Relatório de ocupação por sala/mês** | `ocupacao` | `SELECT ... FROM mv_ocupacao_mensal WHERE ...` (ou `taxa_ocupacao(%s::int, %s::date)`) | Leitura em materialized view (ou function em tempo real) |

### Decisões implementadas (Issue #12)
- **SQL explícito parametrizado, sem ORM:** todas as consultas usam `psycopg` (versão `3.2.3`) com placeholders `%s` e casts explícitos (`::int`, `::date`, `::timestamptz`, `::text`), sem `SQLAlchemy` ou qualquer ORM.
- **Uso do índice GiST na agenda:** a consulta `agenda` filtra `v_agenda_dia` por sobreposição de janela diária local (`periodo && tstzrange((%s::date::timestamp AT TIME ZONE 'America/Sao_Paulo'), ((%s::date + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo'), '[)')`), aproveitando `idx_reserva_sala_periodo_validas_gist` (Issue #13) e cobrindo reservas que cruzem a meia-noite.
- **Role de menor privilégio (`app_reservas`):** a conexão usa `APP_DATABASE_URL` (prioritária) ou `DATABASE_URL` apontando para a role `app_reservas` (Issue #11), exibindo um aviso em `stderr` caso conecte com outra role.
- **`autocommit=True` + `with conn.transaction():` explícito:** evita que a checagem inicial de `current_user` abra uma transação externa implícita e garante `COMMIT` real nas chamadas de `criar_reserva` e `cancelar_reserva` (e `ROLLBACK` automático em caso de falha).
- **Zero validação de regra de negócio na aplicação:** conflito de horário (`23P01`), capacidade da sala (`23514`), duração máxima e limite de 3 reservas ativas futuras (`P0001`), usuário/sala inativos ou inexistentes (`23503`) e estados de cancelamento (`P0002`, `55000`, `42501`) são validados exclusivamente pelo PostgreSQL e repassados ao usuário com `SQLSTATE`, mensagem primária, `Constraint`, `Detalhe` e `Dica`.

---

## 2. Configuração de Ambiente

### 2.1. Ambiente virtual e dependências Python

> **Nota para Windows:** os wheels pré-compilados de `psycopg-binary==3.2.3` atendem até Python 3.13 (ex.: Python 3.11/3.12). Caso tenha Python 3.14 como padrão sem `libpq.dll` no sistema, crie a `.venv` com Python 3.11/3.12.

```powershell
# Criar ambiente virtual e instalar dependências
python -m venv .venv
.\.venv\Scripts\Activate.ps1
pip install -r requirements.txt
```

*(Linux/macOS: `python3 -m venv .venv && source .venv/bin/activate && pip install -r requirements.txt`)*

### 2.2. Variável de conexão no `.env`

A camada [`app/db.py`](../../app/db.py) lê o arquivo `.env` via `python-dotenv` na seguinte ordem de prioridade:
1. Flag `--dsn <url>` na CLI;
2. `APP_DATABASE_URL` no `.env` / ambiente;
3. `DATABASE_URL` no `.env` / ambiente.

O `.env.example` já traz o modelo de `APP_DATABASE_URL` para conectar como `app_reservas`:

```dotenv
APP_DATABASE_URL=postgresql://app_reservas:app_reservas_dev@localhost:5432/trabalho_db
```

---

## 3. Demonstração das Quatro Operações (Dados de Exemplo)

Supondo o banco preparado com o schema, triggers, functions (#6), views (#7), `taxa_ocupacao` (#9), role `app_reservas` (#11) e os dados de `db/seed.sql`:
- Usuário `id = 1` (`Lucas Almeida`, `ALUNO`)
- Sala `id = 1` (`codigo = 'A-101'`, `Sala de Aula A-101`, `Bloco A`, capacidade `40`)
- *(Observação: no `db/seed.sql`, `LAB-101` corresponde a `sala_id = 9` — `Laboratório de Banco de Dados`, `Bloco C`, capacidade `30`.)*

> *(Nota: os valores de `id` e `taxa_ocupacao` nos blocos abaixo são ilustrativos e variam conforme o estado atual do banco; sobre o `db/seed.sql` completo, `id` será `> 12065` e `taxa_ocupacao(1, '2026-12-01')` refletirá as reservas populadas do mês sobre `324.00h` disponíveis.)*

### 3.1. Criar reserva (`criar`)

```powershell
python -m app criar `
  --usuario-id 1 `
  --sala-id 1 `
  --inicio "2026-12-23 14:00-03" `
  --fim "2026-12-23 16:00-03" `
  --participantes 12 `
  --finalidade "Aula Pratica BD"
```

Saída esperada:
```text
=== Reserva Criada ===
  id: 3
  usuario_id: 1
  sala_id: 1
  inicio_local: 2026-12-23T14:00:00
  fim_local: 2026-12-23T16:00:00
  qtd_participantes: 12
  finalidade: Aula Pratica BD
  status: ATIVA
  criado_em: 2026-12-06T00:03:17.024230+00:00
  atualizado_em: 2026-12-06T00:03:17.024230+00:00
```

### 3.2. Consultar agenda de sala/dia (`agenda`)

Aceita `--sala-id <int>` ou `--sala-codigo <str>`, sempre com `--data YYYY-MM-DD`:

```powershell
python -m app agenda --sala-codigo A-101 --data 2026-12-23
```

Saída esperada:
```text
=== Agenda da Sala ===
[1]
  reserva_id: 3
  sala_id: 1
  sala_codigo: A-101
  sala_nome: Sala de Aula A-101
  bloco: Bloco A
  capacidade: 40
  tipo_sala: Sala de Aula
  usuario_id: 1
  usuario_nome: Lucas Almeida
  data_local: 2026-12-23
  inicio_local: 2026-12-23T14:00:00
  fim_local: 2026-12-23T16:00:00
  qtd_participantes: 12
  finalidade: Aula Pratica BD
  status: ATIVA
```

### 3.3. Exibir relatório de ocupação por sala/mês (`ocupacao`)

Aceita `--mes YYYY-MM` (convertido ao 1º dia do mês) ou `--mes YYYY-MM-DD`, consultando diretamente a materialized view `mv_ocupacao_mensal` (padrão quando `--sala-id` é omitido ou com `--fonte mv`) ou a function em tempo real `taxa_ocupacao(...)` (com `--sala-id` e `--fonte function`):

```powershell
# Relatório mensal completo de todas as salas via materialized view (mv_ocupacao_mensal)
python -m app ocupacao --mes 2026-11

# Relatório da MV filtrado por uma sala específica
python -m app ocupacao --mes 2026-11 --sala-id 1 --fonte mv

# Taxa em tempo real via function taxa_ocupacao(sala_id, mes)
python -m app ocupacao --sala-id 1 --mes 2026-12
```

Saída esperada:
```text
=== Ocupação Mensal da Sala ===
[1]
  taxa_ocupacao: 0.83
```

### 3.4. Cancelar reserva (`cancelar`)

Aceita `--reserva-id <int>` e opcionalmente `--usuario-id <int>` (validado no banco para titular ou `ADMIN`):

```powershell
python -m app cancelar --reserva-id 3 --usuario-id 1
```

Também é possível adicionar `--json` antes do subcomando (ex.: `python -m app --json agenda --sala-id 1 --data 2026-12-23`) para saída estruturada em JSON.

### 3.5. Interface Web HTML Mínima (`web`)

Para visualizar e operar as quatro ações pelo navegador (sem adicionar frameworks ou dependências externas):

```powershell
python -m app web --host 127.0.0.1 --port 8000
```

Depois acesse `http://127.0.0.1:8000` no navegador. A página [`app/index.html`](../../app/index.html) consome as rotas HTTP de [`app/web.py`](../../app/web.py), que reutilizam diretamente as funções SQL parametrizadas de [`app/db.py`](../../app/db.py):
- `GET /`: página HTML com os formulários de **Criar Reserva**, **Cancelar Reserva**, **Ocupação por Sala / Mês** e **Agenda de Sala / Dia** (com botão direto de cancelamento na tabela).
- `GET /api/status`: exibe a role ativa no PostgreSQL (`app_reservas`).
- `GET /api/agenda?sala_id=...&data=YYYY-MM-DD` (ou `sala_codigo=...`).
- `POST /api/reservas` e `POST /api/reservas/cancelar`.
- `GET /api/relatorio-ocupacao?mes=YYYY-MM` (ou `&sala_id=...`): consulta o relatório mensal diretamente na materialized view `mv_ocupacao_mensal` (padrão na interface web).
- `GET /api/ocupacao?sala_id=...&mes=YYYY-MM`: consulta a taxa em tempo real via function `taxa_ocupacao(sala_id, mes)`.

---

## 4. Repasse de Erros do PostgreSQL

Qualquer violação de regra é tratada no SGBD e exibida diretamente pela CLI com código de saída `1`:

- **Conflito de horário (`23P01` / `ex_reserva_sem_conflito`):**
  ```text
  Erro: [SQLSTATE 23P01] Conflito de horário: a sala "A-101" (id=1) já possui uma reserva ativa conflitante com o período [...).
  Constraint: ex_reserva_sem_conflito
  Dica: Escolha outro horário ou outra sala disponível.
  ```
- **Excesso de capacidade (`23514`):**
  ```text
  Erro: [SQLSTATE 23514] Regra de capacidade violada: a reserva solicita 9999 participante(s), mas a sala "A-101" (...) suporta no máximo 40.
  Dica: Reduza qtd_participantes ou selecione uma sala com capacidade suficiente.
  ```
- **Cancelamento de reserva inexistente (`P0002`) ou já cancelada (`55000`):**
  ```text
  Erro: [SQLSTATE P0002] Reserva não encontrada: não existe reserva cadastrada com id=2.
  Dica: Verifique o identificador da reserva antes de tentar cancelar.
  ```

---

## 5. Como Executar os Testes

- **Testes unitários offline** (não exigem banco ativo; os testes de integração em `tests/test_cli_reservas.py` são ignorados quando `TEST_APP_DATABASE_URL` não está definida):
  ```powershell
  .\.venv\Scripts\python.exe -m unittest tests/test_cli_reservas.py -v
  ```
- **Suíte completa com PostgreSQL ativo** (`tests/test_cli_reservas.py` com integração real via `app_reservas` + `tests/test_concorrencia_reservas.py` em duas sessões simultâneas):
  ```powershell
  $env:TEST_APP_DATABASE_URL = "postgresql://app_reservas:app_reservas_dev@localhost:5432/trabalho_db"
  $env:TEST_USUARIO_ID = "1"
  $env:TEST_SALA_ID = "1"
  $env:TEST_SALA_CODIGO = "A-101"
  .\.venv\Scripts\python.exe -m unittest discover -s tests -v
  ```
