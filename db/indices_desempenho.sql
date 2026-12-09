-- ============================================================================
-- Índices adicionais de desempenho na tabela `reserva` (Issue #13)
--
-- Pré-requisitos:
--   1. Schema principal aplicado via `db/curupira_schema.sql` (inclui `btree_gist`)
--   2. Views operacionais aplicadas via `db/views_reserva.sql` (`v_agenda_dia`,
--      `v_reservas_usuario`)
--   3. (Recomendado) Seed populado via `db/seed.sql`
--
-- Importante (regra do enunciado):
--   Estes dois índices são adicionais e explícitos para otimização de consulta;
--   não contabilizam índices criados automaticamente por PK, UNIQUE ou EXCLUDE.
--
-- Ordem recomendada de execução:
--   1. db/curupira_schema.sql
--   2. db/log_reserva_trigger.sql
--   3. db/regras_negocio_reserva_triggers.sql
--   4. db/reserva_functions.sql
--   5. db/views_reserva.sql
--   6. db/seed.sql
--   7. db/indices_desempenho.sql
--   8. tests/test_indices_desempenho.sql
--
-- Execução via Docker:
--   PowerShell:
--     Get-Content db/indices_desempenho.sql -Raw -Encoding UTF8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db
--   Bash:
--     docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db/indices_desempenho.sql
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Índice GiST parcial composto para agenda e ocupação por sala/janela
--
-- Alvo:
--   - `v_agenda_dia` filtrada por sala e sobreposição de intervalo (`&&`)
--   - `taxa_ocupacao(p_sala_id, p_mes)` (Issue #9), que consulta reservas
--     com `status <> 'CANCELADA'` e `periodo && janela_mes`
--
-- Por que o índice da constraint `ex_reserva_sem_conflito` não atende:
--   A constraint EXCLUDE possui predicado parcial `WHERE (status = 'ATIVA')`.
--   Consultas de agenda histórica e ocupação mensal exigem reservas tanto
--   `'ATIVA'` quanto `'CONCLUIDA'` (`status <> 'CANCELADA'`), tornando
--   `ex_reserva_sem_conflito` inelegível para o planejador.
-- ----------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_reserva_sala_periodo_validas_gist
    ON reserva USING gist (sala_id, periodo)
    WHERE status <> 'CANCELADA'::status_reserva_enum;

COMMENT ON INDEX idx_reserva_sala_periodo_validas_gist IS
    'Índice GiST parcial (btree_gist) para acelerar buscas por sala_id e sobreposição de periodo (&&) em reservas válidas (ATIVA e CONCLUIDA), atendendo v_agenda_dia e taxa_ocupacao.';

-- ----------------------------------------------------------------------------
-- 2. Índice B-tree composto com expressão funcional para histórico por usuário
--
-- Alvo:
--   - `v_reservas_usuario` filtrada por `usuario_id` e ordenada cronologicamente
--     da reserva mais recente para a mais antiga (`ORDER BY inicio DESC`),
--     especialmente com paginação (`LIMIT`).
--
-- Por que os índices existentes não atendem:
--   - O PostgreSQL não cria índice automático sobre chaves estrangeiras
--     (`fk_reserva_usuario`).
--   - O índice parcial `idx_reserva_usuario_ativas` (das triggers de negócio)
--     cobre apenas `WHERE status = 'ATIVA'`, não atendendo ao histórico
--     completo (`ATIVA`, `CONCLUIDA` e `CANCELADA`).
--   - Incluir `lower(periodo) DESC` na segunda chave alinha o índice à coluna
--     `inicio` de `v_reservas_usuario`, eliminando a ordenação (`Sort`) em
--     consultas ordenadas com `LIMIT`.
-- ----------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_reserva_usuario_inicio
    ON reserva (usuario_id, lower(periodo) DESC);

COMMENT ON INDEX idx_reserva_usuario_inicio IS
    'Índice B-tree composto com expressão funcional para acelerar a listagem cronológica de reservas por usuário em v_reservas_usuario (ORDER BY lower(periodo) DESC).';

-- Atualiza estatísticas da tabela `reserva` (incluindo a expressão `lower(periodo)`)
-- para que o planejador estime seletividade e custos com precisão.
ANALYZE reserva;
