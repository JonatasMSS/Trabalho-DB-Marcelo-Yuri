-- ============================================================================
-- Validação automatizada, contagens e amostras do seed (Issue #8)
--
-- Pré-requisitos:
--   1. `db/curupira_schema.sql` aplicado
--   2. `db/log_reserva_trigger.sql` aplicado (para validar auditoria)
--   3. `db/seed.sql` executado
--
-- Execução via Docker:
--   PowerShell:
--     Get-Content tests/test_seed.sql -Raw | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db
--   Bash:
--     docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < tests/test_seed.sql
--
-- Observação: este script é SOMENTE LEITURA (não altera nem remove os dados
-- persistidos pelo `db/seed.sql`).
-- ============================================================================

-- ============================================================================
-- 1. CONTAGENS GERAIS DE TODAS AS TABELAS
-- ============================================================================
SELECT tabela, total_registros
FROM (
    SELECT 1 AS ord, 'tipo_sala'    AS tabela, COUNT(*)::BIGINT AS total_registros FROM tipo_sala
    UNION ALL
    SELECT 2,        'sala',                   COUNT(*)::BIGINT FROM sala
    UNION ALL
    SELECT 3,        'recurso',                COUNT(*)::BIGINT FROM recurso
    UNION ALL
    SELECT 4,        'sala_recurso',           COUNT(*)::BIGINT FROM sala_recurso
    UNION ALL
    SELECT 5,        'usuario',                COUNT(*)::BIGINT FROM usuario
    UNION ALL
    SELECT 6,        'reserva',                COUNT(*)::BIGINT FROM reserva
    UNION ALL
    SELECT 7,        'log_reserva',            COUNT(*)::BIGINT FROM log_reserva
) t
ORDER BY ord;

-- Distribuição de usuários por perfil e status
SELECT
    perfil,
    COUNT(*) FILTER (WHERE ativo)     AS ativos,
    COUNT(*) FILTER (WHERE NOT ativo) AS inativos,
    COUNT(*)                          AS total
FROM usuario
GROUP BY perfil
ORDER BY perfil;

-- Distribuição de salas por tipo
SELECT
    ts.nome                           AS tipo_sala,
    ts.duracao_maxima_horas,
    COUNT(*) FILTER (WHERE s.ativa)     AS ativas,
    COUNT(*) FILTER (WHERE NOT s.ativa) AS inativas,
    COUNT(*)                            AS total
FROM tipo_sala ts
LEFT JOIN sala s ON s.tipo_sala_id = ts.id
GROUP BY ts.id, ts.nome, ts.duracao_maxima_horas
ORDER BY ts.id;

-- Distribuição de reservas por status
SELECT
    status,
    COUNT(*)                                                                  AS total_reservas,
    ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (), 2)                        AS percentual,
    MIN((lower(periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE)              AS primeira_data,
    MAX((lower(periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE)              AS ultima_data
FROM reserva
GROUP BY status
ORDER BY status;

-- Distribuição dos eventos de auditoria em log_reserva
SELECT
    operacao,
    dados_snapshot ->> 'evento' AS evento,
    COUNT(*)                    AS total_logs
FROM log_reserva
GROUP BY operacao, dados_snapshot ->> 'evento'
ORDER BY operacao, evento;

-- ============================================================================
-- 2. AMOSTRAS PARA DEMONSTRAR AS QUATRO FUNCIONALIDADES DO SISTEMA
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Funcionalidade 1: Agenda de sala/dia (equivalente a `v_agenda_dia`)
-- Mostra a agenda de amanhã na sala `LAB-101` (ocultando a reserva cancelada
-- das 19:00-21:00 e evidenciando o horário livre das 14:00-16:00).
-- ----------------------------------------------------------------------------
SELECT
    r.id                                                               AS reserva_id,
    s.codigo                                                           AS sala_codigo,
    s.nome                                                             AS sala_nome,
    (lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE          AS data_local,
    TO_CHAR(lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo', 'HH24:MI') AS hora_inicio,
    TO_CHAR(upper(r.periodo) AT TIME ZONE 'America/Sao_Paulo', 'HH24:MI') AS hora_fim,
    u.nome                                                             AS solicitante,
    r.qtd_participantes,
    r.finalidade,
    r.status
FROM reserva r
JOIN sala s    ON s.id = r.sala_id
JOIN usuario u ON u.id = r.usuario_id
WHERE s.codigo = 'LAB-101'
  AND (lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE =
      ((clock_timestamp() AT TIME ZONE 'America/Sao_Paulo')::DATE + 1)
  AND r.status <> 'CANCELADA'
ORDER BY lower(r.periodo);

-- ----------------------------------------------------------------------------
-- Funcionalidade 2: Criar reserva (usuários elegíveis e saldo do limite de 3)
-- Evidencia:
--   - `lucas.almeida@curupira.edu.br` tem 2 ativas futuras (pode criar +1);
--   - `carlos.mendes@curupira.edu.br` tem 3 ativas futuras (no limite máximo);
--   - `rafael.souza.inativo@curupira.edu.br` está inativo (bloqueado por regra).
-- ----------------------------------------------------------------------------
SELECT
    u.id                                                                AS usuario_id,
    u.nome,
    u.email,
    u.perfil,
    u.ativo,
    COUNT(r.id) FILTER (
        WHERE r.status = 'ATIVA' AND upper(r.periodo) > clock_timestamp()
    )                                                                   AS ativas_futuras,
    CASE
        WHEN NOT u.ativo THEN 'BLOQUEADO (usuário inativo)'
        WHEN COUNT(r.id) FILTER (
            WHERE r.status = 'ATIVA' AND upper(r.periodo) > clock_timestamp()
        ) >= 3 THEN 'NO LIMITE (3/3 ativas futuras)'
        ELSE 'ELEGÍVEL PARA CRIAR RESERVA'
    END                                                                 AS situacao_para_criar
FROM usuario u
LEFT JOIN reserva r ON r.usuario_id = u.id
WHERE u.id <= 6
GROUP BY u.id, u.nome, u.email, u.perfil, u.ativo
ORDER BY u.id;

-- ----------------------------------------------------------------------------
-- Funcionalidade 3: Cancelar reserva (amostra de ativas prontas para cancelar
--                   + trilha de cancelamento já auditada em `log_reserva`)
-- ----------------------------------------------------------------------------
SELECT
    r.id                                                               AS reserva_id,
    s.codigo                                                           AS sala_codigo,
    u.nome                                                             AS solicitante,
    (lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE          AS data_local,
    TO_CHAR(lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo', 'HH24:MI') AS hora_inicio,
    TO_CHAR(upper(r.periodo) AT TIME ZONE 'America/Sao_Paulo', 'HH24:MI') AS hora_fim,
    r.status,
    r.finalidade
FROM reserva r
JOIN sala s    ON s.id = r.sala_id
JOIN usuario u ON u.id = r.usuario_id
WHERE r.status = 'ATIVA'
  AND u.id IN (1, 2)
ORDER BY lower(r.periodo)
LIMIT 5;

-- Amostra de cancelamentos já registrados na tabela de auditoria `log_reserva`
SELECT
    l.id                                               AS log_id,
    l.reserva_id,
    l.operacao,
    l.status_anterior,
    l.status_novo,
    l.dados_snapshot ->> 'evento'                      AS evento,
    l.dados_snapshot -> 'novo' ->> 'finalidade'        AS finalidade,
    l.usuario_banco,
    l.data_hora
FROM log_reserva l
WHERE l.dados_snapshot ->> 'evento' = 'CANCELAMENTO'
ORDER BY l.id ASC
LIMIT 5;

-- ----------------------------------------------------------------------------
-- Funcionalidade 4: Ocupação por sala/mês (amostra do mês anterior completo)
-- Calcula horas efetivamente ocupadas (status <> 'CANCELADA') vs horas
-- canceladas por sala no mês calendário anterior, incluindo o caso-limite de
-- mês vazio (`AUD-02` com 0 reservas).
-- ----------------------------------------------------------------------------
WITH
mes_ref AS (
    SELECT
        date_trunc('month', (clock_timestamp() AT TIME ZONE 'America/Sao_Paulo')::DATE - INTERVAL '1 month')::DATE AS inicio_mes,
        date_trunc('month', (clock_timestamp() AT TIME ZONE 'America/Sao_Paulo')::DATE)::DATE                       AS fim_mes
),
horas_base AS (
    -- 12 horas úteis/dia * quantidade de dias seg-sáb no mês anterior
    SELECT
        COUNT(*) * 12.0 AS horas_disponiveis_mes
    FROM mes_ref m,
         generate_series(m.inicio_mes, m.fim_mes - INTERVAL '1 day', INTERVAL '1 day') AS d
    WHERE EXTRACT(ISODOW FROM d) <= 6
)
SELECT
    TO_CHAR(m.inicio_mes, 'YYYY-MM')                                    AS mes_referencia,
    s.codigo                                                            AS sala_codigo,
    ts.nome                                                             AS tipo_sala,
    s.ativa,
    COUNT(r.id) FILTER (WHERE r.status <> 'CANCELADA')                  AS qtd_reservas_validas,
    COUNT(r.id) FILTER (WHERE r.status = 'CANCELADA')                   AS qtd_canceladas,
    COALESCE(ROUND(SUM(
        CASE
            WHEN r.status <> 'CANCELADA'
            THEN EXTRACT(EPOCH FROM (upper(r.periodo) - lower(r.periodo))) / 3600.0
            ELSE 0
        END
    )::NUMERIC, 2), 0.00)                                               AS horas_ocupadas,
    ROUND(
        100.0 * COALESCE(SUM(
            CASE
                WHEN r.status <> 'CANCELADA'
                THEN EXTRACT(EPOCH FROM (upper(r.periodo) - lower(r.periodo))) / 3600.0
                ELSE 0
            END
        ), 0) / hb.horas_disponiveis_mes,
        2
    )                                                                   AS taxa_ocupacao_pct
FROM sala s
JOIN tipo_sala ts ON ts.id = s.tipo_sala_id
CROSS JOIN mes_ref m
CROSS JOIN horas_base hb
LEFT JOIN reserva r
       ON r.sala_id = s.id
      AND (lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE >= m.inicio_mes
      AND (lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE <  m.fim_mes
GROUP BY m.inicio_mes, s.id, s.codigo, ts.nome, s.ativa, hb.horas_disponiveis_mes
ORDER BY taxa_ocupacao_pct DESC, s.codigo ASC
LIMIT 12;

-- Confere explicitamente o caso-limite de mês vazio em `AUD-02`
SELECT
    s.codigo AS sala_codigo,
    TO_CHAR(date_trunc('month', (clock_timestamp() AT TIME ZONE 'America/Sao_Paulo')::DATE - INTERVAL '1 month'), 'YYYY-MM') AS mes_anterior,
    COUNT(r.id) AS reservas_no_mes_anterior
FROM sala s
LEFT JOIN reserva r
       ON r.sala_id = s.id
      AND date_trunc('month', (lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo'))::DATE =
          date_trunc('month', (clock_timestamp() AT TIME ZONE 'America/Sao_Paulo')::DATE - INTERVAL '1 month')::DATE
WHERE s.codigo = 'AUD-02'
GROUP BY s.codigo;

-- ============================================================================
-- 3. ASSERÇÕES AUTOMATIZADAS (falham com RAISE EXCEPTION se algo violar regras)
-- ============================================================================
DO $$
DECLARE
    v_qtd_tipos            INT;
    v_qtd_salas            INT;
    v_qtd_recursos         INT;
    v_qtd_sala_recurso     INT;
    v_qtd_usuarios         INT;
    v_qtd_reservas         INT;
    v_qtd_ativas           INT;
    v_qtd_canceladas       INT;
    v_qtd_concluidas       INT;
    v_qtd_logs             INT;
    v_qtd_logs_cancel      INT;
    v_qtd_logs_update      INT;
    v_viol_capacidade      INT;
    v_viol_duracao         INT;
    v_viol_periodo_fmt     INT;
    v_viol_inativos        INT;
    v_viol_limite_3        INT;
    v_viol_sobreposicao    INT;
    v_tem_trigger_audit    BOOLEAN;
BEGIN
    SELECT COUNT(*) INTO v_qtd_tipos        FROM tipo_sala;
    SELECT COUNT(*) INTO v_qtd_salas        FROM sala;
    SELECT COUNT(*) INTO v_qtd_recursos     FROM recurso;
    SELECT COUNT(*) INTO v_qtd_sala_recurso FROM sala_recurso;
    SELECT COUNT(*) INTO v_qtd_usuarios     FROM usuario;
    SELECT COUNT(*) INTO v_qtd_reservas     FROM reserva;

    SELECT COUNT(*) INTO v_qtd_ativas     FROM reserva WHERE status = 'ATIVA';
    SELECT COUNT(*) INTO v_qtd_canceladas FROM reserva WHERE status = 'CANCELADA';
    SELECT COUNT(*) INTO v_qtd_concluidas FROM reserva WHERE status = 'CONCLUIDA';

    -- 3.1. Volumes mínimos esperados
    IF v_qtd_tipos < 4 OR v_qtd_salas < 15 OR v_qtd_recursos < 10 OR v_qtd_sala_recurso < 50 OR v_qtd_usuarios < 100 THEN
        RAISE EXCEPTION 'Volumes cadastrais abaixo do esperado: tipos=%, salas=%, recursos=%, sala_recurso=%, usuarios=%',
            v_qtd_tipos, v_qtd_salas, v_qtd_recursos, v_qtd_sala_recurso, v_qtd_usuarios;
    END IF;

    IF v_qtd_reservas < 10000 THEN
        RAISE EXCEPTION 'Critério de aceite não atendido: esperadas >= 10.000 reservas, encontradas %', v_qtd_reservas;
    END IF;

    IF v_qtd_ativas < 50 OR v_qtd_canceladas < 1000 OR v_qtd_concluidas < 7000 THEN
        RAISE EXCEPTION 'Distribuição de status inadequada: ATIVA=%, CANCELADA=%, CONCLUIDA=%',
            v_qtd_ativas, v_qtd_canceladas, v_qtd_concluidas;
    END IF;

    -- 3.2. Zero violações de capacidade (qtd_participantes <= sala.capacidade)
    SELECT COUNT(*) INTO v_viol_capacidade
    FROM reserva r
    JOIN sala s ON s.id = r.sala_id
    WHERE r.qtd_participantes > s.capacidade;

    IF v_viol_capacidade > 0 THEN
        RAISE EXCEPTION 'Encontradas % reserva(s) excedendo a capacidade da sala.', v_viol_capacidade;
    END IF;

    -- 3.3. Zero violações de duração máxima por tipo_sala
    SELECT COUNT(*) INTO v_viol_duracao
    FROM reserva r
    JOIN sala s       ON s.id = r.sala_id
    JOIN tipo_sala ts ON ts.id = s.tipo_sala_id
    WHERE (upper(r.periodo) - lower(r.periodo)) <= INTERVAL '0 seconds'
       OR (upper(r.periodo) - lower(r.periodo)) > make_interval(hours => ts.duracao_maxima_horas);

    IF v_viol_duracao > 0 THEN
        RAISE EXCEPTION 'Encontradas % reserva(s) violando duracao_maxima_horas.', v_viol_duracao;
    END IF;

    -- 3.4. Formato estrito de tstzrange: finito, não vazio, semiaberto [)
    SELECT COUNT(*) INTO v_viol_periodo_fmt
    FROM reserva
    WHERE isempty(periodo)
       OR lower_inf(periodo)
       OR upper_inf(periodo)
       OR NOT lower_inc(periodo)
       OR upper_inc(periodo)
       OR lower(periodo) >= upper(periodo);

    IF v_viol_periodo_fmt > 0 THEN
        RAISE EXCEPTION 'Encontradas % reserva(s) com formato inválido de tstzrange.', v_viol_periodo_fmt;
    END IF;

    -- 3.5. Nenhuma reserva ATIVA em sala inativa ou usuário inativo
    SELECT COUNT(*) INTO v_viol_inativos
    FROM reserva r
    JOIN sala s    ON s.id = r.sala_id
    JOIN usuario u ON u.id = r.usuario_id
    WHERE r.status = 'ATIVA'
      AND (NOT s.ativa OR NOT u.ativo);

    IF v_viol_inativos > 0 THEN
        RAISE EXCEPTION 'Encontradas % reserva(s) ATIVA vinculada(s) a sala ou usuário inativo.', v_viol_inativos;
    END IF;

    -- 3.6. Nenhum usuário ultrapassa 3 reservas ATIVAS futuras
    SELECT COUNT(*) INTO v_viol_limite_3
    FROM (
        SELECT usuario_id
        FROM reserva
        WHERE status = 'ATIVA'
          AND upper(periodo) > clock_timestamp()
        GROUP BY usuario_id
        HAVING COUNT(*) > 3
    ) sub;

    IF v_viol_limite_3 > 0 THEN
        RAISE EXCEPTION 'Encontrados % usuário(s) com mais de 3 reservas ativas futuras.', v_viol_limite_3;
    END IF;

    -- 3.7. Zero sobreposição de horário na mesma sala entre reservas não-canceladas (ATIVA/CONCLUIDA)
    SELECT COUNT(*) INTO v_viol_sobreposicao
    FROM reserva r1
    JOIN reserva r2
      ON r1.sala_id = r2.sala_id
     AND r1.id < r2.id
     AND r1.status <> 'CANCELADA'
     AND r2.status <> 'CANCELADA'
     AND r1.periodo && r2.periodo;

    IF v_viol_sobreposicao > 0 THEN
        RAISE EXCEPTION 'Encontrados % pares de reservas não-canceladas sobrepostas na mesma sala.', v_viol_sobreposicao;
    END IF;

    -- 3.8. Conferência da auditoria (quando trg_auditar_reserva estiver instalada)
    SELECT EXISTS (
        SELECT 1
        FROM pg_trigger
        WHERE tgrelid = 'reserva'::regclass
          AND tgname = 'trg_auditar_reserva'
          AND NOT tgisinternal
    ) INTO v_tem_trigger_audit;

    IF v_tem_trigger_audit THEN
        SELECT COUNT(*) INTO v_qtd_logs FROM log_reserva;
        SELECT COUNT(*) INTO v_qtd_logs_update FROM log_reserva WHERE dados_snapshot ->> 'evento' = 'ATUALIZACAO';
        SELECT COUNT(*) INTO v_qtd_logs_cancel FROM log_reserva WHERE dados_snapshot ->> 'evento' = 'CANCELAMENTO';

        IF v_qtd_logs < v_qtd_reservas OR v_qtd_logs_update < 20 OR v_qtd_logs_cancel < 20 THEN
            RAISE EXCEPTION 'Auditoria incompleta em log_reserva: total=%, atualizacoes=%, cancelamentos=%',
                v_qtd_logs, v_qtd_logs_update, v_qtd_logs_cancel;
        END IF;
    END IF;

    RAISE NOTICE 'OK [Seed]: % reservas válidas (ATIVA=%, CONCLUIDA=%, CANCELADA=%) | % salas | % usuários | % recursos | % vínculos sala_recurso | auditoria=% logs.',
        v_qtd_reservas, v_qtd_ativas, v_qtd_concluidas, v_qtd_canceladas,
        v_qtd_salas, v_qtd_usuarios, v_qtd_recursos, v_qtd_sala_recurso,
        COALESCE(v_qtd_logs, 0);
END
$$;
