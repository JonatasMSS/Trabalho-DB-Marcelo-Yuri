# Documentação das Views Operacionais (`v_agenda_dia` e `v_reservas_usuario`)

**Arquivos relacionados:**
- Definição das views: [`db/views_reserva.sql`](../../db/views_reserva.sql)
- Roteiro de testes e validação: [`tests/test_views_reserva.sql`](../../tests/test_views_reserva.sql)
- Schema principal do banco: [`db/curupira_schema.sql`](../../db/curupira_schema.sql)

---

## 1. Visão Geral

As views **`v_agenda_dia`** e **`v_reservas_usuario`** expõem consultas prontas sobre o modelo normalizado (`reserva`, `sala`, `tipo_sala` e `usuario`) para atender às duas visões operacionais principais do sistema e permitir que a role de acesso mínimo da aplicação (`app_reservas`) leia dados apenas via `SELECT` nas views, sem acesso direto às tabelas base.

| View | Finalidade | Filtro embutido | Dados do usuário |
| :--- | :--- | :--- | :--- |
| **`v_agenda_dia`** | Consultar a grade de ocupação de uma sala em um dia | `WHERE r.status <> 'CANCELADA'` | Apenas `usuario_id` e `usuario_nome` |
| **`v_reservas_usuario`** | Listar todas as reservas de um usuário (histórico completo) | Nenhum (retorna `ATIVA`, `CANCELADA` e `CONCLUIDA`) | Inclui `id_vinculo`, `usuario_email`, `usuario_perfil`, `criado_em` e `atualizado_em` |

---

## 2. Contrato de Colunas

### 2.1. `v_agenda_dia`

| Coluna | Tipo | Origem | Observação |
| :--- | :--- | :--- | :--- |
| `reserva_id` | `INT` | `reserva.id` | Identificador da reserva. |
| `sala_id` | `INT` | `sala.id` | Chave para filtro por sala. |
| `sala_codigo` | `VARCHAR(20)` | `sala.codigo` | Código único da sala (ex.: `LAB-101`). |
| `sala_nome` | `VARCHAR(100)` | `sala.nome` | Nome descritivo da sala. |
| `bloco` | `VARCHAR(50)` | `sala.bloco` | Localização física. |
| `capacidade` | `INT` | `sala.capacidade` | Lotação máxima da sala. |
| `tipo_sala` | `VARCHAR(60)` | `tipo_sala.nome` | Categoria da sala. |
| `usuario_id` | `INT` | `usuario.id` | Identificador do responsável. |
| `usuario_nome` | `VARCHAR(120)` | `usuario.nome` | Nome exibido na agenda (sem e-mail/matrícula). |
| `data_local` | `DATE` | `(lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE` | Data civil no fuso local. |
| `inicio` | `TIMESTAMPTZ` | `lower(r.periodo)` | Início exato com fuso horário. |
| `fim` | `TIMESTAMPTZ` | `upper(r.periodo)` | Fim exato com fuso horário. |
| `periodo` | `TSTZRANGE` | `reserva.periodo` | Intervalo nativo para filtros de sobreposição (`&&`). |
| `qtd_participantes` | `INT` | `reserva.qtd_participantes` | Quantidade prevista de participantes. |
| `finalidade` | `VARCHAR(200)` | `reserva.finalidade` | Motivo da reserva. |
| `status` | `status_reserva_enum` | `reserva.status` | Apenas `'ATIVA'` ou `'CONCLUIDA'` (`'CANCELADA'` é filtrada na view). |

### 2.2. `v_reservas_usuario`

| Coluna | Tipo | Origem | Observação |
| :--- | :--- | :--- | :--- |
| `reserva_id` | `INT` | `reserva.id` | Identificador da reserva. |
| `usuario_id` | `INT` | `usuario.id` | Chave para filtro por usuário. |
| `id_vinculo` | `VARCHAR(20)` | `usuario.idVinculo` | Matrícula/vínculo (pode ser `NULL` para perfis não-aluno). |
| `usuario_nome` | `VARCHAR(120)` | `usuario.nome` | Nome completo do solicitante. |
| `usuario_email` | `email_institucional` | `usuario.email` | E-mail único do solicitante. |
| `usuario_perfil` | `perfil_usuario_enum` | `usuario.perfil` | `ALUNO`, `PROFESSOR`, `TECNICO` ou `ADMIN`. |
| `sala_id` | `INT` | `sala.id` | Identificador da sala. |
| `sala_codigo` | `VARCHAR(20)` | `sala.codigo` | Código único da sala. |
| `sala_nome` | `VARCHAR(100)` | `sala.nome` | Nome da sala. |
| `bloco` | `VARCHAR(50)` | `sala.bloco` | Bloco da sala. |
| `tipo_sala` | `VARCHAR(60)` | `tipo_sala.nome` | Categoria da sala. |
| `data_local` | `DATE` | `(lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE` | Data civil no fuso local. |
| `inicio` | `TIMESTAMPTZ` | `lower(r.periodo)` | Início exato com fuso horário. |
| `fim` | `TIMESTAMPTZ` | `upper(r.periodo)` | Fim exato com fuso horário. |
| `periodo` | `TSTZRANGE` | `reserva.periodo` | Intervalo nativo com fuso. |
| `qtd_participantes` | `INT` | `reserva.qtd_participantes` | Quantidade prevista de participantes. |
| `finalidade` | `VARCHAR(200)` | `reserva.finalidade` | Motivo da reserva. |
| `status` | `status_reserva_enum` | `reserva.status` | `'ATIVA'`, `'CANCELADA'` ou `'CONCLUIDA'`. |
| `criado_em` | `TIMESTAMPTZ` | `reserva.criado_em` | Momento da criação da reserva. |
| `atualizado_em` | `TIMESTAMPTZ` | `reserva.atualizado_em` | Momento da última alteração. |

