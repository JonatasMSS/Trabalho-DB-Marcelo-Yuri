-- ============================================================================
-- Roteiro de testes da constraint EXCLUDE GiST (`ex_reserva_sem_conflito`)
-- e validação de período (`ck_reserva_periodo_valido`) na tabela `reserva`.
--
-- Pré-requisito:
--   Schema criado via `db/curupira_schema.sql` (com `btree_gist`).
--
-- Execução via Docker (PowerShell):
--   Get-Content tests/test_reserva_conflito.sql -Raw -Encoding UTF8 | docker compose exec -T db psql -U postgres -d trabalho_db -v ON_ERROR_STOP=1
--
-- Execução via Docker (Bash):
--   docker compose exec -T db psql -U postgres -d trabalho_db -v ON_ERROR_STOP=1 < tests/test_reserva_conflito.sql
--
-- Tudo roda dentro de uma transação com ROLLBACK ao final para não sujar o banco.
-- ============================================================================

BEGIN;

DO $$
DECLARE
    v_usuario_id       INT;
    v_usuario_2_id     INT;
    v_tipo_sala_id     INT;
    v_sala_a_id        INT;
    v_sala_b_id        INT;
    v_res_base_id      INT;
    v_res_adj_pos_id   INT;
    v_constraint       TEXT;
    v_falhou           BOOLEAN;
