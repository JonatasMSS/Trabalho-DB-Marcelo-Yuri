-- ============================================================================
-- Roteiro de testes das views operacionais (`v_agenda_dia` e `v_reservas_usuario`)
--
-- Pré-requisitos:
--   1. Tabelas criadas via `db/curupira_schema.sql`
--   2. Views criadas via `db/views_reserva.sql`
--
-- Execução via Docker (PowerShell):
--   Get-Content tests/test_views_reserva.sql -Raw | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db
--
-- Execução via Docker (Bash):
--   docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < tests/test_views_reserva.sql
--
-- O roteiro roda dentro de uma transação com ROLLBACK ao final para não
-- sujar o banco com registros fictícios. Para inspecionar os dados depois,
-- substitua o ROLLBACK final por COMMIT.
-- ============================================================================

BEGIN;

CREATE TEMP TABLE _ctx_views (
    usuario_1_id INT NOT NULL,
    usuario_2_id INT NOT NULL,
    sala_a_id    INT NOT NULL,
    sala_b_id    INT NOT NULL
) ON COMMIT DROP;

-- ----------------------------------------------------------------------------
-- 0. Massa de dados temporária: 2 usuários, 1 tipo de sala, 2 salas e 6 reservas
--    cobrindo status ('ATIVA', 'CANCELADA', 'CONCLUIDA'), múltiplas salas,
--    múltiplos usuários e caso de borda de fuso horário (UTC vs America/Sao_Paulo).
-- ----------------------------------------------------------------------------
WITH
u1 AS (
    INSERT INTO usuario (idVinculo, nome, email, perfil)
    VALUES ('VIEW202601', 'Ana Teste Views', 'ana.views@instituicao.edu.br', 'ALUNO')
    RETURNING id
),
u2 AS (
    INSERT INTO usuario (idVinculo, nome, email, perfil)
    VALUES (NULL, 'Bruno Teste Views', 'bruno.views@instituicao.edu.br', 'PROFESSOR')
    RETURNING id
),
ts AS (
    INSERT INTO tipo_sala (nome, descricao, duracao_maxima_horas)
    VALUES ('Tipo Teste Views', 'Tipo temporário para validação das views', 4)
    RETURNING id
),
sa AS (
    INSERT INTO sala (codigo, nome, bloco, capacidade, tipo_sala_id)
    SELECT 'VW-101', 'Laboratório Teste A', 'Bloco V', 30, ts.id
    FROM ts
    RETURNING id
),
sb AS (
    INSERT INTO sala (codigo, nome, bloco, capacidade, tipo_sala_id)
    SELECT 'VW-102', 'Sala Teste B', 'Bloco V', 20, ts.id
    FROM ts
    RETURNING id
)
INSERT INTO _ctx_views (usuario_1_id, usuario_2_id, sala_a_id, sala_b_id)
SELECT u1.id, u2.id, sa.id, sb.id
FROM u1, u2, sa, sb;

-- R1: Sala A, Usuário 1, dia 2026-12-10 08:00-10:00 (-03), CONCLUIDA
INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
SELECT
    usuario_1_id,
    sala_a_id,
    tstzrange('2026-12-10 08:00:00-03', '2026-12-10 10:00:00-03', '[)'),
    12,
    'Aula concluída de manhã',
    'CONCLUIDA'
FROM _ctx_views;

-- R2: Sala A, Usuário 1, dia 2026-12-10 14:00-16:00 (-03), ATIVA
INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
SELECT
    usuario_1_id,
    sala_a_id,
    tstzrange('2026-12-10 14:00:00-03', '2026-12-10 16:00:00-03', '[)'),
    18,
    'Monitoria ativa à tarde',
    'ATIVA'
FROM _ctx_views;

-- R3: Sala A, Usuário 1, dia 2026-12-10 14:00-16:00 (-03), CANCELADA
--     (mesmo horário de R2 — permitido pela EXCLUDE pois status <> 'ATIVA';
--      NÃO deve aparecer em v_agenda_dia, mas DEVE aparecer em v_reservas_usuario)
INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
SELECT
    usuario_1_id,
    sala_a_id,
    tstzrange('2026-12-10 14:00:00-03', '2026-12-10 16:00:00-03', '[)'),
    10,
    'Reserva cancelada na tarde',
    'CANCELADA'
FROM _ctx_views;

-- R4: Sala A, Usuário 2, dia 2026-12-10 22:00-23:30 (-03), ATIVA
--     Caso de borda de fuso: em UTC isso é 2026-12-11 01:00+00 a 02:30+00,
--     mas em America/Sao_Paulo pertence ao dia local 2026-12-10.
INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
SELECT
    usuario_2_id,
    sala_a_id,
    tstzrange('2026-12-10 22:00:00-03', '2026-12-10 23:30:00-03', '[)'),
    15,
    'Reunião noturna (borda UTC)',
    'ATIVA'
FROM _ctx_views;

-- R5: Sala A, Usuário 2, dia 2026-12-11 09:00-11:00 (-03), ATIVA
INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
SELECT
    usuario_2_id,
    sala_a_id,
    tstzrange('2026-12-11 09:00:00-03', '2026-12-11 11:00:00-03', '[)'),
    8,
    'Seminário do dia seguinte',
    'ATIVA'