---

## 3. Convenção de Data e Fuso Horário

O PostgreSQL armazena `TIMESTAMPTZ` e `TSTZRANGE` internamente em **UTC**. Uma reserva das `22:00` às `23:30` no horário de Brasília (`-03`) corresponde a `01:00`–`02:30` do **dia seguinte em UTC**.

Para evitar que reservas noturnas "pulem" para o dia seguinte em sessões configuradas em UTC (comum em containers Docker):

1. A coluna `data_local` aplica explicitamente `AT TIME ZONE 'America/Sao_Paulo'` antes do cast `::DATE`, mantendo o resultado estável independentemente do `TimeZone` da sessão.
2. Quando for necessário filtrar janelas arbitrárias (incluindo reservas que cruzem a meia-noite) ou aproveitar o índice GiST em `reserva.periodo`, recomenda-se o filtro por sobreposição de `TSTZRANGE` com fuso explícito (`&&`).

---

## 4. Exemplos de Consulta e Filtros

### 4.1. Agenda de uma sala em um dia específico (por `data_local`)
```sql
SELECT
    reserva_id,
    sala_codigo,
    inicio AT TIME ZONE 'America/Sao_Paulo' AS inicio_local,
    fim    AT TIME ZONE 'America/Sao_Paulo' AS fim_local,
    usuario_nome,
    finalidade,
    status
FROM v_agenda_dia
WHERE sala_id = 1
  AND data_local = DATE '2026-12-10'
  AND status = 'ATIVA'
ORDER BY inicio ASC;
```

### 4.2. Agenda de uma sala por janela de dia com fuso explícito (`TSTZRANGE`)
```sql
SELECT
    reserva_id,
    sala_codigo,
    inicio,
    fim,
    usuario_nome,
    finalidade,
    status
FROM v_agenda_dia
WHERE sala_codigo = 'LAB-101'
  AND periodo && tstzrange(
      '2026-12-10 00:00:00-03'::TIMESTAMPTZ,
      '2026-12-11 00:00:00-03'::TIMESTAMPTZ,
      '[)'
  )
ORDER BY inicio ASC;
```

### 4.3. Histórico completo de reservas de um usuário (filtrando status opcionalmente)
```sql
SELECT
    reserva_id,
    sala_codigo,
    sala_nome,
    data_local,
    inicio AT TIME ZONE 'America/Sao_Paulo' AS inicio_local,
    fim    AT TIME ZONE 'America/Sao_Paulo' AS fim_local,
    status,
    finalidade
FROM v_reservas_usuario
WHERE usuario_id = 10
  AND status IN ('ATIVA', 'CONCLUIDA')
ORDER BY inicio DESC;
```

### 4.4. Busca por matrícula (`id_vinculo`) ou e-mail institucional
```sql
SELECT reserva_id, sala_codigo, data_local, status, finalidade
FROM v_reservas_usuario
WHERE usuario_email = 'aluno@instituicao.edu.br'
  AND status = 'CANCELADA'
ORDER BY atualizado_em DESC;
```

---

## 5. Roteiro de Testes e Execução via Docker

O arquivo [`tests/test_views_reserva.sql`](../../tests/test_views_reserva.sql) executa validações automatizadas dentro de `BEGIN ... ROLLBACK;` (sem persistir dados fictícios), cobrindo:

1. Filtro por **sala + dia local** em `v_agenda_dia`, verificando isolamento entre salas.
2. Ocultação automática de reservas `'CANCELADA'` em `v_agenda_dia` e filtros por `'ATIVA'` e `'CONCLUIDA'`.
3. **Caso de borda de fuso horário:** reserva às `22:00-03` (`01:00+00` do dia seguinte), validada inclusive com `SET LOCAL TIME ZONE 'UTC'` e via sobreposição `TSTZRANGE`.
4. Listagem em `v_reservas_usuario` por `usuario_id`, `id_vinculo` e `usuario_email`, confirmando visibilidade de todos os status (`ATIVA`, `CANCELADA`, `CONCLUIDA`) e filtros combinados por sala e data.

### Comandos (Windows `cmd /c` — preserva UTF-8)

```powershell
# 1. Subir o PostgreSQL (caso ainda não esteja rodando)
if (-not (Test-Path .env)) { Copy-Item .env.example .env }
docker compose up -d

# 2. Aplicar o schema (se ainda não aplicado)
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db\curupira_schema.sql"

# 3. Criar/atualizar as views
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db\views_reserva.sql"

# 4. Executar o roteiro de testes
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < tests\test_views_reserva.sql"
```
