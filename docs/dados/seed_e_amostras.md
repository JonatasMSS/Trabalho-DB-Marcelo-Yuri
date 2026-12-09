# Seed Reproduzível, Contagens e Amostras de Demonstração (Issue #8)

**Arquivos relacionados:**
- Script de carga reproduzível: [`db/seed.sql`](../../db/seed.sql)
- Script de validação automatizada, contagens e amostras: [`tests/test_seed.sql`](../../tests/test_seed.sql)
- Schema principal: [`db/curupira_schema.sql`](../../db/curupira_schema.sql)
- Trigger de auditoria: [`db/log_reserva_trigger.sql`](../../db/log_reserva_trigger.sql)

---

## 1. Visão Geral e Volumes Gerados

O script [`db/seed.sql`](../../db/seed.sql) popula todas as 7 tabelas do sistema **Curupira** de forma reproduzível e atômica, persistindo **12.065 reservas válidas** com `generate_series()` e `random()` sem violar nenhuma constraint declarativa (`PK`, `FK`, `UNIQUE`, `CHECK`, `DOMAIN`, `ENUM`, `EXCLUDE USING gist`) nem as triggers do banco (auditoria da Issue #4 e regras de negócio da Issue #5).

### 1.1. Resumo de Contagens Persistidas

| Tabela | Total de Registros | Observação |
| :--- | ---: | :--- |
| `tipo_sala` | **5** | Categorias com `duracao_maxima_horas` variando entre `2` e `8` horas |
| `sala` | **24** | **22 ativas** e **2 inativas** (`A-104` e `LAB-106`) para demonstrar *soft delete* |
| `recurso` | **15** | Catálogo em 6 categorias (`Audiovisual`, `Informática`, `Conectividade`, `Climatização`, `Mobiliário`, `Acessibilidade`) |
| `sala_recurso` | **146** | Vínculos N:N coerentes por tipo de sala, com `quantidade` e `observacao` |
| `usuario` | **150** | **145 ativos** e **5 inativos** (`110 ALUNO`, `25 PROFESSOR`, `10 TECNICO`, `5 ADMIN`) |
| `reserva` | **12.065** | `10.033 CONCLUIDA` (83,16%), `1.830 CANCELADA` (15,17%), `202 ATIVA` (1,67%) |
| `log_reserva` | **12.120** | `12.065 INSERT (CRIACAO)`, `25 UPDATE (ATUALIZACAO)`, `30 UPDATE (CANCELAMENTO)` |

### 1.2. Distribuição de Usuários por Perfil

| Perfil | Ativos | Inativos | Total | Observação sobre `idVinculo` |
| :--- | ---: | ---: | ---: | :--- |
| `ALUNO` | 106 | 4 | 110 | 100% preenchido (`ck_usuario_matricula_por_perfil`) |
| `PROFESSOR` | 24 | 1 | 25 | 20 preenchidos e 5 `NULL` (exercita regra condicional) |
| `TECNICO` | 10 | 0 | 10 | 8 preenchidos e 2 `NULL` |
| `ADMIN` | 5 | 0 | 5 | 3 preenchidos e 2 `NULL` |

### 1.3. Distribuição de Salas por Tipo

| Tipo de Sala | Duração Máxima | Ativas | Inativas | Total |
| :--- | :---: | ---: | ---: | ---: |
| Sala de Aula | 4h | 7 | 1 (`A-104`) | 8 |
| Laboratório de Informática | 4h | 5 | 1 (`LAB-106`) | 6 |
| Laboratório Especializado | 6h | 4 | 0 | 4 |
| Sala de Reunião | 2h | 4 | 0 | 4 |
| Auditório | 8h | 2 | 0 | 2 |

---

## 2. Boas Práticas de Banco de Dados Aplicadas

Para facilitar o entendimento e a apresentação oral do projeto, abaixo estão as principais decisões técnicas adotadas em [`db/seed.sql`](../../db/seed.sql):

1. **Atomicidade (`BEGIN; ... COMMIT;`):**
   Todo o seed roda em uma única transação. Se qualquer linha violar uma constraint ou trigger, o PostgreSQL desfaz tudo automaticamente (*all-or-nothing*), evitando que o banco fique "meio populado".
2. **Reprodutibilidade determinística (`setseed(0.2026)` + `ORDER BY` explícito + `TRUNCATE ... RESTART IDENTITY CASCADE`):**
   - `setseed(0.2026)` fixa a semente do gerador pseudoaleatório `random()`, fazendo execuções repetidas gerarem a mesma distribuição.
   - Cláusulas `ORDER BY` explícitas antes dos `INSERT ... SELECT` garantem até os mesmos IDs sequenciais entre execuções.
   - `TRUNCATE ... RESTART IDENTITY CASCADE` limpa dados anteriores e reinicia as sequências (`SERIAL`/`BIGSERIAL`) em ambiente de desenvolvimento/testes. *(Em produção, nunca se usa `TRUNCATE` em scripts de migração.)*
3. **Grade de blocos disjuntos (zero conflitos sem gambiarras):**
   Em vez de inserir datas totalmente aleatórias e ignorar erros com `ON CONFLICT DO NOTHING`, o histórico (`Lote A`) divide cada dia útil (segunda a sábado) em 3 macro-blocos disjuntos (`08–12`, `13–17`, `17–21`). Cada macro-bloco recebe ou 1 reserva longa (`3h–4h`, apenas para tipos com `duracao_maxima_horas >= 4`) ou 2 sub-slots independentes de até `2h`. Isso garante **matematicamente zero sobreposição** em reservas `CONCLUIDA` e `ATIVA`, além de demonstrar horários adjacentes (ex.: `[08:00, 10:00)` e `[10:00, 12:00)`).
4. **Intervalos `TSTZRANGE` semiabertos `'[)'` e fuso `America/Sao_Paulo`:**
   Todas as reservas usam `tstzrange(inicio, inicio + make_interval(hours => duracao), '[)')`. O limite semiaberto `'[)'` evita conflito falso em horários encostados (`10:00` termina uma reserva e inicia a seguinte), e calcular `fim` somando `make_interval` ao `TIMESTAMPTZ` de início garante duração exata mesmo diante de eventuais mudanças de horário de verão.
5. **Triggers mantidas ativas durante a carga:**
   Nenhuma trigger foi desabilitada durante o seed. As 12.065 reservas passam integralmente pela constraint `EXCLUDE USING gist`, pela trigger de auditoria (`trg_auditar_reserva`) e pelas 3 triggers de regras de negócio (Issue #5: capacidade/elegibilidade, duração máxima e limite de 3 reservas ativas futuras por usuário).
6. **Atualização de estatísticas após carga em lote (`ANALYZE`):**
   Após o `COMMIT`, o script executa `ANALYZE` nas 7 tabelas. No PostgreSQL, o planejador de consultas depende dessas estatísticas (cardinalidade, distribuição de valores) para escolher bons planos de execução — essencial para as análises de `EXPLAIN ANALYZE` (Issue #13).

---

## 3. Como Executar e Validar via Docker

### Ordem recomendada dos scripts

1. `db/curupira_schema.sql` — cria extensão `btree_gist`, tipos, domínio, tabelas e constraints.
2. `db/log_reserva_trigger.sql` — instala a trigger de auditoria `trg_auditar_reserva`.
3. `db/regras_negocio_reserva_triggers.sql` e `db/views_reserva.sql` — instala as triggers de negócio e as views operacionais.
4. `db/seed.sql` — popula o banco com os cadastros e 12.065 reservas.
5. `tests/test_seed.sql` — exibe contagens, amostras das 4 funcionalidades e executa asserções automatizadas.

### Comandos (Windows `cmd /c` — preserva UTF-8)

```powershell
# Garantir PostgreSQL em execução
if (-not (Test-Path .env)) { Copy-Item .env.example .env }
docker compose up -d

# Popular o banco (reproduzível)
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db\seed.sql"

# Validar integridade, contagens e amostras das 4 funcionalidades (somente leitura)
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < tests\test_seed.sql"
```

### Comandos (Bash — Linux/macOS)

```bash
docker compose up -d
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db/seed.sql
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < tests/test_seed.sql
```

> A flag `-v ON_ERROR_STOP=1` é uma boa prática no `psql`: faz o comando interromper imediatamente com código de saída diferente de zero se qualquer instrução ou asserção falhar.

---

## 4. Amostras para Demonstrar as Quatro Funcionalidades

Os exemplos abaixo foram obtidos diretamente da execução de [`tests/test_seed.sql`](../../tests/test_seed.sql) sobre os dados persistidos em `trabalho_db` (com data-base `2026-12-05`, projetando a agenda de demonstração para `2026-12-06`).

### 4.1. Funcionalidade 1 — Agenda de Sala/Dia (`v_agenda_dia`)

A sala `LAB-101` em `data_base + 1` (`2026-12-06`) possui 3 reservas ativas visíveis, **1 faixa livre das 14:00 às 16:00** (pronta para criar nova reserva) e **1 reserva cancelada das 19:00 às 21:00** (corretamente ocultada da agenda):

| `reserva_id` | `sala_codigo` | `data_local` | Início | Fim | Solicitante | Participantes | Finalidade | Status |
| ---: | :--- | :--- | :---: | :---: | :--- | ---: | :--- | :--- |
| 11834 | `LAB-101` | `2026-12-06` | `08:00` | `10:00` | Prof. Carlos Eduardo Mendes | 28 | Aula prática de Banco de Dados II | `ATIVA` |
| 11836 | `LAB-101` | `2026-12-06` | `10:00` | `12:00` | Lucas Almeida | 12 | Monitoria de SQL e Modelagem Relacional | `ATIVA` |
| 11840 | `LAB-101` | `2026-12-06` | `16:00` | `18:00` | Mariana Costa | 20 | Oficina de PostgreSQL, GiST e Índices | `ATIVA` |

### 4.2. Funcionalidade 2 — Criar Reserva (`criar_reserva`)

Os usuários curados (IDs `1..6`) cobrem todos os cenários de criação (sucesso, limite de 3 ativas futuras e usuário inativo):

| `usuario_id` | Nome | E-mail | Perfil | Ativo | Ativas Futuras | Situação para `criar_reserva` |
| ---: | :--- | :--- | :--- | :---: | ---: | :--- |
| 1 | Lucas Almeida | `lucas.almeida@curupira.edu.br` | `ALUNO` | `true` | 2 | **Elegível** (pode reservar `LAB-101` amanhã 14:00–16:00) |
| 2 | Mariana Costa | `mariana.costa@curupira.edu.br` | `ALUNO` | `true` | 2 | **Elegível** |
| 3 | Prof. Carlos Eduardo Mendes | `carlos.mendes@curupira.edu.br` | `PROFESSOR` | `true` | 3 | **No limite (3/3)** — tentar uma 4ª demonstra bloqueio da trigger |
| 4 | Fernanda Ribeiro | `fernanda.ribeiro@curupira.edu.br` | `TECNICO` | `true` | 2 | **Elegível** |
| 5 | Administrador Curupira | `admin@curupira.edu.br` | `ADMIN` | `true` | 2 | **Elegível** |
| 6 | Rafael Souza (Egresso) | `rafael.souza.inativo@curupira.edu.br` | `ALUNO` | `false` | 0 | **Bloqueado** (usuário inativo) |

> Para demonstrar conflito GiST (`ex_reserva_sem_conflito`), basta tentar reservar `LAB-101` em `2026-12-06` das `08:00` às `10:00` (ou `09:00` às `11:00`). Para demonstrar sala inativa, utilize `A-104` ou `LAB-106`.

### 4.3. Funcionalidade 3 — Cancelar Reserva (`cancelar_reserva`) e Auditoria (`log_reserva`)

Reservas ativas futuras prontas para testar cancelamento:

| `reserva_id` | `sala_codigo` | Solicitante | `data_local` | Horário | Status | Finalidade |
| ---: | :--- | :--- | :--- | :---: | :--- | :--- |
| 11836 | `LAB-101` | Lucas Almeida | `2026-12-06` | `10:00–12:00` | `ATIVA` | Monitoria de SQL e Modelagem Relacional |
| 11838 | `REU-302` | Mariana Costa | `2026-12-06` | `14:00–15:00` | `ATIVA` | Revisão do trabalho de banco de dados |
| 11839 | `A-101` | Lucas Almeida | `2026-12-06` | `16:00–18:00` | `ATIVA` | Grupo de estudos para apresentação final |
| 11840 | `LAB-101` | Mariana Costa | `2026-12-06` | `16:00–18:00` | `ATIVA` | Oficina de PostgreSQL, GiST e Índices |

Amostra de cancelamentos já executados via `UPDATE` no Lote E do seed e registrados automaticamente em `log_reserva`:

| `log_id` | `reserva_id` | Operação | `status_anterior` | `status_novo` | Evento | Finalidade |
| ---: | ---: | :--- | :--- | :--- | :--- | :--- |
| 12091 | 11841 | `UPDATE` | `ATIVA` | `CANCELADA` | `CANCELAMENTO` | Treinamento técnico (cancelado em demonstração) |
| 12092 | 11871 | `UPDATE` | `ATIVA` | `CANCELADA` | `CANCELAMENTO` | Reunião acadêmica agendada |
| 12093 | 11872 | `UPDATE` | `ATIVA` | `CANCELADA` | `CANCELAMENTO` | Aula programada do calendário acadêmico |

### 4.4. Funcionalidade 4 — Ocupação por Sala/Mês (`taxa_ocupacao` / MV Mensal)

Amostra das salas mais ocupadas no mês calendário anterior (`2026-11`), separando reservas válidas (`status <> 'CANCELADA'`) de canceladas (que não entram nas horas ocupadas):

| Mês | Sala | Tipo | Ativa | Válidas | Canceladas | Horas Ocupadas | Taxa de Ocupação (%) |
| :--- | :--- | :--- | :---: | ---: | ---: | ---: | ---: |
| `2026-11` | `LAB-101` | Laboratório de Informática | `true` | 50 | 11 | 93,00 | 31,00% |
| `2026-11` | `LAB-102` | Laboratório de Informática | `true` | 48 | 6 | 91,00 | 30,33% |
| `2026-11` | `A-103` | Sala de Aula | `true` | 50 | 9 | 89,00 | 29,67% |
| `2026-11` | `A-102` | Sala de Aula | `true` | 44 | 10 | 85,00 | 28,33% |
| `2026-11` | `LAB-104` | Laboratório de Informática | `true` | 44 | 3 | 85,00 | 28,33% |
| `2026-11` | `AUD-02` | Auditório | `true` | **0** | **0** | **0,00** | **0,00%** *(caso-limite mês vazio)* |

---

## 5. Validações Executadas

- **Persistência em `trabalho_db` (`postgres:16-alpine`):** `db/seed.sql` executou em ~2,5s com `ON_ERROR_STOP=1`, persistindo **12.065 reservas** e **12.120 registros de auditoria**.
- **Reprodutibilidade:** duas execuções consecutivas de `db/seed.sql` produziram exatamente as mesmas contagens e os mesmos `reserva_id`s.
- **Compatibilidade integral com Triggers #4 e #5:** testado em banco isolado contendo simultaneamente `db/curupira_schema.sql`, `db/log_reserva_trigger.sql` e `db/regras_negocio_reserva_triggers.sql` (PR #20), passando todas as 4 triggers (`trg_auditar_reserva`, `trg_reserva_01_capacidade_e_elegibilidade`, `trg_reserva_02_duracao_maxima` e `trg_reserva_03_limite_ativas_futuras`) em ~2,2s sem nenhuma violação.
- **Compatibilidade com Views #7:** consultado via `v_agenda_dia` e `v_reservas_usuario` em `trabalho_db` sem erros.
- **Regressão:** `tests/test_log_reserva_trigger.sql` executado sobre o banco já populado sem falhas (`ROLLBACK` preservando os dados do seed).
