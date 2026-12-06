-- ============================================================================
-- Taxa de ocupação mensal por sala e Materialized View mensal (Issue #9)
--
-- Objetos criados:
--   1. fn_horas_disponiveis_mes(DATE)            -> denominador operacional (12h x seg-sáb)
--   2. fn_janela_mes_local(DATE)                 -> janela mensal [inicio, fim) em America/Sao_Paulo
--   3. taxa_ocupacao(INT, DATE)                  -> função principal de ocupação mensal (%)
--   4. mv_ocupacao_mensal (+ 2 índices)          -> materialized view mensal coerente com taxa_ocupacao
--   5. fn_atualizar_mv_ocupacao_mensal(BOOLEAN)  -> rotina administrativa de REFRESH (CONCURRENTLY / FULL)
--
-- Pré-requisitos:
--   - Schema principal aplicado via `db/curupira_schema.sql`.
--
-- Ordem recomendada de execução:
--   1. db/curupira_schema.sql
--   2. db/log_reserva_trigger.sql
--   3. db/regras_negocio_reserva_triggers.sql
--   4. db/reserva_functions.sql
--   5. db/views_reserva.sql
--   6. db/taxa_ocupacao.sql
--   7. db/seed.sql (opcional; após popular, executar db/refresh_mv_ocupacao_mensal.sql)
--   8. db/role_app_reservas.sql (quando instalada a role mínima; reaplicar após atualizar este script)
--
-- Convenção de fuso e fórmula:
--   - Fuso de referência: 'America/Sao_Paulo' (independente do TimeZone da sessão).
--   - Mês de referência: qualquer DATE passado em p_mes é normalizado para o 1º dia do mês.
--   - Numerador: soma das horas das reservas com status IN ('ATIVA', 'CONCLUIDA')
--     (isto é, status <> 'CANCELADA') recortadas à janela mensal via interseção
--     `r.periodo * fn_janela_mes_local(mes)`.
--   - Denominador: 12 horas operacionais por dia letivo/útil (segunda a sábado,
--     EXTRACT(ISODOW FROM d) <= 6; blocos 08-12, 13-17 e 17-21) no mês calendário.
--   - Fórmula: ROUND((horas_ocupadas / horas_disponiveis) * 100.0, 2) -> percentual (0.00 a 100.00).
-- ============================================================================

-- ============================================================================
-- 1. FUNÇÕES AUXILIARES INTERNAS (fonte única de verdade para função e MV)
-- ============================================================================

-- Calcula o total de horas operacionais disponíveis no mês calendário:
-- 12 horas/dia útil (segunda a sábado, ISODOW 1..6).
CREATE OR REPLACE FUNCTION fn_horas_disponiveis_mes(
    p_mes DATE
)
RETURNS NUMERIC
LANGUAGE sql
IMMUTABLE
STRICT
AS $$
    WITH mes_norm AS (
        SELECT
            date_trunc('month', p_mes::TIMESTAMP)::DATE                          AS inicio_mes,
            (date_trunc('month', p_mes::TIMESTAMP) + INTERVAL '1 month')::DATE   AS fim_mes
    )
    SELECT ROUND((COUNT(*) * 12.0)::NUMERIC, 2)
    FROM mes_norm m,
         generate_series(
             m.inicio_mes::TIMESTAMP,
             (m.fim_mes - 1)::TIMESTAMP,
             INTERVAL '1 day'
         ) AS d
    WHERE EXTRACT(ISODOW FROM d) <= 6;
$$;

COMMENT ON FUNCTION fn_horas_disponiveis_mes(DATE) IS
    'Retorna o denominador operacional mensal (12h x dias de segunda a sábado) para o mês de p_mes.';


-- Constrói a janela mensal exata [YYYY-MM-01 00:00, próximo mês 00:00) no fuso
-- institucional America/Sao_Paulo como TSTZRANGE semiaberto '[)'.
CREATE OR REPLACE FUNCTION fn_janela_mes_local(
    p_mes DATE
)
RETURNS TSTZRANGE
LANGUAGE sql
STABLE
STRICT
AS $$
    WITH mes_norm AS (
        SELECT date_trunc('month', p_mes::TIMESTAMP)::DATE AS inicio_mes
    )
    SELECT tstzrange(
        (m.inicio_mes::TIMESTAMP AT TIME ZONE 'America/Sao_Paulo'),
        (((m.inicio_mes + INTERVAL '1 month')::DATE)::TIMESTAMP AT TIME ZONE 'America/Sao_Paulo'),
        '[)'
    )
    FROM mes_norm m;
$$;

COMMENT ON FUNCTION fn_janela_mes_local(DATE) IS
    'Retorna o intervalo TSTZRANGE semiaberto [inicio, fim) correspondente ao mês civil de p_mes em America/Sao_Paulo.';


-- ============================================================================
-- 2. FUNÇÃO PRINCIPAL: taxa_ocupacao(p_sala_id, p_mes)
--    - Recebe sala_id (INT) e qualquer DATE do mês de referência.
--    - Valida parâmetros e existência da sala com SQLSTATE padronizado.
--    - Calcula o percentual de ocupação em tempo real (0.00 quando vazio ou
--      apenas com reservas canceladas), usando a mesma fórmula da MV mensal.
-- ============================================================================
CREATE OR REPLACE FUNCTION taxa_ocupacao(
    p_sala_id INT,
    p_mes     DATE
)
RETURNS NUMERIC
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    v_mes_ref           DATE;
    v_janela_mes        TSTZRANGE;
    v_horas_disponiveis NUMERIC;
    v_horas_ocupadas    NUMERIC;
BEGIN
    -- 2.1. Validações de entrada
    IF p_sala_id IS NULL OR p_sala_id <= 0 THEN
        RAISE EXCEPTION
            'Parâmetro inválido: sala_id (%) deve ser um inteiro positivo não nulo.',
            p_sala_id
            USING ERRCODE = 'invalid_parameter_value',
                  HINT = 'Informe o ID numérico válido da sala.';
    END IF;

    IF p_mes IS NULL OR p_mes IN ('infinity'::DATE, '-infinity'::DATE) THEN
        RAISE EXCEPTION
            'Parâmetro inválido: o mês de referência (%) deve ser uma data finita não nula.',
            p_mes
            USING ERRCODE = 'invalid_parameter_value',
                  HINT = 'Informe uma data válida no mês desejado (ex.: DATE ''2026-11-01'').';
    END IF;

    -- 2.2. Validação de existência da sala (permite consultar histórico de salas inativas)
    IF NOT EXISTS (SELECT 1 FROM sala s WHERE s.id = p_sala_id) THEN
        RAISE EXCEPTION
            'Sala não encontrada: não existe sala cadastrada com id=%.',
            p_sala_id
            USING ERRCODE = 'no_data_found',
                  HINT = 'Verifique o identificador da sala na tabela sala.';
    END IF;

    -- 2.3. Normalização do período e janela mensal em America/Sao_Paulo
    v_mes_ref           := date_trunc('month', p_mes::TIMESTAMP)::DATE;
    v_janela_mes        := fn_janela_mes_local(v_mes_ref);
    v_horas_disponiveis := fn_horas_disponiveis_mes(v_mes_ref);

    -- 2.4. Soma das horas efetivamente ocupadas (ATIVA e CONCLUIDA; ignora CANCELADA),
    --      recortando reservas que cruzem a fronteira do mês via interseção `*`.
    SELECT COALESCE(
        SUM(
            EXTRACT(
                EPOCH FROM (
                    upper(r.periodo * v_janela_mes) - lower(r.periodo * v_janela_mes)
                )
            )::NUMERIC / 3600.0
        ),
        0.0
    )
    INTO v_horas_ocupadas
    FROM reserva r
    WHERE r.sala_id = p_sala_id
      AND r.status <> 'CANCELADA'::status_reserva_enum
      AND r.periodo && v_janela_mes;

    IF v_horas_disponiveis IS NULL OR v_horas_disponiveis <= 0 THEN
        RETURN 0.00;
    END IF;

    RETURN ROUND((v_horas_ocupadas / v_horas_disponiveis) * 100.0, 2);
END;
$$;

COMMENT ON FUNCTION taxa_ocupacao(INT, DATE) IS
    'Calcula a taxa percentual mensal de ocupação (0.00..100.00) de uma sala no fuso America/Sao_Paulo, considerando reservas ATIVA/CONCLUIDA sobre 12h x dias úteis (seg-sáb).';


-- ============================================================================
-- 3. MATERIALIZED VIEW MENSAL: mv_ocupacao_mensal
--    - Materializa a grade completa (todas as salas x todos os meses contíguos
--      cobertos pelo histórico/agenda em `reserva`), preservando inclusive
--      salas/meses vazios (0.00%) e meses apenas com cancelamentos (0.00%).
--    - Usa exatamente `fn_janela_mes_local(mes)` e `fn_horas_disponiveis_mes(mes)`
--      e o mesmo cálculo sem arredondamento intermediário de `taxa_ocupacao(...)`,
--      garantindo coerência exata entre a MV e a função.
-- ============================================================================
DROP MATERIALIZED VIEW IF EXISTS mv_ocupacao_mensal;

CREATE MATERIALIZED VIEW mv_ocupacao_mensal AS
WITH
limites AS (
    SELECT
        MIN(date_trunc('month', lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE) AS min_mes,
        MAX(
            date_trunc(
                'month',
                (upper(r.periodo) - INTERVAL '1 microsecond') AT TIME ZONE 'America/Sao_Paulo'
            )::DATE
        ) AS max_mes
    FROM reserva r
),
meses AS (
    SELECT
        gs::DATE                           AS mes_referencia,
        fn_janela_mes_local(gs::DATE)      AS janela_mes,
        fn_horas_disponiveis_mes(gs::DATE) AS horas_disponiveis
    FROM limites l,
         generate_series(l.min_mes::TIMESTAMP, l.max_mes::TIMESTAMP, INTERVAL '1 month') AS gs
    WHERE l.min_mes IS NOT NULL
      AND l.max_mes IS NOT NULL
),
ocupacao_por_sala_mes AS (
    -- Pré-agrega as reservas por (mes_referencia, sala_id) antes de cruzar com a grade
    -- completa de salas x meses, evitando varrer `reserva` uma vez para cada sala.
    SELECT
        m.mes_referencia,
        r.sala_id,
        COUNT(r.id) FILTER (WHERE r.status <> 'CANCELADA'::status_reserva_enum) AS qtd_reservas_validas,
        COUNT(r.id) FILTER (WHERE r.status = 'ATIVA'::status_reserva_enum)      AS qtd_reservas_ativas,
        COUNT(r.id) FILTER (WHERE r.status = 'CONCLUIDA'::status_reserva_enum)  AS qtd_reservas_concluidas,
        COUNT(r.id) FILTER (WHERE r.status = 'CANCELADA'::status_reserva_enum)  AS qtd_reservas_canceladas,
        COALESCE(
            SUM(
                CASE
                    WHEN r.status <> 'CANCELADA'::status_reserva_enum THEN
                        EXTRACT(
                            EPOCH FROM (
                                upper(r.periodo * m.janela_mes) - lower(r.periodo * m.janela_mes)
                            )
                        )::NUMERIC / 3600.0
                    ELSE 0.0
                END
            ),
            0.0
        )                                                                       AS horas_ocupadas_exatas
    FROM meses m
    JOIN reserva r
      ON r.periodo && m.janela_mes
    GROUP BY m.mes_referencia, r.sala_id
)
SELECT
    m.mes_referencia,
    TO_CHAR(m.mes_referencia, 'YYYY-MM')                                        AS mes_label,
    s.id                                                                        AS sala_id,
    s.codigo                                                                    AS sala_codigo,
    s.nome                                                                      AS sala_nome,
    s.bloco,
    ts.nome                                                                     AS tipo_sala,
    s.capacidade,
    s.ativa                                                                     AS sala_ativa,
    COALESCE(o.qtd_reservas_validas, 0)                                         AS qtd_reservas_validas,
    COALESCE(o.qtd_reservas_ativas, 0)                                          AS qtd_reservas_ativas,
    COALESCE(o.qtd_reservas_concluidas, 0)                                      AS qtd_reservas_concluidas,
    COALESCE(o.qtd_reservas_canceladas, 0)                                      AS qtd_reservas_canceladas,
    ROUND(COALESCE(o.horas_ocupadas_exatas, 0.0), 2)                            AS horas_ocupadas,
    m.horas_disponiveis,
    ROUND((COALESCE(o.horas_ocupadas_exatas, 0.0) / m.horas_disponiveis) * 100.0, 2) AS taxa_ocupacao_pct
FROM meses m
CROSS JOIN sala s
JOIN tipo_sala ts ON ts.id = s.tipo_sala_id
LEFT JOIN ocupacao_por_sala_mes o
       ON o.mes_referencia = m.mes_referencia
      AND o.sala_id = s.id
WITH DATA;

-- Índice único obrigatório para suportar `REFRESH MATERIALIZED VIEW CONCURRENTLY`
-- e buscas diretas por (sala_id, mes_referencia).
CREATE UNIQUE INDEX ux_mv_ocupacao_mensal_sala_mes
    ON mv_ocupacao_mensal (sala_id, mes_referencia);

-- Índice auxiliar para rankings mensais e filtros por mês/taxa.
CREATE INDEX idx_mv_ocupacao_mensal_mes_taxa
    ON mv_ocupacao_mensal (mes_referencia, taxa_ocupacao_pct DESC);

COMMENT ON MATERIALIZED VIEW mv_ocupacao_mensal IS
    'Resumo mensal materializado de ocupação por sala (fuso America/Sao_Paulo), coerente com taxa_ocupacao(sala_id, mes). Atualizar apenas via rotina administrativa fn_atualizar_mv_ocupacao_mensal().';


-- ============================================================================
-- 4. ROTINA ADMINISTRATIVA DE REFRESH: fn_atualizar_mv_ocupacao_mensal
--    - Permanece `SECURITY INVOKER` (padrão) e tem EXECUTE revogado de `PUBLIC`:
--      apenas o owner/administrador (ex.: `postgres`) pode executá-la; a role
--      de aplicação (`app_reservas`) não consegue nem chamá-la nem rodar REFRESH.
--    - Usa `REFRESH MATERIALIZED VIEW CONCURRENTLY` por padrão (sem bloquear
--      leituras concorrentes na MV), com fallback automático para refresh
--      completo se a MV ainda não estiver populada (`ispopulated = FALSE`) ou
--      quando `p_concorrente = FALSE`.
-- ============================================================================
CREATE OR REPLACE FUNCTION fn_atualizar_mv_ocupacao_mensal(
    p_concorrente BOOLEAN DEFAULT TRUE
)
RETURNS TABLE (
    materialized_view TEXT,
    modo              TEXT,
    total_linhas      BIGINT,
    duracao_ms        NUMERIC,
    atualizado_em     TIMESTAMPTZ
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    v_inicio      TIMESTAMPTZ;
    v_fim         TIMESTAMPTZ;
    v_populada    BOOLEAN;
    v_modo        TEXT;
    v_total       BIGINT;
BEGIN
    IF p_concorrente IS NULL THEN
        RAISE EXCEPTION
            'Parâmetro inválido: p_concorrente não pode ser nulo.'
            USING ERRCODE = 'invalid_parameter_value',
                  HINT = 'Informe TRUE (padrão, CONCURRENTLY) ou FALSE (FULL).';
    END IF;

    SELECT mv.ispopulated
    INTO v_populada
    FROM pg_catalog.pg_matviews mv
    WHERE mv.schemaname = 'public'
      AND mv.matviewname = 'mv_ocupacao_mensal';

    IF NOT FOUND THEN
        RAISE EXCEPTION
            'Materialized view public.mv_ocupacao_mensal não encontrada.'
            USING ERRCODE = 'undefined_table',
                  HINT = 'Aplique db/taxa_ocupacao.sql antes de executar a rotina de refresh.';
    END IF;

    v_inicio := clock_timestamp();

    IF p_concorrente AND v_populada THEN
        REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_ocupacao_mensal;
        v_modo := 'CONCURRENTLY';
    ELSIF p_concorrente AND NOT v_populada THEN
        REFRESH MATERIALIZED VIEW public.mv_ocupacao_mensal;
        v_modo := 'FULL (primeira carga)';
    ELSE
        REFRESH MATERIALIZED VIEW public.mv_ocupacao_mensal;
        v_modo := 'FULL';
    END IF;

    v_fim := clock_timestamp();

    SELECT COUNT(*)
    INTO v_total
    FROM public.mv_ocupacao_mensal;

    RAISE NOTICE 'Refresh de public.mv_ocupacao_mensal concluído (modo=%, linhas=%, duracao=% ms).',
        v_modo,
        v_total,
        ROUND((EXTRACT(EPOCH FROM (v_fim - v_inicio)) * 1000.0)::NUMERIC, 2);

    materialized_view := 'public.mv_ocupacao_mensal';
    modo              := v_modo;
    total_linhas      := v_total;
    duracao_ms        := ROUND((EXTRACT(EPOCH FROM (v_fim - v_inicio)) * 1000.0)::NUMERIC, 2);
    atualizado_em     := v_fim;
    RETURN NEXT;
END;
$$;

REVOKE ALL ON FUNCTION fn_atualizar_mv_ocupacao_mensal(BOOLEAN) FROM PUBLIC;

COMMENT ON FUNCTION fn_atualizar_mv_ocupacao_mensal(BOOLEAN) IS
    'Rotina administrativa (somente owner/admin) para atualizar public.mv_ocupacao_mensal com suporte a REFRESH CONCURRENTLY e retorno de telemetria.';
