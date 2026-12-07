-- =====================================================================
-- Trilha - Gestão de tarefas de projetos
-- Script de criação do banco de dados (PostgreSQL 13+)
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. USUÁRIOS (cadastro e autenticação)
-- ---------------------------------------------------------------------
CREATE TABLE usuarios (
    id             BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    nome           VARCHAR(120)  NOT NULL,
    email          VARCHAR(255)  NOT NULL,
    senha_hash     VARCHAR(255)  NOT NULL,  -- nunca guardar a senha em texto puro (use bcrypt/argon2 na aplicação)
    ativo          BOOLEAN       NOT NULL DEFAULT TRUE,
    criado_em      TIMESTAMPTZ   NOT NULL DEFAULT now(),
    atualizado_em  TIMESTAMPTZ   NOT NULL DEFAULT now(),

    CONSTRAINT ck_usuarios_nome  CHECK (length(trim(nome)) > 0),
    CONSTRAINT ck_usuarios_email CHECK (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$')
);

-- RN01: e-mail único, sem diferenciar maiúsculas de minúsculas
CREATE UNIQUE INDEX ux_usuarios_email ON usuarios (lower(email));

-- ---------------------------------------------------------------------
-- 2. PROJETOS
-- ---------------------------------------------------------------------
CREATE TABLE projetos (
    id             BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    nome           VARCHAR(150)  NOT NULL,
    prazo_final    DATE          NOT NULL,                  -- RN04
    criador_id     BIGINT        NOT NULL,
    criado_em      TIMESTAMPTZ   NOT NULL DEFAULT now(),
    atualizado_em  TIMESTAMPTZ   NOT NULL DEFAULT now(),

    CONSTRAINT ck_projetos_nome CHECK (length(trim(nome)) > 0),
    -- Não permite excluir um usuário que criou projetos
    CONSTRAINT fk_projetos_criador FOREIGN KEY (criador_id)
        REFERENCES usuarios (id) ON DELETE RESTRICT
);

CREATE INDEX ix_projetos_criador ON projetos (criador_id);

-- ---------------------------------------------------------------------
-- 3. MEMBROS DO PROJETO (relação muitos-para-muitos)
-- ---------------------------------------------------------------------
CREATE TABLE projeto_membros (
    projeto_id  BIGINT       NOT NULL,
    usuario_id  BIGINT       NOT NULL,
    entrou_em   TIMESTAMPTZ  NOT NULL DEFAULT now(),

    CONSTRAINT pk_projeto_membros PRIMARY KEY (projeto_id, usuario_id),
    CONSTRAINT fk_membros_projeto FOREIGN KEY (projeto_id)
        REFERENCES projetos (id) ON DELETE CASCADE,
    CONSTRAINT fk_membros_usuario FOREIGN KEY (usuario_id)
        REFERENCES usuarios (id) ON DELETE CASCADE
);

-- Listar "meus projetos" rapidamente
CREATE INDEX ix_membros_usuario ON projeto_membros (usuario_id);

-- ---------------------------------------------------------------------
-- 4. TAREFAS (quadro Kanban e calendário)
-- ---------------------------------------------------------------------
CREATE TYPE status_tarefa AS ENUM ('a_fazer', 'em_andamento', 'concluido');

CREATE TABLE tarefas (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    projeto_id      BIGINT         NOT NULL,
    responsavel_id  BIGINT         NOT NULL,
    titulo          VARCHAR(200)   NOT NULL,
    descricao       TEXT,
    prazo           DATE           NOT NULL,                -- RN04
    status          status_tarefa  NOT NULL DEFAULT 'a_fazer',
    concluida_em    TIMESTAMPTZ,
    criado_em       TIMESTAMPTZ    NOT NULL DEFAULT now(),
    atualizado_em   TIMESTAMPTZ    NOT NULL DEFAULT now(),

    CONSTRAINT ck_tarefas_titulo CHECK (length(trim(titulo)) > 0),

    -- RN07: ao excluir o projeto, as tarefas são excluídas junto
    CONSTRAINT fk_tarefas_projeto FOREIGN KEY (projeto_id)
        REFERENCES projetos (id) ON DELETE CASCADE,

    -- RN05/RF08: o responsável precisa ser MEMBRO do mesmo projeto
    CONSTRAINT fk_tarefas_responsavel_membro FOREIGN KEY (projeto_id, responsavel_id)
        REFERENCES projeto_membros (projeto_id, usuario_id)
);

-- Colunas do Kanban
CREATE INDEX ix_tarefas_projeto_status ON tarefas (projeto_id, status);
-- Calendário e detecção de atrasos
CREATE INDEX ix_tarefas_prazo ON tarefas (prazo);
-- "Minhas tarefas"
CREATE INDEX ix_tarefas_responsavel ON tarefas (responsavel_id);

-- =====================================================================
-- AUTOMAÇÕES (gatilhos)
-- =====================================================================

-- Atualiza "atualizado_em" a cada alteração
CREATE FUNCTION fn_atualizado_em() RETURNS trigger AS $$
BEGIN
    NEW.atualizado_em := now();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER tg_usuarios_atualizado  BEFORE UPDATE ON usuarios
    FOR EACH ROW EXECUTE FUNCTION fn_atualizado_em();
CREATE TRIGGER tg_projetos_atualizado  BEFORE UPDATE ON projetos
    FOR EACH ROW EXECUTE FUNCTION fn_atualizado_em();
CREATE TRIGGER tg_tarefas_atualizado   BEFORE UPDATE ON tarefas
    FOR EACH ROW EXECUTE FUNCTION fn_atualizado_em();

-- RN03: o criador do projeto vira membro automaticamente
CREATE FUNCTION fn_criador_vira_membro() RETURNS trigger AS $$
BEGIN
    INSERT INTO projeto_membros (projeto_id, usuario_id)
    VALUES (NEW.id, NEW.criador_id);
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER tg_projetos_criador_membro AFTER INSERT ON projetos
    FOR EACH ROW EXECUTE FUNCTION fn_criador_vira_membro();

-- Preenche/limpa "concluida_em" conforme o status da tarefa
CREATE FUNCTION fn_tarefa_concluida() RETURNS trigger AS $$
BEGIN
    IF NEW.status = 'concluido' AND (TG_OP = 'INSERT' OR OLD.status <> 'concluido') THEN
        NEW.concluida_em := now();
    ELSIF NEW.status <> 'concluido' THEN
        NEW.concluida_em := NULL;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER tg_tarefas_concluida BEFORE INSERT OR UPDATE OF status ON tarefas
    FOR EACH ROW EXECUTE FUNCTION fn_tarefa_concluida();

-- RN06: somente o criador pode excluir o projeto.
-- A aplicação informa o usuário logado com:  SET LOCAL app.usuario_id = '<id>';
CREATE FUNCTION fn_somente_criador_exclui() RETURNS trigger AS $$
BEGIN
    IF current_setting('app.usuario_id', true) IS DISTINCT FROM OLD.criador_id::text THEN
        RAISE EXCEPTION 'Somente quem criou o projeto pode excluí-lo.'
            USING ERRCODE = '42501';
    END IF;
    RETURN OLD;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER tg_projetos_exclusao BEFORE DELETE ON projetos
    FOR EACH ROW EXECUTE FUNCTION fn_somente_criador_exclui();

-- =====================================================================
-- VISÃO AUXILIAR: progresso e situação dos projetos (RN08, RN09)
-- =====================================================================
CREATE VIEW vw_progresso_projetos AS
SELECT  p.id AS projeto_id,
        p.nome,
        p.prazo_final,
        count(t.id)                                        AS total_tarefas,
        count(t.id) FILTER (WHERE t.status = 'concluido')  AS tarefas_concluidas,
        count(t.id) FILTER (WHERE t.prazo < CURRENT_DATE
                              AND t.status <> 'concluido') AS tarefas_atrasadas,
        CASE WHEN count(t.id) = 0 THEN 0
             ELSE round(100.0 * count(t.id) FILTER (WHERE t.status = 'concluido')
                              / count(t.id))
        END                                                AS progresso_percentual
FROM projetos p
LEFT JOIN tarefas t ON t.projeto_id = p.id
GROUP BY p.id;

-- =====================================================================
-- EXEMPLOS DE CONSULTAS USADAS PELAS TELAS
-- =====================================================================
-- Meus projetos (tela Projetos):
--   SELECT p.* FROM projetos p
--   JOIN projeto_membros m ON m.projeto_id = p.id
--   WHERE m.usuario_id = :usuario_id;
--
-- Quadro Kanban de um projeto:
--   SELECT * FROM tarefas WHERE projeto_id = :projeto_id ORDER BY status, prazo;
--
-- Calendário do mês:
--   SELECT * FROM tarefas
--   WHERE projeto_id = :projeto_id AND prazo BETWEEN :inicio AND :fim;
--
-- Excluir projeto (só o criador consegue):
--   BEGIN;
--   SET LOCAL app.usuario_id = '1';
--   DELETE FROM projetos WHERE id = 10;
--   COMMIT;
