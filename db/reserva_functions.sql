-- ============================================================================
-- Funções de negócio para criação e cancelamento de reservas (`reserva`)
-- Compatível com:
--   1. db/curupira_schema.sql                  (schema base + ex_reserva_sem_conflito)
--   2. db/log_reserva_trigger.sql              (auditoria automática em log_reserva)
--   3. db/regras_negocio_reserva_triggers.sql  (triggers de regras de negócio, se instaladas)
--
-- Ordem recomendada de execução:
--   1. db/curupira_schema.sql
--   2. db/log_reserva_trigger.sql
--   3. db/reserva_functions.sql
--   4. tests/test_reserva_functions.sql
-- ============================================================================

-- ============================================================================
-- 1. CRIAR RESERVA (assinatura principal com início e fim explícitos)
--    - Valida entradas (IDs positivos, período finito e válido, participantes > 0,
--      finalidade não vazia e <= 200 caracteres).
--    - Valida existência e elegibilidade de usuário e sala (ativo/capacidade).
--    - Executa INSERT atômico em `reserva`: conflito de horário é garantido pela
--      constraint `ex_reserva_sem_conflito` (EXCLUDE USING gist), sem SELECT prévio.
-- ============================================================================
CREATE OR REPLACE FUNCTION criar_reserva(
    p_usuario_id        INT,
    p_sala_id           INT,
    p_inicio            TIMESTAMPTZ,
    p_fim               TIMESTAMPTZ,
    p_qtd_participantes INT,
    p_finalidade        TEXT
)
RETURNS reserva
LANGUAGE plpgsql
AS $$
DECLARE
    v_finalidade_limpa  TEXT;
    v_usuario_ativo     BOOLEAN;
    v_usuario_nome      VARCHAR(120);
    v_sala_ativa        BOOLEAN;
    v_sala_capacidade   INT;
    v_sala_codigo       VARCHAR(20);
    v_sala_nome         VARCHAR(100);
    v_periodo           TSTZRANGE;
    v_agora             TIMESTAMPTZ;
    v_reserva           reserva%ROWTYPE;
