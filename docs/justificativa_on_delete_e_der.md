# Justificativa das Políticas `ON DELETE` e Conferência com o DER

**Projeto:** Sistema de Reserva de Salas e Laboratórios (Curupira)  
**Schema analisado:** [`db/curupira_schema.sql`](../db/curupira_schema.sql)  
**Artefatos de referência:** [`docs/DER/DER_conceitual.pdf`](DER/DER_conceitual.pdf), [`docs/DER/DER_Logico.png`](DER/DER_Logico.png) e [`docs/DER/DER_norm.md`](DER/DER_norm.md)

---

## 1. Visão Geral da Integridade Referencial

O esquema relacional em [`db/curupira_schema.sql`](../db/curupira_schema.sql) define **7 tabelas** (`usuario`, `tipo_sala`, `sala`, `recurso`, `sala_recurso`, `reserva` e `log_reserva`) e **5 chaves estrangeiras (`FOREIGN KEY`)** explícitas, além de uma coluna referencial de auditoria sem FK (`log_reserva.reserva_id`).

Todas as 5 FKs utilizam `ON UPDATE CASCADE` (garantindo propagação consistente caso uma chave primária precise ser atualizada) e políticas específicas de `ON DELETE` (`RESTRICT` ou `CASCADE`) conforme o papel de negócio de cada entidade:

| Constraint | Tabela Filha (Coluna) | Tabela Pai (Coluna) | Política `ON DELETE` | Política `ON UPDATE` |
| :--- | :--- | :--- | :--- | :--- |
| `fk_sala_tipo_sala` | `sala (tipo_sala_id)` | `tipo_sala (id)` | **`RESTRICT`** | `CASCADE` |
| `fk_sr_sala` | `sala_recurso (sala_id)` | `sala (id)` | **`CASCADE`** | `CASCADE` |
| `fk_sr_recurso` | `sala_recurso (recurso_id)` | `recurso (id)` | **`RESTRICT`** | `CASCADE` |
| `fk_reserva_usuario` | `reserva (usuario_id)` | `usuario (id)` | **`RESTRICT`** | `CASCADE` |
| `fk_reserva_sala` | `reserva (sala_id)` | `sala (id)` | **`RESTRICT`** | `CASCADE` |
| *(sem FK — auditoria)* | `log_reserva (reserva_id)` | *(referência lógica a `reserva.id`)* | **Sem FK** | **Sem FK** |

---

## 2. Justificativa Detalhada de Cada `ON DELETE`

### 2.1. `fk_sala_tipo_sala`: `sala.tipo_sala_id` → `tipo_sala.id` (`ON DELETE RESTRICT`)
* **Regra de negócio:** `tipo_sala` é uma tabela de domínio/classificação que define regras operacionais compartilhadas (como `duracao_maxima_horas`) aplicadas às salas vinculadas.
* **Por que `RESTRICT`:**
  * A coluna `sala.tipo_sala_id` é `NOT NULL` (cardinalidade obrigatória `(1,1)` de `Sala` para `Tipo_sala`).
  * Excluir um tipo de sala enquanto existirem salas associadas não pode propagar `CASCADE` (pois apagaria salas físicas do cadastro) nem `SET NULL` (incompatível com `NOT NULL` e semântica obrigatória).
  * `RESTRICT` impede a remoção acidental de uma categoria em uso, exigindo que as salas sejam reclassificadas para outro `tipo_sala` antes da exclusão do tipo.

### 2.2. `fk_sr_sala`: `sala_recurso.sala_id` → `sala.id` (`ON DELETE CASCADE`)
* **Regra de negócio:** `sala_recurso` é uma tabela associativa (resolução do relacionamento N:N `Sala — Contém — Recurso`) que descreve a composição de equipamentos instalados em uma sala específica (`quantidade`, `observacao`).
* **Por que `CASCADE`:**
  * Um registro em `sala_recurso` representa um vínculo dependente da existência da sala (`sala_id` compõe a chave primária `(sala_id, recurso_id)`), não possuindo significado próprio sem ela.
  * Caso uma sala sem histórico de reservas (protegida por `fk_reserva_sala`) seja removida definitivamente do sistema, seus vínculos de composição em `sala_recurso` devem ser limpos automaticamente em cascata, sem afetar o catálogo mestre `recurso`.

