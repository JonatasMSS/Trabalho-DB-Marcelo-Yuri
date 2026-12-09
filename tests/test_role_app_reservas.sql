-- ============================================================================
-- Roteiro de testes de segurança e privilégios mínimos da role `app_reservas`
-- (Issue #11)
--
-- Pré-requisitos:
--   1. `db/curupira_schema.sql` e `db/log_reserva_trigger.sql` aplicados
--   2. Opcionalmente aplicados: `db/regras_negocio_reserva_triggers.sql`,
--      `db/reserva_functions.sql`, `db/views_reserva.sql` e objetos da Issue #9
--   3. `db/role_app_reservas.sql` aplicado por role administrativa (`postgres`)
--
-- Execução via Docker (PowerShell):
--   Get-Content tests/test_role_app_reservas.sql -Raw | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db
--
-- Roda integralmente dentro de BEGIN ... ROLLBACK para não deixar dados de
-- teste no banco.
-- ============================================================================

BEGIN;

CREATE TEMP TABLE _ctx_sec_teste (
    usuario_id INT NOT NULL,
    sala_id    INT NOT NULL,
    reserva_id INT
) ON COMMIT DROP;

-- ----------------------------------------------------------------------------
-- 0. Massa de dados mínima (criada como `postgres` antes de assumir a role)
-- ----------------------------------------------------------------------------
WITH
u AS (
    INSERT INTO usuario (idVinculo, nome, email, perfil)
    VALUES ('SEC202601', 'Usuario Teste Seguranca', 'sec.teste@instituicao.edu.br', 'ALUNO')
    RETURNING id
),
ts AS (
    INSERT INTO tipo_sala (nome, descricao, duracao_maxima_horas)
    VALUES ('Tipo Teste Seguranca', 'Tipo temporário para teste de permissões', 4)
    RETURNING id
),
s AS (
    INSERT INTO sala (codigo, nome, bloco, capacidade, tipo_sala_id)
    SELECT 'SEC-101', 'Sala Teste Seguranca', 'Bloco S', 25, ts.id
    FROM ts
    RETURNING id
)
INSERT INTO _ctx_sec_teste (usuario_id, sala_id)
SELECT u.id, s.id FROM u, s;

-- ============================================================================
-- 1. AUDITORIA DE CATÁLOGO (`pg_roles`, `PUBLIC`, `SCHEMA`, TABELAS, SEQUENCES,
--    FUNÇÕES SUBJACENTES E `SECURITY DEFINER` + `search_path`)
-- ============================================================================
DO $$
DECLARE
    v_role      RECORD;
    v_tbl       TEXT;
    v_seq       RECORD;
    v_fn        RECORD;
    v_db        NAME := current_database();
BEGIN
    SELECT rolcanlogin, rolsuper, rolcreatedb, rolcreaterole, rolinherit, rolbypassrls
    INTO v_role
    FROM pg_roles
    WHERE rolname = 'app_reservas';

    IF NOT FOUND THEN
        RAISE EXCEPTION 'FALHA: role app_reservas não encontrada. Execute db/role_app_reservas.sql primeiro.';
    END IF;

    IF NOT v_role.rolcanlogin
       OR v_role.rolsuper
       OR v_role.rolcreatedb
       OR v_role.rolcreaterole
       OR v_role.rolinherit
       OR v_role.rolbypassrls THEN
        RAISE EXCEPTION 'FALHA: atributos da role app_reservas fora do menor privilégio: %', v_role;
    END IF;

    -- Revisão de PUBLIC no banco e no schema public
    IF has_database_privilege('public', v_db, 'CONNECT')
       OR has_database_privilege('public', v_db, 'TEMP')
       OR has_database_privilege('public', v_db, 'CREATE') THEN
        RAISE EXCEPTION 'FALHA: PUBLIC ainda possui privilégios no banco %.', v_db;
    END IF;

    IF NOT has_database_privilege('app_reservas', v_db, 'CONNECT')
       OR has_database_privilege('app_reservas', v_db, 'TEMP')
       OR has_database_privilege('app_reservas', v_db, 'CREATE') THEN
        RAISE EXCEPTION 'FALHA: app_reservas deve ter apenas CONNECT (sem TEMP/CREATE) no banco %.', v_db;
    END IF;

    IF has_schema_privilege('public', 'public', 'USAGE')
       OR has_schema_privilege('public', 'public', 'CREATE') THEN
        RAISE EXCEPTION 'FALHA: PUBLIC ainda possui USAGE ou CREATE no schema public.';
    END IF;

    IF NOT has_schema_privilege('app_reservas', 'public', 'USAGE')
       OR has_schema_privilege('app_reservas', 'public', 'CREATE') THEN
        RAISE EXCEPTION 'FALHA: app_reservas deve possuir apenas USAGE (sem CREATE) no schema public.';
    END IF;

    -- Zero privilégios em tabelas base para PUBLIC e app_reservas
    FOREACH v_tbl IN ARRAY ARRAY['usuario', 'tipo_sala', 'sala', 'recurso', 'sala_recurso', 'reserva', 'log_reserva']
    LOOP
        IF has_table_privilege('app_reservas', format('public.%I', v_tbl), 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER') THEN
            RAISE EXCEPTION 'FALHA: app_reservas possui privilégio direto indevido na tabela %.', v_tbl;
        END IF;

        IF has_table_privilege('public', format('public.%I', v_tbl), 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER') THEN
            RAISE EXCEPTION 'FALHA: PUBLIC possui privilégio direto indevido na tabela %.', v_tbl;
        END IF;
    END LOOP;

    -- Zero privilégios em sequences para PUBLIC e app_reservas
    FOR v_seq IN
        SELECT c.relname
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'public' AND c.relkind = 'S'
    LOOP
        IF has_sequence_privilege('app_reservas', format('public.%I', v_seq.relname), 'USAGE, SELECT, UPDATE')
           OR has_sequence_privilege('public', format('public.%I', v_seq.relname), 'USAGE, SELECT, UPDATE') THEN
            RAISE EXCEPTION 'FALHA: privilégio indevido na sequence %.', v_seq.relname;
        END IF;
    END LOOP;

    -- Funções de aplicação devem ser SECURITY DEFINER com search_path seguro
    -- e executáveis por app_reservas (mas não por PUBLIC).
    -- Funções subjacentes (triggers/refresh) NÃO devem ser executáveis.
    FOR v_fn IN
        SELECT
            p.oid,
            p.proname,
            p.prosecdef,
            p.proconfig,
            p.oid::regprocedure::TEXT AS signature
        FROM pg_proc p
        JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public'
          AND p.prokind = 'f'
          AND NOT EXISTS (
              SELECT 1
              FROM pg_depend d
              WHERE d.classid = 'pg_proc'::regclass
                AND d.objid = p.oid
                AND d.deptype = 'e'
          )
    LOOP
        IF v_fn.proname IN ('criar_reserva', 'cancelar_reserva', 'taxa_ocupacao') THEN
            IF NOT v_fn.prosecdef THEN
                RAISE EXCEPTION 'FALHA: função % não está como SECURITY DEFINER.', v_fn.signature;
            END IF;

            IF v_fn.proconfig IS NULL
               OR NOT ('search_path=pg_catalog, public, pg_temp' = ANY (v_fn.proconfig)) THEN
                RAISE EXCEPTION 'FALHA: função % sem search_path seguro (atual: %).', v_fn.signature, v_fn.proconfig;
            END IF;

            IF has_function_privilege('public', v_fn.oid, 'EXECUTE') THEN
                RAISE EXCEPTION 'FALHA: PUBLIC ainda possui EXECUTE em %.', v_fn.signature;
            END IF;

            IF NOT has_function_privilege('app_reservas', v_fn.oid, 'EXECUTE') THEN
                RAISE EXCEPTION 'FALHA: app_reservas não possui EXECUTE em %.', v_fn.signature;
            END IF;
        ELSE
            IF has_function_privilege('public', v_fn.oid, 'EXECUTE')
               OR has_function_privilege('app_reservas', v_fn.oid, 'EXECUTE') THEN
                RAISE EXCEPTION 'FALHA: função subjacente/administrativa % está executável por PUBLIC ou app_reservas.', v_fn.signature;
            END IF;
        END IF;
    END LOOP;

    RAISE NOTICE 'OK [1/4]: Auditoria de catálogo, PUBLIC, USAGE, SECURITY DEFINER e search_path aprovada.';
END
$$;

-- ============================================================================
-- 2. TESTES NEGATIVOS EM RUNTIME SOB `app_reservas`
--    Comprova que SELECT/INSERT/UPDATE/DELETE em tabelas, nextval em sequence,
--    CREATE em schema/temp e REFRESH MATERIALIZED VIEW são negados (42501).
-- ============================================================================
DO $$
DECLARE
    v_usuario_id INT;
    v_sala_id    INT;
    v_mv_name    TEXT;
    v_mv_simulada BOOLEAN := FALSE;
BEGIN
    SELECT usuario_id, sala_id
    INTO v_usuario_id, v_sala_id
    FROM _ctx_sec_teste;

    -- Se ainda não houver materialized view (Issue #9), cria uma temporária
    -- (dentro desta transação com ROLLBACK) para provar bloqueio de REFRESH.
    SELECT c.relname
    INTO v_mv_name
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relkind = 'm'
    LIMIT 1;

    IF v_mv_name IS NULL THEN
        EXECUTE 'CREATE MATERIALIZED VIEW public._mv_teste_sec_tmp AS SELECT id FROM sala';
        EXECUTE 'REVOKE ALL ON TABLE public._mv_teste_sec_tmp FROM PUBLIC, app_reservas';
        EXECUTE 'GRANT SELECT ON TABLE public._mv_teste_sec_tmp TO app_reservas';
        v_mv_name := '_mv_teste_sec_tmp';
        v_mv_simulada := TRUE;
    END IF;

    SET LOCAL ROLE app_reservas;

    -- 2.1. SELECT direto em tabelas base deve falhar (42501)
    BEGIN
        PERFORM 1 FROM reserva LIMIT 1;
        RAISE EXCEPTION 'FALHA: app_reservas conseguiu fazer SELECT em reserva.';
    EXCEPTION
        WHEN insufficient_privilege THEN NULL;
    END;

    BEGIN
        PERFORM 1 FROM usuario LIMIT 1;
        RAISE EXCEPTION 'FALHA: app_reservas conseguiu fazer SELECT em usuario.';
    EXCEPTION
        WHEN insufficient_privilege THEN NULL;
    END;

    BEGIN
        PERFORM 1 FROM log_reserva LIMIT 1;
        RAISE EXCEPTION 'FALHA: app_reservas conseguiu fazer SELECT em log_reserva.';
    EXCEPTION
        WHEN insufficient_privilege THEN NULL;
    END;

    -- 2.2. INSERT direto em reserva e log_reserva deve falhar (42501)
    BEGIN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
        VALUES (
            v_usuario_id,
            v_sala_id,
            tstzrange('2026-12-28 10:00-03', '2026-12-28 12:00-03', '[)'),
            5,
            'Tentativa direta ilegal'
        );
        RAISE EXCEPTION 'FALHA: app_reservas conseguiu fazer INSERT direto em reserva.';
    EXCEPTION
        WHEN insufficient_privilege THEN NULL;
    END;

    BEGIN
        INSERT INTO log_reserva (reserva_id, operacao)
        VALUES (1, 'INSERT');
        RAISE EXCEPTION 'FALHA: app_reservas conseguiu fazer INSERT direto em log_reserva.';
    EXCEPTION
        WHEN insufficient_privilege THEN NULL;
    END;

    -- 2.3. UPDATE e DELETE diretos em reserva devem falhar (42501)
    BEGIN
        UPDATE reserva SET finalidade = 'Alteração ilegal';
        RAISE EXCEPTION 'FALHA: app_reservas conseguiu fazer UPDATE direto em reserva.';
    EXCEPTION
        WHEN insufficient_privilege THEN NULL;
    END;

    BEGIN
        DELETE FROM reserva;
        RAISE EXCEPTION 'FALHA: app_reservas conseguiu fazer DELETE direto em reserva.';
    EXCEPTION
        WHEN insufficient_privilege THEN NULL;
    END;

    -- 2.4. Acesso direto à sequence deve falhar (42501)
    BEGIN
        PERFORM nextval('reserva_id_seq');
        RAISE EXCEPTION 'FALHA: app_reservas conseguiu acessar reserva_id_seq.';
    EXCEPTION
        WHEN insufficient_privilege THEN NULL;
    END;

    -- 2.5. CREATE TABLE em public e CREATE TEMP TABLE devem falhar (42501)
    BEGIN
        CREATE TABLE public._tabela_ilegal (x INT);
        RAISE EXCEPTION 'FALHA: app_reservas conseguiu criar tabela em public.';
    EXCEPTION
        WHEN insufficient_privilege THEN NULL;
    END;

    BEGIN
        CREATE TEMP TABLE _tmp_ilegal (x INT);
        RAISE EXCEPTION 'FALHA: app_reservas conseguiu criar tabela temporária.';
    EXCEPTION
        WHEN insufficient_privilege THEN NULL;
    END;

    -- 2.6. SELECT na materialized view funciona, mas REFRESH deve falhar (42501)
    EXECUTE format('SELECT 1 FROM public.%I LIMIT 1', v_mv_name);

    BEGIN
        EXECUTE format('REFRESH MATERIALIZED VIEW public.%I', v_mv_name);
        RAISE EXCEPTION 'FALHA: app_reservas conseguiu executar REFRESH MATERIALIZED VIEW em %.', v_mv_name;
    EXCEPTION
        WHEN insufficient_privilege THEN NULL;
    END;

    RESET ROLE;

    IF v_mv_simulada THEN
        EXECUTE 'DROP MATERIALIZED VIEW public._mv_teste_sec_tmp';
    END IF;

    RAISE NOTICE 'OK [2/4]: Todos os acessos diretos (SELECT/INSERT/UPDATE/DELETE, sequence, CREATE, TEMP, REFRESH) foram negados com 42501.';
END
$$;

-- ============================================================================
-- 3. TESTES POSITIVOS DAS OPERAÇÕES DA APLICAÇÃO SOB `app_reservas`
--    Executa as operações disponíveis no banco (`criar_reserva`,
--    `cancelar_reserva`, `v_agenda_dia`, `v_reservas_usuario`, `taxa_ocupacao`
--    e materialized view) usando exclusivamente `app_reservas`.
-- ============================================================================
DO $$
DECLARE
    v_usuario_id       INT;
    v_sala_id          INT;
    v_reserva_id       INT;
    v_reserva_range_id INT;
    v_res              reserva%ROWTYPE;
    v_count            INT;
    v_tem_functions    BOOLEAN;
    v_tem_views        BOOLEAN;
    v_tem_ocupacao     BOOLEAN;
    v_mv_name          TEXT;
BEGIN
    SELECT usuario_id, sala_id
    INTO v_usuario_id, v_sala_id
    FROM _ctx_sec_teste;

    v_tem_functions := EXISTS (
        SELECT 1 FROM pg_proc p
        JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND p.proname = 'criar_reserva'
    ) AND EXISTS (
        SELECT 1 FROM pg_proc p
        JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND p.proname = 'cancelar_reserva'
    );

    v_tem_views := EXISTS (
        SELECT 1 FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'public' AND c.relname = 'v_agenda_dia' AND c.relkind = 'v'
    ) AND EXISTS (
        SELECT 1 FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'public' AND c.relname = 'v_reservas_usuario' AND c.relkind = 'v'
    );

    v_tem_ocupacao := EXISTS (
        SELECT 1 FROM pg_proc p
        JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND p.proname = 'taxa_ocupacao'
    );

    -- Caso #6 ainda não esteja instalado neste banco, cria uma reserva como
    -- `postgres` apenas para validar leitura nas views (se presentes).
    IF NOT v_tem_functions THEN
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
        VALUES (
            v_usuario_id,
            v_sala_id,
            tstzrange('2026-12-28 14:00-03', '2026-12-28 16:00-03', '[)'),
            10,
            'Reserva base para teste de views'
        )
        RETURNING id INTO v_reserva_id;
    END IF;

    SET LOCAL ROLE app_reservas;

    -- 3.1. Operações de escrita via functions (Issue #6)
    IF v_tem_functions THEN
        SELECT * INTO v_res
        FROM criar_reserva(
            v_usuario_id,
            v_sala_id,
            '2026-12-28 14:00-03'::timestamptz,
            '2026-12-28 16:00-03'::timestamptz,
            10,
            'Teste de criação via app_reservas'
        );
        v_reserva_id := v_res.id;

        IF v_res.status <> 'ATIVA' THEN
            RAISE EXCEPTION 'FALHA: criar_reserva retornou status inesperado: %', v_res.status;
        END IF;

        -- Testa também a sobrecarga TSTZRANGE
        SELECT * INTO v_res
        FROM criar_reserva(
            v_usuario_id,
            v_sala_id,
            tstzrange('2026-12-28 16:00-03', '2026-12-28 18:00-03', '[)'),
            8,
            'Teste sobrecarga TSTZRANGE via app_reservas'
        );
        v_reserva_range_id := v_res.id;

        -- Verifica leitura nas views antes do cancelamento (Issue #7)
        IF v_tem_views THEN
            SELECT COUNT(*) INTO v_count
            FROM v_agenda_dia
            WHERE sala_id = v_sala_id
              AND data_local = DATE '2026-12-28';

            IF v_count <> 2 THEN
                RAISE EXCEPTION 'FALHA: v_agenda_dia deveria listar 2 reservas ativas, retornou %.', v_count;
            END IF;
        END IF;

        -- Cancela uma das reservas como app_reservas
        SELECT * INTO v_res
        FROM cancelar_reserva(v_reserva_id, v_usuario_id);

        IF v_res.status <> 'CANCELADA' THEN
            RAISE EXCEPTION 'FALHA: cancelar_reserva retornou status inesperado: %', v_res.status;
        END IF;

        IF v_tem_views THEN
            SELECT COUNT(*) INTO v_count
            FROM v_agenda_dia
            WHERE sala_id = v_sala_id
              AND data_local = DATE '2026-12-28';

            IF v_count <> 1 THEN
                RAISE EXCEPTION 'FALHA: v_agenda_dia após cancelamento deveria listar 1 reserva, retornou %.', v_count;
            END IF;

            SELECT COUNT(*) INTO v_count
            FROM v_reservas_usuario
            WHERE usuario_id = v_usuario_id
              AND reserva_id IN (v_reserva_id, v_reserva_range_id);

            IF v_count <> 2 THEN
                RAISE EXCEPTION 'FALHA: v_reservas_usuario deveria exibir ambas as reservas (ATIVA e CANCELADA), retornou %.', v_count;
            END IF;
        END IF;

        RAISE NOTICE 'OK [3/4]: criar_reserva (6 e 5 args) e cancelar_reserva executadas com sucesso por app_reservas.';
    ELSE
        IF v_tem_views THEN
            SELECT COUNT(*) INTO v_count
            FROM v_agenda_dia
            WHERE reserva_id = v_reserva_id;
            IF v_count <> 1 THEN
                RAISE EXCEPTION 'FALHA: leitura de v_agenda_dia como app_reservas falhou.';
            END IF;

            SELECT COUNT(*) INTO v_count
            FROM v_reservas_usuario
            WHERE reserva_id = v_reserva_id;
            IF v_count <> 1 THEN
                RAISE EXCEPTION 'FALHA: leitura de v_reservas_usuario como app_reservas falhou.';
            END IF;
        END IF;

        RAISE NOTICE 'INFO [3/4]: Functions criar_reserva/cancelar_reserva (Issue #6) ainda não instaladas neste banco; teste de criação/cancelamento pulado.';
    END IF;

    IF NOT v_tem_views THEN
        RAISE NOTICE 'INFO [3/4]: Views v_agenda_dia/v_reservas_usuario (Issue #7) ainda não instaladas neste banco; teste das views pulado.';
    END IF;

    -- 3.2. Operação de ocupação mensal (Issue #9), quando instalada
    IF v_tem_ocupacao THEN
        EXECUTE 'SELECT taxa_ocupacao($1, DATE ''2026-12-01'')' USING v_sala_id;
        RAISE NOTICE 'OK [4/4]: taxa_ocupacao executada com sucesso por app_reservas.';
    ELSE
        RAISE NOTICE 'INFO [4/4]: Função taxa_ocupacao (Issue #9) ainda não instalada neste banco; teste de ocupação pulado.';
    END IF;

    SELECT c.relname
    INTO v_mv_name
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relkind = 'm'
    LIMIT 1;

    IF v_mv_name IS NOT NULL THEN
        EXECUTE format('SELECT 1 FROM public.%I LIMIT 1', v_mv_name);
        RAISE NOTICE 'OK [4/4]: SELECT na materialized view public.% executado com sucesso por app_reservas.', v_mv_name;
    END IF;

    RESET ROLE;
END
$$;

ROLLBACK;