BEGIN
    -- 1.1. Validações de entrada básicas
    IF p_usuario_id IS NULL OR p_usuario_id <= 0 THEN
        RAISE EXCEPTION
            'Parâmetro inválido: usuario_id (%) deve ser um inteiro positivo não nulo.',
            p_usuario_id
            USING ERRCODE = 'invalid_parameter_value',
                  HINT = 'Informe o ID numérico válido do usuário solicitante.';
    END IF;

    IF p_sala_id IS NULL OR p_sala_id <= 0 THEN
        RAISE EXCEPTION
            'Parâmetro inválido: sala_id (%) deve ser um inteiro positivo não nulo.',
            p_sala_id
            USING ERRCODE = 'invalid_parameter_value',
                  HINT = 'Informe o ID numérico válido da sala desejada.';
    END IF;

    IF p_inicio IS NULL OR p_fim IS NULL THEN
        RAISE EXCEPTION
            'Parâmetro inválido: as datas/horas de início e fim da reserva são obrigatórias.'
            USING ERRCODE = 'invalid_parameter_value',
                  HINT = 'Informe valores TIMESTAMPTZ não nulos para p_inicio e p_fim.';
    END IF;

    IF p_inicio IN ('infinity'::timestamptz, '-infinity'::timestamptz)
       OR p_fim IN ('infinity'::timestamptz, '-infinity'::timestamptz) THEN
        RAISE EXCEPTION
            'Período inválido: os limites de início (%) e fim (%) devem ser finitos.',
            p_inicio, p_fim
            USING ERRCODE = 'invalid_parameter_value',
                  HINT = 'Informe datas/horas reais com fuso horário.';
    END IF;

    IF p_inicio >= p_fim THEN
        RAISE EXCEPTION
            'Período inválido: o horário de início (%) deve ser estritamente anterior ao horário de fim (%).',
            p_inicio, p_fim
            USING ERRCODE = 'invalid_parameter_value',
                  HINT = 'Ajuste o intervalo para que p_inicio < p_fim.';
    END IF;

    IF p_qtd_participantes IS NULL OR p_qtd_participantes <= 0 THEN
        RAISE EXCEPTION
            'Parâmetro inválido: qtd_participantes (%) deve ser maior que zero.',
            p_qtd_participantes
            USING ERRCODE = 'invalid_parameter_value',
                  HINT = 'Informe ao menos 1 participante para a reserva.';
    END IF;

    v_finalidade_limpa := TRIM(COALESCE(p_finalidade, ''));
    IF LENGTH(v_finalidade_limpa) = 0 THEN
        RAISE EXCEPTION
            'Parâmetro inválido: a finalidade da reserva não pode ser nula ou vazia.'
            USING ERRCODE = 'invalid_parameter_value',
                  HINT = 'Descreva brevemente o objetivo da reserva (1 a 200 caracteres).';
    END IF;

    IF LENGTH(v_finalidade_limpa) > 200 THEN
        RAISE EXCEPTION
            'Parâmetro inválido: a finalidade excede o limite de 200 caracteres (% caracteres informados).',
            LENGTH(v_finalidade_limpa)
            USING ERRCODE = 'invalid_parameter_value',
                  HINT = 'Resuma a finalidade para no máximo 200 caracteres.';
    END IF;

    -- 1.2. Validação referencial e de elegibilidade (mensagens legíveis)
    SELECT u.ativo, u.nome
    INTO v_usuario_ativo, v_usuario_nome
    FROM usuario u
    WHERE u.id = p_usuario_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION
            'Usuário não encontrado: não existe usuário cadastrado com id=%.',
            p_usuario_id
            USING ERRCODE = 'foreign_key_violation',
                  CONSTRAINT = 'fk_reserva_usuario',
                  HINT = 'Informe um usuario_id existente na tabela usuario.';
    END IF;

    IF NOT v_usuario_ativo THEN
        RAISE EXCEPTION
            'Regra de elegibilidade violada: o usuário "%" (id=%) está inativo e não pode criar reservas.',
            v_usuario_nome, p_usuario_id
            USING ERRCODE = 'check_violation',
                  HINT = 'Reative o cadastro do usuário (ativo = TRUE) antes de reservar.';
    END IF;

    SELECT s.ativa, s.capacidade, s.codigo, s.nome
    INTO v_sala_ativa, v_sala_capacidade, v_sala_codigo, v_sala_nome
    FROM sala s
    WHERE s.id = p_sala_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION
            'Sala não encontrada: não existe sala cadastrada com id=%.',
            p_sala_id
            USING ERRCODE = 'foreign_key_violation',
                  CONSTRAINT = 'fk_reserva_sala',
                  HINT = 'Informe um sala_id existente na tabela sala.';
    END IF;

    IF NOT v_sala_ativa THEN
        RAISE EXCEPTION
            'Regra de disponibilidade violada: a sala "%" (%) está inativa e não pode receber reservas.',
            v_sala_codigo, v_sala_nome
            USING ERRCODE = 'check_violation',
                  HINT = 'Escolha uma sala com ativa = TRUE ou reative a sala antes de reservar.';
    END IF;

    IF p_qtd_participantes > v_sala_capacidade THEN
        RAISE EXCEPTION
            'Regra de capacidade violada: a reserva solicita % participante(s), mas a sala "%" (%) suporta no máximo %.',
            p_qtd_participantes, v_sala_codigo, v_sala_nome, v_sala_capacidade
            USING ERRCODE = 'check_violation',
                  HINT = 'Reduza qtd_participantes ou selecione uma sala com capacidade suficiente.';
    END IF;

    -- 1.3. Inserção atômica: conflito de agenda é garantido pela constraint
    --      `ex_reserva_sem_conflito` (sem SELECT prévio sujeito a condição de corrida).
    v_periodo := tstzrange(p_inicio, p_fim, '[)');
    v_agora   := clock_timestamp();

    BEGIN
        INSERT INTO reserva (
            usuario_id,
            sala_id,
            periodo,
            qtd_participantes,
            finalidade,
            status,
            criado_em,
            atualizado_em
        ) VALUES (
            p_usuario_id,
            p_sala_id,
            v_periodo,
            p_qtd_participantes,
            v_finalidade_limpa,
            'ATIVA'::status_reserva_enum,
            v_agora,
            v_agora
        )
        RETURNING *
        INTO v_reserva;
    EXCEPTION
        WHEN exclusion_violation THEN
            RAISE EXCEPTION
                'Conflito de horário: a sala "%" (id=%) já possui uma reserva ativa conflitante com o período [%, %).',
                v_sala_codigo, p_sala_id, p_inicio, p_fim
                USING ERRCODE = 'exclusion_violation',
                      CONSTRAINT = 'ex_reserva_sem_conflito',
                      HINT = 'Escolha outro horário ou outra sala disponível.';
    END;

    RETURN v_reserva;
