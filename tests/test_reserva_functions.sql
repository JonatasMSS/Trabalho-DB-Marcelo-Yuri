-- ============================================================================
-- Roteiro de testes das funções `criar_reserva(...)` e `cancelar_reserva(...)`
--
-- Pré-requisitos:
--   1. Schema base criado via `db/curupira_schema.sql`
--   2. Auditoria instalada via `db/log_reserva_trigger.sql`
--   3. Funções instaladas via `db/reserva_functions.sql`
--
-- Execução via Docker (PowerShell / Bash):
--   docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < tests/test_reserva_functions.sql
--
-- O roteiro roda dentro de uma transação com ROLLBACK ao final para não
-- sujar o banco com dados fictícios.
-- ============================================================================

BEGIN;

CREATE TEMP TABLE _ctx_func_teste (
    usuario_ativo_id       INT NOT NULL,
    usuario_outro_id       INT NOT NULL,
    usuario_admin_id       INT NOT NULL,
    usuario_inativo_id     INT NOT NULL,
    usuario_admin_inat_id  INT NOT NULL,
    sala_ativa_id          INT NOT NULL,
    sala_inativa_id        INT NOT NULL,
    reserva_1_id           INT,
    reserva_2_id           INT,
    reserva_concluida_id   INT
) ON COMMIT DROP;

-- ----------------------------------------------------------------------------
-- 0. Massa de dados isolada para os testes
-- ----------------------------------------------------------------------------
WITH
ts AS (
    INSERT INTO tipo_sala (nome, descricao, duracao_maxima_horas)
    VALUES ('Tipo Teste Funcoes', 'Tipo temporário para teste de funções', 4)
    RETURNING id
),
u_ativo AS (
    INSERT INTO usuario (idVinculo, nome, email, perfil, ativo)
    VALUES ('FUNC202601', 'Usuario Ativo Funcoes', 'func.ativo@instituicao.edu.br', 'ALUNO', TRUE)
    RETURNING id
),
u_outro AS (
    INSERT INTO usuario (idVinculo, nome, email, perfil, ativo)
    VALUES ('FUNC202602', 'Outro Usuario Funcoes', 'func.outro@instituicao.edu.br', 'PROFESSOR', TRUE)
    RETURNING id
),
u_admin AS (
    INSERT INTO usuario (idVinculo, nome, email, perfil, ativo)
    VALUES ('FUNC202603', 'Admin Funcoes', 'func.admin@instituicao.edu.br', 'ADMIN', TRUE)
    RETURNING id
),
u_inativo AS (
    INSERT INTO usuario (idVinculo, nome, email, perfil, ativo)
    VALUES ('FUNC202604', 'Usuario Inativo Funcoes', 'func.inativo@instituicao.edu.br', 'ALUNO', FALSE)
    RETURNING id
),
u_admin_inat AS (
    INSERT INTO usuario (idVinculo, nome, email, perfil, ativo)
    VALUES ('FUNC202605', 'Admin Inativo Funcoes', 'func.admin.inativo@instituicao.edu.br', 'ADMIN', FALSE)
    RETURNING id
),
s_ativa AS (
    INSERT INTO sala (codigo, nome, bloco, capacidade, tipo_sala_id, ativa)
    SELECT 'FNC-101', 'Sala Ativa Funcoes', 'Bloco F', 20, ts.id, TRUE
    FROM ts
    RETURNING id
),
s_inativa AS (
    INSERT INTO sala (codigo, nome, bloco, capacidade, tipo_sala_id, ativa)
    SELECT 'FNC-102', 'Sala Inativa Funcoes', 'Bloco F', 20, ts.id, FALSE
    FROM ts
    RETURNING id
)
INSERT INTO _ctx_func_teste (
    usuario_ativo_id,
    usuario_outro_id,
    usuario_admin_id,
    usuario_inativo_id,
    usuario_admin_inat_id,
    sala_ativa_id,
    sala_inativa_id
)
SELECT
    u_ativo.id,
    u_outro.id,
    u_admin.id,
    u_inativo.id,
    u_admin_inat.id,
    s_ativa.id,
    s_inativa.id
FROM u_ativo, u_outro, u_admin, u_inativo, u_admin_inat, s_ativa, s_inativa;

