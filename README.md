# Sistema Curupira — Reserva de Salas e Laboratórios

Projeto de banco de dados em **PostgreSQL 16** (Docker) com aplicação mínima em **Python** (`psycopg 3`, sem ORM) oferecendo **CLI** e **Interface Web HTML**. Toda regra de negócio, prevenção de conflito temporal, auditoria e controle de acesso reside no PostgreSQL.

## Estrutura do Projeto

- [`db/`](db/) — schema 3FN (`curupira_schema.sql`), auditoria (`log_reserva_trigger.sql`), triggers de negócio (`regras_negocio_reserva_triggers.sql`), functions (`reserva_functions.sql`, `taxa_ocupacao.sql`), views (`views_reserva.sql`), seed (`seed.sql`), índices (`indices_desempenho.sql`), consultas analíticas (`consultas_analiticas.sql`), role mínima (`role_app_reservas.sql`) e inicialização unificada (`init_all.sql`).
- [`app/`](app/) — camada SQL parametrizada (`db.py`), CLI (`cli.py`), servidor HTTP (`web.py`) e interface web (`index.html`).
- [`tests/`](tests/) — 10 suítes SQL (`test_*.sql`) e 2 suítes Python (`test_cli_reservas.py` e `test_concorrencia_reservas.py`).
- [`docs/`](docs/) — DER conceitual/lógico, normalização 3FN, justificativa `ON DELETE`, documentação técnica e evidências de `EXPLAIN ANALYZE`.

---

## Pré-requisitos

