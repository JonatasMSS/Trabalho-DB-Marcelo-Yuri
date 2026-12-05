-- ============================================================================
-- Views de consulta operacional (Issue #7):
--   1. v_agenda_dia       -> agenda diária de ocupação por sala
--   2. v_reservas_usuario -> histórico e listagem de reservas por usuário
--
-- Pré-requisito: schema criado via `db/curupira_schema.sql`.
-- Convenção de fuso: `reserva.periodo` é armazenado em TSTZRANGE (UTC
-- internamente); `data_local` converte o início para `America/Sao_Paulo` para
-- filtrar corretamente o dia local sem deslocamento por virada de dia em UTC.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. v_agenda_dia
-- Exibe as reservas que efetivamente ocupam (ou ocuparam) a agenda de uma sala
-- em um determinado dia.
--
-- Decisões:
--   - WHERE r.status <> 'CANCELADA': reservas canceladas liberam o horário e
--     não devem aparecer na grade da sala; reservas 'ATIVA' e 'CONCLUIDA'
--     permanecem consultáveis (e filtráveis por `status` na consulta).
--   - Não expõe dados pessoais do solicitante (`email`, `idVinculo`, `perfil`)
--     para manter privacidade na visualização da agenda da sala.
--   - Expõe `data_local`, `inicio`, `fim` e `periodo` para suportar filtro por
--     dia local (`data_local = DATE '...'`) ou por sobreposição de intervalo
--     com fuso (`periodo && tstzrange(...)`).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE VIEW v_agenda_dia AS
SELECT
    r.id                                                      AS reserva_id,
    s.id                                                      AS sala_id,
    s.codigo                                                  AS sala_codigo,
    s.nome                                                    AS sala_nome,
    s.bloco,
    s.capacidade,
    ts.nome                                                   AS tipo_sala,
    u.id                                                      AS usuario_id,
    u.nome                                                    AS usuario_nome,
    (lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE AS data_local,
    lower(r.periodo)                                          AS inicio,
    upper(r.periodo)                                          AS fim,
    r.periodo,
    r.qtd_participantes,
    r.finalidade,
    r.status
FROM reserva r
JOIN sala s       ON s.id = r.sala_id
JOIN tipo_sala ts ON ts.id = s.tipo_sala_id
JOIN usuario u    ON u.id = r.usuario_id
WHERE r.status <> 'CANCELADA';


-- ----------------------------------------------------------------------------
-- 2. v_reservas_usuario
-- Lista todas as reservas de um usuário, incluindo os dados de identificação
-- do solicitante, detalhes da sala e timestamps de auditoria do ciclo de vida.
--
-- Decisões:
--   - Sem filtro de `status` no WHERE: retorna 'ATIVA', 'CANCELADA' e
--     'CONCLUIDA' para permitir consultar o histórico completo e filtrar por
--     `status`, `usuario_id`, `usuario_email`, `id_vinculo`, `sala_id` ou data.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE VIEW v_reservas_usuario AS
SELECT
    r.id                                                      AS reserva_id,
    u.id                                                      AS usuario_id,
    u.idVinculo                                               AS id_vinculo,
    u.nome                                                    AS usuario_nome,
    u.email                                                   AS usuario_email,
    u.perfil                                                  AS usuario_perfil,
    s.id                                                      AS sala_id,
    s.codigo                                                  AS sala_codigo,
    s.nome                                                    AS sala_nome,
    s.bloco,
    ts.nome                                                   AS tipo_sala,
    (lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE AS data_local,
    lower(r.periodo)                                          AS inicio,
    upper(r.periodo)                                          AS fim,
    r.periodo,
    r.qtd_participantes,
    r.finalidade,
    r.status,
    r.criado_em,
    r.atualizado_em
FROM reserva r
JOIN usuario u    ON u.id = r.usuario_id
JOIN sala s       ON s.id = r.sala_id
JOIN tipo_sala ts ON ts.id = s.tipo_sala_id;
