-- ============================================================================
-- Triggers de Regras de Negócio da tabela `reserva`
-- Compatível com db/curupira_schema.sql (branch feat/create--db-tables-schema)
-- e db/log_reserva_trigger.sql (branch feat/Audit-Log--Inserts,-Updates-&-Cancellations)
--
-- Ordem recomendada de execução:
--   1. db/curupira_schema.sql                    (cria tipos, tabelas e constraints)
--   2. db/log_reserva_trigger.sql                (opcional: auditoria em log_reserva)
--   3. db/regras_negocio_reserva_triggers.sql    (instala índice e triggers de negócio)
--   4. db/test_regras_negocio_reserva_triggers.sql (executa testes de válido, limite e violação)
--
-- Regras implementadas diretamente no PostgreSQL (BEFORE INSERT OR UPDATE):
--   1. trg_reserva_01_capacidade_e_elegibilidade:
--        - Sala ativa (`sala.ativa = TRUE`) e usuário ativo (`usuario.ativo = TRUE`)
--        - Quantidade de participantes dentro da capacidade (`qtd_participantes <= sala.capacidade`)
--   2. trg_reserva_02_duracao_maxima:
--        - Período limitado (sem limites infinitos/nulos) e positivo
--        - Duração (`upper(periodo) - lower(periodo)`) <= `tipo_sala.duracao_maxima_horas`
--   3. trg_reserva_03_limite_ativas_futuras:
--        - Máximo de 3 reservas simultâneas com `status = 'ATIVA'` e `upper(periodo) > clock_timestamp()`
--          por usuário, com trava transacional (`pg_advisory_xact_lock`) contra corrida
-- ============================================================================

-- Índice parcial para acelerar a contagem de reservas ativas por usuário
CREATE INDEX IF NOT EXISTS idx_reserva_usuario_ativas
    ON reserva (usuario_id)
    WHERE status = 'ATIVA';

-- ============================================================================
-- 1. REGRA DE CAPACIDADE DA SALA E ELEGIBILIDADE (SALA ATIVA / USUÁRIO ATIVO)
-- ============================================================================
CREATE OR REPLACE FUNCTION fn_validar_capacidade_e_elegibilidade_reserva()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_capacidade            INT;
    v_sala_ativa            BOOLEAN;
    v_sala_codigo           VARCHAR(20);
    v_sala_nome             VARCHAR(100);
    v_usuario_ativo         BOOLEAN;
    v_usuario_nome          VARCHAR(120);
    v_validar_sala_ativa    BOOLEAN;
    v_validar_usuario_ativo BOOLEAN;
BEGIN
    -- Cancelamentos e conclusões não devem ser bloqueados por regras de novas reservas ativas
    IF NEW.status <> 'ATIVA'::status_reserva_enum THEN
        RETURN NEW;
    END IF;

    IF TG_OP = 'INSERT' THEN
        v_validar_sala_ativa    := TRUE;
        v_validar_usuario_ativo := TRUE;
    ELSE
        v_validar_sala_ativa := (
            OLD.status IS DISTINCT FROM 'ATIVA'::status_reserva_enum
            OR NEW.sala_id IS DISTINCT FROM OLD.sala_id
        );
        v_validar_usuario_ativo := (
            OLD.status IS DISTINCT FROM 'ATIVA'::status_reserva_enum
            OR NEW.usuario_id IS DISTINCT FROM OLD.usuario_id
        );
    END IF;

    -- Busca metadados da sala; se não existir, delega à FK `fk_reserva_sala`
    SELECT s.capacidade, s.ativa, s.codigo, s.nome
    INTO v_capacidade, v_sala_ativa, v_sala_codigo, v_sala_nome
    FROM sala s
    WHERE s.id = NEW.sala_id;

    IF NOT FOUND THEN
        RETURN NEW;
    END IF;

    IF v_validar_sala_ativa AND NOT v_sala_ativa THEN
        RAISE EXCEPTION
            'Regra de disponibilidade violada: a sala "%" (%) está inativa e não pode receber reservas ativas.',
            v_sala_codigo, v_sala_nome
            USING HINT = 'Escolha uma sala com ativa = TRUE ou reative a sala antes de reservar.';
    END IF;

    IF NEW.qtd_participantes > v_capacidade THEN
        RAISE EXCEPTION
            'Regra de capacidade violada: a reserva solicita % participante(s), mas a sala "%" (%) suporta no máximo %.',
            NEW.qtd_participantes, v_sala_codigo, v_sala_nome, v_capacidade
            USING HINT = 'Reduza qtd_participantes ou selecione uma sala com capacidade suficiente.';
    END IF;

    -- Busca elegibilidade do usuário; se não existir, delega à FK `fk_reserva_usuario`
    SELECT u.ativo, u.nome
    INTO v_usuario_ativo, v_usuario_nome
    FROM usuario u
    WHERE u.id = NEW.usuario_id;

    IF FOUND AND v_validar_usuario_ativo AND NOT v_usuario_ativo THEN
        RAISE EXCEPTION
            'Regra de elegibilidade violada: o usuário "%" (id=%) está inativo e não pode possuir novas reservas ativas.',
            v_usuario_nome, NEW.usuario_id
            USING HINT = 'Reative o cadastro do usuário (ativo = TRUE) antes de criar ou transferir reservas.';
    END IF;

    RETURN NEW;
END;
$$;

-- ============================================================================
-- 2. REGRA DE DURAÇÃO MÁXIMA POR TIPO DE SALA
-- ============================================================================
CREATE OR REPLACE FUNCTION fn_validar_duracao_maxima_reserva()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_tipo_sala_nome        VARCHAR(60);
    v_duracao_maxima_horas  INT;
    v_duracao               INTERVAL;
    v_duracao_maxima        INTERVAL;
