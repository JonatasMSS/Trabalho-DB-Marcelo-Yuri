-- ============================================================================
-- Segurança e controle de acesso mínimo: role `app_reservas` (Issue #11)
--
-- Pré-requisitos:
--   - Executado por role administrativa/proprietária dos objetos (ex.: `postgres`)
--   - Schema base aplicado (`db/curupira_schema.sql`) e trigger de auditoria
--     (`db/log_reserva_trigger.sql`)
--   - Opcionalmente (e recomendado antes da versão final):
--       * `db/regras_negocio_reserva_triggers.sql` (Issue #5)
--       * `db/reserva_functions.sql`                (Issue #6)
--       * `db/views_reserva.sql`                    (Issue #7)
--       * `taxa_ocupacao` e materialized view       (Issue #9)
--
-- O script é idempotente: pode ser reexecutado após o surgimento de novos
-- objetos (funções, views e materialized views) para aplicar os grants mínimos,
-- revogar `PUBLIC` e configurar `SECURITY DEFINER` com `search_path` seguro.
-- ============================================================================

-- ============================================================================
-- 1. CRIAÇÃO / PADRONIZAÇÃO DA ROLE `app_reservas`
--    - Role de login sem privilégios administrativos (NOSUPERUSER, NOCREATEDB,
--      NOCREATEROLE, NOINHERIT, NOREPLICATION, NOBYPASSRLS).
--    - Senha inicial de desenvolvimento: 'app_reservas_dev' (alterar em
--      produção via `ALTER ROLE app_reservas WITH PASSWORD '...'`).
-- ============================================================================
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'app_reservas') THEN
        CREATE ROLE app_reservas
            WITH LOGIN
                 PASSWORD 'app_reservas_dev'
                 NOSUPERUSER
                 NOCREATEDB
                 NOCREATEROLE
                 NOINHERIT
                 NOREPLICATION
                 NOBYPASSRLS;
    ELSE
        ALTER ROLE app_reservas
            WITH LOGIN
                 NOSUPERUSER
                 NOCREATEDB
                 NOCREATEROLE
                 NOINHERIT
                 NOREPLICATION
                 NOBYPASSRLS;
    END IF;
END
$$;

-- Fixa search_path seguro na sessão da role (`pg_temp` por último)
ALTER ROLE app_reservas SET search_path = pg_catalog, public, pg_temp;

-- ============================================================================
-- 2. REVISÃO DE `PUBLIC` E PRIVILÉGIOS DE BANCO / SCHEMA
--    - Remove privilégios implícitos de `PUBLIC` no banco atual e no schema
--      `public` (evita `TEMP`, `CREATE` e `USAGE` irrestritos).
--    - Concede apenas `CONNECT` no banco e `USAGE` no schema `public` para
--      `app_reservas` (sem `CREATE` e sem `TEMP`).
-- ============================================================================
DO $$
DECLARE
    v_db NAME := current_database();
BEGIN
    EXECUTE format('REVOKE ALL ON DATABASE %I FROM PUBLIC, app_reservas', v_db);
    EXECUTE format('GRANT CONNECT ON DATABASE %I TO app_reservas', v_db);
END
$$;

REVOKE ALL ON SCHEMA public FROM PUBLIC, app_reservas;
GRANT USAGE ON SCHEMA public TO app_reservas;

-- ============================================================================
-- 3. NEGAÇÃO DE ACESSO DIRETO A TABELAS E SEQUENCES (POLÍTICA DENY-BY-DEFAULT)
--    - Revoga tudo de `PUBLIC` e `app_reservas` em todas as relações e
--      sequences existentes no schema `public`.
--    - Configura `ALTER DEFAULT PRIVILEGES` para objetos futuros criados pelo
--      owner atual (`CURRENT_USER`), evitando exposição acidental via `PUBLIC`.
-- ============================================================================
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC, app_reservas;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC, app_reservas;

ALTER DEFAULT PRIVILEGES IN SCHEMA public
    REVOKE ALL ON TABLES FROM PUBLIC, app_reservas;

ALTER DEFAULT PRIVILEGES IN SCHEMA public
    REVOKE ALL ON SEQUENCES FROM PUBLIC, app_reservas;

ALTER DEFAULT PRIVILEGES IN SCHEMA public
    REVOKE ALL ON FUNCTIONS FROM PUBLIC, app_reservas;

-- ============================================================================
-- 4. CONCESSÃO MÍNIMA EM VIEWS E MATERIALIZED VIEWS (`SELECT` APENAS)
--    - Views operacionais (Issue #7): `v_agenda_dia`, `v_reservas_usuario`.
--    - Materialized views no schema `public` (Issue #9): concede apenas
--      `SELECT`. Como `app_reservas` NÃO é proprietária das materialized views,
--      qualquer `REFRESH MATERIALIZED VIEW` é bloqueado pelo SGBD (42501).
--    - As views permanecem com `security_invoker = false` (padrão) para que a
--      leitura das tabelas subjacentes ocorra sob os privilégios do owner.
-- ============================================================================
DO $$
DECLARE
    v_view_name TEXT;
    v_mv        RECORD;
BEGIN
    FOREACH v_view_name IN ARRAY ARRAY['v_agenda_dia', 'v_reservas_usuario']
    LOOP
        IF EXISTS (
            SELECT 1
            FROM pg_class c
            JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = 'public'
              AND c.relname = v_view_name
              AND c.relkind = 'v'
        ) THEN
            EXECUTE format('REVOKE ALL ON TABLE public.%I FROM PUBLIC, app_reservas', v_view_name);
            EXECUTE format('GRANT SELECT ON TABLE public.%I TO app_reservas', v_view_name);
        ELSE
            RAISE NOTICE 'View public.% ainda não existe neste banco; execute este script novamente após aplicá-la.', v_view_name;
        END IF;
    END LOOP;

    FOR v_mv IN
        SELECT c.relname, pg_get_userbyid(c.relowner) AS owner_name
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'public'
          AND c.relkind = 'm'
    LOOP
        IF v_mv.owner_name = 'app_reservas' THEN
            RAISE EXCEPTION
                'Configuração insegura: materialized view public.% pertence à role app_reservas (permitiria REFRESH).',
                v_mv.relname;
        END IF;

        EXECUTE format('REVOKE ALL ON TABLE public.%I FROM PUBLIC, app_reservas', v_mv.relname);
        EXECUTE format('GRANT SELECT ON TABLE public.%I TO app_reservas', v_mv.relname);
    END LOOP;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'public'
          AND c.relkind = 'm'
    ) THEN
        RAISE NOTICE 'Nenhuma materialized view encontrada em public (Issue #9); reexecute este script após criá-la.';
    END IF;
END
$$;

-- ============================================================================
-- 5. FUNÇÕES DA APLICAÇÃO (`SECURITY DEFINER` + `search_path` SEGURO) E
--    FUNÇÕES SUBJACENTES / ADMINISTRATIVAS (REVOGAÇÃO DE `PUBLIC`)
--
--    - Funções de aplicação autorizadas (`criar_reserva`, `cancelar_reserva`,
--      `taxa_ocupacao`):
--        * Alteradas para `SECURITY DEFINER` para operarem sobre tabelas e
--          sequences sem expô-las diretamente à role `app_reservas`.
--        * Configuradas com `SET search_path = pg_catalog, public, pg_temp`
--          para mitigar ataques de hijacking/shadowing de objetos.
--        * `REVOKE ALL ... FROM PUBLIC` + `GRANT EXECUTE ... TO app_reservas`.
--
--    - Demais funções/procedures próprias do schema `public` (não pertencentes
--      a extensões como `btree_gist`), incluindo triggers (`fn_auditar_reserva`,
--      `fn_validar_*`) e futuras rotinas administrativas de `REFRESH`:
--        * `REVOKE ALL ... FROM PUBLIC, app_reservas` (nenhum `EXECUTE` direto).
--        * Trigger functions recebem `SET search_path = pg_catalog, public, pg_temp`
--          mantendo `SECURITY INVOKER` (privilégio mínimo).
-- ============================================================================
DO $$
DECLARE
    v_proc          RECORD;
    v_fn_name       TEXT;
BEGIN
    FOR v_proc IN
        SELECT
            p.oid,
            p.proname,
            p.prokind,
            p.oid::regprocedure::TEXT AS signature
        FROM pg_proc p
        JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public'
          -- Ignora funções instaladas por extensões (ex.: btree_gist)
          AND NOT EXISTS (
              SELECT 1
              FROM pg_depend d
              WHERE d.classid = 'pg_proc'::regclass
                AND d.objid = p.oid
                AND d.deptype = 'e'
          )
    LOOP
        IF v_proc.proname IN ('criar_reserva', 'cancelar_reserva', 'taxa_ocupacao')
           AND v_proc.prokind = 'f' THEN
            EXECUTE format(
                'ALTER FUNCTION %s SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp',
                v_proc.signature
            );
            EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', v_proc.signature);
            EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO app_reservas', v_proc.signature);

        ELSIF v_proc.prokind = 'p' THEN
            EXECUTE format('REVOKE ALL ON PROCEDURE %s FROM PUBLIC, app_reservas', v_proc.signature);

        ELSIF v_proc.prokind IN ('f', 'w') THEN
            EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, app_reservas', v_proc.signature);
            IF v_proc.proname LIKE 'fn\_%' ESCAPE '\' THEN
                EXECUTE format(
                    'ALTER FUNCTION %s SET search_path = pg_catalog, public, pg_temp',
                    v_proc.signature
                );
            END IF;
        END IF;
    END LOOP;

    FOREACH v_fn_name IN ARRAY ARRAY['criar_reserva', 'cancelar_reserva', 'taxa_ocupacao']
    LOOP
        IF NOT EXISTS (
            SELECT 1
            FROM pg_proc p
            JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE n.nspname = 'public'
              AND p.proname = v_fn_name
              AND p.prokind = 'f'
        ) THEN
            RAISE NOTICE 'Função public.% ainda não existe neste banco; reexecute este script após aplicá-la.', v_fn_name;
        END IF;
    END LOOP;
END
$$;