-- ----------------------------------------------------------------------------
-- 1. Sucesso na criação, conflito pela constraint, cancelamento e auditoria
-- ----------------------------------------------------------------------------
DO $$
DECLARE
    v_ctx                 _ctx_func_teste%ROWTYPE;
    v_res_1               reserva%ROWTYPE;
    v_res_2               reserva%ROWTYPE;
    v_res_cancelada       reserva%ROWTYPE;
    v_res_reocupada       reserva%ROWTYPE;
    v_res_concluida       reserva%ROWTYPE;
    v_count_reservas_ini  INT;
    v_count_logs_ini      INT;
    v_count_reservas_now  INT;
    v_count_logs_now      INT;
    v_sqlstate            TEXT;
    v_message             TEXT;
    v_constraint          TEXT;
    v_log_criacao         log_reserva%ROWTYPE;
    v_log_cancelamento    log_reserva%ROWTYPE;
    v_t1_ini              TIMESTAMPTZ := '2026-12-20 14:00:00-03';
    v_t1_fim              TIMESTAMPTZ := '2026-12-20 16:00:00-03';
    v_t2_ini              TIMESTAMPTZ := '2026-12-20 16:00:00-03';
    v_t2_fim              TIMESTAMPTZ := '2026-12-20 18:00:00-03';