### 2.3. `fk_sr_recurso`: `sala_recurso.recurso_id` → `recurso.id` (`ON DELETE RESTRICT`)
* **Regra de negócio:** `recurso` mantém o catálogo mestre de equipamentos e infraestruturas disponíveis na instituição (ex.: projetor, computadores, ar-condicionado).
* **Por que `RESTRICT`:**
  * Se um recurso ainda está associado a uma ou mais salas em `sala_recurso`, apagá-lo em `CASCADE` removeria silenciosamente itens do inventário das salas, gerando perda de informação sobre a infraestrutura oferecida aos usuários.
  * `RESTRICT` obriga o administrador a desvincular ou substituir o recurso nas salas afetadas (`sala_recurso`) antes de removê-lo do catálogo `recurso`.

### 2.4. `fk_reserva_usuario`: `reserva.usuario_id` → `usuario.id` (`ON DELETE RESTRICT`)
* **Regra de negócio:** `reserva` registra o histórico operacional de agendamentos (`ATIVA`, `CANCELADA`, `CONCLUIDA`) realizados pelos usuários. Além disso, a tabela `usuario` possui a coluna `ativo BOOLEAN NOT NULL DEFAULT TRUE` para **exclusão lógica (soft delete)**.
* **Por que `RESTRICT`:**
  * Usar `CASCADE` apagaria o histórico de reservas de um usuário que deixou a instituição, comprometendo relatórios de ocupação, rastreabilidade e auditoria.
  * Usar `SET NULL` violaria `usuario_id INT NOT NULL` e a participação obrigatória `(1,1)` do relacionamento `realiza` (toda reserva precisa de um responsável identificado).
  * `RESTRICT` bloqueia a remoção física de usuários que já possuam reservas, direcionando o sistema para a desativação lógica (`ativo = FALSE`).

### 2.5. `fk_reserva_sala`: `reserva.sala_id` → `sala.id` (`ON DELETE RESTRICT`)
* **Regra de negócio:** Assim como `usuario`, a tabela `sala` possui a flag `ativa BOOLEAN NOT NULL DEFAULT TRUE` para desativação lógica de ambientes reformados, interditados ou desativados.
* **Por que `RESTRICT`:**
  * Excluir fisicamente uma sala que já teve reservas (`ATIVA`, `CANCELADA` ou `CONCLUIDA`) não deve apagar em `CASCADE` os registros históricos de agendamentos nem deixá-los sem referência (`sala_id NOT NULL`).
  * `RESTRICT` protege a integridade histórica e reforça o uso de `ativa = FALSE` quando a sala já possui reservas registradas (permitindo exclusão física apenas de salas recém-criadas sem histórico).

### 2.6. Caso Especial — `log_reserva.reserva_id` (Ausência intencional de `FOREIGN KEY`)
* **Definição no schema:** `reserva_id INT NOT NULL`, sem cláusula `REFERENCES reserva(id)` e, portanto, sem `ON DELETE`.
* **Por que não há FK nem `ON DELETE`:**
  * `log_reserva` é uma tabela de **auditoria imutável** (`INSERT`, `UPDATE`, `DELETE`) que armazena `status_anterior`, `status_novo` e `dados_snapshot JSONB`.
  * Se houvesse FK com `ON DELETE CASCADE`, uma eventual remoção de reserva apagaria seus próprios logs de auditoria — anulando o propósito de auditar operações `DELETE`.
  * Se houvesse FK com `ON DELETE RESTRICT`, qualquer log gerado no `INSERT`/`UPDATE` de uma reserva impediria para sempre a exclusão da linha em `reserva`.
  * Se houvesse FK com `ON DELETE SET NULL`, conflitaria com `reserva_id INT NOT NULL` e perderia a identificação do registro auditado.
  * Manter `reserva_id` desacoplado de FK garante que o rastro de auditoria sobreviva ao ciclo de vida da tabela `reserva`.

---

## 3. Conferência de Correspondência com o DER