BEGIN
    -- Impede intervalos nulos, vazios ou abertos/infinitos (inclusive em CANCELADA/CONCLUIDA)
    IF NEW.periodo IS NULL
       OR isempty(NEW.periodo)
       OR lower_inf(NEW.periodo)
       OR upper_inf(NEW.periodo)
       OR NOT isfinite(lower(NEW.periodo))
       OR NOT isfinite(upper(NEW.periodo)) THEN
        RAISE EXCEPTION
            'Regra de período violada: o campo periodo deve possuir início e fim finitos e não pode ser vazio.'
            USING HINT = 'Informe um tstzrange válido com início e fim definidos, ex: tstzrange(inicio, fim, ''[)'').';
    END IF;

    IF NEW.status <> 'ATIVA'::status_reserva_enum THEN
        RETURN NEW;
    END IF;

    SELECT ts.nome, ts.duracao_maxima_horas
    INTO v_tipo_sala_nome, v_duracao_maxima_horas
    FROM sala s
    JOIN tipo_sala ts ON ts.id = s.tipo_sala_id
    WHERE s.id = NEW.sala_id;

    -- Se a sala não existir, delega à constraint FK `fk_reserva_sala`
    IF NOT FOUND THEN
        RETURN NEW;
    END IF;

    v_duracao := upper(NEW.periodo) - lower(NEW.periodo);
    v_duracao_maxima := make_interval(hours => v_duracao_maxima_horas);

    IF v_duracao <= INTERVAL '0 seconds' THEN
        RAISE EXCEPTION
            'Regra de duração violada: a duração da reserva (%) deve ser maior que zero.',
            v_duracao;
    END IF;

    IF v_duracao > v_duracao_maxima THEN
        RAISE EXCEPTION
            'Regra de duração máxima violada: a reserva possui duração de %, excedendo o máximo permitido de % hora(s) para o tipo de sala "%".',
            v_duracao, v_duracao_maxima_horas, v_tipo_sala_nome
            USING HINT = 'Reduza o intervalo em periodo ou utilize uma sala cujo tipo permita maior duração.';
    END IF;

    RETURN NEW;
END;
$$;

-- ============================================================================
-- 3. REGRA DE LIMITE DE ATÉ 3 RESERVAS ATIVAS FUTURAS POR USUÁRIO
-- ============================================================================
CREATE OR REPLACE FUNCTION fn_validar_limite_reservas_ativas_futuras()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    c_limite_maximo       CONSTANT INT := 3;
    v_agora               TIMESTAMPTZ := clock_timestamp();
    v_qtd_ativas_futuras  INT;
BEGIN
    -- Só contabiliza se a linha resultante for ATIVA e terminar no futuro
    IF NEW.status <> 'ATIVA'::status_reserva_enum
       OR NEW.periodo IS NULL
       OR isempty(NEW.periodo)
       OR upper_inf(NEW.periodo)
       OR upper(NEW.periodo) <= v_agora THEN
        RETURN NEW;
    END IF;

    -- Serializa alterações simultâneas do mesmo usuário na transação corrente
    PERFORM pg_advisory_xact_lock(
        hashtext('fn_validar_limite_reservas_ativas_futuras'),
        NEW.usuario_id
    );

    SELECT COUNT(*)
    INTO v_qtd_ativas_futuras
    FROM reserva r
    WHERE r.usuario_id = NEW.usuario_id
      AND r.status = 'ATIVA'::status_reserva_enum
      AND upper(r.periodo) > v_agora
      AND (TG_OP = 'INSERT' OR r.id <> NEW.id);

    IF v_qtd_ativas_futuras >= c_limite_maximo THEN
        RAISE EXCEPTION
            'Regra de limite de reservas violada: o usuário (id=%) já possui % reserva(s) ativa(s) futura(s), atingindo o limite máximo permitido de %.',
            NEW.usuario_id, v_qtd_ativas_futuras, c_limite_maximo
            USING HINT = 'Cancele ou conclua uma reserva ativa futura existente antes de criar ou reativar outra.';
    END IF;

    RETURN NEW;
END;
$$;

-- ============================================================================
-- 4. VINCULAÇÃO DAS TRIGGERS NA TABELA `reserva`
-- A numeração garante execução determinística antes do INSERT/UPDATE:
--   01 -> capacidade/elegibilidade, 02 -> duração máxima, 03 -> limite por usuário
-- ============================================================================
DROP TRIGGER IF EXISTS trg_reserva_01_capacidade_e_elegibilidade ON reserva;
CREATE TRIGGER trg_reserva_01_capacidade_e_elegibilidade
    BEFORE INSERT OR UPDATE
    ON reserva
    FOR EACH ROW
    EXECUTE FUNCTION fn_validar_capacidade_e_elegibilidade_reserva();

DROP TRIGGER IF EXISTS trg_reserva_02_duracao_maxima ON reserva;
CREATE TRIGGER trg_reserva_02_duracao_maxima
    BEFORE INSERT OR UPDATE
    ON reserva
    FOR EACH ROW
    EXECUTE FUNCTION fn_validar_duracao_maxima_reserva();

DROP TRIGGER IF EXISTS trg_reserva_03_limite_ativas_futuras ON reserva;
CREATE TRIGGER trg_reserva_03_limite_ativas_futuras
    BEFORE INSERT OR UPDATE
    ON reserva
    FOR EACH ROW
    EXECUTE FUNCTION fn_validar_limite_reservas_ativas_futuras();
