-- ============================================================================
-- Roteiro de testes da trigger de auditoria (`trg_auditar_reserva` / `log_reserva`)
--
-- Pré-requisitos:
--   1. Tabelas criadas via `db/curupira_schema.sql`
--   2. Trigger criada via `db/log_reserva_trigger.sql`
--
-- Execução via Docker (PowerShell / Bash):
--   docker compose exec -T db psql -U postgres -d trabalho_db < tests/test_log_reserva_trigger.sql
--
-- O roteiro roda dentro de uma transação com ROLLBACK ao final para não
-- sujar o banco com registros fictícios. Para inspecionar os dados depois,
-- substitua o ROLLBACK final por COMMIT.
-- ============================================================================

BEGIN;

CREATE TEMP TABLE _ctx_teste (
    usuario_id INT NOT NULL,
    sala_id    INT NOT NULL,
    reserva_id INT
) ON COMMIT DROP;

-- ----------------------------------------------------------------------------
-- 0. Massa de dados mínima para satisfazer as FKs e CHECKs de `reserva`
-- ----------------------------------------------------------------------------
WITH
u AS (
    INSERT INTO usuario (idVinculo, nome, email, perfil)
    VALUES ('AUDIT202601', 'Usuario Teste Auditoria', 'audit.teste@instituicao.edu.br', 'ALUNO')
    RETURNING id
),
ts AS (
    INSERT INTO tipo_sala (nome, descricao, duracao_maxima_horas)
    VALUES ('Tipo Teste Auditoria', 'Tipo temporário para teste da trigger', 4)
    RETURNING id
),
s AS (
    INSERT INTO sala (codigo, nome, bloco, capacidade, tipo_sala_id)
    SELECT 'AUD-101', 'Sala Teste Auditoria', 'Bloco T', 30, ts.id
    FROM ts
    RETURNING id
)
INSERT INTO _ctx_teste (usuario_id, sala_id)
SELECT u.id, s.id FROM u, s;

-- ----------------------------------------------------------------------------
-- 1. Teste de INSERT (criação de reserva com status padrão 'ATIVA')
-- ----------------------------------------------------------------------------
WITH nova_reserva AS (
    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
    SELECT
        usuario_id,
        sala_id,
        tstzrange('2026-12-10 14:00:00-03', '2026-12-10 16:00:00-03', '[)'),
        15,
        'Reunião inicial de projeto'
    FROM _ctx_teste
    RETURNING id
)
UPDATE _ctx_teste
SET reserva_id = nova_reserva.id
FROM nova_reserva;

-- ----------------------------------------------------------------------------
-- 2. Teste de UPDATE (alteração de finalidade e quantidade de participantes)
-- ----------------------------------------------------------------------------
UPDATE reserva
SET
    finalidade        = 'Reunião de projeto (sala ampliada)',
    qtd_participantes = 25,
    atualizado_em     = clock_timestamp()
WHERE id = (SELECT reserva_id FROM _ctx_teste);

-- ----------------------------------------------------------------------------
-- 3. Teste de CANCELAMENTO por mudança de status ('ATIVA' -> 'CANCELADA')
-- ----------------------------------------------------------------------------
UPDATE reserva
SET
    status        = 'CANCELADA',
    atualizado_em = clock_timestamp()
WHERE id = (SELECT reserva_id FROM _ctx_teste);

-- ----------------------------------------------------------------------------
-- 4. Teste de DELETE (comprova preservação do histórico sem FK em log_reserva)
-- ----------------------------------------------------------------------------
DELETE FROM reserva
WHERE id = (SELECT reserva_id FROM _ctx_teste);

-- ----------------------------------------------------------------------------
-- 5. Roteiro de consulta para conferência visual do histórico
-- ----------------------------------------------------------------------------
SELECT
    l.id                                                      AS log_id,
    l.reserva_id,
    l.operacao,
    l.status_anterior,
    l.status_novo,
    l.dados_snapshot ->> 'evento'                             AS evento,
    l.dados_snapshot -> 'anterior' ->> 'finalidade'           AS finalidade_anterior,
    l.dados_snapshot -> 'novo' ->> 'finalidade'               AS finalidade_nova,
    (l.dados_snapshot -> 'novo' ->> 'qtd_participantes')::INT AS qtd_participantes_nova,
    l.usuario_banco,
    l.data_hora
