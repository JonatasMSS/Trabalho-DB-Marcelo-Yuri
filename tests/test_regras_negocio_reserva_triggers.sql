-- ============================================================================
-- Roteiro de testes das triggers de regras de negócio da tabela `reserva`
--
-- Pré-requisitos:
--   1. Tabelas criadas via `db/curupira_schema.sql`
--   2. Triggers instaladas via `db/regras_negocio_reserva_triggers.sql`
--
-- Execução via Docker (PowerShell / Bash):
--   docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < tests/test_regras_negocio_reserva_triggers.sql
--
-- O roteiro roda dentro de uma transação com ROLLBACK ao final para não
-- deixar massa de teste persistida no banco.
-- ============================================================================

BEGIN;

CREATE TEMP TABLE _ctx_teste_regras (
    usuario_principal_id  INT NOT NULL,
    usuario_secundario_id INT NOT NULL,
    usuario_inativo_id    INT NOT NULL,
    sala_4h_cap30_id      INT NOT NULL,
    sala_2h_cap10_id      INT NOT NULL,
    sala_inativa_id       INT NOT NULL
) ON COMMIT DROP;

-- ----------------------------------------------------------------------------
-- 0. Massa de dados mínima para os cenários de válido, limite e violação
-- ----------------------------------------------------------------------------
WITH
u_principal AS (
    INSERT INTO usuario (idVinculo, nome, email, perfil, ativo)
    VALUES ('REGRA202601', 'Usuario Teste Principal', 'regra.principal@instituicao.edu.br', 'ALUNO', TRUE)
    RETURNING id
),
u_secundario AS (
    INSERT INTO usuario (idVinculo, nome, email, perfil, ativo)
    VALUES ('REGRA202602', 'Usuario Teste Secundario', 'regra.secundario@instituicao.edu.br', 'PROFESSOR', TRUE)
    RETURNING id
),
u_inativo AS (
    INSERT INTO usuario (idVinculo, nome, email, perfil, ativo)
    VALUES ('REGRA202603', 'Usuario Teste Inativo', 'regra.inativo@instituicao.edu.br', 'ALUNO', FALSE)
    RETURNING id
),
ts_4h AS (
    INSERT INTO tipo_sala (nome, descricao, duracao_maxima_horas)
    VALUES ('Lab Teste 4h', 'Tipo de sala com limite máximo de 4 horas', 4)
    RETURNING id
),
ts_2h AS (
    INSERT INTO tipo_sala (nome, descricao, duracao_maxima_horas)
    VALUES ('Sala Reunião Teste 2h', 'Tipo de sala com limite máximo de 2 horas', 2)
    RETURNING id
),
s_4h_cap30 AS (
    INSERT INTO sala (codigo, nome, bloco, capacidade, tipo_sala_id, ativa)
    SELECT 'REG-401', 'Laboratório Capacidade 30', 'Bloco R', 30, ts_4h.id, TRUE
    FROM ts_4h
    RETURNING id
),
s_2h_cap10 AS (
    INSERT INTO sala (codigo, nome, bloco, capacidade, tipo_sala_id, ativa)
    SELECT 'REG-201', 'Sala Pequena Capacidade 10', 'Bloco R', 10, ts_2h.id, TRUE
    FROM ts_2h
    RETURNING id
),
s_inativa AS (
    INSERT INTO sala (codigo, nome, bloco, capacidade, tipo_sala_id, ativa)
    SELECT 'REG-999', 'Sala Desativada', 'Bloco R', 20, ts_4h.id, FALSE
    FROM ts_4h
    RETURNING id
)
INSERT INTO _ctx_teste_regras (
    usuario_principal_id,
    usuario_secundario_id,
    usuario_inativo_id,
    sala_4h_cap30_id,
    sala_2h_cap10_id,
    sala_inativa_id
)
SELECT
    u_principal.id,
    u_secundario.id,
    u_inativo.id,
    s_4h_cap30.id,
    s_2h_cap10.id,
    s_inativa.id
FROM u_principal, u_secundario, u_inativo, s_4h_cap30, s_2h_cap10, s_inativa;

-- ----------------------------------------------------------------------------
-- 1. Testes da Regra 1: Capacidade da sala e elegibilidade (INSERT e UPDATE)
-- ----------------------------------------------------------------------------
DO $$
DECLARE
    v_ctx            _ctx_teste_regras%ROWTYPE;
    v_reserva_id     INT;
    v_base_futuro    TIMESTAMPTZ := date_trunc('hour', clock_timestamp()) + INTERVAL '10 days';
    v_erro_capturado TEXT;
