-- ============================================================================
-- Auditoria da tabela `reserva` (tabela `log_reserva` + função + trigger)
-- Compatível com db/curupira_schema.sql (branch feat/create--db-tables-schema)
--
-- Ordem recomendada de execução:
--   1. db/curupira_schema.sql      (cria tipos, tabelas e constraints)
--   2. db/log_reserva_trigger.sql  (garante log_reserva e instala a trigger)
--   3. tests/test_log_reserva_trigger.sql (executa testes de INSERT/UPDATE/cancelamento)
-- ============================================================================

-- 1. Tipos enumerados necessários (idempotente caso curupira_schema.sql já tenha rodado)
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_type WHERE typname = 'status_reserva_enum') THEN
        CREATE TYPE status_reserva_enum AS ENUM ('ATIVA', 'CANCELADA', 'CONCLUIDA');
    END IF;

    IF NOT EXISTS (SELECT 1 FROM pg_type WHERE typname = 'operacao_log_enum') THEN
        CREATE TYPE operacao_log_enum AS ENUM ('INSERT', 'UPDATE', 'DELETE');
    END IF;
END
$$;

-- 2. Tabela de auditoria `log_reserva` (sem FK em reserva_id para preservar histórico após DELETE)
CREATE TABLE IF NOT EXISTS log_reserva (
    id                  BIGSERIAL PRIMARY KEY,
    reserva_id          INT NOT NULL,
    operacao            operacao_log_enum NOT NULL,
    status_anterior     status_reserva_enum,
    status_novo         status_reserva_enum,
    dados_snapshot      JSONB,
    usuario_banco       NAME NOT NULL DEFAULT CURRENT_USER,
    data_hora           TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_log_reserva_reserva_data
    ON log_reserva (reserva_id, data_hora);

-- 3. Função de trigger responsável por registrar INSERT, UPDATE (inclusive cancelamento) e DELETE
CREATE OR REPLACE FUNCTION fn_auditar_reserva()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_reserva_id       INT;
    v_operacao         operacao_log_enum;
    v_status_anterior  status_reserva_enum;
    v_status_novo      status_reserva_enum;
    v_snapshot         JSONB;
    v_evento           TEXT;
BEGIN
    IF TG_OP = 'INSERT' THEN
        v_reserva_id      := NEW.id;
        v_operacao        := 'INSERT'::operacao_log_enum;
        v_status_anterior := NULL;
        v_status_novo     := NEW.status;
        v_snapshot        := jsonb_build_object(
            'evento', 'CRIACAO',
            'novo',   to_jsonb(NEW)
        );

    ELSIF TG_OP = 'UPDATE' THEN
        v_reserva_id      := NEW.id;
        v_operacao        := 'UPDATE'::operacao_log_enum;
        v_status_anterior := OLD.status;
        v_status_novo     := NEW.status;

        -- Diferencia atualização comum de cancelamento por mudança de status
        IF OLD.status IS DISTINCT FROM 'CANCELADA'::status_reserva_enum
           AND NEW.status = 'CANCELADA'::status_reserva_enum THEN
            v_evento := 'CANCELAMENTO';
        ELSE
            v_evento := 'ATUALIZACAO';
        END IF;

        v_snapshot := jsonb_build_object(
            'evento',   v_evento,
            'anterior', to_jsonb(OLD),
            'novo',     to_jsonb(NEW)
        );

    ELSIF TG_OP = 'DELETE' THEN
        v_reserva_id      := OLD.id;
        v_operacao        := 'DELETE'::operacao_log_enum;
        v_status_anterior := OLD.status;
        v_status_novo     := NULL;
        v_snapshot        := jsonb_build_object(
            'evento',   'EXCLUSAO',
            'anterior', to_jsonb(OLD)
        );
    END IF;

    INSERT INTO log_reserva (
        reserva_id,
        operacao,
        status_anterior,
        status_novo,
        dados_snapshot,
        usuario_banco,
        data_hora
    ) VALUES (
        v_reserva_id,
        v_operacao,
        v_status_anterior,
        v_status_novo,
        v_snapshot,
        CURRENT_USER,
        clock_timestamp()
    );

    RETURN NULL;
END;
$$;

-- 4. Vinculação da trigger à tabela `reserva`
DROP TRIGGER IF EXISTS trg_auditar_reserva ON reserva;

CREATE TRIGGER trg_auditar_reserva
    AFTER INSERT OR UPDATE OR DELETE
    ON reserva
    FOR EACH ROW
    EXECUTE FUNCTION fn_auditar_reserva();
