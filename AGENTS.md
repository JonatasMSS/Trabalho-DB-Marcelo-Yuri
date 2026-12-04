# AGENTS.md

Instruções para agentes de IA trabalhando neste repositório.

## Convenções de commit e PR

- Não adicionar rodapé de atribuição de ferramenta (ex: "Generated with ...") nas mensagens de commit nem na descrição de PRs.
- Não adicionar trailers `Co-Authored-By` de bots.
- Mensagens de commit e descrições de PR em português, curtas e diretas.

## Banco de dados

O PostgreSQL roda em Docker. Subir com:

```bash
cp .env.example .env
docker compose up -d
```

Verificar se está saudável:

```bash
docker compose ps
```

Rodar uma query de verificação:

```bash
docker compose exec -T db psql -U postgres -d trabalho_db -c "SELECT 1;"
```

Credenciais e porta ficam em `.env` (não versionado), com modelo em `.env.example`.
Os dados persistem no volume `postgres_data`; `docker compose down -v` apaga tudo.

## Aplicação

Python, dependências em `requirements.txt`. Conexão via `DATABASE_URL` do `.env`.
