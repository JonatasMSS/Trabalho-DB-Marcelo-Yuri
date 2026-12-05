-- ============================================================================
-- Seed reproduzível do Sistema de Reserva de Salas e Laboratórios (Curupira)
-- Issue #8: Popular salas, alunos/usuários, recursos, sala_recurso e 10 mil+ reservas
--
-- Pré-requisitos:
--   1. Schema aplicado via `db/curupira_schema.sql`
--   2. (Recomendado) Trigger de auditoria via `db/log_reserva_trigger.sql`
--   3. (Opcional) Triggers de regras de negócio via `db/regras_negocio_reserva_triggers.sql`
--   4. (Opcional) Views operacionais via `db/views_reserva.sql`
--
-- Execução via Docker:
--   PowerShell:
--     Get-Content db/seed.sql -Raw | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db
--   Bash:
--     docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db/seed.sql
--
-- Boas práticas aplicadas:
--   - Execução atômica em transação (BEGIN ... COMMIT): ou tudo persiste válido,
--     ou nada é gravado em caso de erro.
--   - Reprodutibilidade com `setseed(0.2026)` e `TRUNCATE ... RESTART IDENTITY CASCADE`
--     (ambiente de desenvolvimento/testes/demonstração).
--   - Intervalos `TSTZRANGE` sempre finitos e semiabertos `'[)'` no fuso
--     `America/Sao_Paulo`, sem sobreposição de salas em reservas ativas/concluídas.
--   - Total compatibilidade com constraints declarativas (#2, #3), trigger de
--     auditoria (#4) e triggers de regras de negócio (#5: capacidade, elegibilidade,
--     duração máxima por tipo_sala e limite de 3 reservas ativas futuras por usuário).
--   - `ANALYZE` ao final para atualizar estatísticas do planejador de consultas.
-- ============================================================================

BEGIN;

-- Semente determinística para random() dentro desta sessão
SELECT setseed(0.2026);

-- Limpa dados anteriores e reinicia sequências para garantir IDs reproduzíveis
-- ATENÇÃO: usar apenas em ambiente de desenvolvimento, testes ou demonstração.
TRUNCATE TABLE
    log_reserva,
    reserva,
    sala_recurso,
    sala,
    recurso,
    tipo_sala,
    usuario
RESTART IDENTITY CASCADE;

-- Data de referência local (America/Sao_Paulo) compartilhada por todo o seed.
-- Ancorar a janela na data local garante que reservas históricas estejam sempre
-- no passado (CONCLUIDA/CANCELADA) e reservas de demonstração estejam sempre no
-- futuro (ATIVA), independentemente do dia em que o seed for executado.
CREATE TEMP TABLE _seed_cfg (
    data_base DATE NOT NULL
) ON COMMIT DROP;

INSERT INTO _seed_cfg (data_base)
VALUES ((clock_timestamp() AT TIME ZONE 'America/Sao_Paulo')::DATE);

-- ============================================================================
-- 1. TIPO_SALA (5 categorias com durações máximas distintas)
-- ============================================================================
INSERT INTO tipo_sala (nome, descricao, duracao_maxima_horas) VALUES
    ('Sala de Aula',               'Ambiente expositivo padrão para aulas teóricas e seminários.',        4),
    ('Laboratório de Informática', 'Laboratório equipado com estações de trabalho e rede cabeada.',       4),
    ('Laboratório Especializado',  'Laboratório técnico para aulas práticas de redes, robótica e física.',6),
    ('Sala de Reunião',            'Espaço compacto para reuniões de colegiado, TCC e grupos de estudo.', 2),
    ('Auditório',                  'Espaço amplo para palestras, defesas públicas e eventos acadêmicos.', 8);

-- ============================================================================
-- 2. SALA (24 salas em 5 blocos: 22 ativas + 2 inativas para soft-delete)
-- ============================================================================
INSERT INTO sala (codigo, nome, bloco, capacidade, tipo_sala_id, ativa) VALUES
    -- Salas de Aula (Bloco A e Bloco B)
    ('A-101',   'Sala de Aula A-101',             'Bloco A',        40, (SELECT id FROM tipo_sala WHERE nome = 'Sala de Aula'), TRUE),
    ('A-102',   'Sala de Aula A-102',             'Bloco A',        40, (SELECT id FROM tipo_sala WHERE nome = 'Sala de Aula'), TRUE),
    ('A-103',   'Sala de Aula A-103',             'Bloco A',        50, (SELECT id FROM tipo_sala WHERE nome = 'Sala de Aula'), TRUE),
    ('A-104',   'Sala de Aula A-104 (Reforma)',   'Bloco A',        35, (SELECT id FROM tipo_sala WHERE nome = 'Sala de Aula'), FALSE),
    ('B-101',   'Sala de Aula B-101',             'Bloco B',        30, (SELECT id FROM tipo_sala WHERE nome = 'Sala de Aula'), TRUE),
    ('B-102',   'Sala de Aula B-102',             'Bloco B',        45, (SELECT id FROM tipo_sala WHERE nome = 'Sala de Aula'), TRUE),
    ('B-103',   'Sala de Aula B-103',             'Bloco B',        50, (SELECT id FROM tipo_sala WHERE nome = 'Sala de Aula'), TRUE),
    ('B-104',   'Sala de Aula B-104',             'Bloco B',        60, (SELECT id FROM tipo_sala WHERE nome = 'Sala de Aula'), TRUE),

    -- Laboratórios de Informática (Bloco C)
    ('LAB-101', 'Laboratório de Banco de Dados',  'Bloco C',        30, (SELECT id FROM tipo_sala WHERE nome = 'Laboratório de Informática'), TRUE),
    ('LAB-102', 'Laboratório de Programação I',   'Bloco C',        35, (SELECT id FROM tipo_sala WHERE nome = 'Laboratório de Informática'), TRUE),
    ('LAB-103', 'Laboratório de Programação II',  'Bloco C',        40, (SELECT id FROM tipo_sala WHERE nome = 'Laboratório de Informática'), TRUE),
    ('LAB-104', 'Laboratório de Engenharia SW',   'Bloco C',        30, (SELECT id FROM tipo_sala WHERE nome = 'Laboratório de Informática'), TRUE),
    ('LAB-105', 'Laboratório de Ciência de Dados','Bloco C',        25, (SELECT id FROM tipo_sala WHERE nome = 'Laboratório de Informática'), TRUE),
    ('LAB-106', 'Laboratório C-106 (Manutenção)', 'Bloco C',        20, (SELECT id FROM tipo_sala WHERE nome = 'Laboratório de Informática'), FALSE),

    -- Laboratórios Especializados (Bloco C)
    ('ESP-201', 'Laboratório de Redes',           'Bloco C',        25, (SELECT id FROM tipo_sala WHERE nome = 'Laboratório Especializado'), TRUE),
    ('ESP-202', 'Laboratório de Robótica',        'Bloco C',        20, (SELECT id FROM tipo_sala WHERE nome = 'Laboratório Especializado'), TRUE),
    ('ESP-203', 'Laboratório de Eletrônica',      'Bloco C',        20, (SELECT id FROM tipo_sala WHERE nome = 'Laboratório Especializado'), TRUE),
    ('ESP-204', 'Laboratório de Sistemas Emb.',   'Bloco C',        30, (SELECT id FROM tipo_sala WHERE nome = 'Laboratório Especializado'), TRUE),

    -- Salas de Reunião (Bloco D)
    ('REU-301', 'Sala de Reunião Colegiado',      'Bloco D',        12, (SELECT id FROM tipo_sala WHERE nome = 'Sala de Reunião'), TRUE),
    ('REU-302', 'Sala de Reunião Pesquisa',       'Bloco D',         8, (SELECT id FROM tipo_sala WHERE nome = 'Sala de Reunião'), TRUE),
    ('REU-303', 'Sala de Reunião Extensão',       'Bloco D',        10, (SELECT id FROM tipo_sala WHERE nome = 'Sala de Reunião'), TRUE),
    ('REU-304', 'Sala de Videoconferência',       'Bloco D',        16, (SELECT id FROM tipo_sala WHERE nome = 'Sala de Reunião'), TRUE),

    -- Auditórios (Prédio Central)
    ('AUD-01',  'Auditório Central Curupira',     'Prédio Central', 180, (SELECT id FROM tipo_sala WHERE nome = 'Auditório'), TRUE),
    ('AUD-02',  'Auditório Anexo Norte',          'Prédio Central', 120, (SELECT id FROM tipo_sala WHERE nome = 'Auditório'), TRUE);

-- ============================================================================
-- 3. RECURSO (15 recursos em 6 categorias)
-- ============================================================================
INSERT INTO recurso (nome, categoria, descricao) VALUES
    ('Projetor Multimídia 4K',       'Audiovisual',    'Projetor fixo de alta luminosidade com entrada HDMI e USB-C.'),
    ('Tela de Projeção Retrátil',    'Audiovisual',    'Tela motorizada de 120 polegadas para projeção.'),
    ('Sistema de Som Ambiente',      'Audiovisual',    'Conjunto de caixas acústicas e mesa amplificadora.'),
    ('Microfone Sem Fio',            'Audiovisual',    'Par de microfones UHF com base receptora.'),
    ('Câmera de Videoconferência',   'Audiovisual',    'Câmera PTZ Full HD com captação omnidirecional de áudio.'),
    ('Quadro Interativo Digital',    'Audiovisual',    'Tela sensível ao toque de 75 polegadas com caneta digital.'),
    ('Computador Desktop',           'Informática',    'Estação de trabalho com Linux/Windows e ferramentas de aula.'),
    ('Monitor 24 Polegadas',         'Informática',    'Monitor IPS Full HD com ajuste ergonômico.'),
    ('Switch Gerenciável 24 Portas', 'Conectividade',  'Switch L2/L3 para práticas de redes e VLANs.'),
    ('Ponto de Rede Gigabit',        'Conectividade',  'Tomada RJ-45 cabeada em 1 Gbps.'),
    ('Wi-Fi Institucional 6',        'Conectividade',  'Ponto de acesso Wi-Fi 6 de alta densidade.'),
    ('Ar-Condicionado Split',        'Climatização',   'Unidade inverter de climatização ambiente.'),
    ('Quadro Branco Magnético',      'Mobiliário',     'Quadro branco panorâmico de 3 metros com apagador.'),
    ('Bancada de Eletrônica',        'Mobiliário',     'Bancada aterrada com fonte DC regulável e osciloscópio.'),
    ('Rampa e Assento Acessível',    'Acessibilidade', 'Infraestrutura física adaptada conforme NBR 9050.');

-- ============================================================================
-- 4. SALA_RECURSO (associação N:N coerente com cada categoria de sala)
-- ============================================================================

-- 4.1. Infraestrutura base em todas as salas (Climatização, Wi-Fi e Acessibilidade)
INSERT INTO sala_recurso (sala_id, recurso_id, quantidade, observacao)
SELECT
    s.id,
    r.id,
    CASE
        WHEN s.capacidade >= 120 THEN 4
        WHEN s.capacidade >= 45  THEN 2
        ELSE 1
    END,
    CASE
        WHEN s.ativa THEN 'Manutenção preventiva em dia'
        ELSE 'Sala temporariamente interditada para manutenção'
    END
FROM sala s
JOIN recurso r ON r.nome = 'Ar-Condicionado Split';

INSERT INTO sala_recurso (sala_id, recurso_id, quantidade, observacao)
SELECT
    s.id,
    r.id,
    CASE WHEN s.capacidade >= 100 THEN 2 ELSE 1 END,
    'Cobertura validada pela DTI'
FROM sala s
JOIN recurso r ON r.nome = 'Wi-Fi Institucional 6';

-- 4.2. Salas de Aula: Projetor, Tela Retrátil, Quadro Branco
INSERT INTO sala_recurso (sala_id, recurso_id, quantidade, observacao)
SELECT s.id, r.id, 1, 'Instalado no suporte central'
FROM sala s
JOIN tipo_sala ts ON ts.id = s.tipo_sala_id
JOIN recurso r    ON r.nome IN ('Projetor Multimídia 4K', 'Tela de Projeção Retrátil', 'Quadro Branco Magnético')
WHERE ts.nome = 'Sala de Aula';

-- 4.3. Laboratórios de Informática: Desktops, Monitores, Pontos de Rede, Projetor e Quadro
INSERT INTO sala_recurso (sala_id, recurso_id, quantidade, observacao)
SELECT
    s.id,
    r.id,
    CASE
        WHEN r.nome IN ('Computador Desktop', 'Monitor 24 Polegadas', 'Ponto de Rede Gigabit')
            THEN s.capacidade
        ELSE 1
    END,
    CASE
        WHEN r.nome = 'Computador Desktop' THEN 'Imagem padrão com PostgreSQL 16, Python 3 e VS Code'
        ELSE 'Equipamento padrão do laboratório'
    END
FROM sala s
JOIN tipo_sala ts ON ts.id = s.tipo_sala_id
JOIN recurso r    ON r.nome IN (
    'Computador Desktop',
    'Monitor 24 Polegadas',
    'Ponto de Rede Gigabit',
    'Projetor Multimídia 4K',
    'Quadro Branco Magnético'
)
WHERE ts.nome = 'Laboratório de Informática';

-- 4.4. Laboratórios Especializados: Bancadas, Switches, Pontos de Rede e Projetor
INSERT INTO sala_recurso (sala_id, recurso_id, quantidade, observacao)
SELECT
    s.id,
    r.id,
    CASE
        WHEN r.nome = 'Bancada de Eletrônica'         THEN GREATEST(4, s.capacidade / 2)
        WHEN r.nome = 'Ponto de Rede Gigabit'         THEN s.capacidade
        WHEN r.nome = 'Switch Gerenciável 24 Portas'  THEN CASE WHEN s.codigo = 'ESP-201' THEN 4 ELSE 1 END
        ELSE 1
    END,
    CASE
        WHEN s.codigo = 'ESP-201' AND r.nome = 'Switch Gerenciável 24 Portas'
            THEN 'Rack didático dedicado para práticas de roteamento'
        ELSE 'Uso supervisionado por técnico ou docente'
    END
FROM sala s
JOIN tipo_sala ts ON ts.id = s.tipo_sala_id
JOIN recurso r    ON r.nome IN (
    'Bancada de Eletrônica',
    'Switch Gerenciável 24 Portas',
    'Ponto de Rede Gigabit',
    'Projetor Multimídia 4K',
    'Quadro Branco Magnético'
)
WHERE ts.nome = 'Laboratório Especializado';

-- 4.5. Salas de Reunião: Câmera de Videoconferência, Quadro Interativo e Som
INSERT INTO sala_recurso (sala_id, recurso_id, quantidade, observacao)
SELECT s.id, r.id, 1, 'Pronto para reuniões híbridas'
FROM sala s
JOIN tipo_sala ts ON ts.id = s.tipo_sala_id
JOIN recurso r    ON r.nome IN (
    'Câmera de Videoconferência',
    'Quadro Interativo Digital',
    'Sistema de Som Ambiente'
)
WHERE ts.nome = 'Sala de Reunião';

-- 4.6. Auditórios: Audiovisual completo e Acessibilidade
INSERT INTO sala_recurso (sala_id, recurso_id, quantidade, observacao)
SELECT
    s.id,
    r.id,
    CASE
        WHEN r.nome = 'Microfone Sem Fio'         THEN 4
        WHEN r.nome = 'Rampa e Assento Acessível' THEN 6
        ELSE 1
    END,
    'Verificado antes de cada evento institucional'
FROM sala s
JOIN tipo_sala ts ON ts.id = s.tipo_sala_id
JOIN recurso r    ON r.nome IN (
    'Projetor Multimídia 4K',
    'Tela de Projeção Retrátil',
    'Sistema de Som Ambiente',
    'Microfone Sem Fio',
    'Câmera de Videoconferência',
    'Rampa e Assento Acessível'
)
WHERE ts.nome = 'Auditório';

-- ============================================================================
-- 5. USUARIO (150 usuários: 6 curados para demonstração + 144 gerados)
--    Distribuição: 110 ALUNO, 25 PROFESSOR, 10 TECNICO, 5 ADMIN
--    Status: 145 ativos + 5 inativos (soft delete)
-- ============================================================================

-- 5.1. Usuários curados (IDs 1..6) para roteiros de demonstração e testes
INSERT INTO usuario (idVinculo, nome, email, perfil, ativo, criado_em)
SELECT
    v.id_vinculo,
    v.nome,
    v.email,
    v.perfil::perfil_usuario_enum,
    v.ativo,
    ((SELECT data_base FROM _seed_cfg) - INTERVAL '400 days') AT TIME ZONE 'America/Sao_Paulo'
FROM (VALUES
    ('ALU2026001', 'Lucas Almeida',               'lucas.almeida@curupira.edu.br',        'ALUNO',     TRUE),
    ('ALU2026002', 'Mariana Costa',               'mariana.costa@curupira.edu.br',        'ALUNO',     TRUE),
    ('PROF202601', 'Prof. Carlos Eduardo Mendes', 'carlos.mendes@curupira.edu.br',        'PROFESSOR', TRUE),
    ('TEC2026001', 'Fernanda Ribeiro',            'fernanda.ribeiro@curupira.edu.br',     'TECNICO',   TRUE),
    ('ADM2026001', 'Administrador Curupira',      'admin@curupira.edu.br',                'ADMIN',     TRUE),
    ('ALU2026099', 'Rafael Souza (Egresso)',      'rafael.souza.inativo@curupira.edu.br', 'ALUNO',     FALSE)
) AS v(id_vinculo, nome, email, perfil, ativo);

-- 5.2. 144 usuários adicionais gerados com generate_series()
WITH
nomes AS (
    SELECT
        ARRAY[
            'Ana Clara', 'Bruno', 'Camila', 'Daniel', 'Eduarda', 'Felipe',
            'Gabriela', 'Henrique', 'Isabela', 'João Pedro', 'Larissa', 'Matheus',
            'Natália', 'Otávio', 'Patrícia', 'Rafael', 'Sofia', 'Thiago',
            'Vitória', 'Yuri', 'Beatriz', 'Caio', 'Diego', 'Helena'
        ] AS primeiros_disp,
        ARRAY[
            'ana.clara', 'bruno', 'camila', 'daniel', 'eduarda', 'felipe',
            'gabriela', 'henrique', 'isabela', 'joao.pedro', 'larissa', 'matheus',
            'natalia', 'otavio', 'patricia', 'rafael', 'sofia', 'thiago',
            'vitoria', 'yuri', 'beatriz', 'caio', 'diego', 'helena'
        ] AS primeiros_ascii,
        ARRAY[
            'Silva', 'Santos', 'Oliveira', 'Souza', 'Pereira', 'Costa',
            'Rodrigues', 'Almeida', 'Nascimento', 'Lima', 'Araújo', 'Fernandes',
            'Carvalho', 'Gomes', 'Martins', 'Rocha', 'Ribeiro', 'Alves'
        ] AS sobrenomes_disp,
        ARRAY[
            'silva', 'santos', 'oliveira', 'souza', 'pereira', 'costa',
            'rodrigues', 'almeida', 'nascimento', 'lima', 'araujo', 'fernandes',
            'carvalho', 'gomes', 'martins', 'rocha', 'ribeiro', 'alves'
        ] AS sobrenomes_ascii
),
base_usuarios AS (
    SELECT
        g AS seq,
        CASE
            WHEN g <= 107 THEN 'ALUNO'
            WHEN g <= 131 THEN 'PROFESSOR'
            WHEN g <= 140 THEN 'TECNICO'
            ELSE 'ADMIN'
        END::perfil_usuario_enum AS perfil,
        -- Deixa alguns perfis não-ALUNO com idVinculo NULL para validar a regra condicional
        CASE
            WHEN g <= 107 THEN 'ALU2026' || LPAD((g + 100)::TEXT, 4, '0')
            WHEN g <= 126 THEN 'PROF'    || LPAD((g - 106)::TEXT, 4, '0')
            WHEN g <= 131 THEN NULL
            WHEN g <= 138 THEN 'TEC'     || LPAD((g - 130)::TEXT, 4, '0')
            WHEN g <= 140 THEN NULL
            WHEN g <= 142 THEN 'ADM'     || LPAD((g - 139)::TEXT, 4, '0')
            ELSE NULL
        END AS id_vinculo,
        -- 4 usuários adicionais inativos (totalizando 5 inativos com o id=6)
        CASE
            WHEN g IN (105, 106, 107, 131) THEN FALSE
            ELSE TRUE
        END AS ativo,
        ((g - 1) % 24) + 1 AS idx_p,
        (((g - 1) / 6) % 18) + 1 AS idx_s
    FROM generate_series(1, 144) AS g
)
INSERT INTO usuario (idVinculo, nome, email, perfil, ativo, criado_em)
SELECT
    b.id_vinculo,
    n.primeiros_disp[b.idx_p] || ' ' || n.sobrenomes_disp[b.idx_s],
    n.primeiros_ascii[b.idx_p] || '.' || n.sobrenomes_ascii[b.idx_s] || '.' || LPAD(b.seq::TEXT, 3, '0') || '@curupira.edu.br',
    b.perfil,
    b.ativo,
    ((SELECT data_base FROM _seed_cfg) - ((380 - (b.seq % 90)) || ' days')::INTERVAL) AT TIME ZONE 'America/Sao_Paulo'
FROM base_usuarios b
CROSS JOIN nomes n
ORDER BY b.seq;

-- ============================================================================
-- 6. RESERVA (10.000+ reservas válidas com generate_series() e random())
--
-- Estratégia sem conflitos e 100% compatível com constraints e triggers:
--   - Lote A (~8.500): histórico de 12 meses (`CONCLUIDA`), construído em grade
--     de blocos horários disjuntos (08-12, 13-17, 17-21) sem sobreposição por sala.
--     Inclui durações de 1h, 2h, 3h e 4h respeitando `tipo_sala.duracao_maxima_horas`.
--     A sala `AUD-02` fica propositalmente vazia no mês anterior para testar
--     o caso-limite de mês sem ocupação na Issue #9.
--   - Lote B (1.800): histórico de 12 meses (`CANCELADA`), com `generate_series`
--     e `random()`, demonstrando cancelamentos que liberam horários.
--   - Lote C (12): reservas curadas de demonstração em `data_base + 1` e
--     `data_base + 2` para exercitar diretamente as 4 funcionalidades.
--   - Lote D (~220): reservas futuras (`ATIVA`) em `data_base + 3`..`data_base + 21`,
--     distribuídas em round-robin para garantir no máximo 2 ativas futuras por usuário
--     (abaixo do teto de 3 exigido pela trigger `trg_reserva_03_limite_ativas_futuras`).
--   - Lote E (55 UPDATEs): alterações de finalidade (25) e cancelamentos reais (30)
--     para popular eventos `ATUALIZACAO` e `CANCELAMENTO` em `log_reserva`.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Lote A: Reservas históricas CONCLUIDA (últimos 365 dias, seg-sáb)
-- ----------------------------------------------------------------------------
WITH
cfg AS (
    SELECT
        data_base,
        date_trunc('month', data_base - INTERVAL '1 month')::DATE AS mes_anterior
    FROM _seed_cfg
),
usuarios_pool AS (
    SELECT ARRAY_AGG(id ORDER BY id) AS ids, COUNT(*)::INT AS total
    FROM usuario
),
finalidades_por_tipo AS (
    SELECT * FROM (VALUES
        ('Sala de Aula', ARRAY[
            'Aula expositiva de Banco de Dados',
            'Aula de Estruturas de Dados',
            'Aula de Engenharia de Software',
            'Seminário de Arquitetura de Computadores',
            'Avaliação presencial da disciplina',
            'Monitoria aberta para graduandos'
        ]),
        ('Laboratório de Informática', ARRAY[
            'Prática de SQL e Tuning PostgreSQL',
            'Laboratório de Programação Orientada a Objetos',
            'Oficina de Desenvolvimento Web',
            'Prática de Ciência de Dados com Python',
            'Prova prática em ambiente controlado',
            'Maratona interna de programação'
        ]),
        ('Laboratório Especializado', ARRAY[
            'Prática de Configuração de Redes e VLANs',
            'Experimento de Robótica Móvel',
            'Montagem de Circuitos em Bancada',
            'Testes de Sistemas Embarcados',
            'Projeto integrador de hardware e software'
        ]),
        ('Sala de Reunião', ARRAY[
            'Reunião de orientação de TCC',
            'Reunião de colegiado de curso',
            'Alinhamento de projeto de iniciação científica',
            'Banca interna de avaliação de estágio',
            'Planejamento de atividades de extensão'
        ]),
        ('Auditório', ARRAY[
            'Palestra magna de abertura do semestre',
            'Defesa pública de Trabalho de Conclusão de Curso',
            'Semana Acadêmica de Computação',
            'Workshop institucional de banco de dados',
            'Cerimônia de premiação acadêmica'
        ])
    ) AS t(tipo_nome, opcoes)
),
dias AS (
    SELECT d::DATE AS dia
    FROM cfg,
         generate_series(cfg.data_base - 365, cfg.data_base - 1, INTERVAL '1 day') AS d
    WHERE EXTRACT(ISODOW FROM d) <= 6 -- Segunda a Sábado
),
-- 3 macro-blocos disjuntos de 4h por dia: [08-12), [13-17), [17-21)
macro_blocos AS (
    SELECT
        s.id                      AS sala_id,
        s.codigo                  AS sala_codigo,
        s.capacidade,
        ts.nome                   AS tipo_nome,
        ts.duracao_maxima_horas,
        d.dia,
        b.hora_bloco,
        -- Decide se o macro-bloco terá 1 reserva longa (3h ou 4h) ou 2 sub-slots de até 2h
        (ts.duracao_maxima_horas >= 4 AND random() < 0.18) AS bloco_longo,
        -- Probabilidade realista de ocupação variando por tipo de sala e época letiva
        (
            CASE ts.nome
                WHEN 'Laboratório de Informática' THEN 0.34
                WHEN 'Sala de Aula'               THEN 0.30
                WHEN 'Laboratório Especializado'  THEN 0.24
                WHEN 'Sala de Reunião'            THEN 0.22
                WHEN 'Auditório'                  THEN 0.14
                ELSE 0.20
            END
            *
            CASE
                WHEN EXTRACT(MONTH FROM d.dia) IN (1, 7, 12) THEN 0.65 -- período de recesso/férias
                ELSE 1.00
            END
        ) AS prob_ocupacao
    FROM sala s
    JOIN tipo_sala ts ON ts.id = s.tipo_sala_id
    CROSS JOIN dias d
    CROSS JOIN (VALUES (8), (13), (17)) AS b(hora_bloco)
    CROSS JOIN cfg
    WHERE
        -- Salas inativas só possuem histórico anterior aos últimos 60 dias
        (s.ativa OR d.dia < cfg.data_base - 60)
        -- Deixa AUD-02 sem reservas no mês anterior (caso-limite de mês vazio)
        AND NOT (s.codigo = 'AUD-02' AND date_trunc('month', d.dia)::DATE = cfg.mes_anterior)
    ORDER BY s.id, d.dia, b.hora_bloco
),
slots_candidatos AS (
    -- Sub-caso 1: reserva longa (3h ou 4h) ocupando o macro-bloco
    SELECT
        mb.sala_id,
        mb.capacidade,
        mb.tipo_nome,
        mb.dia,
        mb.hora_bloco AS hora_inicio,
        (CASE WHEN random() < 0.5 THEN 3 ELSE 4 END) AS duracao_horas,
        mb.prob_ocupacao
    FROM macro_blocos mb
    WHERE mb.bloco_longo

    UNION ALL

    -- Sub-caso 2: dois sub-slots independentes de 2h dentro do macro-bloco
    SELECT
        mb.sala_id,
        mb.capacidade,
        mb.tipo_nome,
        mb.dia,
        mb.hora_bloco + sub.offset_h AS hora_inicio,
        (CASE WHEN random() < 0.35 THEN 1 ELSE 2 END) AS duracao_horas,
        mb.prob_ocupacao
    FROM macro_blocos mb
    CROSS JOIN (VALUES (0), (2)) AS sub(offset_h)
    WHERE NOT mb.bloco_longo
),
slots_sorteados AS (
    SELECT
        sc.sala_id,
        sc.capacidade,
        sc.tipo_nome,
        ((sc.dia + make_time(sc.hora_inicio, 0, 0)) AT TIME ZONE 'America/Sao_Paulo') AS inicio_ts,
        sc.duracao_horas,
        (1 + floor(random() * up.total)::INT) AS idx_usuario,
        GREATEST(
            1,
            LEAST(sc.capacidade, CEIL(sc.capacidade * (0.25 + random() * 0.75))::INT)
        ) AS qtd_participantes,
        (1 + floor(random() * 14)::INT) AS dias_antecedencia,
        random() AS rnd_finalidade
    FROM slots_candidatos sc
    CROSS JOIN usuarios_pool up
    WHERE random() < sc.prob_ocupacao
)
INSERT INTO reserva (
    usuario_id,
    sala_id,
    periodo,
    qtd_participantes,
    finalidade,
    status,
    criado_em,
    atualizado_em
)
SELECT
    up.ids[ss.idx_usuario],
    ss.sala_id,
    tstzrange(ss.inicio_ts, ss.inicio_ts + make_interval(hours => ss.duracao_horas), '[)'),
    ss.qtd_participantes,
    ft.opcoes[1 + floor(ss.rnd_finalidade * array_length(ft.opcoes, 1))::INT],
    'CONCLUIDA'::status_reserva_enum,
    ss.inicio_ts - make_interval(days => ss.dias_antecedencia),
    ss.inicio_ts + make_interval(hours => ss.duracao_horas)
FROM slots_sorteados ss
CROSS JOIN usuarios_pool up
JOIN finalidades_por_tipo ft ON ft.tipo_nome = ss.tipo_nome
ORDER BY ss.inicio_ts, ss.sala_id;

-- ----------------------------------------------------------------------------
-- Lote B: 1.800 reservas históricas CANCELADA (com generate_series + random)
-- ----------------------------------------------------------------------------
WITH
cfg AS (
    SELECT
        data_base,
        date_trunc('month', data_base - INTERVAL '1 month')::DATE AS mes_anterior
    FROM _seed_cfg
),
usuarios_pool AS (
    SELECT ARRAY_AGG(id ORDER BY id) AS ids, COUNT(*)::INT AS total
    FROM usuario
),
salas_pool AS (
    SELECT
        ROW_NUMBER() OVER (ORDER BY s.id) AS rn,
        s.id                              AS sala_id,
        s.codigo,
        s.capacidade,
        s.ativa,
        ts.duracao_maxima_horas
    FROM sala s
    JOIN tipo_sala ts ON ts.id = s.tipo_sala_id
),
salas_qtd AS (
    SELECT COUNT(*)::INT AS total FROM salas_pool
),
motivos_cancelamento AS (
    SELECT ARRAY[
        'Aula prática remarcada pelo docente',
        'Reunião de grupo transferida para formato online',
        'Atividade de monitoria adiada',
        'Palestra reagendada por conflito de agenda',
        'Reserva duplicada cancelada pelo solicitante',
        'Treinamento de equipe adiado para o próximo mês'
    ] AS opcoes
),
geradas AS (
    SELECT
        g AS seq,
        (1 + floor(random() * sq.total)::INT)           AS sala_rn,
        (1 + floor(random() * up.total)::INT)           AS idx_usuario,
        (1 + floor(random() * 364)::INT)                AS dias_atras,
        (ARRAY[8, 10, 13, 15, 17, 19])[1 + floor(random() * 6)::INT] AS hora_inicio,
        (CASE WHEN random() < 0.4 THEN 1 ELSE 2 END)    AS duracao_horas,
        random()                                        AS rnd_part,
        random()                                        AS rnd_fin,
        (2 + floor(random() * 12)::INT)                 AS dias_antecedencia
    FROM generate_series(1, 1800) AS g
    CROSS JOIN salas_qtd sq
    CROSS JOIN usuarios_pool up
),
resolvidas AS (
    SELECT
        up.ids[g.idx_usuario] AS usuario_id,
        sp.sala_id,
        -- Garante que salas inativas tenham datas anteriores a 60 dias e AUD-02 mantenha mês anterior vazio
        CASE
            WHEN NOT sp.ativa AND g.dias_atras <= 60 THEN cfg.data_base - (61 + (g.seq % 280))
            WHEN sp.codigo = 'AUD-02'
                 AND date_trunc('month', cfg.data_base - g.dias_atras)::DATE = cfg.mes_anterior
                 THEN cfg.data_base - (65 + (g.seq % 250))
            ELSE cfg.data_base - g.dias_atras
        END AS dia,
        g.hora_inicio,
        LEAST(g.duracao_horas, sp.duracao_maxima_horas) AS duracao_horas,
        GREATEST(1, LEAST(sp.capacidade, CEIL(sp.capacidade * (0.20 + g.rnd_part * 0.70))::INT)) AS qtd_participantes,
        mc.opcoes[1 + floor(g.rnd_fin * array_length(mc.opcoes, 1))::INT] AS finalidade,
        g.dias_antecedencia
    FROM geradas g
    JOIN salas_pool sp ON sp.rn = g.sala_rn
    CROSS JOIN usuarios_pool up
    CROSS JOIN motivos_cancelamento mc
    CROSS JOIN cfg
),
com_horarios AS (
    SELECT
        r.*,
        ((r.dia + make_time(r.hora_inicio, 0, 0)) AT TIME ZONE 'America/Sao_Paulo') AS inicio_ts
    FROM resolvidas r
)
INSERT INTO reserva (
    usuario_id,
    sala_id,
    periodo,
    qtd_participantes,
    finalidade,
    status,
    criado_em,
    atualizado_em
)
SELECT
    ch.usuario_id,
    ch.sala_id,
    tstzrange(ch.inicio_ts, ch.inicio_ts + make_interval(hours => ch.duracao_horas), '[)'),
    ch.qtd_participantes,
    ch.finalidade,
    'CANCELADA'::status_reserva_enum,
    ch.inicio_ts - make_interval(days => ch.dias_antecedencia),
    ch.inicio_ts - INTERVAL '3 hours'
FROM com_horarios ch
ORDER BY ch.inicio_ts, ch.sala_id, ch.usuario_id;

-- ----------------------------------------------------------------------------
-- Lote C: 12 reservas curadas de demonstração (data_base + 1 e data_base + 2)
--
-- Cenários prontos para demonstrar as 4 funcionalidades e regras de negócio:
--   - `LAB-101` amanhã (`data_base + 1`):
--       08:00-10:00 ATIVA (Prof. Carlos)
--       10:00-12:00 ATIVA (Lucas Almeida)
--       14:00-16:00 LIVRE  -> pronto para testar `criar_reserva` com sucesso!
--       16:00-18:00 ATIVA (Mariana Costa)
--       19:00-21:00 ATIVA -> será cancelada no Lote E para validar `v_agenda_dia` e `log_reserva`!
--   - Usuário `lucas.almeida@curupira.edu.br` (id=1): 2 ativas futuras
--       (pode criar mais 1 antes de atingir o limite de 3; tem reserva pronta para cancelar).
--   - Usuário `carlos.mendes@curupira.edu.br` (id=3): 3 ativas futuras
--       (no teto da regra de limite — tentar criar uma 4ª demonstra o bloqueio da trigger).
-- ----------------------------------------------------------------------------
CREATE TEMP TABLE _demo_cancelar (
    reserva_id INT NOT NULL
) ON COMMIT DROP;

WITH
cfg AS (SELECT data_base FROM _seed_cfg),
itens_demo (email_usuario, codigo_sala, offset_dias, hora_ini, duracao_h, qtd_part, finalidade, cancelar_depois) AS (
    VALUES
        -- Amanhã (data_base + 1): grade completa de demonstração
        ('carlos.mendes@curupira.edu.br',    'LAB-101', 1,  8, 2, 28, 'Aula prática de Banco de Dados II',            FALSE),
        ('lucas.almeida@curupira.edu.br',    'LAB-101', 1, 10, 2, 12, 'Monitoria de SQL e Modelagem Relacional',      FALSE),
        ('mariana.costa@curupira.edu.br',    'LAB-101', 1, 16, 2, 20, 'Oficina de PostgreSQL, GiST e Índices',        FALSE),
        ('fernanda.ribeiro@curupira.edu.br', 'LAB-101', 1, 19, 2, 15, 'Treinamento técnico (cancelado em demonstração)', TRUE),
        ('carlos.mendes@curupira.edu.br',    'A-101',   1, 14, 2, 35, 'Aula de Engenharia de Software',               FALSE),
        ('lucas.almeida@curupira.edu.br',    'A-101',   1, 16, 2, 18, 'Grupo de estudos para apresentação final',     FALSE),
        ('admin@curupira.edu.br',            'REU-301', 1,  9, 2,  8, 'Reunião de alinhamento do colegiado',          FALSE),
        ('mariana.costa@curupira.edu.br',    'REU-302', 1, 14, 1,  6, 'Revisão do trabalho de banco de dados',        FALSE),

        -- Depois de amanhã (data_base + 2)
        ('carlos.mendes@curupira.edu.br',    'AUD-01',  2,  8, 4, 150,'Seminário de Projetos de Banco de Dados',      FALSE),
        ('fernanda.ribeiro@curupira.edu.br', 'ESP-201', 2, 14, 3, 20, 'Manutenção assistida de switches do rack',     FALSE),
        ('admin@curupira.edu.br',            'B-101',   2, 10, 2, 24, 'Apresentação do sistema Curupira',             FALSE),
        ('fernanda.ribeiro@curupira.edu.br', 'LAB-102', 2, 16, 2, 22, 'Atualização de imagens das estações',          FALSE)
),
inseridas AS (
    INSERT INTO reserva (
        usuario_id,
        sala_id,
        periodo,
        qtd_participantes,
        finalidade,
        status,
        criado_em,
        atualizado_em
    )
    SELECT
        u.id,
        s.id,
        tstzrange(
            ((cfg.data_base + d.offset_dias) + make_time(d.hora_ini, 0, 0)) AT TIME ZONE 'America/Sao_Paulo',
            (((cfg.data_base + d.offset_dias) + make_time(d.hora_ini, 0, 0)) AT TIME ZONE 'America/Sao_Paulo')
                + make_interval(hours => d.duracao_h),
            '[)'
        ),
        d.qtd_part,
        d.finalidade,
        'ATIVA'::status_reserva_enum,
        clock_timestamp() - INTERVAL '1 day',
        clock_timestamp() - INTERVAL '1 day'
    FROM itens_demo d
    JOIN usuario u ON u.email = d.email_usuario
    JOIN sala s    ON s.codigo = d.codigo_sala
    CROSS JOIN cfg
    ORDER BY d.offset_dias, d.hora_ini, s.codigo
    RETURNING id, finalidade
)
INSERT INTO _demo_cancelar (reserva_id)
SELECT id
FROM inseridas
WHERE finalidade LIKE '%cancelado em demonstração%';

-- ----------------------------------------------------------------------------
-- Lote D: ~220 reservas futuras ATIVA (data_base + 3 .. data_base + 21)
-- Usa apenas salas ativas e usuários ativos com id > 6, distribuídos em
-- round-robin para garantir no máximo 2 ativas futuras por usuário.
-- ----------------------------------------------------------------------------
CREATE TEMP TABLE _futuras_lote_d (
    reserva_id INT NOT NULL,
    ordem      INT NOT NULL
) ON COMMIT DROP;

WITH
cfg AS (SELECT data_base FROM _seed_cfg),
usuarios_ativos AS (
    SELECT
        ROW_NUMBER() OVER (ORDER BY id) AS u_rn,
        id                              AS usuario_id
    FROM usuario
    WHERE ativo = TRUE
      AND id > 6
),
usuarios_qtd AS (
    SELECT COUNT(*)::INT AS total FROM usuarios_ativos
),
dias_futuros AS (
    SELECT d::DATE AS dia
    FROM cfg,
         generate_series(cfg.data_base + 3, cfg.data_base + 21, INTERVAL '1 day') AS d
    WHERE EXTRACT(ISODOW FROM d) <= 6
),
grade_futura AS (
    SELECT
        s.id                      AS sala_id,
        s.capacidade,
        ts.nome                   AS tipo_nome,
        ts.duracao_maxima_horas,
        df.dia,
        h.hora_ini,
        (CASE WHEN random() < 0.35 THEN 1 ELSE 2 END) AS duracao_h,
        random()                  AS ord_rnd,
        random()                  AS part_rnd
    FROM sala s
    JOIN tipo_sala ts ON ts.id = s.tipo_sala_id
    CROSS JOIN dias_futuros df
    CROSS JOIN (VALUES (8), (10), (14), (16), (19)) AS h(hora_ini)
    WHERE s.ativa = TRUE
    ORDER BY s.id, df.dia, h.hora_ini
),
selecionadas AS (
    SELECT
        gf.*,
        ROW_NUMBER() OVER (ORDER BY gf.ord_rnd, gf.sala_id, gf.dia, gf.hora_ini) AS slot_rn
    FROM grade_futura gf
),
limitadas AS (
    -- Limita a 220 slots (< 2 * total de usuários ativos > 6), garantindo <= 2 por usuário
    SELECT
        sel.sala_id,
        sel.capacidade,
        sel.tipo_nome,
        ((sel.dia + make_time(sel.hora_ini, 0, 0)) AT TIME ZONE 'America/Sao_Paulo') AS inicio_ts,
        LEAST(sel.duracao_h, sel.duracao_maxima_horas) AS duracao_h,
        GREATEST(1, LEAST(sel.capacidade, CEIL(sel.capacidade * (0.25 + sel.part_rnd * 0.70))::INT)) AS qtd_participantes,
        ((sel.slot_rn - 1) % uq.total) + 1 AS u_rn,
        sel.slot_rn
    FROM selecionadas sel
    CROSS JOIN usuarios_qtd uq
    WHERE sel.slot_rn <= LEAST(220, uq.total * 2)
),
inseridas_d AS (
    INSERT INTO reserva (
        usuario_id,
        sala_id,
        periodo,
        qtd_participantes,
        finalidade,
        status,
        criado_em,
        atualizado_em
    )
    SELECT
        ua.usuario_id,
        lim.sala_id,
        tstzrange(lim.inicio_ts, lim.inicio_ts + make_interval(hours => lim.duracao_h), '[)'),
        lim.qtd_participantes,
        CASE lim.tipo_nome
            WHEN 'Sala de Aula'               THEN 'Aula programada do calendário acadêmico'
            WHEN 'Laboratório de Informática' THEN 'Prática orientada em laboratório'
            WHEN 'Laboratório Especializado'  THEN 'Atividade experimental supervisionada'
            WHEN 'Sala de Reunião'            THEN 'Reunião acadêmica agendada'
            ELSE 'Evento institucional programado'
        END,
        'ATIVA'::status_reserva_enum,
        clock_timestamp() - INTERVAL '2 hours',
        clock_timestamp() - INTERVAL '2 hours'
    FROM limitadas lim
    JOIN usuarios_ativos ua ON ua.u_rn = lim.u_rn
    ORDER BY lim.slot_rn
    RETURNING id
)
INSERT INTO _futuras_lote_d (reserva_id, ordem)
SELECT id, ROW_NUMBER() OVER (ORDER BY id)
FROM inseridas_d;

-- ----------------------------------------------------------------------------
-- Lote E: Operações reais de UPDATE (edição e cancelamento) para exercitar
--         `trg_auditar_reserva` e popular eventos `ATUALIZACAO` e `CANCELAMENTO`
--         na tabela `log_reserva`.
-- ----------------------------------------------------------------------------

-- E.1. 25 atualizações comuns de finalidade (gera evento 'ATUALIZACAO' em log_reserva)
UPDATE reserva r
SET
    finalidade    = r.finalidade || ' (confirmada)',
    atualizado_em = clock_timestamp()
FROM _futuras_lote_d f
WHERE r.id = f.reserva_id
  AND f.ordem BETWEEN 1 AND 25;

-- E.2. 30 cancelamentos reais (1 do Lote C + 29 do Lote D -> gera evento 'CANCELAMENTO')
UPDATE reserva
SET
    status        = 'CANCELADA'::status_reserva_enum,
    atualizado_em = clock_timestamp()
WHERE id IN (
    SELECT reserva_id FROM _demo_cancelar
    UNION ALL
    SELECT reserva_id FROM _futuras_lote_d WHERE ordem BETWEEN 26 AND 54
);

COMMIT;

-- Atualiza as estatísticas do planejador após a carga em lote (essencial para EXPLAIN ANALYZE)
ANALYZE usuario, tipo_sala, sala, recurso, sala_recurso, reserva, log_reserva;
