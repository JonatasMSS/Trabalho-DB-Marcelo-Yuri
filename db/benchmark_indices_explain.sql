-- ============================================================================
-- Roteiro reproduzível de medição EXPLAIN (ANALYZE, BUFFERS) (Issue #13)
--
-- Objetivo:
--   Executar as mesmas consultas, com exatamente os mesmos parâmetros e dados,
--   tanto ANTES quanto DEPOIS da aplicação de `db/indices_desempenho.sql`,
--   registrando os planos completos, buffers lidos e tempos de execução.
--
-- Pré-requisitos:
--   - Schema (`db/curupira_schema.sql`), views (`db/views_reserva.sql`) e
--     seed (`db/seed.sql`) já aplicados em `trabalho_db`.
--
-- Como usar (PowerShell):
--   # 1) Medir ANTES (sem os dois índices adicionais):
--   Get-Content db/benchmark_indices_explain.sql -Raw -Encoding UTF8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db
--
--   # 2) Criar os dois índices adicionais:
--   Get-Content db/indices_desempenho.sql -Raw -Encoding UTF8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db
--
--   # 3) Medir DEPOIS (com os mesmos dados e parâmetros):
--   Get-Content db/benchmark_indices_explain.sql -Raw -Encoding UTF8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db
-- ============================================================================

\pset pager off

\echo '============================================================================'
\echo 'CONTEXTO DO BANCO E ÍNDICES ATUAIS EM reserva'
\echo '============================================================================'
SELECT
    current_database()                                          AS banco,
    version()                                                   AS versao_postgres,
    (SELECT COUNT(*) FROM reserva)                              AS total_reservas,
    pg_size_pretty(pg_relation_size('reserva'))                 AS tamanho_heap_reserva,
    pg_size_pretty(pg_indexes_size('reserva'))                  AS tamanho_indices_reserva;

SELECT
    indexname,
    pg_size_pretty(pg_relation_size(indexname::regclass))       AS tamanho,
    indexdef
FROM pg_indexes
WHERE schemaname = 'public'
  AND tablename = 'reserva'
ORDER BY indexname;

-- Aquecimento de cache (warm-up) para reduzir ruído de leitura fria entre execuções
SELECT COUNT(*) AS warmup_reservas FROM reserva;
SELECT COUNT(*) AS warmup_usuarios FROM usuario;
SELECT COUNT(*) AS warmup_salas    FROM sala;

\echo ''
\echo '============================================================================'
\echo 'CONSULTA 1 — Agenda mensal da sala LAB-101 (2026-11) via v_agenda_dia'
\echo 'Parâmetros fixos: sala_codigo = LAB-101, janela [2026-11-01, 2026-12-01) -03'
\echo '============================================================================'
EXPLAIN (ANALYZE, BUFFERS)
SELECT
    reserva_id,
    sala_codigo,
    data_local,
    inicio,
    fim,
    usuario_nome,
    qtd_participantes,
    finalidade,
    status
FROM v_agenda_dia
WHERE sala_codigo = 'LAB-101'
  AND periodo && tstzrange(
      '2026-11-01 00:00:00-03'::TIMESTAMPTZ,
      '2026-12-01 00:00:00-03'::TIMESTAMPTZ,
      '[)'
  )
ORDER BY inicio ASC;

\echo ''
\echo '============================================================================'
\echo 'CONSULTA 2 — Histórico recente (20 últimas) do usuário id=1 via v_reservas_usuario'
\echo 'Parâmetros fixos: usuario_id = 1, ORDER BY inicio DESC LIMIT 20'
\echo '============================================================================'
EXPLAIN (ANALYZE, BUFFERS)
SELECT
    reserva_id,
    sala_codigo,
    sala_nome,
    data_local,
    inicio,
    fim,
    status,
    finalidade
FROM v_reservas_usuario
WHERE usuario_id = 1
ORDER BY inicio DESC
LIMIT 20;

\echo ''
\echo '============================================================================'
\echo 'CONTROLE / RESSALVA DO PLANEJADOR — Consulta 2 SEM LIMIT (todas as reservas do usuário id=1)'
\echo 'Demonstra a troca do planejador entre Index Scan (com LIMIT) e Bitmap Heap Scan (sem LIMIT)'
\echo '============================================================================'
EXPLAIN (ANALYZE, BUFFERS)
SELECT
    reserva_id,
    sala_codigo,
    sala_nome,
    data_local,
    inicio,
    fim,
    status,
    finalidade
FROM v_reservas_usuario
WHERE usuario_id = 1
ORDER BY inicio DESC;