FROM _ctx_views;

-- R6: Sala B, Usuário 1, dia 2026-12-10 14:00-16:00 (-03), ATIVA
--     (mesmo dia/horário de R2, mas em outra sala)
INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
SELECT
    usuario_1_id,
    sala_b_id,
    tstzrange('2026-12-10 14:00:00-03', '2026-12-10 16:00:00-03', '[)'),
    20,
    'Oficina na Sala B',
    'ATIVA'
FROM _ctx_views;

-- ----------------------------------------------------------------------------
-- 1. Consultas de conferência visual dos filtros principais
-- ----------------------------------------------------------------------------

-- 1.1 Agenda da Sala A em 2026-12-10 (espera R1, R2 e R4 — sem R3 cancelada)
SELECT
    reserva_id,
    sala_codigo,
    data_local,
    inicio AT TIME ZONE 'America/Sao_Paulo' AS inicio_local,
    fim    AT TIME ZONE 'America/Sao_Paulo' AS fim_local,
    usuario_nome,
    status,
    finalidade
FROM v_agenda_dia
WHERE sala_id = (SELECT sala_a_id FROM _ctx_views)
  AND data_local = DATE '2026-12-10'
ORDER BY inicio ASC;

-- 1.2 Histórico completo do Usuário 1 (espera R1, R2, R3 e R6 — incluindo CANCELADA)
SELECT
    reserva_id,
    usuario_nome,
    id_vinculo,
    sala_codigo,
    data_local,
    status,
    finalidade
FROM v_reservas_usuario
WHERE usuario_id = (SELECT usuario_1_id FROM _ctx_views)
ORDER BY inicio ASC, reserva_id ASC;

-- ----------------------------------------------------------------------------
-- 2. Validações automatizadas (falha com erro explícito se algo divergir)
-- ----------------------------------------------------------------------------
DO $$
DECLARE
    v_ctx           _ctx_views%ROWTYPE;
    v_qtd           INT;
    v_data_noturna  DATE;
