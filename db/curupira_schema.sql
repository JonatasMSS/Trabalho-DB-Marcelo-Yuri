
CREATE EXTENSION IF NOT EXISTS btree_gist;

CREATE TYPE perfil_usuario_enum AS ENUM ('ALUNO', 'PROFESSOR', 'TECNICO', 'ADMIN');
CREATE TYPE status_reserva_enum AS ENUM ('ATIVA', 'CANCELADA', 'CONCLUIDA');
CREATE TYPE operacao_log_enum   AS ENUM ('INSERT', 'UPDATE', 'DELETE');

-- Criação da constrapara verificar o email

CREATE DOMAIN email_institucional AS VARCHAR(150)
    CHECK (VALUE ~* '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$');

CREATE TABLE usuario (
    id              SERIAL PRIMARY KEY,
    idVinculo       VARCHAR(20) UNIQUE,
    nome            VARCHAR(120) NOT NULL,
    email           email_institucional NOT NULL UNIQUE,
    perfil          perfil_usuario_enum NOT NULL DEFAULT 'ALUNO',
    ativo           BOOLEAN NOT NULL DEFAULT TRUE,
    criado_em       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    
    -- Verifica se usuário tem noma maior que 3 caracteres
    CONSTRAINT ck_usuario_nome_nao_vazio 
        CHECK (LENGTH(TRIM(nome)) >= 3),
    
    -- Verifica se cada aluno com perfil tem idVinculo não nulo
    CONSTRAINT ck_usuario_matricula_por_perfil CHECK (
        (perfil = 'ALUNO' AND idVinculo IS NOT NULL AND LENGTH(TRIM(idVinculo)) > 0)
        OR
        (perfil <> 'ALUNO')
    )
);

CREATE TABLE tipo_sala (
    id                      SERIAL PRIMARY KEY,
    nome                    VARCHAR(60) NOT NULL UNIQUE,
    descricao               TEXT,
    duracao_maxima_horas    INT NOT NULL DEFAULT 4,
    
    CONSTRAINT ck_tipo_sala_duracao CHECK (duracao_maxima_horas BETWEEN 1 AND 12)
);

CREATE TABLE sala (
    id              SERIAL PRIMARY KEY,
    codigo          VARCHAR(20) NOT NULL UNIQUE,
    nome            VARCHAR(100) NOT NULL,
    bloco           VARCHAR(50) NOT NULL,
    capacidade      INT NOT NULL,
    tipo_sala_id    INT NOT NULL,
    ativa           BOOLEAN NOT NULL DEFAULT TRUE,
    
    CONSTRAINT ck_sala_capacidade CHECK (capacidade > 0 AND capacidade <= 500),
    
    CONSTRAINT fk_sala_tipo_sala 
        FOREIGN KEY (tipo_sala_id) REFERENCES tipo_sala(id) 
        ON DELETE RESTRICT ON UPDATE CASCADE
);

CREATE TABLE recurso (
    id              SERIAL PRIMARY KEY,
    nome            VARCHAR(80) NOT NULL UNIQUE,
    categoria       VARCHAR(50) NOT NULL,
    descricao       TEXT
);

CREATE TABLE sala_recurso (
    sala_id         INT NOT NULL,
    recurso_id      INT NOT NULL,
    quantidade      INT NOT NULL DEFAULT 1,
    observacao      VARCHAR(200),
    
    PRIMARY KEY (sala_id, recurso_id),
    
    CONSTRAINT ck_sala_recurso_qtd CHECK (quantidade > 0),
    
    CONSTRAINT fk_sr_sala 
        FOREIGN KEY (sala_id) REFERENCES sala(id) 
        ON DELETE CASCADE ON UPDATE CASCADE,
        
    CONSTRAINT fk_sr_recurso 
        FOREIGN KEY (recurso_id) REFERENCES recurso(id) 
        ON DELETE RESTRICT ON UPDATE CASCADE
);

CREATE TABLE reserva (
    id                  SERIAL PRIMARY KEY,
    usuario_id          INT NOT NULL,
    sala_id             INT NOT NULL,
    periodo             TSTZRANGE NOT NULL,
    qtd_participantes   INT NOT NULL,
    finalidade          VARCHAR(200) NOT NULL,
    status              status_reserva_enum NOT NULL DEFAULT 'ATIVA',
    criado_em           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    atualizado_em       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    
    CONSTRAINT ck_reserva_periodo_valido 
    CHECK (
        --Intevalo não vazio
        NOT isempty(periodo)
        -- Com um limite inferior e superior
        AND NOT lower_inf(periodo)
        AND NOT upper_inf(periodo)

        -- data inicial e final finitas
        AND isfinite(lower(periodo))
        AND isfinite(upper(periodo))
        AND lower_inc(periodo)
        AND NOT upper_inc(periodo)

        -- Horario inicial deve ser menor que horario final
        AND lower(periodo) < upper(periodo)
    ),

        
    CONSTRAINT ck_reserva_participantes 
        CHECK (qtd_participantes > 0),
        
    CONSTRAINT fk_reserva_usuario 
        FOREIGN KEY (usuario_id) REFERENCES usuario(id) 
        ON DELETE RESTRICT ON UPDATE CASCADE,
        
    CONSTRAINT fk_reserva_sala 
        FOREIGN KEY (sala_id) REFERENCES sala(id) 
        ON DELETE RESTRICT ON UPDATE CASCADE,
        
    CONSTRAINT ex_reserva_sem_conflito 
        EXCLUDE USING gist (
            sala_id WITH =,
            periodo WITH &&
        ) WHERE (status = 'ATIVA')
);

CREATE TABLE log_reserva (
    id                  BIGSERIAL PRIMARY KEY,
    reserva_id          INT NOT NULL,
    operacao            operacao_log_enum NOT NULL,
    status_anterior     status_reserva_enum,
    status_novo         status_reserva_enum,
    dados_snapshot      JSONB,
    usuario_banco       NAME NOT NULL DEFAULT CURRENT_USER,
    data_hora           TIMESTAMPTZ NOT NULL DEFAULT NOW()
);