END;
$$;

-- ============================================================================
-- 2. SOBRECARGA DE CONVENIÊNCIA PARA `criar_reserva` COM `TSTZRANGE`
--    Permite chamadas SQL passando diretamente um intervalo `TSTZRANGE` [).
-- ============================================================================
CREATE OR REPLACE FUNCTION criar_reserva(
    p_usuario_id        INT,
    p_sala_id           INT,
    p_periodo           TSTZRANGE,
    p_qtd_participantes INT,
    p_finalidade        TEXT
)
RETURNS reserva
LANGUAGE plpgsql
AS $$
BEGIN
    IF p_periodo IS NULL
       OR isempty(p_periodo)
       OR lower_inf(p_periodo)
       OR upper_inf(p_periodo) THEN
        RAISE EXCEPTION
            'Período inválido: o intervalo TSTZRANGE não pode ser nulo, vazio ou possuir limites infinitos.'
            USING ERRCODE = 'invalid_parameter_value',
                  HINT = 'Informe um tstzrange finito com início e fim definidos, ex: tstzrange(inicio, fim, ''[)'').';
    END IF;

    IF lower(p_periodo) >= upper(p_periodo) THEN
        RAISE EXCEPTION
            'Período inválido: o limite inferior (%) deve ser estritamente anterior ao limite superior (%).',
            lower(p_periodo), upper(p_periodo)
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    RETURN criar_reserva(
        p_usuario_id        => p_usuario_id,
        p_sala_id           => p_sala_id,
        p_inicio            => lower(p_periodo),
        p_fim               => upper(p_periodo),
        p_qtd_participantes => p_qtd_participantes,
        p_finalidade        => p_finalidade
    );
END;
$$;

-- ============================================================================
-- 3. CANCELAR RESERVA
--    - Recebe `p_reserva_id` e opcionalmente `p_usuario_id` (para validar titular
--      ou ADMIN quando a aplicação quiser delegar autorização ao banco).
--    - Usa `SELECT ... FOR UPDATE` para serializar cancelamentos concorrentes.
--    - Lança `RAISE EXCEPTION` legível para inexistente, já cancelada ou concluída.
-- ============================================================================
CREATE OR REPLACE FUNCTION cancelar_reserva(
    p_reserva_id INT,
    p_usuario_id INT DEFAULT NULL
)
RETURNS reserva
LANGUAGE plpgsql
AS $$
DECLARE
    v_reserva        reserva%ROWTYPE;
    v_usuario_perfil perfil_usuario_enum;
    v_usuario_ativo  BOOLEAN;
    v_usuario_nome   VARCHAR(120);