BEGIN
    -- ------------------------------------------------------------------------
    -- 0. Verificação estrutural (extensão btree_gist e constraints em reserva)
    -- ------------------------------------------------------------------------
    IF NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'btree_gist') THEN
        RAISE EXCEPTION 'Extensão btree_gist não está habilitada.';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint
        WHERE conname = 'ex_reserva_sem_conflito'
          AND contype = 'x'
          AND conrelid = 'reserva'::regclass
    ) THEN
        RAISE EXCEPTION 'Constraint EXCLUDE ex_reserva_sem_conflito não encontrada em reserva.';
    END IF;

    -- ------------------------------------------------------------------------
    -- 1. Massa de dados mínima (2 usuários, 1 tipo de sala, 2 salas: A e B)
    --    Dois usuários evitam atingir o limite de 3 reservas ativas futuras
    --    da trigger de regra de negócio ao testar Sala B e reativação.
    -- ------------------------------------------------------------------------
    INSERT INTO usuario (idVinculo, nome, email, perfil)
    VALUES ('CONFL202601', 'Usuario Teste Conflito 1', 'conflito.teste1@instituicao.edu.br', 'ALUNO')
    RETURNING id INTO v_usuario_id;

    INSERT INTO usuario (idVinculo, nome, email, perfil)
    VALUES ('CONFL202602', 'Usuario Teste Conflito 2', 'conflito.teste2@instituicao.edu.br', 'ALUNO')
    RETURNING id INTO v_usuario_2_id;

    INSERT INTO tipo_sala (nome, descricao, duracao_maxima_horas)
    VALUES ('Tipo Teste Conflito', 'Tipo temporário para teste EXCLUDE GiST', 4)
    RETURNING id INTO v_tipo_sala_id;

    INSERT INTO sala (codigo, nome, bloco, capacidade, tipo_sala_id)
    VALUES ('CONF-A', 'Sala Teste A', 'Bloco C', 30, v_tipo_sala_id)
    RETURNING id INTO v_sala_a_id;

    INSERT INTO sala (codigo, nome, bloco, capacidade, tipo_sala_id)
    VALUES ('CONF-B', 'Sala Teste B', 'Bloco C', 30, v_tipo_sala_id)
    RETURNING id INTO v_sala_b_id;

    -- ------------------------------------------------------------------------
    -- 2. Reserva base válida: Sala A, [14:00, 16:00), ATIVA
    -- ------------------------------------------------------------------------
    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
    VALUES (
        v_usuario_id,
        v_sala_a_id,
        tstzrange('2026-12-10 14:00:00-03', '2026-12-10 16:00:00-03', '[)'),
        10,
        'Reserva base'
    )
    RETURNING id INTO v_res_base_id;

    RAISE NOTICE '[OK] 1. Reserva base criada na Sala A [14:00, 16:00).';

    -- ------------------------------------------------------------------------
    -- 3. Sobreposições na mesma sala (TODAS devem falhar com exclusion_violation)
    -- ------------------------------------------------------------------------

    -- 3a. Horário idêntico [14:00, 16:00)
    v_falhou := FALSE;
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
        VALUES (
            v_usuario_id,
            v_sala_a_id,
            tstzrange('2026-12-10 14:00:00-03', '2026-12-10 16:00:00-03', '[)'),
            8,
            'Conflito idêntico'
        );
    EXCEPTION
        WHEN exclusion_violation THEN
            GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
            IF v_constraint = 'ex_reserva_sem_conflito' THEN
                v_falhou := TRUE;
            END IF;
    END;
    IF NOT v_falhou THEN
        RAISE EXCEPTION 'Falha: sobreposição idêntica deveria ter sido bloqueada.';
    END IF;

    -- 3b. Sobreposição parcial posterior [15:00, 17:00)
    v_falhou := FALSE;
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
        VALUES (
            v_usuario_id,
            v_sala_a_id,
            tstzrange('2026-12-10 15:00:00-03', '2026-12-10 17:00:00-03', '[)'),
            8,
            'Conflito parcial posterior'
        );
    EXCEPTION
        WHEN exclusion_violation THEN
            GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
            IF v_constraint = 'ex_reserva_sem_conflito' THEN
                v_falhou := TRUE;
            END IF;
    END;
    IF NOT v_falhou THEN
        RAISE EXCEPTION 'Falha: sobreposição parcial posterior deveria ter sido bloqueada.';
    END IF;

    -- 3c. Sobreposição parcial anterior [13:00, 15:00)
    v_falhou := FALSE;
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
        VALUES (
            v_usuario_id,
            v_sala_a_id,
            tstzrange('2026-12-10 13:00:00-03', '2026-12-10 15:00:00-03', '[)'),
            8,
            'Conflito parcial anterior'
        );
    EXCEPTION
        WHEN exclusion_violation THEN
            GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
            IF v_constraint = 'ex_reserva_sem_conflito' THEN
                v_falhou := TRUE;
            END IF;
    END;
    IF NOT v_falhou THEN
        RAISE EXCEPTION 'Falha: sobreposição parcial anterior deveria ter sido bloqueada.';
    END IF;

    -- 3d. Intervalo contido [14:30, 15:30)
    v_falhou := FALSE;
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
        VALUES (
            v_usuario_id,
            v_sala_a_id,
            tstzrange('2026-12-10 14:30:00-03', '2026-12-10 15:30:00-03', '[)'),
            8,
            'Conflito contido'
        );
    EXCEPTION
        WHEN exclusion_violation THEN
            GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
            IF v_constraint = 'ex_reserva_sem_conflito' THEN
                v_falhou := TRUE;
            END IF;
    END;
    IF NOT v_falhou THEN
        RAISE EXCEPTION 'Falha: intervalo contido deveria ter sido bloqueado.';
    END IF;

    RAISE NOTICE '[OK] 2. Sobreposições (idêntica, parcial anterior/posterior e contida) bloqueadas por ex_reserva_sem_conflito.';

    -- ------------------------------------------------------------------------
    -- 4. Horários adjacentes na mesma sala (DEVEM ser permitidos)
    -- ------------------------------------------------------------------------
    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
    VALUES (
        v_usuario_id,
        v_sala_a_id,
        tstzrange('2026-12-10 16:00:00-03', '2026-12-10 18:00:00-03', '[)'),
        10,
        'Horário adjacente posterior'
    )
    RETURNING id INTO v_res_adj_pos_id;

    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
    VALUES (
        v_usuario_id,
        v_sala_a_id,
        tstzrange('2026-12-10 12:00:00-03', '2026-12-10 14:00:00-03', '[)'),
        10,
        'Horário adjacente anterior'
    );

    RAISE NOTICE '[OK] 3. Horários adjacentes ([12:00, 14:00) e [16:00, 18:00)) permitidos na Sala A.';

    -- 4b. UPDATE que gera conflito (mover [16:00, 18:00) para [15:00, 17:00)) deve falhar
    v_falhou := FALSE;
    BEGIN
        UPDATE reserva
        SET periodo = tstzrange('2026-12-10 15:00:00-03', '2026-12-10 17:00:00-03', '[)')
        WHERE id = v_res_adj_pos_id;
    EXCEPTION
        WHEN exclusion_violation THEN
            GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
            IF v_constraint = 'ex_reserva_sem_conflito' THEN
                v_falhou := TRUE;
            END IF;
    END;
    IF NOT v_falhou THEN
        RAISE EXCEPTION 'Falha: UPDATE gerando sobreposição deveria ter sido bloqueado.';
    END IF;

    RAISE NOTICE '[OK] 4. UPDATE gerando sobreposição bloqueado corretamente.';

    -- ------------------------------------------------------------------------
    -- 5. Sala diferente no mesmo horário (DEVE ser permitido)
    -- ------------------------------------------------------------------------
    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
    VALUES (
        v_usuario_2_id,
        v_sala_b_id,
        tstzrange('2026-12-10 14:00:00-03', '2026-12-10 16:00:00-03', '[)'),
        12,
        'Mesmo horário na Sala B'
    );

    RAISE NOTICE '[OK] 5. Mesmo horário [14:00, 16:00) permitido em sala diferente (Sala B).';

    -- ------------------------------------------------------------------------
    -- 6. Cancelamento não bloqueia + nova reserva no mesmo horário + reativação
    -- ------------------------------------------------------------------------

    -- 6a. Inserir uma reserva já CANCELADA no mesmo horário de uma ATIVA deve passar
    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
    VALUES (
        v_usuario_id,
        v_sala_a_id,
        tstzrange('2026-12-10 14:00:00-03', '2026-12-10 16:00:00-03', '[)'),
        5,
        'Registro histórico já cancelado',
        'CANCELADA'
    );

    -- 6b. Cancelar a reserva base e criar nova reserva ATIVA no mesmo horário
    --     (com v_usuario_2_id para que v_usuario_id fique abaixo do limite de 3
    --      reservas ativas no passo 6c e o bloqueio venha da EXCLUDE constraint)
    UPDATE reserva
    SET status = 'CANCELADA', atualizado_em = clock_timestamp()
    WHERE id = v_res_base_id;

    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
    VALUES (
        v_usuario_2_id,
        v_sala_a_id,
        tstzrange('2026-12-10 14:00:00-03', '2026-12-10 16:00:00-03', '[)'),
        15,
        'Nova reserva após cancelamento'
    );

    -- 6c. Tentar reativar a reserva cancelada agora que o horário está ocupado deve falhar
    v_falhou := FALSE;
    BEGIN
        UPDATE reserva
        SET status = 'ATIVA', atualizado_em = clock_timestamp()
        WHERE id = v_res_base_id;
    EXCEPTION
        WHEN exclusion_violation THEN
            GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
            IF v_constraint = 'ex_reserva_sem_conflito' THEN
                v_falhou := TRUE;
            END IF;
    END;
    IF NOT v_falhou THEN
        RAISE EXCEPTION 'Falha: reativar reserva cancelada em horário ocupado deveria ter sido bloqueado.';
    END IF;

    RAISE NOTICE '[OK] 6. Cancelamento libera o horário e reativação em conflito é bloqueada.';

    -- ------------------------------------------------------------------------
    -- 7. Validações de tstzrange inválido (`ck_reserva_periodo_valido` / trigger)
    --    Usa status = 'CANCELADA' para isolar regras exclusivas de reservas ATIVA;
    --    quando `trg_reserva_02_duracao_maxima` está instalada, ela intercepta
    --    intervalos vazios ou infinitos antes da CHECK constraint.
    -- ------------------------------------------------------------------------

    -- 7a. Intervalo vazio ('empty')
    v_falhou := FALSE;
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
        VALUES (v_usuario_2_id, v_sala_a_id, 'empty'::tstzrange, 5, 'Intervalo vazio', 'CANCELADA');
    EXCEPTION
        WHEN check_violation THEN
            GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
            IF v_constraint = 'ck_reserva_periodo_valido' THEN
                v_falhou := TRUE;
            END IF;
        WHEN raise_exception THEN
            IF SQLERRM LIKE '%Regra de período violada%' THEN
                v_falhou := TRUE;
            END IF;
    END;
    IF NOT v_falhou THEN
        RAISE EXCEPTION 'Falha: intervalo vazio deveria ser rejeitado por ck_reserva_periodo_valido ou trigger.';
    END IF;

    -- 7b. Início igual ao fim com limite fechado '[]'
    v_falhou := FALSE;
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
        VALUES (
            v_usuario_2_id,
            v_sala_a_id,
            tstzrange('2026-12-11 14:00:00-03', '2026-12-11 14:00:00-03', '[]'),
            5,
            'Início igual ao fim',
            'CANCELADA'
        );
    EXCEPTION
        WHEN check_violation THEN
            GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
            IF v_constraint = 'ck_reserva_periodo_valido' THEN
                v_falhou := TRUE;
            END IF;
    END;
    IF NOT v_falhou THEN
        RAISE EXCEPTION 'Falha: início igual ao fim deveria ser rejeitado por ck_reserva_periodo_valido.';
    END IF;

    -- 7c. Início maior que fim (rejeitado pelo próprio tipo tstzrange - SQLSTATE 22000)
    v_falhou := FALSE;
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
        VALUES (
            v_usuario_2_id,
            v_sala_a_id,
            tstzrange('2026-12-11 16:00:00-03', '2026-12-11 14:00:00-03', '[)'),
            5,
            'Início maior que fim',
            'CANCELADA'
        );
    EXCEPTION
        WHEN data_exception THEN
            v_falhou := TRUE;
    END;
    IF NOT v_falhou THEN
        RAISE EXCEPTION 'Falha: início maior que fim deveria ser rejeitado.';
    END IF;

    -- 7d. Limite superior infinito/NULL
    v_falhou := FALSE;
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
        VALUES (
            v_usuario_2_id,
            v_sala_a_id,
            tstzrange('2026-12-11 14:00:00-03', NULL, '[)'),
            5,
            'Sem fim definido',
            'CANCELADA'
        );
    EXCEPTION
        WHEN check_violation THEN
            GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
            IF v_constraint = 'ck_reserva_periodo_valido' THEN
                v_falhou := TRUE;
            END IF;
        WHEN raise_exception THEN
            IF SQLERRM LIKE '%Regra de período violada%' THEN
                v_falhou := TRUE;
            END IF;
    END;
    IF NOT v_falhou THEN
        RAISE EXCEPTION 'Falha: intervalo sem fim (NULL) deveria ser rejeitado por ck_reserva_periodo_valido ou trigger.';
    END IF;

    -- 7e. Limite inferior infinito/NULL
    v_falhou := FALSE;
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
        VALUES (
            v_usuario_2_id,
            v_sala_a_id,
            tstzrange(NULL, '2026-12-11 16:00:00-03', '[)'),
            5,
            'Sem início definido',
            'CANCELADA'
        );
    EXCEPTION
        WHEN check_violation THEN
            GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
            IF v_constraint = 'ck_reserva_periodo_valido' THEN
                v_falhou := TRUE;
            END IF;
        WHEN raise_exception THEN
            IF SQLERRM LIKE '%Regra de período violada%' THEN
                v_falhou := TRUE;
            END IF;
    END;
    IF NOT v_falhou THEN
        RAISE EXCEPTION 'Falha: intervalo sem início (NULL) deveria ser rejeitado por ck_reserva_periodo_valido ou trigger.';
    END IF;

    -- 7f. Intervalo com limite fechado '[]' (deve exigir padrão semiaberto '[)')
    v_falhou := FALSE;
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
        VALUES (
            v_usuario_2_id,
            v_sala_a_id,
            tstzrange('2026-12-11 14:00:00-03', '2026-12-11 16:00:00-03', '[]'),
            5,
            'Limite fechado inválido',
            'CANCELADA'
        );
    EXCEPTION
        WHEN check_violation THEN
            GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
            IF v_constraint = 'ck_reserva_periodo_valido' THEN
                v_falhou := TRUE;
            END IF;
    END;
    IF NOT v_falhou THEN
        RAISE EXCEPTION 'Falha: intervalo fechado [] deveria ser rejeitado por ck_reserva_periodo_valido.';
    END IF;

    RAISE NOTICE '[OK] 7. Períodos inválidos (vazio, início>=fim, sem limite, fechado []) rejeitados corretamente.';
    RAISE NOTICE 'SUCESSO: Todos os testes da constraint EXCLUDE GiST e validação de tstzrange passaram!';
END
$$;

ROLLBACK;