BEGIN
    SELECT * INTO v_ctx FROM _ctx_views;

    -- ------------------------------------------------------------------------
    -- 2.1 v_agenda_dia: filtro por sala + dia local (exclui CANCELADA e outra sala)
    -- ------------------------------------------------------------------------
    SELECT COUNT(*) INTO v_qtd
    FROM v_agenda_dia
    WHERE sala_id = v_ctx.sala_a_id
      AND data_local = DATE '2026-12-10';

    IF v_qtd <> 3 THEN
        RAISE EXCEPTION 'v_agenda_dia (Sala A, 2026-12-10): esperadas 3 reservas (R1, R2, R4), encontradas %', v_qtd;
    END IF;

    -- Garante que nenhuma reserva CANCELADA aparece em v_agenda_dia
    SELECT COUNT(*) INTO v_qtd
    FROM v_agenda_dia
    WHERE sala_id = v_ctx.sala_a_id
      AND status = 'CANCELADA';

    IF v_qtd <> 0 THEN
        RAISE EXCEPTION 'v_agenda_dia não deveria expor reservas CANCELADA, encontradas %', v_qtd;
    END IF;

    -- Filtro adicional por status = 'ATIVA' na agenda do dia (R2 e R4)
    SELECT COUNT(*) INTO v_qtd
    FROM v_agenda_dia
    WHERE sala_id = v_ctx.sala_a_id
      AND data_local = DATE '2026-12-10'
      AND status = 'ATIVA';

    IF v_qtd <> 2 THEN
        RAISE EXCEPTION 'v_agenda_dia (Sala A, 2026-12-10, ATIVA): esperadas 2 reservas (R2, R4), encontradas %', v_qtd;
    END IF;

    -- Filtro adicional por status = 'CONCLUIDA' na agenda do dia (R1)
    SELECT COUNT(*) INTO v_qtd
    FROM v_agenda_dia
    WHERE sala_id = v_ctx.sala_a_id
      AND data_local = DATE '2026-12-10'
      AND status = 'CONCLUIDA';

    IF v_qtd <> 1 THEN
        RAISE EXCEPTION 'v_agenda_dia (Sala A, 2026-12-10, CONCLUIDA): esperada 1 reserva (R1), encontradas %', v_qtd;
    END IF;

    -- Isolamento por sala: Sala B no dia 2026-12-10 deve ter apenas R6
    SELECT COUNT(*) INTO v_qtd
    FROM v_agenda_dia
    WHERE sala_id = v_ctx.sala_b_id
      AND data_local = DATE '2026-12-10';

    IF v_qtd <> 1 THEN
        RAISE EXCEPTION 'v_agenda_dia (Sala B, 2026-12-10): esperada 1 reserva (R6), encontradas %', v_qtd;
    END IF;

    -- ------------------------------------------------------------------------
    -- 2.2 Fuso horário: borda 22:00-03 (01:00 UTC do dia seguinte)
    -- ------------------------------------------------------------------------
    -- Mesmo com a sessão em UTC, `data_local` deve continuar sendo 2026-12-10
    EXECUTE 'SET LOCAL TIME ZONE ''UTC''';

    SELECT data_local INTO v_data_noturna
    FROM v_agenda_dia
    WHERE sala_id = v_ctx.sala_a_id
      AND finalidade = 'Reunião noturna (borda UTC)';

    IF v_data_noturna <> DATE '2026-12-10' THEN
        RAISE EXCEPTION 'Falha de fuso: reserva de 22:00-03 deveria ter data_local=2026-12-10 mesmo com sessão UTC, obtido %', v_data_noturna;
    END IF;

    -- No dia 2026-12-11 na Sala A deve aparecer somente R5 (não R4)
    SELECT COUNT(*) INTO v_qtd
    FROM v_agenda_dia
    WHERE sala_id = v_ctx.sala_a_id
      AND data_local = DATE '2026-12-11';

    IF v_qtd <> 1 THEN
        RAISE EXCEPTION 'v_agenda_dia (Sala A, 2026-12-11): esperada 1 reserva (R5), encontradas %', v_qtd;
    END IF;

    -- Filtro equivalente por sobreposição de intervalo TSTZRANGE com fuso explícito
    SELECT COUNT(*) INTO v_qtd
    FROM v_agenda_dia
    WHERE sala_id = v_ctx.sala_a_id
      AND periodo && tstzrange(
          '2026-12-10 00:00:00-03'::TIMESTAMPTZ,
          '2026-12-11 00:00:00-03'::TIMESTAMPTZ,
          '[)'
      );

    IF v_qtd <> 3 THEN
        RAISE EXCEPTION 'v_agenda_dia por sobreposição TSTZRANGE (2026-12-10 -03): esperadas 3 reservas, encontradas %', v_qtd;
    END IF;

    -- ------------------------------------------------------------------------
    -- 2.3 v_reservas_usuario: filtros por usuário, identificação, sala e status
    -- ------------------------------------------------------------------------
    -- Usuário 1 deve enxergar todas as suas 4 reservas (R1, R2, R3, R6)
    SELECT COUNT(*) INTO v_qtd
    FROM v_reservas_usuario
    WHERE usuario_id = v_ctx.usuario_1_id;

    IF v_qtd <> 4 THEN
        RAISE EXCEPTION 'v_reservas_usuario (Usuário 1): esperadas 4 reservas, encontradas %', v_qtd;
    END IF;

    -- Usuário 1 deve enxergar sua reserva CANCELADA (R3)
    SELECT COUNT(*) INTO v_qtd
    FROM v_reservas_usuario
    WHERE usuario_id = v_ctx.usuario_1_id
      AND status = 'CANCELADA';

    IF v_qtd <> 1 THEN
        RAISE EXCEPTION 'v_reservas_usuario (Usuário 1, CANCELADA): esperada 1 reserva (R3), encontradas %', v_qtd;
    END IF;

    -- Usuário 1 filtrando por id_vinculo + status = 'ATIVA' (R2 e R6)
    SELECT COUNT(*) INTO v_qtd
    FROM v_reservas_usuario
    WHERE id_vinculo = 'VIEW202601'
      AND status = 'ATIVA';

    IF v_qtd <> 2 THEN
        RAISE EXCEPTION 'v_reservas_usuario (id_vinculo=VIEW202601, ATIVA): esperadas 2 reservas (R2, R6), encontradas %', v_qtd;
    END IF;

    -- Usuário 1 filtrando por sala específica (Sala A -> R1, R2, R3)
    SELECT COUNT(*) INTO v_qtd
    FROM v_reservas_usuario
    WHERE usuario_id = v_ctx.usuario_1_id
      AND sala_id = v_ctx.sala_a_id;

    IF v_qtd <> 3 THEN
        RAISE EXCEPTION 'v_reservas_usuario (Usuário 1, Sala A): esperadas 3 reservas (R1, R2, R3), encontradas %', v_qtd;
    END IF;

    -- Usuário 2 filtrando por e-mail (R4 e R5; id_vinculo é NULL para PROFESSOR)
    SELECT COUNT(*) INTO v_qtd
    FROM v_reservas_usuario
    WHERE usuario_email = 'bruno.views@instituicao.edu.br';

    IF v_qtd <> 2 THEN
        RAISE EXCEPTION 'v_reservas_usuario (email Bruno): esperadas 2 reservas (R4, R5), encontradas %', v_qtd;
    END IF;

    -- Usuário 2 filtrando por data_local = 2026-12-10 (apenas R4 noturna)
    SELECT COUNT(*) INTO v_qtd
    FROM v_reservas_usuario
    WHERE usuario_id = v_ctx.usuario_2_id
      AND data_local = DATE '2026-12-10';

    IF v_qtd <> 1 THEN
        RAISE EXCEPTION 'v_reservas_usuario (Usuário 2, 2026-12-10): esperada 1 reserva (R4), encontradas %', v_qtd;
    END IF;

    RAISE NOTICE 'Sucesso: todos os testes de v_agenda_dia e v_reservas_usuario (sala, usuário, status e fuso horário) passaram.';
END
$$;

ROLLBACK;