A comparação abaixo verifica o alinhamento entre o DDL físico ([`db/curupira_schema.sql`](../db/curupira_schema.sql)) e os diagramas atuais em `docs/DER/` ([`DER_conceitual.pdf`](DER/DER_conceitual.pdf), [`DER_Logico.png`](DER/DER_Logico.png) e [`DER_norm.md`](DER/DER_norm.md)).

### 3.1. Tabelas, Colunas, Tipos e Chaves

| Tabela | `DER_conceitual.pdf` | `DER_Logico.png` | `db/curupira_schema.sql` | Situação |
| :--- | :--- | :--- | :--- | :--- |
| **`usuario`** | `id(pk)`, `idVinculo`, `nome`, `email`, `perfil`, `ativo`, `criado_em` | `id` (PK, `int`), **`matricula`** (`varchar(20)`, unique, **anulável**), `nome` (`varchar(120)`, `NN`), `email` (`varchar(150)`, `NN`, unique), `perfil` (`perfil_usuario_enum`, `NN`), `ativo` (`boolean`, `NN`), `criado_em` (`timestamptz`, `NN`) | `id` (`SERIAL PK`), **`idVinculo`** (`VARCHAR(20) UNIQUE`, **anulável** + `CHECK` obrigatório para `ALUNO`), `nome` (`VARCHAR(120) NOT NULL`), `email` (`email_institucional NOT NULL UNIQUE`), `perfil` (`perfil_usuario_enum NOT NULL`), `ativo` (`BOOLEAN NOT NULL`), `criado_em` (`TIMESTAMPTZ NOT NULL`) | **Divergência de nomenclatura (`matricula` vs. `idVinculo`)** *(ver seção 3.3)* |
| **`tipo_sala`** | `id`, `nome`, `descricao`, `duracao_maxima_horas` | `id` (PK, `int`), `nome` (`varchar(60)`, `NN`, unique), `descricao` (`text`), `duracao_maxima_horas` (`int`, `NN`) | `id` (`SERIAL PK`), `nome` (`VARCHAR(60) NOT NULL UNIQUE`), `descricao` (`TEXT`), `duracao_maxima_horas` (`INT NOT NULL DEFAULT 4`) | **Conforme** *(conceitual omite `(PK)` em `id`)* |
| **`sala`** | `id(PK)`, `codigo`, `nome`, `bloco`, `capacidade`, `ativa` | `id` (PK, `int`), `codigo` (`varchar(20)`, `NN`, unique), `nome` (`varchar(100)`, `NN`), `bloco` (`varchar(50)`, `NN`), `capacidade` (`int`, `NN`), `tipo_sala_id` (FK, `int`, `NN`), `ativa` (`boolean`, `NN`) | `id` (`SERIAL PK`), `codigo` (`VARCHAR(20) NOT NULL UNIQUE`), `nome` (`VARCHAR(100) NOT NULL`), `bloco` (`VARCHAR(50) NOT NULL`), `capacidade` (`INT NOT NULL`), `tipo_sala_id` (`INT NOT NULL` FK), `ativa` (`BOOLEAN NOT NULL DEFAULT TRUE`) | **Conforme** |
| **`recurso`** | `id(PK)`, `nome`, `categoria`, `descricao` | `id` (PK, `int`), `nome` (`varchar(80)`, `NN`, unique), `categoria` (`varchar(50)`, `NN`), `descricao` (`text`) | `id` (`SERIAL PK`), `nome` (`VARCHAR(80) NOT NULL UNIQUE`), `categoria` (`VARCHAR(50) NOT NULL`), `descricao` (`TEXT`) | **Conforme** |
| **`sala_recurso`** | Relacionamento `Contém` `(0,n):(0,n)` com atributos `quantidade` e `observacao` | `sala_id` (PK+FK, `int`), `recurso_id` (PK+FK, `int`), `quantidade` (`int`, `NN`), `observacao` (`varchar(200)`) | `sala_id` (`INT NOT NULL` FK), `recurso_id` (`INT NOT NULL` FK), `quantidade` (`INT NOT NULL DEFAULT 1`), `observacao` (`VARCHAR(200)`), `PRIMARY KEY (sala_id, recurso_id)` | **Conforme** |
| **`reserva`** | `id(PK)`, `periodo`, `qtd_participantes`, `finalidade`, `status`, `criado_em`, `atualizado_em` | `id` (PK, `int`), `usuario_id` (FK, `int`, `NN`), `sala_id` (FK, `int`, `NN`), `periodo` (`tstzrange`, `NN`), `qtd_participantes` (`int`, `NN`), `finalidade` (`varchar(200)`, `NN`), `status` (`status_reserva_enum`, `NN`), `criado_em` (`timestamptz`, `NN`), `atualizado_em` (`timestamptz`, `NN`) | Mesmas colunas, tipos e `NOT NULL`; inclui `CHECK`s e `EXCLUDE USING gist` | **Conforme** |
| **`log_reserva`** | `id(PK)`, `operacao`, `status_anterior`, `status_novo`, `dados_snapshot`, `usuario_banco`, `data_hora` | `id` (PK, `bigint`), `reserva_id` (**FK**, `int`, `NN`), `operacao` (`operacao_log_enum`, `NN`), `status_anterior` (`status_reserva_enum`), `status_novo` (`status_reserva_enum`), `dados_snapshot` (`jsonb`), `usuario_banco` (`name`, `NN`), `data_hora` (`timestamptz`, `NN`) | `id` (`BIGSERIAL PK`), `reserva_id` (`INT NOT NULL`, **sem FK física**), demais colunas idênticas | **Divergência intencional no DDL físico** *(ver seções 2.6 e 3.3)* |