BEGIN
    SELECT * INTO v_ctx FROM _ctx_teste_regras;

    -- 1.1 Caso válido: 15 participantes em sala com capacidade 30
    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
    VALUES (
        v_ctx.usuario_secundario_id,
        v_ctx.sala_4h_cap30_id,
        tstzrange(v_base_futuro, v_base_futuro + INTERVAL '1 hour', '[)'),
        15,
        'Teste capacidade válido'
    )
    RETURNING id INTO v_reserva_id;

    -- 1.2 Caso limite: exatamente 30 participantes (igual à capacidade)
    UPDATE reserva
    SET qtd_participantes = 30
    WHERE id = v_reserva_id;

    -- 1.3 Caso violação no INSERT: 31 participantes (> 30)
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
        VALUES (
            v_ctx.usuario_secundario_id,
            v_ctx.sala_4h_cap30_id,
            tstzrange(v_base_futuro + INTERVAL '2 hours', v_base_futuro + INTERVAL '3 hours', '[)'),
            31,
            'Teste capacidade excedida INSERT'
        );
        RAISE EXCEPTION 'FALHA DE TESTE: INSERT com 31 participantes deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de capacidade violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em capacidade INSERT: %', v_erro_capturado;
            END IF;
    END;

    -- 1.4 Caso violação no UPDATE de qtd_participantes: alterar para 31
    BEGIN
        UPDATE reserva
        SET qtd_participantes = 31
        WHERE id = v_reserva_id;
        RAISE EXCEPTION 'FALHA DE TESTE: UPDATE com 31 participantes deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de capacidade violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em capacidade UPDATE qtd: %', v_erro_capturado;
            END IF;
    END;

    -- 1.5 Caso violação no UPDATE de sala_id: mover reserva de 30 participantes para sala de 10
    BEGIN
        UPDATE reserva
        SET sala_id = v_ctx.sala_2h_cap10_id
        WHERE id = v_reserva_id;
        RAISE EXCEPTION 'FALHA DE TESTE: UPDATE para sala menor deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de capacidade violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em capacidade UPDATE sala: %', v_erro_capturado;
            END IF;
    END;

    -- 1.6 Caso violação: reserva em sala inativa
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
        VALUES (
            v_ctx.usuario_secundario_id,
            v_ctx.sala_inativa_id,
            tstzrange(v_base_futuro + INTERVAL '4 hours', v_base_futuro + INTERVAL '5 hours', '[)'),
            5,
            'Teste sala inativa'
        );
        RAISE EXCEPTION 'FALHA DE TESTE: INSERT em sala inativa deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de disponibilidade violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em sala inativa: %', v_erro_capturado;
            END IF;
    END;

    -- 1.7 Caso violação: reserva por usuário inativo
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
        VALUES (
            v_ctx.usuario_inativo_id,
            v_ctx.sala_4h_cap30_id,
            tstzrange(v_base_futuro + INTERVAL '6 hours', v_base_futuro + INTERVAL '7 hours', '[)'),
            5,
            'Teste usuario inativo'
        );
        RAISE EXCEPTION 'FALHA DE TESTE: INSERT com usuário inativo deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de elegibilidade violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em usuário inativo: %', v_erro_capturado;
            END IF;
    END;

    -- 1.8 Caso violação no UPDATE de sala_id: transferir reserva ativa para sala inativa
    BEGIN
        UPDATE reserva
        SET sala_id = v_ctx.sala_inativa_id
        WHERE id = v_reserva_id;
        RAISE EXCEPTION 'FALHA DE TESTE: UPDATE para sala inativa deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de disponibilidade violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em UPDATE sala inativa: %', v_erro_capturado;
            END IF;
    END;

    -- 1.9 Caso violação no UPDATE de usuario_id: transferir reserva ativa para usuário inativo
    BEGIN
        UPDATE reserva
        SET usuario_id = v_ctx.usuario_inativo_id
        WHERE id = v_reserva_id;
        RAISE EXCEPTION 'FALHA DE TESTE: UPDATE para usuário inativo deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de elegibilidade violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em UPDATE usuário inativo: %', v_erro_capturado;
            END IF;
    END;

    -- 1.10 Caso válido no UPDATE: editar finalidade de reserva ativa após desativação da sala e do usuário
    UPDATE sala SET ativa = FALSE WHERE id = v_ctx.sala_4h_cap30_id;
    UPDATE usuario SET ativo = FALSE WHERE id = v_ctx.usuario_secundario_id;

    UPDATE reserva
    SET finalidade = 'Finalidade editada com sala e usuário desativados'
    WHERE id = v_reserva_id;

    UPDATE sala SET ativa = TRUE WHERE id = v_ctx.sala_4h_cap30_id;
    UPDATE usuario SET ativo = TRUE WHERE id = v_ctx.usuario_secundario_id;

    -- Limpa reserva auxiliar desta seção via cancelamento (comprova que UPDATE -> CANCELADA funciona)
    UPDATE reserva SET status = 'CANCELADA' WHERE id = v_reserva_id;

    RAISE NOTICE 'OK [Regra 1]: Capacidade da sala e elegibilidade (válido, limite e violações INSERT/UPDATE) validadas.';
