-- ============================================================================
-- Cinco Consultas Analíticas do Sistema Curupira (Issue #10)
--
-- Cobertura obrigatória de recursos SQL:
--   1. JOIN (múltiplos INNER JOIN + LEFT JOIN)
--   2. GROUP BY / HAVING (agregação condicional + filtro pós-agregação)
--   3. Subconsulta (correlacionada com EXISTS, escalar no SELECT e no HAVING
--      com tabela derivada no FROM)
--   4. CTE (Common Table Expressions encadeadas com WITH)
--   5. Window Function (RANK() OVER, SUM() OVER e FIRST_VALUE() OVER)
--
-- Pré-requisitos:
--   1. Schema aplicado via `db/curupira_schema.sql`
--   2. Trigger de auditoria aplicada via `db/log_reserva_trigger.sql`
--   3. Seed populado via `db/seed.sql` (12.065 reservas)
--
-- Execução via Docker (somente leitura):
--   PowerShell:
--     Get-Content db/consultas_analiticas.sql -Raw -Encoding UTF8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db
--   Bash:
--     docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db/consultas_analiticas.sql
-- ============================================================================

-- ============================================================================
-- CONSULTA 1 — JOIN (Múltiplos INNER JOIN e LEFT JOIN)
-- Pergunta de negócio:
--   Quais reservas ativas futuras operam com alta lotação (>= 92% da
--   capacidade da sala), quem são os solicitantes, em qual infraestrutura
--   ocorrerão e qual o registro de criação correspondente na auditoria?
--
-- Tabelas envolvidas (5): reserva, usuario, sala, tipo_sala, log_reserva.
-- Destaque técnico:
--   - INNER JOIN nas chaves estrangeiras obrigatórias (reserva -> usuario,
--     reserva -> sala -> tipo_sala).
--   - LEFT JOIN em log_reserva (operacao = 'INSERT') para anexar a trilha
--     de auditoria sem descartar a reserva caso o log não exista.
-- ============================================================================
SELECT
    r.id                                                                   AS reserva_id,
    (lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE              AS data_local,
    TO_CHAR(lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo', 'HH24:MI')
        || '-'
        || TO_CHAR(upper(r.periodo) AT TIME ZONE 'America/Sao_Paulo', 'HH24:MI')
                                                                           AS horario_local,
    ROUND(
        (EXTRACT(EPOCH FROM (upper(r.periodo) - lower(r.periodo))) / 3600.0)::NUMERIC,
        1
    )                                                                      AS duracao_horas,
    s.codigo                                                               AS sala_codigo,
    s.bloco,
    ts.nome                                                                AS tipo_sala,
    u.nome                                                                 AS solicitante,
    u.perfil,
    r.qtd_participantes,
    s.capacidade,
    ROUND(100.0 * r.qtd_participantes / s.capacidade, 1)                   AS lotacao_pct,
    lr.operacao                                                            AS auditoria_op,
    lr.dados_snapshot ->> 'evento'                                         AS auditoria_evento
FROM reserva r
INNER JOIN usuario u
    ON u.id = r.usuario_id
INNER JOIN sala s
    ON s.id = r.sala_id
INNER JOIN tipo_sala ts
    ON ts.id = s.tipo_sala_id
LEFT JOIN log_reserva lr
    ON lr.reserva_id = r.id
   AND lr.operacao = 'INSERT'
WHERE r.status = 'ATIVA'
  AND (r.qtd_participantes::NUMERIC / s.capacidade) >= 0.92
ORDER BY lotacao_pct DESC, lower(r.periodo) ASC, r.id ASC;


-- ============================================================================
-- CONSULTA 2 — GROUP BY e HAVING
-- Pergunta de negócio:
--   Entre os grupos de bloco e tipo de sala com alto volume operacional
--   (>= 1.000 reservas registradas), quais apresentam taxa de cancelamento
--   igual ou superior ao patamar de atenção de 14%?
--
-- Tabelas envolvidas (3): sala, tipo_sala, reserva.
-- Destaque técnico:
--   - GROUP BY s.bloco, ts.nome com agregações condicionais FILTER (WHERE ...).
--   - HAVING filtrando métricas pós-agregação (volume total >= 1.000 e taxa
--     de cancelamento >= 14,0%), algo impossível na cláusula WHERE.
-- ============================================================================
SELECT
    s.bloco,
    ts.nome                                                                AS tipo_sala,
    COUNT(DISTINCT s.id)                                                   AS qtd_salas,
    COUNT(r.id)                                                            AS total_reservas,
    COUNT(r.id) FILTER (WHERE r.status = 'CONCLUIDA')                      AS concluidas,
    COUNT(r.id) FILTER (WHERE r.status = 'ATIVA')                          AS ativas,
    COUNT(r.id) FILTER (WHERE r.status = 'CANCELADA')                      AS canceladas,
    ROUND(
        100.0 * COUNT(r.id) FILTER (WHERE r.status = 'CANCELADA')
        / NULLIF(COUNT(r.id), 0),
        2
    )                                                                      AS taxa_cancelamento_pct,
    ROUND(
        COALESCE(
            SUM(EXTRACT(EPOCH FROM (upper(r.periodo) - lower(r.periodo))) / 3600.0)
            FILTER (WHERE r.status <> 'CANCELADA'),
            0
        )::NUMERIC,
        2
    )                                                                      AS horas_ocupadas,
    ROUND(
        AVG(100.0 * r.qtd_participantes / s.capacidade)
        FILTER (WHERE r.status <> 'CANCELADA')::NUMERIC,
        1
    )                                                                      AS lotacao_media_pct
FROM sala s
INNER JOIN tipo_sala ts
    ON ts.id = s.tipo_sala_id
LEFT JOIN reserva r
    ON r.sala_id = s.id
GROUP BY s.bloco, ts.nome
HAVING COUNT(r.id) >= 1000
   AND (
       100.0 * COUNT(r.id) FILTER (WHERE r.status = 'CANCELADA')
       / NULLIF(COUNT(r.id), 0)
   ) >= 14.0
ORDER BY taxa_cancelamento_pct DESC, horas_ocupadas DESC;


-- ============================================================================
-- CONSULTA 3 — Subconsulta (EXISTS correlacionada, escalar e tabela derivada)
-- Pergunta de negócio:
--   Quais salas equipadas com 'Projetor Multimídia 4K' acumularam mais horas
--   de reservas concluídas do que a média geral de todas as salas do campus?
--
-- Tabelas envolvidas (5): sala, tipo_sala, reserva, sala_recurso, recurso.
-- Destaque técnico:
--   - Subconsulta correlacionada com EXISTS no WHERE para checar o recurso
--     sem multiplicar linhas de reserva (evita fan-out do relacionamento N:N).
--   - Subconsulta escalar correlacionada no SELECT para contar os tipos de
--     recursos distintos instalados em cada sala.
--   - Subconsulta escalar no HAVING (calculada sobre tabela derivada no FROM)
--     para comparar cada sala com a média global das 24 salas do campus.
-- ============================================================================
SELECT
    s.codigo                                                               AS sala_codigo,
    s.nome                                                                 AS sala_nome,
    s.bloco,
    ts.nome                                                                AS tipo_sala,
    s.ativa,
    s.capacidade,
    (
        SELECT COUNT(*)
        FROM sala_recurso sr_cnt
        WHERE sr_cnt.sala_id = s.id
    )                                                                      AS qtd_recursos_distintos,
    COUNT(r.id)                                                            AS reservas_concluidas,
    ROUND(
        SUM(EXTRACT(EPOCH FROM (upper(r.periodo) - lower(r.periodo))) / 3600.0)::NUMERIC,
        2
    )                                                                      AS horas_concluidas
FROM sala s
INNER JOIN tipo_sala ts
    ON ts.id = s.tipo_sala_id
INNER JOIN reserva r
    ON r.sala_id = s.id
   AND r.status = 'CONCLUIDA'
WHERE EXISTS (
    SELECT 1
    FROM sala_recurso sr
    INNER JOIN recurso rec
        ON rec.id = sr.recurso_id
    WHERE sr.sala_id = s.id
      AND rec.nome = 'Projetor Multimídia 4K'
)
GROUP BY s.id, s.codigo, s.nome, s.bloco, ts.nome, s.ativa, s.capacidade
HAVING SUM(EXTRACT(EPOCH FROM (upper(r.periodo) - lower(r.periodo))) / 3600.0) > (
    SELECT AVG(todas_salas.horas_sala)
    FROM (
        SELECT
            s2.id,
            COALESCE(
                SUM(EXTRACT(EPOCH FROM (upper(r2.periodo) - lower(r2.periodo))) / 3600.0)
                FILTER (WHERE r2.status = 'CONCLUIDA'),
                0
            ) AS horas_sala
        FROM sala s2
        LEFT JOIN reserva r2
            ON r2.sala_id = s2.id
        GROUP BY s2.id
    ) AS todas_salas
)
ORDER BY horas_concluidas DESC, s.codigo ASC;


-- ============================================================================
-- CONSULTA 4 — CTE (Common Table Expressions encadeadas com WITH)
-- Pergunta de negócio:
--   Como se comporta a sazonalidade mensal das reservas nos meses calendário
--   completos do histórico, comparando meses de Período Letivo com meses de
--   Recesso/Férias (janeiro, julho e dezembro) frente à média de cada período?
--
-- Tabelas envolvidas (1): reserva (com 4 etapas analíticas em CTEs).
-- Destaque técnico:
--   - Quatro CTEs encadeadas (`limites_historico` -> `reservas_mensais` ->
--     `meses_classificados` -> `media_por_periodo`), separando cálculo da
--     janela completa, agregação mensal, classificação acadêmica e benchmark.
--   - Exclui meses parciais de borda de forma dinâmica, preservando rigor
--     estatístico independentemente da data em que o seed for executado.
-- ============================================================================
WITH limites_historico AS (
    SELECT
        CASE
            WHEN EXTRACT(DAY FROM MIN(lower(periodo) AT TIME ZONE 'America/Sao_Paulo')) = 1
                THEN date_trunc('month', MIN(lower(periodo) AT TIME ZONE 'America/Sao_Paulo'))::DATE
            ELSE (date_trunc('month', MIN(lower(periodo) AT TIME ZONE 'America/Sao_Paulo')) + INTERVAL '1 month')::DATE
        END AS primeiro_mes_completo,
        date_trunc('month', (MAX(lower(periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE + 1))::DATE
            AS limite_superior_exclusivo
    FROM reserva
    WHERE status = 'CONCLUIDA'
),
reservas_mensais AS (
    SELECT
        date_trunc('month', lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE AS mes_ref,
        EXTRACT(MONTH FROM lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::INT   AS num_mes,
        COUNT(*)                                                                     AS total_reservas,
        COUNT(*) FILTER (WHERE r.status = 'CONCLUIDA')                               AS concluidas,
        COUNT(*) FILTER (WHERE r.status = 'CANCELADA')                               AS canceladas,
        ROUND(
            SUM(EXTRACT(EPOCH FROM (upper(r.periodo) - lower(r.periodo))) / 3600.0)
            FILTER (WHERE r.status = 'CONCLUIDA')::NUMERIC,
            2
        )                                                                            AS horas_concluidas
    FROM reserva r
    CROSS JOIN limites_historico lh
    WHERE r.status IN ('CONCLUIDA', 'CANCELADA')
      AND (lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE >= lh.primeiro_mes_completo
      AND (lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE <  lh.limite_superior_exclusivo
    GROUP BY 1, 2
),
meses_classificados AS (
    SELECT
        TO_CHAR(mes_ref, 'YYYY-MM')                                                  AS ano_mes,
        CASE
            WHEN num_mes IN (1, 7, 12) THEN 'Recesso/Férias'
            ELSE 'Período Letivo'
        END                                                                          AS periodo_academico,
        total_reservas,
        concluidas,
        canceladas,
        ROUND(100.0 * canceladas / NULLIF(total_reservas, 0), 2)                     AS taxa_cancelamento_pct,
        horas_concluidas
    FROM reservas_mensais
),
media_por_periodo AS (
    SELECT
        periodo_academico,
        ROUND(AVG(horas_concluidas), 2)                                              AS media_horas_periodo,
        ROUND(AVG(taxa_cancelamento_pct), 2)                                         AS media_cancelamento_periodo_pct
    FROM meses_classificados
    GROUP BY periodo_academico
)
SELECT
    mc.ano_mes,
    mc.periodo_academico,
    mc.total_reservas,
    mc.concluidas,
    mc.canceladas,
    mc.taxa_cancelamento_pct,
    mc.horas_concluidas,
    mp.media_horas_periodo,
    ROUND(mc.horas_concluidas - mp.media_horas_periodo, 2)                           AS desvio_horas_vs_periodo,
    ROUND(
        100.0 * (mc.horas_concluidas - mp.media_horas_periodo)
        / NULLIF(mp.media_horas_periodo, 0),
        1
    )                                                                                AS variacao_pct
FROM meses_classificados mc
INNER JOIN media_por_periodo mp
    ON mp.periodo_academico = mc.periodo_academico
ORDER BY mc.ano_mes ASC;


-- ============================================================================
-- CONSULTA 5 — Window Function (RANK() OVER, SUM() OVER, FIRST_VALUE() OVER)
-- Pergunta de negócio:
--   Qual o ranking de ocupação (horas válidas: ATIVA + CONCLUIDA) de cada uma
--   das 24 salas dentro do seu tipo de sala e no ranking geral do campus,
--   qual a participação percentual na categoria e a distância para a líder?
--
-- Tabelas envolvidas (3): sala, tipo_sala, reserva.
-- Destaque técnico:
--   - RANK() OVER (PARTITION BY tipo_sala ORDER BY horas_ocupadas DESC):
--     ranking particionado por categoria sem perder a granularidade por sala.
--   - RANK() OVER (ORDER BY horas_ocupadas DESC): ranking institucional global.
--   - SUM() OVER (PARTITION BY tipo_sala): participação percentual na categoria.
--   - FIRST_VALUE() OVER (PARTITION BY tipo_sala ORDER BY horas_ocupadas DESC):
--     diferença em horas em relação à sala líder do mesmo tipo.
-- ============================================================================
WITH resumo_salas AS (
    SELECT
        s.id                                                               AS sala_id,
        s.codigo                                                           AS sala_codigo,
        s.bloco,
        ts.nome                                                            AS tipo_sala,
        s.ativa,
        COUNT(r.id) FILTER (WHERE r.status <> 'CANCELADA')                 AS reservas_validas,
        ROUND(
            COALESCE(
                SUM(EXTRACT(EPOCH FROM (upper(r.periodo) - lower(r.periodo))) / 3600.0)
                FILTER (WHERE r.status <> 'CANCELADA'),
                0
            )::NUMERIC,
            2
        )                                                                  AS horas_ocupadas
    FROM sala s
    INNER JOIN tipo_sala ts
        ON ts.id = s.tipo_sala_id
    LEFT JOIN reserva r
        ON r.sala_id = s.id
    GROUP BY s.id, s.codigo, s.bloco, ts.nome, s.ativa
)
SELECT
    tipo_sala,
    RANK() OVER (
        PARTITION BY tipo_sala
        ORDER BY horas_ocupadas DESC
    )                                                                      AS rank_no_tipo,
    RANK() OVER (
        ORDER BY horas_ocupadas DESC
    )                                                                      AS rank_geral,
    sala_codigo,
    bloco,
    ativa,
    reservas_validas,
    horas_ocupadas,
    ROUND(
        100.0 * horas_ocupadas
        / NULLIF(SUM(horas_ocupadas) OVER (PARTITION BY tipo_sala), 0),
        2
    )                                                                      AS participacao_tipo_pct,
    ROUND(
        horas_ocupadas - FIRST_VALUE(horas_ocupadas) OVER (
            PARTITION BY tipo_sala
            ORDER BY horas_ocupadas DESC
        ),
        2
    )                                                                      AS dif_para_lider_tipo
FROM resumo_salas
ORDER BY tipo_sala ASC, rank_no_tipo ASC, sala_codigo ASC;
