-- ============================================================================
-- Validação automatizada das cinco consultas analíticas (Issue #10)
--
-- Pré-requisitos:
--   1. `db/curupira_schema.sql` aplicado
--   2. `db/log_reserva_trigger.sql` aplicado (para validar trilha de auditoria na Q1)
--   3. `db/seed.sql` executado (12.065 reservas)
--
-- Execução via Docker (somente leitura):
--   PowerShell:
--     Get-Content tests/test_consultas_analiticas.sql -Raw -Encoding UTF8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db
--   Bash:
--     docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < tests/test_consultas_analiticas.sql
--
-- Observação: este script é SOMENTE LEITURA (não modifica nenhum dado).
-- ============================================================================

DO $$
DECLARE
    v_q1_linhas             INT;
    v_q1_distintas          INT;
    v_q1_viol_lotacao       INT;
    v_q2_linhas             INT;
    v_q2_grupos_totais      INT;
    v_q2_viol_having        INT;
    v_q3_linhas             INT;
    v_q3_media_geral        NUMERIC;
    v_q3_min_horas          NUMERIC;
    v_q3_sem_projetor       INT;
    v_q4_linhas             INT;
    v_q4_media_letivo       NUMERIC;
    v_q4_media_recesso      NUMERIC;
    v_q5_linhas             INT;
    v_q5_total_salas        INT;
    v_q5_lideres            INT;
    v_q5_viol_soma_pct      INT;
    v_q5_viol_lider_dif     INT;
BEGIN
    -- ------------------------------------------------------------------------
    -- 1. Validação da Consulta 1 (JOIN: 5 tabelas)
    --    - Deve retornar reservas ATIVAS com lotação >= 92% e sem duplicação
    --      (1 linha por reserva_id, mesmo com LEFT JOIN em log_reserva).
    -- ------------------------------------------------------------------------
    WITH q1 AS (
        SELECT
            r.id AS reserva_id,
            ROUND(100.0 * r.qtd_participantes / s.capacidade, 1) AS lotacao_pct
        FROM reserva r
        INNER JOIN usuario u    ON u.id = r.usuario_id
        INNER JOIN sala s       ON s.id = r.sala_id
        INNER JOIN tipo_sala ts ON ts.id = s.tipo_sala_id
        LEFT JOIN log_reserva lr
            ON lr.reserva_id = r.id
           AND lr.operacao = 'INSERT'
        WHERE r.status = 'ATIVA'
          AND (r.qtd_participantes::NUMERIC / s.capacidade) >= 0.92
    )
    SELECT
        COUNT(*),
        COUNT(DISTINCT reserva_id),
        COUNT(*) FILTER (WHERE lotacao_pct < 92.0 OR lotacao_pct > 100.0)
    INTO v_q1_linhas, v_q1_distintas, v_q1_viol_lotacao
    FROM q1;

    IF v_q1_linhas = 0 THEN
        RAISE EXCEPTION 'Q1 (JOIN): nenhuma reserva ativa com lotação >= 92%% encontrada.';
    END IF;
    IF v_q1_linhas <> v_q1_distintas THEN
        RAISE EXCEPTION 'Q1 (JOIN): duplicação de linhas detectada (linhas=%, distintas=%).', v_q1_linhas, v_q1_distintas;
    END IF;
    IF v_q1_viol_lotacao > 0 THEN
        RAISE EXCEPTION 'Q1 (JOIN): % linha(s) fora do intervalo esperado de lotação [92%%, 100%%].', v_q1_viol_lotacao;
    END IF;

    -- ------------------------------------------------------------------------
    -- 2. Validação da Consulta 2 (GROUP BY / HAVING)
    --    - HAVING deve filtrar grupos de forma efetiva (retornar subconjunto
    --      não vazio e estritamente menor que o total de grupos bloco/tipo).
    -- ------------------------------------------------------------------------
    SELECT COUNT(*) INTO v_q2_grupos_totais
    FROM (
        SELECT s.bloco, ts.nome
        FROM sala s
        INNER JOIN tipo_sala ts ON ts.id = s.tipo_sala_id
        GROUP BY s.bloco, ts.nome
    ) g;

    WITH q2 AS (
        SELECT
            s.bloco,
            ts.nome AS tipo_sala,
            COUNT(r.id) AS total_reservas,
            ROUND(
                100.0 * COUNT(r.id) FILTER (WHERE r.status = 'CANCELADA')
                / NULLIF(COUNT(r.id), 0),
                2
            ) AS taxa_cancelamento_pct
        FROM sala s
        INNER JOIN tipo_sala ts ON ts.id = s.tipo_sala_id
        LEFT JOIN reserva r     ON r.sala_id = s.id
        GROUP BY s.bloco, ts.nome
        HAVING COUNT(r.id) >= 1000
           AND (
               100.0 * COUNT(r.id) FILTER (WHERE r.status = 'CANCELADA')
               / NULLIF(COUNT(r.id), 0)
           ) >= 14.0
    )
    SELECT
        COUNT(*),
        COUNT(*) FILTER (WHERE total_reservas < 1000 OR taxa_cancelamento_pct < 14.0)
    INTO v_q2_linhas, v_q2_viol_having
    FROM q2;

    IF v_q2_linhas = 0 OR v_q2_linhas >= v_q2_grupos_totais THEN
        RAISE EXCEPTION 'Q2 (GROUP BY/HAVING): filtro HAVING não retornou subconjunto válido (retornou % de % grupos).',
            v_q2_linhas, v_q2_grupos_totais;
    END IF;
    IF v_q2_viol_having > 0 THEN
        RAISE EXCEPTION 'Q2 (GROUP BY/HAVING): % grupo(s) violaram o critério de HAVING.', v_q2_viol_having;
    END IF;

    -- ------------------------------------------------------------------------
    -- 3. Validação da Consulta 3 (Subconsultas: EXISTS, escalar e derivada)
    --    - Todas as salas retornadas devem possuir Projetor Multimídia 4K e
    --      horas concluídas estritamente acima da média geral das 24 salas.
    -- ------------------------------------------------------------------------
    SELECT AVG(todas.horas_sala) INTO v_q3_media_geral
    FROM (
        SELECT
            s2.id,
            COALESCE(
                SUM(EXTRACT(EPOCH FROM (upper(r2.periodo) - lower(r2.periodo))) / 3600.0)
                FILTER (WHERE r2.status = 'CONCLUIDA'),
                0
            ) AS horas_sala
        FROM sala s2
        LEFT JOIN reserva r2 ON r2.sala_id = s2.id
        GROUP BY s2.id
    ) todas;

    WITH q3 AS (
        SELECT
            s.id AS sala_id,
            ROUND(
                SUM(EXTRACT(EPOCH FROM (upper(r.periodo) - lower(r.periodo))) / 3600.0)::NUMERIC,
                2
            ) AS horas_concluidas
        FROM sala s
        INNER JOIN tipo_sala ts ON ts.id = s.tipo_sala_id
        INNER JOIN reserva r    ON r.sala_id = s.id AND r.status = 'CONCLUIDA'
        WHERE EXISTS (
            SELECT 1
            FROM sala_recurso sr
            INNER JOIN recurso rec ON rec.id = sr.recurso_id
            WHERE sr.sala_id = s.id
              AND rec.nome = 'Projetor Multimídia 4K'
        )
        GROUP BY s.id
        HAVING SUM(EXTRACT(EPOCH FROM (upper(r.periodo) - lower(r.periodo))) / 3600.0) > v_q3_media_geral
    )
    SELECT
        COUNT(*),
        MIN(horas_concluidas),
        COUNT(*) FILTER (WHERE NOT EXISTS (
            SELECT 1
            FROM sala_recurso sr
            JOIN recurso rec ON rec.id = sr.recurso_id
            WHERE sr.sala_id = q3.sala_id
              AND rec.nome = 'Projetor Multimídia 4K'
        ))
    INTO v_q3_linhas, v_q3_min_horas, v_q3_sem_projetor
    FROM q3;

    IF v_q3_linhas = 0 THEN
        RAISE EXCEPTION 'Q3 (Subconsulta): nenhuma sala acima da média geral (%h) encontrada.', ROUND(v_q3_media_geral, 2);
    END IF;
    IF v_q3_min_horas <= v_q3_media_geral THEN
        RAISE EXCEPTION 'Q3 (Subconsulta): menor hora retornada (%) não excede média geral (%).', v_q3_min_horas, v_q3_media_geral;
    END IF;
    IF v_q3_sem_projetor > 0 THEN
        RAISE EXCEPTION 'Q3 (Subconsulta): % sala(s) sem Projetor Multimídia 4K apareceram no resultado.', v_q3_sem_projetor;
    END IF;

    -- ------------------------------------------------------------------------
    -- 4. Validação da Consulta 4 (CTEs encadeadas — sazonalidade mensal)
    --    - Deve retornar meses completos (>= 10) e comprovar que a média de
    --      horas concluídas no Período Letivo supera a de Recesso/Férias.
    -- ------------------------------------------------------------------------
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
            TO_CHAR(mes_ref, 'YYYY-MM') AS ano_mes,
            CASE WHEN num_mes IN (1, 7, 12) THEN 'Recesso/Férias' ELSE 'Período Letivo' END AS periodo_academico,
            horas_concluidas
        FROM reservas_mensais
    ),
    media_por_periodo AS (
        SELECT
            periodo_academico,
            ROUND(AVG(horas_concluidas), 2) AS media_horas_periodo
        FROM meses_classificados
        GROUP BY periodo_academico
    )
    SELECT
        (SELECT COUNT(*) FROM meses_classificados),
        (SELECT media_horas_periodo FROM media_por_periodo WHERE periodo_academico = 'Período Letivo'),
        (SELECT media_horas_periodo FROM media_por_periodo WHERE periodo_academico = 'Recesso/Férias')
    INTO v_q4_linhas, v_q4_media_letivo, v_q4_media_recesso;

    IF v_q4_linhas < 10 THEN
        RAISE EXCEPTION 'Q4 (CTE): esperados >= 10 meses completos no histórico, encontrados %.', v_q4_linhas;
    END IF;
    IF v_q4_media_letivo IS NULL OR v_q4_media_recesso IS NULL OR v_q4_media_letivo <= v_q4_media_recesso THEN
        RAISE EXCEPTION 'Q4 (CTE): média do Período Letivo (%) deveria superar Recesso/Férias (%).',
            v_q4_media_letivo, v_q4_media_recesso;
    END IF;

    -- ------------------------------------------------------------------------
    -- 5. Validação da Consulta 5 (Window Functions: RANK, SUM, FIRST_VALUE)
    --    - Deve ranquear todas as 24 salas, ter soma de participação ~100% em
    --      cada tipo_sala e diferença 0.00 para o líder (rank_no_tipo = 1).
    -- ------------------------------------------------------------------------
    SELECT COUNT(*) INTO v_q5_total_salas FROM sala;

    WITH resumo_salas AS (
        SELECT
            s.id AS sala_id,
            ts.nome AS tipo_sala,
            ROUND(
                COALESCE(
                    SUM(EXTRACT(EPOCH FROM (upper(r.periodo) - lower(r.periodo))) / 3600.0)
                    FILTER (WHERE r.status <> 'CANCELADA'),
                    0
                )::NUMERIC,
                2
            ) AS horas_ocupadas
        FROM sala s
        INNER JOIN tipo_sala ts ON ts.id = s.tipo_sala_id
        LEFT JOIN reserva r     ON r.sala_id = s.id
        GROUP BY s.id, ts.nome
    ),
    q5 AS (
        SELECT
            tipo_sala,
            RANK() OVER (PARTITION BY tipo_sala ORDER BY horas_ocupadas DESC) AS rank_no_tipo,
            ROUND(
                100.0 * horas_ocupadas
                / NULLIF(SUM(horas_ocupadas) OVER (PARTITION BY tipo_sala), 0),
                2
            ) AS participacao_tipo_pct,
            ROUND(
                horas_ocupadas - FIRST_VALUE(horas_ocupadas) OVER (
                    PARTITION BY tipo_sala ORDER BY horas_ocupadas DESC
                ),
                2
            ) AS dif_para_lider_tipo
        FROM resumo_salas
    ),
    somas_tipo AS (
        SELECT tipo_sala, SUM(participacao_tipo_pct) AS soma_pct
        FROM q5
        GROUP BY tipo_sala
    )
    SELECT
        (SELECT COUNT(*) FROM q5),
        (SELECT COUNT(*) FROM q5 WHERE rank_no_tipo = 1),
        (SELECT COUNT(*) FROM somas_tipo WHERE ABS(soma_pct - 100.00) > 0.05),
        (SELECT COUNT(*) FROM q5 WHERE (rank_no_tipo = 1 AND dif_para_lider_tipo <> 0.00) OR dif_para_lider_tipo > 0.00)
    INTO v_q5_linhas, v_q5_lideres, v_q5_viol_soma_pct, v_q5_viol_lider_dif;

    IF v_q5_linhas <> v_q5_total_salas THEN
        RAISE EXCEPTION 'Q5 (Window): esperadas % salas no ranking, obtidas %.', v_q5_total_salas, v_q5_linhas;
    END IF;
    IF v_q5_lideres < (SELECT COUNT(*) FROM tipo_sala) THEN
        RAISE EXCEPTION 'Q5 (Window): número de líderes por tipo (%) menor que total de tipos.', v_q5_lideres;
    END IF;
    IF v_q5_viol_soma_pct > 0 THEN
        RAISE EXCEPTION 'Q5 (Window): % categoria(s) com soma de participação percentual divergente de 100%%.', v_q5_viol_soma_pct;
    END IF;
    IF v_q5_viol_lider_dif > 0 THEN
        RAISE EXCEPTION 'Q5 (Window): % inconsistência(s) na diferença de horas em relação à líder da categoria.', v_q5_viol_lider_dif;
    END IF;

    RAISE NOTICE 'OK [Consultas Analíticas #10]: Q1(JOIN)=% linhas | Q2(GROUP BY/HAVING)=%/% grupos | Q3(Subconsulta)=% salas (> %h) | Q4(CTE)=% meses (letivo=%h vs recesso=%h) | Q5(Window)=% salas ranqueadas em % categorias.',
        v_q1_linhas, v_q2_linhas, v_q2_grupos_totais,
        v_q3_linhas, ROUND(v_q3_media_geral, 2),
        v_q4_linhas, v_q4_media_letivo, v_q4_media_recesso,
        v_q5_linhas, v_q5_lideres;
END
$$;