END
$$;

-- ----------------------------------------------------------------------------
-- 2. Testes da Regra 2: Duração máxima por tipo de sala (INSERT e UPDATE)
-- ----------------------------------------------------------------------------
DO $$
DECLARE
    v_ctx            _ctx_teste_regras%ROWTYPE;
    v_reserva_id     INT;
    v_base_futuro    TIMESTAMPTZ := date_trunc('hour', clock_timestamp()) + INTERVAL '20 days';
    v_erro_capturado TEXT;
BEGIN
    SELECT * INTO v_ctx FROM _ctx_teste_regras;

    -- 2.1 Caso válido: 2h em tipo_sala de máximo 4h
    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
    VALUES (
        v_ctx.usuario_secundario_id,
        v_ctx.sala_4h_cap30_id,
        tstzrange(v_base_futuro, v_base_futuro + INTERVAL '2 hours', '[)'),
        8,
        'Teste duração válida 2h'
    )
    RETURNING id INTO v_reserva_id;

    -- 2.2 Caso limite (UPDATE): exatamente 4h em tipo_sala de máximo 4h
    UPDATE reserva
    SET periodo = tstzrange(v_base_futuro, v_base_futuro + INTERVAL '4 hours', '[)')
    WHERE id = v_reserva_id;

    -- 2.3 Caso limite (INSERT): exatamente 2h em tipo_sala de máximo 2h
    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
    VALUES (
        v_ctx.usuario_secundario_id,
        v_ctx.sala_2h_cap10_id,
        tstzrange(v_base_futuro + INTERVAL '6 hours', v_base_futuro + INTERVAL '8 hours', '[)'),
        5,
        'Teste duração limite exato 2h'
    );

    -- 2.4 Caso violação no INSERT: 4h01min em tipo_sala de máximo 4h
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
        VALUES (
            v_ctx.usuario_secundario_id,
            v_ctx.sala_4h_cap30_id,
            tstzrange(v_base_futuro + INTERVAL '10 hours', v_base_futuro + INTERVAL '14 hours 1 minute', '[)'),
            8,
            'Teste duração excedida INSERT'
        );
        RAISE EXCEPTION 'FALHA DE TESTE: INSERT de 4h01min deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de duração máxima violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em duração INSERT: %', v_erro_capturado;
            END IF;
    END;

    -- 2.5 Caso violação no INSERT: intervalo infinito superior (NULL)
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
        VALUES (
            v_ctx.usuario_secundario_id,
            v_ctx.sala_4h_cap30_id,
            tstzrange(v_base_futuro + INTERVAL '15 hours', NULL, '[)'),
            8,
            'Teste período infinito'
        );
        RAISE EXCEPTION 'FALHA DE TESTE: INSERT com periodo infinito deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de período violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em período infinito: %', v_erro_capturado;
            END IF;
    END;

    -- 2.6 Caso violação no INSERT: período infinito em reserva CANCELADA (upper_inf)
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
        VALUES (
            v_ctx.usuario_secundario_id,
            v_ctx.sala_4h_cap30_id,
            tstzrange(v_base_futuro + INTERVAL '16 hours', NULL, '[)'),
            8,
            'Teste período infinito CANCELADA',
            'CANCELADA'
        );
        RAISE EXCEPTION 'FALHA DE TESTE: INSERT CANCELADA com periodo infinito deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de período violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em período infinito CANCELADA: %', v_erro_capturado;
            END IF;
    END;

    -- 2.7 Caso violação no INSERT: período infinito em reserva CONCLUIDA (upper_inf e lower_inf)
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
        VALUES (
            v_ctx.usuario_secundario_id,
            v_ctx.sala_4h_cap30_id,
            tstzrange(v_base_futuro + INTERVAL '17 hours', NULL, '[)'),
            8,
            'Teste período infinito superior CONCLUIDA',
            'CONCLUIDA'
        );
        RAISE EXCEPTION 'FALHA DE TESTE: INSERT CONCLUIDA com upper_inf deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de período violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em período infinito CONCLUIDA (upper_inf): %', v_erro_capturado;
            END IF;
    END;

    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
        VALUES (
            v_ctx.usuario_secundario_id,
            v_ctx.sala_4h_cap30_id,
            tstzrange(NULL, v_base_futuro + INTERVAL '18 hours', '[)'),
            8,
            'Teste período infinito inferior CONCLUIDA',
            'CONCLUIDA'
        );
        RAISE EXCEPTION 'FALHA DE TESTE: INSERT CONCLUIDA com lower_inf deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de período violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em período infinito CONCLUIDA (lower_inf): %', v_erro_capturado;
            END IF;
    END;

    -- 2.7b Caso violação no INSERT: timestamps ±infinity em ATIVA, CANCELADA e CONCLUIDA
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
        VALUES (
            v_ctx.usuario_secundario_id,
            v_ctx.sala_4h_cap30_id,
            tstzrange(v_base_futuro + INTERVAL '18 hours', 'infinity'::timestamptz, '[)'),
            8,
            'Teste infinity ATIVA',
            'ATIVA'
        );
        RAISE EXCEPTION 'FALHA DE TESTE: INSERT ATIVA com infinity deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de período violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em infinity ATIVA: %', v_erro_capturado;
            END IF;
    END;

    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
        VALUES (
            v_ctx.usuario_secundario_id,
            v_ctx.sala_4h_cap30_id,
            tstzrange('-infinity'::timestamptz, v_base_futuro + INTERVAL '18 hours', '[)'),
            8,
            'Teste -infinity ATIVA',
            'ATIVA'
        );
        RAISE EXCEPTION 'FALHA DE TESTE: INSERT ATIVA com -infinity deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de período violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em -infinity ATIVA: %', v_erro_capturado;
            END IF;
    END;

    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
        VALUES (
            v_ctx.usuario_secundario_id,
            v_ctx.sala_4h_cap30_id,
            tstzrange(v_base_futuro + INTERVAL '19 hours', 'infinity'::timestamptz, '[)'),
            8,
            'Teste infinity CANCELADA',
            'CANCELADA'
        );
        RAISE EXCEPTION 'FALHA DE TESTE: INSERT CANCELADA com infinity deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de período violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em infinity CANCELADA: %', v_erro_capturado;
            END IF;
    END;

    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
        VALUES (
            v_ctx.usuario_secundario_id,
            v_ctx.sala_4h_cap30_id,
            tstzrange('-infinity'::timestamptz, v_base_futuro + INTERVAL '20 hours', '[)'),
            8,
            'Teste -infinity CONCLUIDA',
            'CONCLUIDA'
        );
        RAISE EXCEPTION 'FALHA DE TESTE: INSERT CONCLUIDA com -infinity deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de período violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em -infinity CONCLUIDA: %', v_erro_capturado;
            END IF;
    END;

    -- 2.8 Caso violação no UPDATE de periodo: tentar estender de 4h para 5h
    BEGIN
        UPDATE reserva
        SET periodo = tstzrange(v_base_futuro, v_base_futuro + INTERVAL '5 hours', '[)')
        WHERE id = v_reserva_id;
        RAISE EXCEPTION 'FALHA DE TESTE: UPDATE para 5h deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de duração máxima violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em duração UPDATE periodo: %', v_erro_capturado;
            END IF;
    END;

    -- 2.9 Caso violação no UPDATE de sala_id: mover reserva de 4h para sala cujo tipo permite 2h
    BEGIN
        UPDATE reserva
        SET sala_id = v_ctx.sala_2h_cap10_id
        WHERE id = v_reserva_id;
        RAISE EXCEPTION 'FALHA DE TESTE: UPDATE para sala de max 2h deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de duração máxima violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em duração UPDATE sala: %', v_erro_capturado;
            END IF;
    END;

    -- Limpa reservas auxiliares da seção
    UPDATE reserva
    SET status = 'CANCELADA'
    WHERE usuario_id = v_ctx.usuario_secundario_id AND status = 'ATIVA';

    -- 2.10 Caso violação no UPDATE: período infinito em reserva já CANCELADA
    BEGIN
        UPDATE reserva
        SET periodo = tstzrange(v_base_futuro, NULL, '[)')
        WHERE id = v_reserva_id;
        RAISE EXCEPTION 'FALHA DE TESTE: UPDATE em reserva CANCELADA com periodo infinito deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de período violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em período infinito UPDATE CANCELADA: %', v_erro_capturado;
            END IF;
    END;

    -- 2.11 Caso violação no UPDATE: timestamp 'infinity' em reserva já CANCELADA
    BEGIN
        UPDATE reserva
        SET periodo = tstzrange(v_base_futuro, 'infinity'::timestamptz, '[)')
        WHERE id = v_reserva_id;
        RAISE EXCEPTION 'FALHA DE TESTE: UPDATE em reserva CANCELADA com infinity deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de período violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada em infinity UPDATE CANCELADA: %', v_erro_capturado;
            END IF;
    END;

    RAISE NOTICE 'OK [Regra 2]: Duração máxima por tipo de sala (válido, limite e violações INSERT/UPDATE) validada.';
