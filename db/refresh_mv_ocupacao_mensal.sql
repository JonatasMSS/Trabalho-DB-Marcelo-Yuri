-- ============================================================================
-- Script administrativo de atualização da materialized view mensal (Issue #9)
--
-- Executar exclusivamente com role administrativa/proprietária (ex.: `postgres`),
-- sob demanda ou agendado (cron / Task Scheduler).
--
-- Execução via Docker (PowerShell):
--   Get-Content db/refresh_mv_ocupacao_mensal.sql -Raw -Encoding UTF8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db
--
-- Execução via Docker (Bash):
--   docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db/refresh_mv_ocupacao_mensal.sql
-- ============================================================================

SELECT
    materialized_view,
    modo,
    total_linhas,
    duracao_ms,
    atualizado_em AT TIME ZONE 'America/Sao_Paulo' AS atualizado_em_local
FROM fn_atualizar_mv_ocupacao_mensal(p_concorrente => TRUE);