- [Docker](https://docs.docker.com/get-docker/) com Docker Compose (v2)
- Python 3.10 a 3.13 *(para executar a CLI, a interface web fora do Docker ou os testes Python; no Windows, `psycopg-binary==3.2.3` possui wheels pré-compilados até Python 3.13)*

---

## 1. Configurar variáveis de ambiente

Copie o modelo de configuração (o arquivo `.env` não é versionado):

```powershell
# Windows (PowerShell)
Copy-Item .env.example .env
```

```bash
# Linux / macOS / Git Bash
cp .env.example .env
```

---

## 2. Subir o projeto via Docker (PostgreSQL + Interface Web)

```bash
docker compose up -d --build
```

O que acontece automaticamente:
1. Na primeira subida (volume vazio), o PostgreSQL executa [`db/init_all.sql`](db/init_all.sql) criando schema, triggers, functions, views, populando o `seed.sql` (~12 mil reservas), atualizando `mv_ocupacao_mensal`, criando os 2 índices de desempenho e aplicando a role `app_reservas`.
2. O serviço **`web`** sobe conectado ao banco como **`app_reservas`** e fica disponível em **`http://localhost:8000`** (ou na porta configurada em `WEB_PORT`).
3. O PostgreSQL fica acessível em **`localhost:5432`** (ou na porta configurada em `POSTGRES_PORT`).

### Resetar o banco em um único comando

- **Resetar apenas o banco** (recria `public`, reaplica todos os 10 scripts e repopula o seed mantendo a interface web no ar):
  ```bash
  docker compose --profile tools run --rm reset-db
  ```
- **Resetar volume + subir tudo do zero:**
  ```powershell
  docker compose down -v; docker compose up -d --build
  ```

Verificar status e logs:

```bash
docker compose ps
docker compose logs -f db
docker compose logs -f web
```

---

## 3. Executar a aplicação localmente (CLI e Web via Python)

Caso queira usar a **CLI** ou subir a **interface web** diretamente pelo Python local (conectando ao PostgreSQL do Docker):

```powershell
# 1. Criar e ativar o ambiente virtual
python -m venv .venv
.\.venv\Scripts\Activate.ps1      # Windows PowerShell
# source .venv/bin/activate       # Linux / macOS

# 2. Instalar dependências (sem ORM)
pip install -r requirements.txt
```

A aplicação prioriza `APP_DATABASE_URL` (role restrita `app_reservas`) definida no `.env`, com fallback para `DATABASE_URL`.

### Subir a interface web local

```powershell
python -m app web --host 127.0.0.1 --port 8000
```

Acesse **`http://127.0.0.1:8000`** no navegador.

### Comandos da CLI (`python -m app`)

Adicione `--json` antes do subcomando para saída em JSON (mais detalhes em [`docs/app/cli_reservas.md`](docs/app/cli_reservas.md)):

```powershell
# 1. Listar agenda de uma sala em um dia (v_agenda_dia)
python -m app agenda --sala-codigo LAB-101 --data 2026-12-09

# 2. Criar reserva (criar_reserva)
python -m app criar --usuario-id 1 --sala-id 9 --inicio "2026-12-09 14:00-03" --fim "2026-12-09 16:00-03" --participantes 12 --finalidade "Aula Pratica BD"

# 3. Cancelar reserva (cancelar_reserva)
python -m app cancelar --reserva-id <ID> --usuario-id 1

# 4. Relatório mensal de ocupação via Materialized View (mv_ocupacao_mensal)
python -m app ocupacao --mes 2026-11
python -m app ocupacao --mes 2026-11 --sala-id 9 --fonte mv

# 4b. Taxa mensal em tempo real via function (taxa_ocupacao)
python -m app ocupacao --sala-id 9 --mes 2026-11
```

---

## 4. Conectar ao banco e rodar scripts SQL

Via `psql` dentro do container:

```bash
docker compose exec db psql -U postgres -d trabalho_db
```

Via cliente externo (DBeaver, extensão do VS Code, etc.):

| Campo   | Valor         |
| ------- | ------------- |
| Host    | `localhost`   |
| Porta   | `5432`        |
| Banco   | `trabalho_db` |
| Usuário | `postgres`    |
| Senha   | `postgres`    |

Executar um script SQL (preservando UTF-8):

```powershell
# Windows (PowerShell 5.1 — use cmd /c para evitar mojibake em acentos UTF-8)
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db\consultas_analiticas.sql"
```

```bash
# Linux / macOS / Git Bash
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db/consultas_analiticas.sql
```

---

## 5. Executar os testes

### Testes Python (unitários, integração real via `app_reservas` e concorrência)

```powershell
# Somente unitários offline (sem exigir PostgreSQL)
.\.venv\Scripts\python.exe -m unittest tests/test_cli_reservas.py -v

# Suíte completa (unitários + integração real CLI/Web + disputa em 2 sessões)
$env:TEST_APP_DATABASE_URL = "postgresql://app_reservas:app_reservas_dev@localhost:5432/trabalho_db"
$env:TEST_USUARIO_ID = "1"
$env:TEST_SALA_ID = "1"
$env:TEST_SALA_CODIGO = "A-101"
.\.venv\Scripts\python.exe -m unittest discover -s tests -v

# Demonstração visual de disputa concorrente com PIDs reais
.\.venv\Scripts\python.exe tests/test_concorrencia_reservas.py
```

### Testes SQL (`tests/test_*.sql`)

```powershell
# Windows (PowerShell)
Get-ChildItem tests\test_*.sql | Sort-Object Name | ForEach-Object {
  Write-Host "=== $($_.Name) ==="
  cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < tests\$($_.Name)"
  if ($LASTEXITCODE -ne 0) { break }
}
```

```bash
# Linux / macOS / Git Bash
for f in tests/test_*.sql; do
  echo "=== $f ==="
  docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < "$f" || break
done
```

---

## Comandos úteis do Docker

| Ação | Comando |
| --- | --- |
| Subir banco + interface web | `docker compose up -d --build` |
| Subir apenas o banco | `docker compose up -d db` |
| Resetar e recriar todo o banco (schema + seed + MV + índices + role) | `docker compose --profile tools run --rm reset-db` |
| Parar os containers | `docker compose stop` |
| Parar e remover os containers | `docker compose down` |
| Remover containers **e os dados** | `docker compose down -v` |
| Reiniciar o banco | `docker compose restart db` |

> `docker compose down -v` apaga o volume `postgres_data` e, com ele, todo o conteúdo do banco.

---

## Solução de problemas

- **Porta 5432 ou 8000 já em uso:** altere `POSTGRES_PORT` ou `WEB_PORT` no `.env` e rode `docker compose up -d` novamente.
- **Alteração em `POSTGRES_USER`/`POSTGRES_PASSWORD` não teve efeito:** essas variáveis só são aplicadas na criação do volume. Rode `docker compose down -v` e suba novamente.
- **Erro de build/pull do Docker com proxy corporativo/local (`x509: unknown authority`):** suba apenas o banco (`docker compose up -d db`) e rode a interface web localmente via `.venv` (`python -m app web`).
- **Acentos quebrados em mensagens de erro SQL no Windows PowerShell 5.1:** prefira `docker compose --profile tools run --rm reset-db` (roda UTF-8 dentro do container) ou `cmd /c "docker compose exec -T db psql ... < arquivo.sql"` em vez de `Get-Content ... | psql`.
