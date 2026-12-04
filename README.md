# Trabalho-DB-Marcelo-Yuri

Projeto de banco de dados com PostgreSQL rodando em Docker e aplicação em Python.

## Pré-requisitos

- [Docker](https://docs.docker.com/get-docker/) com Docker Compose (v2)
- Python 3.10+

## 1. Configurar variáveis de ambiente

Copie o arquivo de exemplo e ajuste os valores se quiser:

```bash
cp .env.example .env
```

No Windows (PowerShell):

```powershell
Copy-Item .env.example .env
```

O arquivo `.env` não é versionado.

## 2. Subir o PostgreSQL

```bash
docker compose up -d
```

O banco fica disponível em `localhost:5432` (ou na porta definida em `POSTGRES_PORT`).

Verificar se está saudável:

```bash
docker compose ps
```

Acompanhar os logs:

```bash
docker compose logs -f db
```

## 3. Conectar ao banco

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

Executar um arquivo SQL no banco:

```bash
docker compose exec -T db psql -U postgres -d trabalho_db < caminho/para/script.sql
```

## 4. Rodar a aplicação Python

Crie e ative um ambiente virtual:

```bash
python -m venv .venv
source .venv/bin/activate      # Linux/macOS
.venv\Scripts\activate         # Windows
```

Instale as dependências:

```bash
pip install -r requirements.txt
```

A conexão usa a variável `DATABASE_URL` do `.env`.

## Comandos úteis do Docker

| Ação                              | Comando                     |
| --------------------------------- | --------------------------- |
| Subir em background               | `docker compose up -d`      |
| Parar os containers               | `docker compose stop`       |
| Parar e remover os containers     | `docker compose down`       |
| Remover containers **e os dados** | `docker compose down -v`    |
| Reiniciar o banco                 | `docker compose restart db` |

> `docker compose down -v` apaga o volume `postgres_data` e, com ele, todo o conteúdo do banco.

## Solução de problemas

- **Porta 5432 já em uso**: há um PostgreSQL instalado localmente. Altere `POSTGRES_PORT` no `.env` (ex: `5433`) e rode `docker compose up -d` de novo.
- **Alteração em `POSTGRES_USER`/`POSTGRES_PASSWORD` não teve efeito**: essas variáveis só são aplicadas na criação do volume. Rode `docker compose down -v` e suba novamente.
- **`docker: command not found`**: o Docker não está instalado ou o Docker Desktop não está em execução.