END
$$;

-- ----------------------------------------------------------------------------
-- 3. Testes da Regra 3: Limite de até 3 reservas ativas futuras por usuário
-- ----------------------------------------------------------------------------
DO $$
DECLARE
    v_ctx                 _ctx_teste_regras%ROWTYPE;
    v_base_futuro         TIMESTAMPTZ := date_trunc('hour', clock_timestamp()) + INTERVAL '30 days';
    v_base_passado        TIMESTAMPTZ := date_trunc('hour', clock_timestamp()) - INTERVAL '10 days';
    v_res_futura_1_id     INT;
    v_res_futura_3_id     INT;
    v_res_cancelada_id    INT;
    v_res_passada_id      INT;
    v_res_outro_user_id   INT;
    v_erro_capturado      TEXT;
BEGIN
    SELECT * INTO v_ctx FROM _ctx_teste_regras;

    -- 3.1 Registros que NÃO devem contar contra o limite de 3 ativas futuras:
    -- (a) Reserva ativa no passado
    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
    VALUES (
        v_ctx.usuario_principal_id,
        v_ctx.sala_4h_cap30_id,
        tstzrange(v_base_passado, v_base_passado + INTERVAL '2 hours', '[)'),
        5,
        'Reserva passada (não conta)',
        'ATIVA'
    )
    RETURNING id INTO v_res_passada_id;

    -- (b) Reserva futura CANCELADA
    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
    VALUES (
        v_ctx.usuario_principal_id,
        v_ctx.sala_4h_cap30_id,
        tstzrange(v_base_futuro + INTERVAL '10 days', v_base_futuro + INTERVAL '10 days 2 hours', '[)'),
        5,
        'Reserva futura cancelada (não conta)',
        'CANCELADA'
    )
    RETURNING id INTO v_res_cancelada_id;

    -- (c) Reserva futura CONCLUIDA
    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
    VALUES (
        v_ctx.usuario_principal_id,
        v_ctx.sala_4h_cap30_id,
        tstzrange(v_base_futuro + INTERVAL '11 days', v_base_futuro + INTERVAL '11 days 2 hours', '[)'),
        5,
        'Reserva futura concluída (não conta)',
        'CONCLUIDA'
    );

    -- 3.2 Casos válidos: 1ª e 2ª reservas ativas futuras
    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
    VALUES (
        v_ctx.usuario_principal_id,
        v_ctx.sala_4h_cap30_id,
        tstzrange(v_base_futuro + INTERVAL '1 day', v_base_futuro + INTERVAL '1 day 2 hours', '[)'),
        10,
        'Ativa futura #1'
    )
    RETURNING id INTO v_res_futura_1_id;

    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
    VALUES (
        v_ctx.usuario_principal_id,
        v_ctx.sala_4h_cap30_id,
        tstzrange(v_base_futuro + INTERVAL '2 days', v_base_futuro + INTERVAL '2 days 2 hours', '[)'),
        10,
        'Ativa futura #2'
    );

    -- 3.3 Caso limite exato: 3ª reserva ativa futura deve ser permitida
    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
    VALUES (
        v_ctx.usuario_principal_id,
        v_ctx.sala_4h_cap30_id,
        tstzrange(v_base_futuro + INTERVAL '3 days', v_base_futuro + INTERVAL '3 days 2 hours', '[)'),
        10,
        'Ativa futura #3 (limite)'
    )
    RETURNING id INTO v_res_futura_3_id;

    -- 3.4 Caso válido: UPDATE na própria 3ª reserva não pode falhar por autocontagem
    UPDATE reserva
    SET finalidade = 'Ativa futura #3 (finalidade editada)'
    WHERE id = v_res_futura_3_id;

    -- 3.5 Caso violação no INSERT: 4ª reserva ativa futura
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
        VALUES (
            v_ctx.usuario_principal_id,
            v_ctx.sala_4h_cap30_id,
            tstzrange(v_base_futuro + INTERVAL '4 days', v_base_futuro + INTERVAL '4 days 2 hours', '[)'),
            10,
            'Ativa futura #4 (deve falhar)'
        );
        RAISE EXCEPTION 'FALHA DE TESTE: 4ª reserva ativa futura deveria ter sido bloqueada.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de limite de reservas violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada no limite 4ª reserva INSERT: %', v_erro_capturado;
            END IF;
    END;

    -- 3.6 Caso violação no UPDATE: reativar reserva CANCELADA para ATIVA
    BEGIN
        UPDATE reserva
        SET status = 'ATIVA'
        WHERE id = v_res_cancelada_id;
        RAISE EXCEPTION 'FALHA DE TESTE: reativar cancelada além do limite deveria ter sido bloqueado.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de limite de reservas violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada no limite UPDATE reativação: %', v_erro_capturado;
            END IF;
    END;

    -- 3.7 Caso violação no UPDATE: mover reserva ATIVA passada para o futuro
    BEGIN
        UPDATE reserva
        SET periodo = tstzrange(v_base_futuro + INTERVAL '5 days', v_base_futuro + INTERVAL '5 days 2 hours', '[)')
        WHERE id = v_res_passada_id;
        RAISE EXCEPTION 'FALHA DE TESTE: mover reserva passada para o futuro além do limite deveria falhar.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de limite de reservas violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada no limite UPDATE periodo futuro: %', v_erro_capturado;
            END IF;
    END;

    -- 3.8 Caso violação no UPDATE: transferir usuario_id de outro usuário para quem já tem 3
    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
    VALUES (
        v_ctx.usuario_secundario_id,
        v_ctx.sala_4h_cap30_id,
        tstzrange(v_base_futuro + INTERVAL '6 days', v_base_futuro + INTERVAL '6 days 2 hours', '[)'),
        10,
        'Reserva de outro usuário'
    )
    RETURNING id INTO v_res_outro_user_id;

    BEGIN
        UPDATE reserva
        SET usuario_id = v_ctx.usuario_principal_id
        WHERE id = v_res_outro_user_id;
        RAISE EXCEPTION 'FALHA DE TESTE: transferência de usuario_id além do limite deveria falhar.';
    EXCEPTION
        WHEN raise_exception THEN
            v_erro_capturado := SQLERRM;
            IF v_erro_capturado NOT LIKE '%Regra de limite de reservas violada%' THEN
                RAISE EXCEPTION 'Mensagem inesperada no limite UPDATE usuario_id: %', v_erro_capturado;
            END IF;
    END;

    -- 3.9 Caso válido pós-liberação de vaga: cancelar a #1 libera vaga para nova #4
    UPDATE reserva SET status = 'CANCELADA' WHERE id = v_res_futura_1_id;

    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
    VALUES (
        v_ctx.usuario_principal_id,
        v_ctx.sala_4h_cap30_id,
        tstzrange(v_base_futuro + INTERVAL '7 days', v_base_futuro + INTERVAL '7 days 2 hours', '[)'),
        10,
        'Nova reserva após cancelamento'
    );

    RAISE NOTICE 'OK [Regra 3]: Limite de 3 reservas ativas futuras (válido, limite e violações INSERT/UPDATE) validado.';
END
$$;

-- Conferência visual das reservas criadas nesta transação de teste antes do ROLLBACK
SELECT
    r.id,
    u.nome AS usuario,
    s.codigo AS sala,
    r.status,
    r.qtd_participantes,
    (upper(r.periodo) - lower(r.periodo)) AS duracao,
    r.finalidade
FROM reserva r
JOIN usuario u ON u.id = r.usuario_id
JOIN sala s ON s.id = r.sala_id
WHERE u.id IN (
    SELECT usuario_principal_id FROM _ctx_teste_regras
    UNION ALL
    SELECT usuario_secundario_id FROM _ctx_teste_regras
)
ORDER BY r.id;

ROLLBACK;
