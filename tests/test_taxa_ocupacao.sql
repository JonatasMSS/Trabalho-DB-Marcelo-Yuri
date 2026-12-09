-- ============================================================================
-- Roteiro de testes e validação de `taxa_ocupacao`, `mv_ocupacao_mensal` e
-- rotina administrativa `fn_atualizar_mv_ocupacao_mensal` (Issue #9)
--
-- Pré-requisitos:
--   1. `db/curupira_schema.sql` aplicado
--   2. `db/taxa_ocupacao.sql` aplicado
--   3. (Opcional, recomendado para a Parte 1) `db/seed.sql` aplicado
--
-- Execução via Docker (PowerShell):
--   Get-Content tests/test_taxa_ocupacao.sql -Raw -Encoding UTF8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db
--
-- Execução via Docker (Bash):
--   docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < tests/test_taxa_ocupacao.sql
--
-- A Parte 1 valida os dados reais já persistidos no banco (somente leitura +
-- refresh administrativo). A Parte 2 executa todos os casos-limite dentro de
-- `BEGIN ... ROLLBACK;` sem deixar dados fictícios no banco.
-- ============================================================================

-- ============================================================================
-- PARTE 1: VALIDAÇÃO COM DADOS REAIS (SEED) E COERÊNCIA INTEGRAL FUNÇÃO x MV
-- ============================================================================

-- 1.1. Executa a rotina administrativa de REFRESH (modo CONCURRENTLY)
SELECT
    materialized_view,
    modo,
    total_linhas,
    duracao_ms,
    atualizado_em AT TIME ZONE 'America/Sao_Paulo' AS atualizado_em_local
FROM fn_atualizar_mv_ocupacao_mensal(p_concorrente => TRUE);

-- 1.2. Amostra do ranking de ocupação no mês anterior (evidenciando múltiplas salas e AUD-02)
WITH mes_anterior AS (
    SELECT date_trunc('month', (clock_timestamp() AT TIME ZONE 'America/Sao_Paulo')::DATE - INTERVAL '1 month')::DATE AS mes
)
SELECT
    mv.mes_label,
    mv.sala_codigo,
    mv.tipo_sala,
    mv.sala_ativa,
    mv.qtd_reservas_validas,
    mv.qtd_reservas_canceladas,
    mv.horas_ocupadas,
    mv.horas_disponiveis,
    mv.taxa_ocupacao_pct,
    taxa_ocupacao(mv.sala_id, mv.mes_referencia) AS taxa_via_funcao
FROM mv_ocupacao_mensal mv
JOIN mes_anterior m ON m.mes = mv.mes_referencia
ORDER BY mv.taxa_ocupacao_pct DESC, mv.sala_codigo ASC;

-- 1.3. Asserções sobre os objetos instalados e coerência total MV x taxa_ocupacao
DO $$
DECLARE
    v_total_mv       BIGINT;
    v_divergencias   BIGINT;
    v_aud02_id       INT;
    v_mes_anterior   DATE;
    v_aud02_fn       NUMERIC;
    v_aud02_mv       NUMERIC;
    v_aud02_validas  BIGINT;
BEGIN
    -- Verifica que PUBLIC não tem EXECUTE na rotina administrativa de REFRESH
    IF has_function_privilege('public', 'fn_atualizar_mv_ocupacao_mensal(boolean)', 'EXECUTE') THEN
        RAISE EXCEPTION 'FALHA: PUBLIC não deve possuir EXECUTE em fn_atualizar_mv_ocupacao_mensal(boolean).';
    END IF;

    -- Verifica que o índice único obrigatório para REFRESH CONCURRENTLY existe
    IF NOT EXISTS (
        SELECT 1
        FROM pg_indexes
        WHERE schemaname = 'public'
          AND tablename = 'mv_ocupacao_mensal'
          AND indexname = 'ux_mv_ocupacao_mensal_sala_mes'
    ) THEN
        RAISE EXCEPTION 'FALHA: índice único ux_mv_ocupacao_mensal_sala_mes não encontrado.';
    END IF;

    SELECT COUNT(*) INTO v_total_mv FROM mv_ocupacao_mensal;

    -- Verifica coerência 100% exata entre TODAS as linhas da MV e taxa_ocupacao(sala_id, mes)
    SELECT COUNT(*)
    INTO v_divergencias
    FROM mv_ocupacao_mensal mv
    WHERE mv.taxa_ocupacao_pct IS DISTINCT FROM taxa_ocupacao(mv.sala_id, mv.mes_referencia);

    IF v_divergencias > 0 THEN
        RAISE EXCEPTION 'FALHA: encontradas % divergência(s) entre mv_ocupacao_mensal e taxa_ocupacao().', v_divergencias;
    END IF;

    -- Se o seed estiver carregado (`AUD-02` presente), valida o caso-limite real de mês vazio
    SELECT id INTO v_aud02_id FROM sala WHERE codigo = 'AUD-02';
    IF v_aud02_id IS NOT NULL THEN
        v_mes_anterior := date_trunc(
            'month',
            (clock_timestamp() AT TIME ZONE 'America/Sao_Paulo')::DATE - INTERVAL '1 month'
        )::DATE;

        v_aud02_fn := taxa_ocupacao(v_aud02_id, v_mes_anterior);

        SELECT mv.taxa_ocupacao_pct, mv.qtd_reservas_validas
        INTO v_aud02_mv, v_aud02_validas
        FROM mv_ocupacao_mensal mv
        WHERE mv.sala_id = v_aud02_id
          AND mv.mes_referencia = v_mes_anterior;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'FALHA: AUD-02 deveria constar em mv_ocupacao_mensal para o mês vazio %.', v_mes_anterior;
        END IF;

        IF v_aud02_fn <> 0.00 OR v_aud02_mv <> 0.00 OR v_aud02_validas <> 0 THEN
            RAISE EXCEPTION 'FALHA: caso-limite AUD-02 (%) esperado 0.00%%, obtido fn=%, mv=%, validas=%.',
                v_mes_anterior, v_aud02_fn, v_aud02_mv, v_aud02_validas;
        END IF;

        RAISE NOTICE 'OK [Parte 1 - Seed]: % linhas na MV com 0 divergências vs taxa_ocupacao() | AUD-02 (%) = 0.00%% validado.',
            v_total_mv, TO_CHAR(v_mes_anterior, 'YYYY-MM');
    ELSE
        RAISE NOTICE 'OK [Parte 1 - Banco sem seed]: % linhas na MV com 0 divergências vs taxa_ocupacao().', v_total_mv;
    END IF;
END
$$;


-- ============================================================================
-- PARTE 2: CASOS-LIMITE ISOLADOS E CICLO DE REFRESH (BEGIN ... ROLLBACK)
--   Testa:
--     1. Mês vazio (na grade da MV, fora da grade da MV e com data no meio do mês)
--     2. Reservas canceladas (mistas e mês só com canceladas = 0.00%)
--     3. Múltiplas salas (ativas e inativa com histórico)
--     4. Fuso horário America/Sao_Paulo sob sessão UTC e virada de mês à meia-noite
--     5. Ciclo de REFRESH (antes vs depois do cancelamento; CONCURRENTLY e FULL)
--     6. Validações de parâmetros inválidos e sala inexistente
-- ============================================================================
BEGIN;

-- Força sessão em UTC para provar independência do TimeZone da sessão
SET LOCAL TIME ZONE 'UTC';

DO $$
DECLARE
    v_tipo_id          INT;
    v_user_id          INT;
    v_sala1_id         INT;
    v_sala2_id         INT;
    v_sala3_inativa_id INT;
    v_res_ativa_id     INT;

    -- Março/2031: 31 dias com 5 domingos (2, 9, 16, 23, 30) -> 26 dias seg-sáb * 12h = 312.00h
    -- Abril/2031: 30 dias com 4 domingos (6, 13, 20, 27)     -> 26 dias seg-sáb * 12h = 312.00h
    v_h_mar_2031       NUMERIC;
    v_h_abr_2031       NUMERIC;

    v_fn_val           NUMERIC;
    v_mv_row           RECORD;
    v_refresh_row      RECORD;
    v_divergencias     BIGINT;
    v_sqlstate         TEXT;
BEGIN
    -- 2.0. Confere o denominador operacional de 2031-03 e 2031-04
    v_h_mar_2031 := fn_horas_disponiveis_mes(DATE '2031-03-01');
    v_h_abr_2031 := fn_horas_disponiveis_mes(DATE '2031-04-01');

    IF v_h_mar_2031 <> 312.00 OR v_h_abr_2031 <> 312.00 THEN
        RAISE EXCEPTION 'FALHA: horas disponíveis esperadas 312.00 para 2031-03 e 2031-04, obtido mar=%, abr=%.',
            v_h_mar_2031, v_h_abr_2031;
    END IF;

    -- Massa controlada de teste (3 salas + 1 usuário)
    INSERT INTO tipo_sala (nome, descricao, duracao_maxima_horas)
    VALUES ('Tipo Teste Ocupacao #9', 'Categoria isolada para teste da Issue #9', 6)
    RETURNING id INTO v_tipo_id;

    INSERT INTO usuario (idVinculo, nome, email, perfil, ativo)
    VALUES ('OCC203101', 'Usuario Teste Ocupacao', 'occ.teste.9@curupira.edu.br', 'PROFESSOR', TRUE)
    RETURNING id INTO v_user_id;

    INSERT INTO sala (codigo, nome, bloco, capacidade, tipo_sala_id, ativa)
    VALUES ('TST-OCC-01', 'Sala Teste Ocupacao 01', 'Bloco T', 30, v_tipo_id, TRUE)
    RETURNING id INTO v_sala1_id;

    INSERT INTO sala (codigo, nome, bloco, capacidade, tipo_sala_id, ativa)
    VALUES ('TST-OCC-02', 'Sala Teste Ocupacao 02', 'Bloco T', 20, v_tipo_id, TRUE)
    RETURNING id INTO v_sala2_id;

    -- Sala 3 criada inativa após receber histórico concluído (ou inserida diretamente como inativa com histórico CONCLUIDA)
    INSERT INTO sala (codigo, nome, bloco, capacidade, tipo_sala_id, ativa)
    VALUES ('TST-OCC-03', 'Sala Teste Inativa 03', 'Bloco T', 15, v_tipo_id, FALSE)
    RETURNING id INTO v_sala3_inativa_id;

    -- ------------------------------------------------------------------------
    -- Inserção de reservas em 2031-03 (e 1 cruzando para 2031-04):
    --
    -- SALA 1 (TST-OCC-01):
    --   a) 2031-03-10 08:00-11:00 (-03) -> 3.0h CONCLUIDA
    --   b) 2031-03-15 14:00-17:00 (-03) -> 3.0h ATIVA      (será cancelada no teste de refresh!)
    --   c) 2031-03-18 09:00-13:00 (-03) -> 4.0h CANCELADA  (NÃO conta)
    --   d) 2031-03-31 22:00-23:30 (-03) -> 1.5h CONCLUIDA  (= 2031-04-01 01:00..02:30 UTC! Deve ficar 100% em 2031-03!)
    --   Total válido Sala 1 em 2031-03 = 3.0 + 3.0 + 1.5 = 7.5h -> ROUND(7.5 / 312 * 100, 2) = 2.40%
    --   Total válido Sala 1 em 2031-04 = 0.0h -> 0.00%
    --
    -- SALA 2 (TST-OCC-02):
    --   e) 2031-03-12 08:00-12:00 (-03) -> 4.0h CANCELADA  (NÃO conta)
    --   f) 2031-03-20 13:00-15:00 (-03) -> 2.0h CANCELADA  (NÃO conta)
    --   Total válido Sala 2 em 2031-03 = 0.0h (2 canceladas) -> 0.00%
    --
    -- SALA 3 INATIVA (TST-OCC-03):
    --   g) 2031-03-31 23:00 (-03) até 2031-04-01 01:00 (-03) -> 2.0h CONCLUIDA cruzando meia-noite!
    --      Deve creditar 1.0h em 2031-03 (ROUND(1/312*100, 2) = 0.32%)
    --      e 1.0h em 2031-04 (ROUND(1/312*100, 2) = 0.32%)!
    -- ------------------------------------------------------------------------
    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
    VALUES
        (v_user_id, v_sala1_id, tstzrange('2031-03-10 08:00-03', '2031-03-10 11:00-03', '[)'), 10, 'Aula concluida', 'CONCLUIDA'),
        (v_user_id, v_sala1_id, tstzrange('2031-03-18 09:00-03', '2031-03-18 13:00-03', '[)'), 10, 'Reserva cancelada 1', 'CANCELADA'),
        (v_user_id, v_sala1_id, tstzrange('2031-03-31 22:00-03', '2031-03-31 23:30-03', '[)'), 10, 'Noturna borda UTC', 'CONCLUIDA'),
        (v_user_id, v_sala2_id, tstzrange('2031-03-12 08:00-03', '2031-03-12 12:00-03', '[)'),  8, 'Cancelada sala 2 A', 'CANCELADA'),
        (v_user_id, v_sala2_id, tstzrange('2031-03-20 13:00-03', '2031-03-20 15:00-03', '[)'),  8, 'Cancelada sala 2 B', 'CANCELADA'),
        (v_user_id, v_sala3_inativa_id, tstzrange('2031-03-31 23:00-03', '2031-04-01 01:00-03', '[)'), 5, 'Virada de mes sala inativa', 'CONCLUIDA');

    INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade, status)
    VALUES (v_user_id, v_sala1_id, tstzrange('2031-03-15 14:00-03', '2031-03-15 17:00-03', '[)'), 12, 'Reserva ativa teste refresh', 'ATIVA')
    RETURNING id INTO v_res_ativa_id;

    -- Atualiza a materialized view (modo CONCURRENTLY) após inserir os dados de teste
    SELECT * INTO v_refresh_row FROM fn_atualizar_mv_ocupacao_mensal(p_concorrente => TRUE);
    IF v_refresh_row.modo <> 'CONCURRENTLY' OR v_refresh_row.total_linhas <= 0 THEN
        RAISE EXCEPTION 'FALHA: refresh CONCURRENTLY retornou resultado inesperado: %', v_refresh_row;
    END IF;

    -- ------------------------------------------------------------------------
    -- CASO 1: Mês vazio (fora do range, dentro do range, e data no meio do mês)
    -- ------------------------------------------------------------------------
    v_fn_val := taxa_ocupacao(v_sala1_id, DATE '2035-06-15');
    IF v_fn_val <> 0.00 THEN
        RAISE EXCEPTION 'FALHA [Caso 1a]: mês totalmente vazio (2035-06) deveria retornar 0.00, retornou %.', v_fn_val;
    END IF;

    -- Sala 1 em 2031-04 (vazia mesmo tendo reserva às 22:00-03 de 31/03 = 01:00 UTC de 01/04!)
    v_fn_val := taxa_ocupacao(v_sala1_id, DATE '2031-04-20');
    SELECT * INTO v_mv_row
    FROM mv_ocupacao_mensal
    WHERE sala_id = v_sala1_id AND mes_referencia = DATE '2031-04-01';

    IF NOT FOUND OR v_fn_val <> 0.00 OR v_mv_row.taxa_ocupacao_pct <> 0.00 OR v_mv_row.horas_ocupadas <> 0.00 THEN
        RAISE EXCEPTION 'FALHA [Caso 1b/Fuso]: Sala 1 em 2031-04 deveria ser 0.00%% (sem vazamento UTC), fn=%, mv=%.',
            v_fn_val, v_mv_row.taxa_ocupacao_pct;
    END IF;

    -- ------------------------------------------------------------------------
    -- CASO 2: Reservas canceladas (Sala 1 mista; Sala 2 apenas canceladas)
    -- ------------------------------------------------------------------------
    -- Sala 1 em 2031-03 (passando dia intermediário '2031-03-19' para validar normalização)
    v_fn_val := taxa_ocupacao(v_sala1_id, DATE '2031-03-19');
    SELECT * INTO v_mv_row
    FROM mv_ocupacao_mensal
    WHERE sala_id = v_sala1_id AND mes_referencia = DATE '2031-03-01';

    IF v_fn_val <> 2.40
       OR v_mv_row.taxa_ocupacao_pct <> 2.40
       OR v_mv_row.horas_ocupadas <> 7.50
       OR v_mv_row.qtd_reservas_validas <> 3
       OR v_mv_row.qtd_reservas_ativas <> 1
       OR v_mv_row.qtd_reservas_concluidas <> 2
       OR v_mv_row.qtd_reservas_canceladas <> 1 THEN
        RAISE EXCEPTION 'FALHA [Caso 2a]: Sala 1 em 2031-03 divergente. fn=%, mv=%', v_fn_val, v_mv_row;
    END IF;

    -- Sala 2 em 2031-03 (somente 2 canceladas -> 0.00%)
    v_fn_val := taxa_ocupacao(v_sala2_id, DATE '2031-03-01');
    SELECT * INTO v_mv_row
    FROM mv_ocupacao_mensal
    WHERE sala_id = v_sala2_id AND mes_referencia = DATE '2031-03-01';

    IF v_fn_val <> 0.00
       OR v_mv_row.taxa_ocupacao_pct <> 0.00
       OR v_mv_row.horas_ocupadas <> 0.00
       OR v_mv_row.qtd_reservas_validas <> 0
       OR v_mv_row.qtd_reservas_canceladas <> 2 THEN
        RAISE EXCEPTION 'FALHA [Caso 2b]: Sala 2 (apenas canceladas) deveria ter 0.00%% e 2 canceladas. fn=%, mv=%',
            v_fn_val, v_mv_row;
    END IF;

    -- ------------------------------------------------------------------------
    -- CASO 3 & 4: Múltiplas salas (inativa) + recorte exato na virada de mês
    -- ------------------------------------------------------------------------
    -- Sala 3 inativa em 2031-03: 1.00h / 312.00h = 0.32%
    v_fn_val := taxa_ocupacao(v_sala3_inativa_id, DATE '2031-03-01');
    SELECT * INTO v_mv_row
    FROM mv_ocupacao_mensal
    WHERE sala_id = v_sala3_inativa_id AND mes_referencia = DATE '2031-03-01';

    IF v_fn_val <> 0.32
       OR v_mv_row.taxa_ocupacao_pct <> 0.32
       OR v_mv_row.horas_ocupadas <> 1.00
       OR v_mv_row.sala_ativa IS NOT FALSE THEN
        RAISE EXCEPTION 'FALHA [Caso 3/4 mar]: Sala 3 inativa em 2031-03 esperada 1.00h / 0.32%%, fn=%, mv=%',
            v_fn_val, v_mv_row;
    END IF;

    -- Sala 3 inativa em 2031-04: 1.00h / 312.00h = 0.32%
    v_fn_val := taxa_ocupacao(v_sala3_inativa_id, DATE '2031-04-01');
    SELECT * INTO v_mv_row
    FROM mv_ocupacao_mensal
    WHERE sala_id = v_sala3_inativa_id AND mes_referencia = DATE '2031-04-01';

    IF v_fn_val <> 0.32 OR v_mv_row.taxa_ocupacao_pct <> 0.32 OR v_mv_row.horas_ocupadas <> 1.00 THEN
        RAISE EXCEPTION 'FALHA [Caso 3/4 abr]: Sala 3 inativa em 2031-04 esperada 1.00h / 0.32%%, fn=%, mv=%',
            v_fn_val, v_mv_row;
    END IF;

    -- ------------------------------------------------------------------------
    -- CASO 5: Ciclo de REFRESH (antes vs depois do cancelamento; CONCURRENTLY e FULL)
    -- ------------------------------------------------------------------------
    -- Cancela a reserva ativa de 3.0h da Sala 1 -> ocupação real cai de 7.5h (2.40%) para 4.5h (1.44%)
    UPDATE reserva
    SET status = 'CANCELADA', atualizado_em = clock_timestamp()
    WHERE id = v_res_ativa_id;

    -- Antes do refresh: função já reflete 1.44%, enquanto a MV mantém o snapshot 2.40%
    v_fn_val := taxa_ocupacao(v_sala1_id, DATE '2031-03-01');
    SELECT * INTO v_mv_row
    FROM mv_ocupacao_mensal
    WHERE sala_id = v_sala1_id AND mes_referencia = DATE '2031-03-01';

    IF v_fn_val <> 1.44 THEN
        RAISE EXCEPTION 'FALHA [Caso 5 antes-refresh]: taxa_ocupacao() esperada 1.44%% após cancelamento, obtida %.', v_fn_val;
    END IF;
    IF v_mv_row.taxa_ocupacao_pct <> 2.40 THEN
        RAISE EXCEPTION 'FALHA [Caso 5 antes-refresh]: MV deveria manter snapshot 2.40%% antes do refresh, obtida %.', v_mv_row.taxa_ocupacao_pct;
    END IF;

    -- Executa REFRESH administrativo (CONCURRENTLY)
    SELECT * INTO v_refresh_row FROM fn_atualizar_mv_ocupacao_mensal(p_concorrente => TRUE);

    SELECT * INTO v_mv_row
    FROM mv_ocupacao_mensal
    WHERE sala_id = v_sala1_id AND mes_referencia = DATE '2031-03-01';

    IF v_mv_row.taxa_ocupacao_pct <> 1.44
       OR v_mv_row.horas_ocupadas <> 4.50
       OR v_mv_row.qtd_reservas_validas <> 2
       OR v_mv_row.qtd_reservas_ativas <> 0
       OR v_mv_row.qtd_reservas_canceladas <> 2 THEN
        RAISE EXCEPTION 'FALHA [Caso 5 pós-refresh CONCURRENTLY]: MV não sincronizou corretamente: %', v_mv_row;
    END IF;

    -- Executa também REFRESH administrativo em modo FULL (p_concorrente => FALSE)
    SELECT * INTO v_refresh_row FROM fn_atualizar_mv_ocupacao_mensal(p_concorrente => FALSE);
    IF v_refresh_row.modo <> 'FULL' THEN
        RAISE EXCEPTION 'FALHA [Caso 5 FULL]: modo esperado FULL, obtido %.', v_refresh_row.modo;
    END IF;

    -- Confirma coerência integral entre MV e função nas 3 salas de teste nos meses 2031-03 e 2031-04
    SELECT COUNT(*)
    INTO v_divergencias
    FROM mv_ocupacao_mensal mv
    WHERE mv.sala_id IN (v_sala1_id, v_sala2_id, v_sala3_inativa_id)
      AND mv.mes_referencia IN (DATE '2031-03-01', DATE '2031-04-01')
      AND mv.taxa_ocupacao_pct IS DISTINCT FROM taxa_ocupacao(mv.sala_id, mv.mes_referencia);

    IF v_divergencias > 0 THEN
        RAISE EXCEPTION 'FALHA [Caso 5 coerência]: % divergência(s) entre MV e taxa_ocupacao após refresh.', v_divergencias;
    END IF;

    -- ------------------------------------------------------------------------
    -- CASO 6: Validações de erro (parâmetros inválidos e sala inexistente)
    -- ------------------------------------------------------------------------
    BEGIN
        PERFORM taxa_ocupacao(NULL, DATE '2031-03-01');
        RAISE EXCEPTION 'FALHA: sala_id NULL deveria lançar erro 22023.';
    EXCEPTION
        WHEN invalid_parameter_value THEN NULL;
    END;

    BEGIN
        PERFORM taxa_ocupacao(0, DATE '2031-03-01');
        RAISE EXCEPTION 'FALHA: sala_id = 0 deveria lançar erro 22023.';
    EXCEPTION
        WHEN invalid_parameter_value THEN NULL;
    END;

    BEGIN
        PERFORM taxa_ocupacao(v_sala1_id, NULL);
        RAISE EXCEPTION 'FALHA: p_mes NULL deveria lançar erro 22023.';
    EXCEPTION
        WHEN invalid_parameter_value THEN NULL;
    END;

    BEGIN
        PERFORM taxa_ocupacao(v_sala1_id, 'infinity'::DATE);
        RAISE EXCEPTION 'FALHA: p_mes infinity deveria lançar erro 22023.';
    EXCEPTION
        WHEN invalid_parameter_value THEN NULL;
    END;

    BEGIN
        PERFORM taxa_ocupacao(99999999, DATE '2031-03-01');
        RAISE EXCEPTION 'FALHA: sala_id inexistente deveria lançar erro P0002.';
    EXCEPTION
        WHEN no_data_found THEN NULL;
    END;

    BEGIN
        PERFORM * FROM fn_atualizar_mv_ocupacao_mensal(NULL);
        RAISE EXCEPTION 'FALHA: p_concorrente NULL deveria lançar erro 22023.';
    EXCEPTION
        WHEN invalid_parameter_value THEN NULL;
    END;

    RAISE NOTICE 'OK [Parte 2 - Casos-limite]: mês vazio, reservas canceladas, múltiplas salas (ativa/inativa), fuso UTC/America/Sao_Paulo, virada de mês, REFRESH (CONCURRENTLY/FULL) e validações de erro aprovados.';
END
$$;

ROLLBACK;
