-- ============================================================================
-- Testes automatizados de validação dos índices de desempenho (Issue #13)
--
-- Valida (sem alterar dados):
--   1. Existência dos dois índices adicionais na tabela `reserva`
--      (`idx_reserva_sala_periodo_validas_gist` e `idx_reserva_usuario_inicio`),
--      confirmando que NÃO são índices de constraint (PK/UNIQUE/EXCLUDE).
--   2. Método de acesso correto (`gist` parcial e `btree` com expressão).
--   3. Uso efetivo de cada índice pelo planejador do PostgreSQL via
--      `EXPLAIN (FORMAT JSON)` nas duas consultas-alvo (sem forçar parâmetros
--      como `enable_seqscan = off`).
--   4. Eliminação do nó `Sort` na Consulta 2 com `LIMIT 20`.
--   5. Consistência de resultados (comparando execução com índice vs.
--      `enable_indexscan/enable_bitmapscan = off` dentro de subbloco local).
--
-- Pré-requisitos:
--   - Schema, views, seed (>= 10.000 reservas) e `db/indices_desempenho.sql`
--     aplicados.
--
-- Execução via Docker:
--   PowerShell:
--     Get-Content tests/test_indices_desempenho.sql -Raw -Encoding UTF8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db
--   Bash:
--     docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < tests/test_indices_desempenho.sql
-- ============================================================================

BEGIN;

DO $$
DECLARE
    v_total_reservas INT;
    v_am_gist        NAME;
    v_am_btree       NAME;
    v_is_constraint  BOOLEAN;
    v_plan_q1        JSON;
    v_plan_q2        JSON;
    v_plan_q1_text   TEXT;
    v_plan_q2_text   TEXT;
    v_cnt_q1_idx     INT;
    v_cnt_q1_seq     INT;
    v_cnt_q2_idx     INT;
    v_cnt_q2_seq     INT;
    v_ids_q1_idx     INT[];
    v_ids_q1_seq     INT[];
    v_ids_q2_idx     INT[];
    v_ids_q2_seq     INT[];
BEGIN
    -- 0. Pré-condição: base populada com volume significativo (>= 10.000 reservas)
    SELECT COUNT(*) INTO v_total_reservas FROM reserva;
    IF v_total_reservas < 10000 THEN
        RAISE EXCEPTION
            'Falha de pré-condição: esperado >= 10.000 reservas para validar seletividade dos índices, encontrado %.',
            v_total_reservas;
    END IF;

    -- 1. Verificar existência e método de acesso do Índice 1 (GiST parcial)
    SELECT am.amname
    INTO v_am_gist
    FROM pg_class ic
    JOIN pg_index ix     ON ix.indexrelid = ic.oid
    JOIN pg_class tc     ON tc.oid = ix.indrelid
    JOIN pg_namespace ns ON ns.oid = ic.relnamespace
    JOIN pg_am am        ON am.oid = ic.relam
    WHERE ns.nspname = 'public'
      AND tc.relname = 'reserva'
      AND ic.relname = 'idx_reserva_sala_periodo_validas_gist'
      AND ix.indisvalid
      AND ix.indisready
      AND ix.indpred IS NOT NULL;

    IF v_am_gist IS DISTINCT FROM 'gist' THEN
        RAISE EXCEPTION
            'Falha: índice parcial GiST idx_reserva_sala_periodo_validas_gist não encontrado ou inválido (am=%).',
            v_am_gist;
    END IF;

    -- Garantir que Índice 1 NÃO está associado a PK, UNIQUE ou EXCLUDE
    SELECT EXISTS (
        SELECT 1
        FROM pg_constraint con
        JOIN pg_class ic ON ic.oid = con.conindid
        JOIN pg_namespace ns ON ns.oid = ic.relnamespace
        WHERE ns.nspname = 'public'
          AND ic.relname = 'idx_reserva_sala_periodo_validas_gist'
    ) INTO v_is_constraint;

    IF v_is_constraint THEN
        RAISE EXCEPTION
            'Falha: idx_reserva_sala_periodo_validas_gist não pode ser um índice de constraint (PK/UNIQUE/EXCLUDE).';
    END IF;

    -- 2. Verificar existência e método de acesso do Índice 2 (B-tree com expressão)
    SELECT am.amname
    INTO v_am_btree
    FROM pg_class ic
    JOIN pg_index ix     ON ix.indexrelid = ic.oid
    JOIN pg_class tc     ON tc.oid = ix.indrelid
    JOIN pg_namespace ns ON ns.oid = ic.relnamespace
    JOIN pg_am am        ON am.oid = ic.relam
    WHERE ns.nspname = 'public'
      AND tc.relname = 'reserva'
      AND ic.relname = 'idx_reserva_usuario_inicio'
      AND ix.indisvalid
      AND ix.indisready
      AND ix.indexprs IS NOT NULL;

    IF v_am_btree IS DISTINCT FROM 'btree' THEN
        RAISE EXCEPTION
            'Falha: índice B-tree funcional idx_reserva_usuario_inicio não encontrado ou inválido (am=%).',
            v_am_btree;
    END IF;

    -- Garantir que Índice 2 NÃO está associado a PK, UNIQUE ou EXCLUDE
    SELECT EXISTS (
        SELECT 1
        FROM pg_constraint con
        JOIN pg_class ic ON ic.oid = con.conindid
        JOIN pg_namespace ns ON ns.oid = ic.relnamespace
        WHERE ns.nspname = 'public'
          AND ic.relname = 'idx_reserva_usuario_inicio'
    ) INTO v_is_constraint;

    IF v_is_constraint THEN
        RAISE EXCEPTION
            'Falha: idx_reserva_usuario_inicio não pode ser um índice de constraint (PK/UNIQUE/EXCLUDE).';
    END IF;

    -- 3. Validar escolha espontânea do Índice 1 no plano da Consulta 1
    EXPLAIN (FORMAT JSON)
    SELECT
        reserva_id,
        sala_codigo,
        data_local,
        inicio,
        fim,
        usuario_nome,
        qtd_participantes,
        finalidade,
        status
    FROM v_agenda_dia
    WHERE sala_codigo = 'LAB-101'
      AND periodo && tstzrange(
          '2026-11-01 00:00:00-03'::TIMESTAMPTZ,
          '2026-12-01 00:00:00-03'::TIMESTAMPTZ,
          '[)'
      )
    ORDER BY inicio ASC
    INTO v_plan_q1;

    v_plan_q1_text := v_plan_q1::TEXT;
    IF position('idx_reserva_sala_periodo_validas_gist' IN v_plan_q1_text) = 0 THEN
        RAISE EXCEPTION
            'Falha: o planejador não utilizou idx_reserva_sala_periodo_validas_gist na Consulta 1. Plano: %',
            v_plan_q1_text;
    END IF;

    -- 4. Validar escolha espontânea do Índice 2 e ausência de Sort na Consulta 2
    EXPLAIN (FORMAT JSON)
    SELECT
        reserva_id,
        sala_codigo,
        sala_nome,
        data_local,
        inicio,
        fim,
        status,
        finalidade
    FROM v_reservas_usuario
    WHERE usuario_id = 1
    ORDER BY inicio DESC
    LIMIT 20
    INTO v_plan_q2;

    v_plan_q2_text := v_plan_q2::TEXT;
    IF position('idx_reserva_usuario_inicio' IN v_plan_q2_text) = 0 THEN
        RAISE EXCEPTION
            'Falha: o planejador não utilizou idx_reserva_usuario_inicio na Consulta 2. Plano: %',
            v_plan_q2_text;
    END IF;

    IF position('"Node Type": "Sort"' IN v_plan_q2_text) > 0 THEN
        RAISE EXCEPTION
            'Falha: esperado que idx_reserva_usuario_inicio eliminasse o nó Sort na Consulta 2 com LIMIT 20. Plano: %',
            v_plan_q2_text;
    END IF;

    -- 5. Validar equivalência exata dos resultados (com índice vs. varredura sequencial)
    SELECT COUNT(*), ARRAY_AGG(reserva_id ORDER BY inicio ASC, reserva_id ASC)
    INTO v_cnt_q1_idx, v_ids_q1_idx
    FROM v_agenda_dia
    WHERE sala_codigo = 'LAB-101'
      AND periodo && tstzrange(
          '2026-11-01 00:00:00-03'::TIMESTAMPTZ,
          '2026-12-01 00:00:00-03'::TIMESTAMPTZ,
          '[)'
      );

    SELECT COUNT(*), ARRAY_AGG(reserva_id)
    INTO v_cnt_q2_idx, v_ids_q2_idx
    FROM (
        SELECT reserva_id
        FROM v_reservas_usuario
        WHERE usuario_id = 1
        ORDER BY inicio DESC, reserva_id DESC
        LIMIT 20
    ) t;

    -- Força Seq Scan apenas localmente nesta transação de teste para conferir equivalência
    SET LOCAL enable_indexscan = off;
    SET LOCAL enable_bitmapscan = off;
    SET LOCAL enable_indexonlyscan = off;

    SELECT COUNT(*), ARRAY_AGG(reserva_id ORDER BY inicio ASC, reserva_id ASC)
    INTO v_cnt_q1_seq, v_ids_q1_seq
    FROM v_agenda_dia
    WHERE sala_codigo = 'LAB-101'
      AND periodo && tstzrange(
          '2026-11-01 00:00:00-03'::TIMESTAMPTZ,
          '2026-12-01 00:00:00-03'::TIMESTAMPTZ,
          '[)'
      );

    SELECT COUNT(*), ARRAY_AGG(reserva_id)
    INTO v_cnt_q2_seq, v_ids_q2_seq
    FROM (
        SELECT reserva_id
        FROM v_reservas_usuario
        WHERE usuario_id = 1
        ORDER BY inicio DESC, reserva_id DESC
        LIMIT 20
    ) t;

    IF v_cnt_q1_idx <= 0 OR v_cnt_q1_idx <> v_cnt_q1_seq OR v_ids_q1_idx IS DISTINCT FROM v_ids_q1_seq THEN
        RAISE EXCEPTION
            'Falha: divergência de resultados na Consulta 1 (com índice=% vs. seq scan=%).',
            v_cnt_q1_idx, v_cnt_q1_seq;
    END IF;

    IF v_cnt_q2_idx <> 20 OR v_cnt_q2_idx <> v_cnt_q2_seq OR v_ids_q2_idx IS DISTINCT FROM v_ids_q2_seq THEN
        RAISE EXCEPTION
            'Falha: divergência de resultados na Consulta 2 (com índice=% vs. seq scan=%).',
            v_cnt_q2_idx, v_cnt_q2_seq;
    END IF;

    RAISE NOTICE 'OK [Issue #13]: dois índices adicionais validados (GiST parcial + B-tree funcional).';
    RAISE NOTICE 'OK [Consulta 1]: % linhas idênticas e uso confirmado de idx_reserva_sala_periodo_validas_gist.', v_cnt_q1_idx;
    RAISE NOTICE 'OK [Consulta 2]: % linhas idênticas, uso confirmado de idx_reserva_usuario_inicio e nó Sort eliminado.', v_cnt_q2_idx;
END
$$;

ROLLBACK;