---

### 3.2. Relacionamentos e Cardinalidades

| Relacionamento no `DER_conceitual.pdf` | Cardinalidade Conceitual | Ligação no `DER_Logico.png` | Implementação em `curupira_schema.sql` | Situação |
| :--- | :--- | :--- | :--- | :--- |
| `USUARIO` — `realiza` — `Reserva` | `USUARIO (0, n)` ↔ `(1, 1) Reserva` | `usuario.id` (`1`) → `reserva.usuario_id` (`N`) | `reserva.usuario_id INT NOT NULL` + `fk_reserva_usuario` (`ON DELETE RESTRICT`) | **Conforme** (`NOT NULL` garante `(1,1)` na reserva) |
| `Sala` — `aloca` — `Reserva` | `Sala (0, n)` ↔ `(1, 1) Reserva` | `sala.id` (`1`) → `reserva.sala_id` (`N`) | `reserva.sala_id INT NOT NULL` + `fk_reserva_sala` (`ON DELETE RESTRICT`) | **Conforme** (`NOT NULL` garante `(1,1)` na reserva) |
| `Sala` — `classifica` — `Tipo_sala` | `Sala (1, 1)` ↔ `(0, n) Tipo_sala` | `tipo_sala.id` (`1`) → `sala.tipo_sala_id` (`N`) | `sala.tipo_sala_id INT NOT NULL` + `fk_sala_tipo_sala` (`ON DELETE RESTRICT`) | **Conforme** (`NOT NULL` garante `(1,1)` na sala) |
| `Sala` — `Contém` — `Recurso` | `Sala (0, n)` ↔ `(0, n) Recurso` (`quantidade`, `observacao`) | Tabela associativa `sala_recurso` (`1:N` de `sala` e `1:N` de `recurso`) | `sala_recurso` com PK `(sala_id, recurso_id)`, `fk_sr_sala` (`CASCADE`) e `fk_sr_recurso` (`RESTRICT`) | **Conforme** (decomposição padrão N:N) |
| `Reserva` — `gera` — `Log_reserva` | `Reserva (1, 1)` ↔ `(1, n) Log_reserva` | `reserva.id` (`1`) → `log_reserva.reserva_id` (`N`, ícone FK) | `log_reserva.reserva_id INT NOT NULL` (**sem `FOREIGN KEY` física**) | **Divergência intencional** *(auditoria imutável — ver seções 2.6 e 3.3)* |

---

### 3.3. Divergências e Observações Encontradas na Conferência