FROM log_reserva l
WHERE l.reserva_id = (SELECT reserva_id FROM _ctx_teste)
ORDER BY l.id ASC;

-- ----------------------------------------------------------------------------
-- 6. Validações automatizadas (falha com erro explícito se algo divergir)
-- ----------------------------------------------------------------------------
DO $$
DECLARE
    v_reserva_id INT;
    v_logs       log_reserva[];
BEGIN
    SELECT reserva_id INTO v_reserva_id FROM _ctx_teste;

    SELECT ARRAY_AGG(l ORDER BY l.id ASC)
    INTO v_logs
    FROM log_reserva l
    WHERE l.reserva_id = v_reserva_id;

    IF COALESCE(array_length(v_logs, 1), 0) <> 4 THEN
        RAISE EXCEPTION 'Esperados 4 registros em log_reserva para reserva_id=%, encontrados %',
            v_reserva_id, COALESCE(array_length(v_logs, 1), 0);
    END IF;

    -- Log 1: INSERT
    IF v_logs[1].operacao <> 'INSERT'
       OR v_logs[1].status_anterior IS NOT NULL
       OR v_logs[1].status_novo <> 'ATIVA'
       OR v_logs[1].dados_snapshot ->> 'evento' <> 'CRIACAO'
       OR v_logs[1].dados_snapshot -> 'novo' ->> 'finalidade' <> 'Reunião inicial de projeto' THEN
        RAISE EXCEPTION 'Falha na validação do log de INSERT: %', to_jsonb(v_logs[1]);
    END IF;

    -- Log 2: UPDATE comum
    IF v_logs[2].operacao <> 'UPDATE'
       OR v_logs[2].status_anterior <> 'ATIVA'
       OR v_logs[2].status_novo <> 'ATIVA'
       OR v_logs[2].dados_snapshot ->> 'evento' <> 'ATUALIZACAO'
       OR v_logs[2].dados_snapshot -> 'anterior' ->> 'finalidade' <> 'Reunião inicial de projeto'
       OR v_logs[2].dados_snapshot -> 'novo' ->> 'finalidade' <> 'Reunião de projeto (sala ampliada)'
       OR (v_logs[2].dados_snapshot -> 'novo' ->> 'qtd_participantes')::INT <> 25 THEN
        RAISE EXCEPTION 'Falha na validação do log de UPDATE: %', to_jsonb(v_logs[2]);
    END IF;

    -- Log 3: Cancelamento por mudança de status
    IF v_logs[3].operacao <> 'UPDATE'
       OR v_logs[3].status_anterior <> 'ATIVA'
       OR v_logs[3].status_novo <> 'CANCELADA'
       OR v_logs[3].dados_snapshot ->> 'evento' <> 'CANCELAMENTO' THEN
        RAISE EXCEPTION 'Falha na validação do log de CANCELAMENTO: %', to_jsonb(v_logs[3]);
    END IF;

    -- Log 4: DELETE (histórico preservado após exclusão)
    IF v_logs[4].operacao <> 'DELETE'
       OR v_logs[4].status_anterior <> 'CANCELADA'
       OR v_logs[4].status_novo IS NOT NULL
       OR v_logs[4].dados_snapshot ->> 'evento' <> 'EXCLUSAO' THEN
        RAISE EXCEPTION 'Falha na validação do log de DELETE: %', to_jsonb(v_logs[4]);
    END IF;

    -- Ordem temporal e preenchimento de auditoria
    IF v_logs[1].data_hora IS NULL
       OR v_logs[1].usuario_banco IS NULL
       OR NOT (v_logs[1].data_hora <= v_logs[2].data_hora
               AND v_logs[2].data_hora <= v_logs[3].data_hora
               AND v_logs[3].data_hora <= v_logs[4].data_hora) THEN
        RAISE EXCEPTION 'Falha na validação temporal/usuário dos logs';
    END IF;

    RAISE NOTICE 'Sucesso: os 4 eventos de auditoria (INSERT, UPDATE, CANCELAMENTO e DELETE) foram validados para reserva_id=%.', v_reserva_id;
END
$$;

ROLLBACK;
