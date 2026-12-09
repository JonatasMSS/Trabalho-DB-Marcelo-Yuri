-- ============================================================================
-- Reset e inicialização completa do banco Curupira em uma única execução.
-- Reseta o schema `public` e aplica todos os scripts na ordem oficial (UTF-8).
--
-- Uso via Docker (reset completo):
--   docker compose --profile tools run --rm reset-db
--
-- Ou direto no container em execução:
--   docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db -f /db/init_all.sql
-- ============================================================================

\set ON_ERROR_STOP on

DROP SCHEMA IF EXISTS public CASCADE;
CREATE SCHEMA public;

\ir curupira_schema.sql
\ir log_reserva_trigger.sql
\ir regras_negocio_reserva_triggers.sql
\ir reserva_functions.sql
\ir views_reserva.sql
\ir taxa_ocupacao.sql
\ir seed.sql
\ir refresh_mv_ocupacao_mensal.sql
\ir indices_desempenho.sql
\ir role_app_reservas.sql