BEGIN
    IF p_reserva_id IS NULL OR p_reserva_id <= 0 THEN
        RAISE EXCEPTION
            'Parâmetro inválido: reserva_id (%) deve ser um inteiro positivo não nulo.',
            p_reserva_id
            USING ERRCODE = 'invalid_parameter_value',
                  HINT = 'Informe o identificador numérico válido da reserva.';
    END IF;

    IF p_usuario_id IS NOT NULL AND p_usuario_id <= 0 THEN
        RAISE EXCEPTION
            'Parâmetro inválido: usuario_id (%) deve ser um inteiro positivo quando informado.',
            p_usuario_id
            USING ERRCODE = 'invalid_parameter_value',
                  HINT = 'Informe um usuario_id válido ou omita o parâmetro.';
    END IF;

    -- Bloqueia a linha da reserva até o fim da transação para evitar corrida
    SELECT *
    INTO v_reserva
    FROM reserva r
    WHERE r.id = p_reserva_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION
            'Reserva não encontrada: não existe reserva cadastrada com id=%.',
            p_reserva_id
            USING ERRCODE = 'no_data_found',
                  HINT = 'Verifique o identificador da reserva antes de tentar cancelar.';
    END IF;

    IF p_usuario_id IS NOT NULL THEN
        SELECT u.perfil, u.ativo, u.nome
        INTO v_usuario_perfil, v_usuario_ativo, v_usuario_nome
        FROM usuario u
        WHERE u.id = p_usuario_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION
                'Usuário solicitante não encontrado: não existe usuário cadastrado com id=%.',
                p_usuario_id
                USING ERRCODE = 'foreign_key_violation',
                      CONSTRAINT = 'fk_reserva_usuario',
                      HINT = 'Informe um usuario_id válido ou omita o parâmetro.';
        END IF;

        IF NOT v_usuario_ativo THEN
            RAISE EXCEPTION
                'Regra de elegibilidade violada: o usuário "%" (id=%) está inativo e não pode cancelar reservas.',
                v_usuario_nome, p_usuario_id
                USING ERRCODE = 'check_violation',
                      HINT = 'Reative o cadastro do usuário (ativo = TRUE) antes de cancelar reservas.';
        END IF;

        IF v_reserva.usuario_id <> p_usuario_id
           AND v_usuario_perfil <> 'ADMIN'::perfil_usuario_enum THEN
            RAISE EXCEPTION
                'Permissão negada: o usuário (id=%) não é o titular da reserva id=% nem possui perfil ADMIN.',
                p_usuario_id, p_reserva_id
                USING ERRCODE = 'insufficient_privilege',
                      HINT = 'Apenas o titular da reserva ou um administrador pode cancelá-la.';
        END IF;
    END IF;

    IF v_reserva.status = 'CANCELADA'::status_reserva_enum THEN
        RAISE EXCEPTION
            'Cancelamento inválido: a reserva id=% já está com status CANCELADA (atualizada em %).',
            p_reserva_id, v_reserva.atualizado_em
            USING ERRCODE = 'object_not_in_prerequisite_state',
                  HINT = 'Nenhuma alteração foi realizada porque a reserva já foi cancelada anteriormente.';
    END IF;

    IF v_reserva.status = 'CONCLUIDA'::status_reserva_enum THEN
        RAISE EXCEPTION
            'Cancelamento inválido: a reserva id=% já está com status CONCLUIDA e não pode ser cancelada.',
            p_reserva_id
            USING ERRCODE = 'object_not_in_prerequisite_state',
                  HINT = 'Apenas reservas com status ATIVA podem ser canceladas.';
    END IF;

    UPDATE reserva
    SET
        status        = 'CANCELADA'::status_reserva_enum,
        atualizado_em = clock_timestamp()
    WHERE id = p_reserva_id
    RETURNING *
    INTO v_reserva;

    RETURN v_reserva;
END;
$$;