1. **Relacionamento `Reserva — gera — Log_reserva` (FK no `DER_Logico.png` vs. ausência intencional de FK física no `curupira_schema.sql`):**
   * **O que foi observado:** Tanto o `DER_conceitual.pdf` (losango `gera`) quanto o `DER_Logico.png` (ligação `reserva.id → log_reserva.reserva_id` com ícone de FK) representam a relação lógica entre `reserva` e `log_reserva`. No DDL físico (`db/curupira_schema.sql` e `db/log_reserva_trigger.sql`), porém, `log_reserva.reserva_id` é mantida como `INT NOT NULL` **sem constraint `FOREIGN KEY`** (conforme também resumido em `DER_norm.md`: `— (auditoria)`).
   * **Decisão arquitetural (mantida intencionalmente sem FK no banco):** Conforme detalhado na seção 2.6, impor uma FK física em `log_reserva.reserva_id` inviabiliza a auditoria completa de `DELETE` via trigger `AFTER DELETE` (`trg_auditar_reserva`): `ON DELETE RESTRICT` impediria qualquer exclusão física de reserva, `ON DELETE CASCADE` destruiria os logs anteriores e ainda falharia ao inserir o log de `'EXCLUSAO'` (pois a linha em `reserva` já foi removida), e `ON DELETE SET NULL` obrigaria a tornar `reserva_id` anulável e perder a chave no evento de exclusão. Manter a referência lógica sem FK física preserva `reserva_id NOT NULL` e a trilha imutável de auditoria (`INSERT`, `UPDATE`, `CANCELAMENTO` e `DELETE`).

2. **Nomenclatura de `usuario.matricula` (`DER_Logico.png`) vs. `usuario.idVinculo` (`DER_conceitual.pdf` e `curupira_schema.sql`):**
   * **O que foi observado:** No `DER_Logico.png`, a coluna aparece nomeada como `matricula` (`varchar(20)`, `UNIQUE` e anulável — já sem `NN`, alinhada à regra multiperfil). Já no `DER_conceitual.pdf`, no `db/curupira_schema.sql`, nas views e no seed, o identificador adotado é `idVinculo` (`VARCHAR(20) UNIQUE`, anulável com obrigatoriedade condicional para `ALUNO` via `ck_usuario_matricula_por_perfil`).
   * **Avaliação:** Semanticamente referem-se ao mesmo atributo (conforme registrado em `docs/DER/DER_atributos.md`); caso o `DER_Logico.png` seja reexportado no dbdiagram.io, recomenda-se renomear `matricula` para `idVinculo` (e remover a linha de FK física de `log_reserva`) para espelhar 1:1 o DDL.

3. **Detalhes de notação e case de identificadores:**
   * No `DER_conceitual.pdf`, `Tipo_sala.id` omite o marcador `(PK)` (enquanto `USUARIO`, `Sala`, `Recurso`, `Reserva` e `Log_reserva` exibem `id(pk)`/`id(PK)`).
   * No `curupira_schema.sql`, o identificador `idVinculo` foi escrito sem aspas duplas; no PostgreSQL, identificadores sem aspas são convertidos para minúsculas (`idvinculo`), embora os diagramas e scripts o referenciem como `idVinculo`.
   * No `DER_Logico.png`, as colunas `sala_id` e `recurso_id` de `sala_recurso` exibem os ícones de PK e FK sem o rótulo `NN` impresso ao lado (padrão do dbdiagram.io para PKs, equivalente ao `NOT NULL` do SQL).

4. **Restrições físicas exclusivas do DDL (`curupira_schema.sql`):**
   * O DDL implementa `DOMAIN email_institucional` (validação regex sobre `VARCHAR(150)`), `CHECK`s de domínio (`ck_usuario_nome_nao_vazio`, `ck_usuario_matricula_por_perfil`, `ck_tipo_sala_duracao`, `ck_sala_capacidade`, `ck_sala_recurso_qtd`, `ck_reserva_periodo_valido`, `ck_reserva_participantes`) e a constraint temporal `EXCLUDE USING gist (sala_id WITH =, periodo WITH &&) WHERE (status = 'ATIVA')`. Por serem regras físicas específicas do PostgreSQL, é esperado que não apareçam graficamente nos DERs conceitual/lógico.