BEGIN
    SELECT * INTO v_ctx FROM _ctx_func_teste;

    -- 1.1. Criação válida com assinatura principal (6 parâmetros)
    v_res_1 := criar_reserva(
        v_ctx.usuario_ativo_id,
        v_ctx.sala_ativa_id,
        v_t1_ini,
        v_t1_fim,
        10,
        '  Seminário de Banco de Dados  '
    );

    IF v_res_1.id IS NULL
       OR v_res_1.status <> 'ATIVA'
       OR v_res_1.finalidade <> 'Seminário de Banco de Dados'
       OR v_res_1.periodo <> tstzrange(v_t1_ini, v_t1_fim, '[)') THEN
        RAISE EXCEPTION 'Falha no retorno de criar_reserva (6 args): %', to_jsonb(v_res_1);
    END IF;

    UPDATE _ctx_func_teste SET reserva_1_id = v_res_1.id;

    -- Conferência de auditoria (#4) para criação
    SELECT * INTO v_log_criacao
    FROM log_reserva
    WHERE reserva_id = v_res_1.id
      AND operacao = 'INSERT';

    IF NOT FOUND
       OR v_log_criacao.status_anterior IS NOT NULL
       OR v_log_criacao.status_novo <> 'ATIVA'
       OR v_log_criacao.dados_snapshot ->> 'evento' <> 'CRIACAO' THEN
        RAISE EXCEPTION 'Auditoria de CRIACAO ausente ou inválida para reserva_id=%', v_res_1.id;
    END IF;

    -- 1.2. Criação válida adjacente [16:00, 18:00) via sobrecarga TSTZRANGE (5 parâmetros)
    v_res_2 := criar_reserva(
        v_ctx.usuario_ativo_id,
        v_ctx.sala_ativa_id,
        tstzrange(v_t2_ini, v_t2_fim, '[)'),
        15,
        'Monitoria adjacente'
    );

    IF v_res_2.id IS NULL OR v_res_2.status <> 'ATIVA' THEN
        RAISE EXCEPTION 'Falha na criação de reserva adjacente via sobrecarga TSTZRANGE.';
    END IF;

    UPDATE _ctx_func_teste SET reserva_2_id = v_res_2.id;

    -- Marca contagem base após os dois sucessos
    SELECT COUNT(*) INTO v_count_reservas_ini FROM reserva WHERE sala_id = v_ctx.sala_ativa_id;
    SELECT COUNT(*) INTO v_count_logs_ini
    FROM log_reserva
    WHERE reserva_id IN (v_res_1.id, v_res_2.id);

    -- ------------------------------------------------------------------------
    -- 2. Testes de falha em `criar_reserva` SEM persistência parcial
    -- ------------------------------------------------------------------------

    -- 2.1. Conflito de horário (garantido pela constraint `ex_reserva_sem_conflito` - 23P01)
    BEGIN
        PERFORM criar_reserva(
            v_ctx.usuario_outro_id,
            v_ctx.sala_ativa_id,
            '2026-12-20 15:00:00-03'::timestamptz,
            '2026-12-20 17:00:00-03'::timestamptz,
            5,
            'Tentativa conflitante'
        );
        RAISE EXCEPTION 'Erro esperado de conflito não foi lançado!';
    EXCEPTION
        WHEN exclusion_violation THEN
            GET STACKED DIAGNOSTICS
                v_sqlstate   = RETURNED_SQLSTATE,
                v_message    = MESSAGE_TEXT,
                v_constraint = CONSTRAINT_NAME;

            IF v_sqlstate <> '23P01'
               OR v_constraint <> 'ex_reserva_sem_conflito'
               OR v_message NOT ILIKE '%Conflito de horário%' THEN
                RAISE EXCEPTION 'Exceção de conflito fora do contrato: sqlstate=%, constraint=%, msg=%',
                    v_sqlstate, v_constraint, v_message;
            END IF;
    END;

    -- 2.2. Entradas inválidas (parâmetros nulos, <= 0, início >= fim, finalidade vazia / > 200 chars)
    BEGIN
        PERFORM criar_reserva(0, v_ctx.sala_ativa_id, v_t1_ini, v_t1_fim, 5, 'Teste');
        RAISE EXCEPTION 'Deveria falhar para usuario_id <= 0';
    EXCEPTION WHEN invalid_parameter_value THEN NULL;
    END;

    BEGIN
        PERFORM criar_reserva(v_ctx.usuario_ativo_id, NULL, v_t1_ini, v_t1_fim, 5, 'Teste');
        RAISE EXCEPTION 'Deveria falhar para sala_id NULL';
    EXCEPTION WHEN invalid_parameter_value THEN NULL;
    END;

    BEGIN
        PERFORM criar_reserva(v_ctx.usuario_ativo_id, v_ctx.sala_ativa_id, v_t1_fim, v_t1_ini, 5, 'Teste');
        RAISE EXCEPTION 'Deveria falhar para inicio >= fim';
    EXCEPTION WHEN invalid_parameter_value THEN NULL;
    END;

    BEGIN
        PERFORM criar_reserva(v_ctx.usuario_ativo_id, v_ctx.sala_ativa_id, v_t1_ini, v_t1_fim, 0, 'Teste');
        RAISE EXCEPTION 'Deveria falhar para qtd_participantes <= 0';
    EXCEPTION WHEN invalid_parameter_value THEN NULL;
    END;

    BEGIN
        PERFORM criar_reserva(v_ctx.usuario_ativo_id, v_ctx.sala_ativa_id, v_t1_ini, v_t1_fim, 5, '   ');
        RAISE EXCEPTION 'Deveria falhar para finalidade vazia';
    EXCEPTION WHEN invalid_parameter_value THEN NULL;
    END;

    BEGIN
        PERFORM criar_reserva(v_ctx.usuario_ativo_id, v_ctx.sala_ativa_id, v_t1_ini, v_t1_fim, 5, repeat('X', 201));
        RAISE EXCEPTION 'Deveria falhar para finalidade > 200 caracteres';
    EXCEPTION WHEN invalid_parameter_value THEN NULL;
    END;

    BEGIN
        PERFORM criar_reserva(v_ctx.usuario_ativo_id, v_ctx.sala_ativa_id, 'empty'::tstzrange, 5, 'Teste');
        RAISE EXCEPTION 'Deveria falhar para tstzrange vazio';
    EXCEPTION WHEN invalid_parameter_value THEN NULL;
    END;

    -- 2.3. Usuário/sala inexistentes, inativos ou acima da capacidade
    BEGIN
        PERFORM criar_reserva(9999999, v_ctx.sala_ativa_id, '2026-12-21 10:00-03', '2026-12-21 11:00-03', 5, 'Teste');
        RAISE EXCEPTION 'Deveria falhar para usuario inexistente';
    EXCEPTION WHEN foreign_key_violation THEN NULL;
    END;

    BEGIN
        PERFORM criar_reserva(v_ctx.usuario_inativo_id, v_ctx.sala_ativa_id, '2026-12-21 10:00-03', '2026-12-21 11:00-03', 5, 'Teste');
        RAISE EXCEPTION 'Deveria falhar para usuario inativo';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    BEGIN
        PERFORM criar_reserva(v_ctx.usuario_ativo_id, 9999999, '2026-12-21 10:00-03', '2026-12-21 11:00-03', 5, 'Teste');
        RAISE EXCEPTION 'Deveria falhar para sala inexistente';
    EXCEPTION WHEN foreign_key_violation THEN NULL;
    END;

    BEGIN
        PERFORM criar_reserva(v_ctx.usuario_ativo_id, v_ctx.sala_inativa_id, '2026-12-21 10:00-03', '2026-12-21 11:00-03', 5, 'Teste');
        RAISE EXCEPTION 'Deveria falhar para sala inativa';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    BEGIN
        PERFORM criar_reserva(v_ctx.usuario_ativo_id, v_ctx.sala_ativa_id, '2026-12-21 10:00-03', '2026-12-21 11:00-03', 21, 'Teste');
        RAISE EXCEPTION 'Deveria falhar para qtd_participantes > capacidade';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    -- Confirma que NENHUMA falha gerou persistência parcial em `reserva` ou `log_reserva`
    SELECT COUNT(*) INTO v_count_reservas_now FROM reserva WHERE sala_id = v_ctx.sala_ativa_id;
    SELECT COUNT(*) INTO v_count_logs_now
    FROM log_reserva
    WHERE reserva_id IN (v_res_1.id, v_res_2.id);

    IF v_count_reservas_now <> v_count_reservas_ini OR v_count_logs_now <> v_count_logs_ini THEN
        RAISE EXCEPTION 'Persistência parcial detectada após falhas em criar_reserva!';
    END IF;

    -- ------------------------------------------------------------------------
    -- 3. Testes de `cancelar_reserva`: sucesso, auditoria, reocupação e erros
    -- ------------------------------------------------------------------------

    -- 3.1. Tentativa por usuário não titular e não ADMIN deve falhar (42501)
    BEGIN
        PERFORM cancelar_reserva(v_res_1.id, v_ctx.usuario_outro_id);
        RAISE EXCEPTION 'Deveria negar cancelamento por usuário não titular';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;

    -- 3.1b. Tentativa por usuário inativo (inclusive ADMIN inativo) deve falhar (23514)
    BEGIN
        PERFORM cancelar_reserva(v_res_1.id, v_ctx.usuario_inativo_id);
        RAISE EXCEPTION 'Deveria negar cancelamento por usuário inativo';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    BEGIN
        PERFORM cancelar_reserva(v_res_1.id, v_ctx.usuario_admin_inat_id);
        RAISE EXCEPTION 'Deveria negar cancelamento por ADMIN inativo';
    EXCEPTION
        WHEN check_violation THEN
            GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
            IF v_message NOT ILIKE '%está inativo e não pode cancelar reservas%' THEN
                RAISE EXCEPTION 'Mensagem inesperada para ADMIN inativo: %', v_message;
            END IF;
    END;

    -- 3.2. Cancelamento válido pelo titular
    v_res_cancelada := cancelar_reserva(v_res_1.id, v_ctx.usuario_ativo_id);

    IF v_res_cancelada.status <> 'CANCELADA'
       OR v_res_cancelada.atualizado_em < v_res_1.criado_em THEN
        RAISE EXCEPTION 'Falha ao cancelar reserva válida: %', to_jsonb(v_res_cancelada);
    END IF;

    -- Conferência de auditoria (#4) para cancelamento
    SELECT * INTO v_log_cancelamento
    FROM log_reserva
    WHERE reserva_id = v_res_1.id
      AND operacao = 'UPDATE'
      AND dados_snapshot ->> 'evento' = 'CANCELAMENTO';

    IF NOT FOUND
       OR v_log_cancelamento.status_anterior <> 'ATIVA'
       OR v_log_cancelamento.status_novo <> 'CANCELADA' THEN
        RAISE EXCEPTION 'Auditoria de CANCELAMENTO ausente ou inválida para reserva_id=%', v_res_1.id;
    END IF;

    -- 3.3. Cancelar novamente a mesma reserva já cancelada deve falhar com mensagem clara
    BEGIN
        PERFORM cancelar_reserva(v_res_1.id);
        RAISE EXCEPTION 'Deveria falhar ao cancelar reserva já cancelada';
    EXCEPTION
        WHEN object_not_in_prerequisite_state THEN
            GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
            IF v_message NOT ILIKE '%já está com status CANCELADA%' THEN
                RAISE EXCEPTION 'Mensagem inesperada para reserva já cancelada: %', v_message;
            END IF;
    END;

    -- 3.4. Cancelar reserva inexistente deve falhar com mensagem clara (P0002)
    BEGIN
        PERFORM cancelar_reserva(9999999);
        RAISE EXCEPTION 'Deveria falhar para reserva inexistente';
    EXCEPTION
        WHEN no_data_found THEN
            GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
            IF v_message NOT ILIKE '%Reserva não encontrada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada para reserva inexistente: %', v_message;
            END IF;
    END;

    -- 3.5. Cancelar reserva com ID inválido deve falhar (22023)
    BEGIN
        PERFORM cancelar_reserva(-5);
        RAISE EXCEPTION 'Deveria falhar para reserva_id <= 0';
    EXCEPTION WHEN invalid_parameter_value THEN NULL;
    END;

    -- 3.6. Cancelar reserva CONCLUIDA deve falhar (55000)
    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
    VALUES (
        v_ctx.usuario_outro_id,
        v_ctx.sala_ativa_id,
        tstzrange('2026-12-01 08:00-03', '2026-12-01 09:00-03', '[)'),
        5,
        'Reserva passada concluída',
        'CONCLUIDA'
    )
    RETURNING * INTO v_res_concluida;

    BEGIN
        PERFORM cancelar_reserva(v_res_concluida.id);
        RAISE EXCEPTION 'Deveria falhar para reserva CONCLUIDA';
    EXCEPTION WHEN object_not_in_prerequisite_state THEN NULL;
    END;

    -- 3.7. Após cancelamento da reserva 1, o mesmo horário [14:00, 16:00) volta a ficar livre
    v_res_reocupada := criar_reserva(
        v_ctx.usuario_outro_id,
        v_ctx.sala_ativa_id,
        v_t1_ini,
        v_t1_fim,
        8,
        'Reocupação após cancelamento'
    );

    IF v_res_reocupada.status <> 'ATIVA' THEN
        RAISE EXCEPTION 'Deveria permitir nova reserva após cancelamento do horário.';
    END IF;

    -- 3.8. ADMIN pode cancelar reserva de outro usuário (1 argumento padrão ou com admin_id)
    v_res_reocupada := cancelar_reserva(v_res_reocupada.id, v_ctx.usuario_admin_id);
    IF v_res_reocupada.status <> 'CANCELADA' THEN
        RAISE EXCEPTION 'ADMIN deveria poder cancelar reserva de terceiros.';
    END IF;

    -- ------------------------------------------------------------------------
    -- 4. Teste de atomicidade composta (sem persistência parcial em falha)
    --    Se a 2ª chamada falha dentro de uma transação/subtransação atômica,
    --    a 1ª reserva e seu respectivo log em `log_reserva` são desfeitos.
    -- ------------------------------------------------------------------------
    SELECT COUNT(*) INTO v_count_reservas_ini FROM reserva WHERE sala_id = v_ctx.sala_ativa_id;
    SELECT COUNT(*) INTO v_count_logs_ini FROM log_reserva;

    BEGIN
        -- Passo 1 válido na subtransação
        PERFORM criar_reserva(
            v_ctx.usuario_outro_id,
            v_ctx.sala_ativa_id,
            '2026-12-22 10:00:00-03'::timestamptz,
            '2026-12-22 12:00:00-03'::timestamptz,
            6,
            'Passo 1 de transação composta'
        );

        -- Passo 2 conflitante com o passo 1 -> força rollback da subtransação inteira
        PERFORM criar_reserva(
            v_ctx.usuario_ativo_id,
            v_ctx.sala_ativa_id,
            '2026-12-22 11:00:00-03'::timestamptz,
            '2026-12-22 13:00:00-03'::timestamptz,
            6,
            'Passo 2 conflitante'
        );

        RAISE EXCEPTION 'Passo 2 deveria ter falhado por conflito!';
    EXCEPTION
        WHEN exclusion_violation THEN
            NULL;
    END;

    SELECT COUNT(*) INTO v_count_reservas_now FROM reserva WHERE sala_id = v_ctx.sala_ativa_id;
    SELECT COUNT(*) INTO v_count_logs_now FROM log_reserva;

    IF v_count_reservas_now <> v_count_reservas_ini OR v_count_logs_now <> v_count_logs_ini THEN
        RAISE EXCEPTION 'Atomicidade violada: persistência parcial detectada após rollback composto!';
    END IF;

    RAISE NOTICE 'Sucesso: criar_reserva, cancelar_reserva, ex_reserva_sem_conflito, auditoria em log_reserva e atomicidade sem persistência parcial validados!';
END
$$;

-- Conferência visual do histórico auditado das reservas de teste
SELECT
    l.id                          AS log_id,
    l.reserva_id,
    l.operacao,
    l.status_anterior,
    l.status_novo,
    l.dados_snapshot ->> 'evento' AS evento,
    l.usuario_banco,
    l.data_hora
FROM log_reserva l
WHERE l.reserva_id IN (
    SELECT reserva_1_id FROM _ctx_func_teste
    UNION ALL
    SELECT reserva_2_id FROM _ctx_func_teste
)
ORDER BY l.id ASC;

ROLLBACK;
