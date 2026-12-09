# Dicionário e Justificativa dos Atributos do DER

**Projeto:** Sistema de Reserva de Salas e Laboratórios  
**Referências analisadas:**
- Modelo Conceitual: [DER_conceitual.pdf](./DER_conceitual.pdf)
- Modelo Lógico: [DER_Logico.png](./DER_Logico.png)
- Normalização: [DER_norm.md](./DER_norm.md)

---

## 1. Visão Geral

Este documento explica **o porquê de cada atributo** presente nas **7 entidades/tabelas** do modelo (`usuario`, `tipo_sala`, `sala`, `recurso`, `sala_recurso`, `reserva` e `log_reserva`), considerando tanto a semântica do negócio representada no **DER Conceitual** quanto as decisões de tipagem, obrigatoriedade (`NN`), unicidade e chaves definidas no **DER Lógico**.

> **Nota sobre correspondência entre Conceitual, Lógico e DDL físico:**
> - Na entidade `usuario`, o atributo chamado `idVinculo` no `DER_conceitual.pdf` e no DDL (`db/curupira_schema.sql`) corresponde ao atributo `matricula` no `DER_Logico.png` (ambos `UNIQUE` e anuláveis, com obrigatoriedade condicional para `ALUNO` via `CHECK`).
> - Os relacionamentos do DER Conceitual (`realiza`, `aloca`, `classifica`, `Contém` e `gera`) são materializados no DER Lógico por meio de chaves estrangeiras (`usuario_id`, `sala_id`, `tipo_sala_id`, `recurso_id`, `reserva_id`) e da tabela associativa `sala_recurso`. No DDL físico, `log_reserva.reserva_id` permanece intencionalmente **sem `FOREIGN KEY`** para preservar o histórico de auditoria após operações `DELETE` (detalhes em [`docs/justificativa_on_delete_e_der.md`](../justificativa_on_delete_e_der.md)).

---

## 2. Entidade `usuario` (`USUARIO`)

Armazena as pessoas autorizadas a interagir com o sistema (solicitantes e administradores), garantindo identificação institucional, controle de acesso por perfil e preservação de histórico.

| Atributo | Tipo (Lógico) | Restrições (Lógico) | Por que existe? |
| :--- | :--- | :--- | :--- |
| **`id`** | `int` | **PK** | Chave primária artificial (*surrogate key*). Evita expor ou propagar dados pessoais/institucionais (`matricula` ou `email`) como chave estrangeira em `reserva`, mantendo as referências compactas, imutáveis e independentes de alterações cadastrais. |
| **`idVinculo`** | `varchar(20)` | **UNIQUE** (anulável) | Identificador institucional do vínculo acadêmico/administrativo (ex.: matrícula de aluno ou registro funcional). É único para evitar duplicidade de cadastro da mesma pessoa e permanece anulável no lógico porque certos perfis administrativos ou externos podem não possuir matrícula estudantil. |
| **`nome`** | `varchar(120)` | **NN** | Nome completo do usuário para exibição em comprovantes, listagens de agenda e identificação do responsável pela reserva. Obrigatório (`NN`) pois não faz sentido cadastrar um usuário anônimo. |
| **`email`** | `varchar(150)` | **NN**, **UNIQUE** | Canal oficial de comunicação, login e notificações (confirmação/cancelamento de reserva). É obrigatório e único porque funciona como credencial institucional inequívoca. |
| **`perfil`** | `perfil_usuario_enum` | **E**, **NN** | Classifica o papel do usuário no sistema (como aluno, professor, técnico ou administrador) por meio de um tipo enumerado (`ENUM`), impedindo valores livres inválidos e permitindo aplicar permissões e regras diferenciadas por categoria. |
| **`ativo`** | `boolean` | **NN** | Permite a **exclusão lógica (*soft delete*)** ou suspensão temporária de usuários sem apagar o registro do banco. Isso evita que reservas passadas em `reserva` fiquem órfãs ou que o histórico de ocupação seja perdido quando alguém deixa a instituição. |
| **`criado_em`** | `timestamptz` | **NN** | Registra o instante exato (com fuso horário) em que o cadastro foi criado, fornecendo rastreabilidade básica de entrada de usuários no sistema. |

---

## 3. Entidade `tipo_sala` (`Tipo_sala`)

Tabela de domínio extraída durante a normalização para **3FN** (conforme detalhado em [DER_norm.md](./DER_norm.md)), isolando características e limites operacionais compartilhados por categorias de salas.

| Atributo | Tipo (Lógico) | Restrições (Lógico) | Por que existe? |
| :--- | :--- | :--- | :--- |
| **`id`** | `int` | **PK** | Chave primária artificial para referenciar a categoria de forma estável em `sala.tipo_sala_id`, mesmo que o nome da categoria seja renomeado no futuro. |
| **`nome`** | `varchar(60)` | **NN**, **UNIQUE** | Nome da categoria de espaço (ex.: *Sala de Aula*, *Laboratório de Informática*, *Auditório*). Obrigatório e único para padronizar a classificação e evitar categorias duplicadas com grafias distintas. |
| **`descricao`** | `text` | Anulável | Texto livre explicando a finalidade e características gerais daquele tipo de sala. É opcional (`text` anulável) porque o `nome` já identifica a categoria e nem todo tipo exige detalhamento extenso. |
| **`duracao_maxima_horas`** | `int` | **NN** | Define a regra de negócio de tempo máximo contínuo permitido por reserva para aquela categoria (evitando que um único usuário bloqueie um laboratório ou auditório o dia inteiro). Fica em `tipo_sala` — e não em `sala` — para eliminar dependência transitiva (3FN) e permitir atualizar a política de toda uma categoria em um único registro. |

---

## 4. Entidade `sala` (`Sala`)

Representa os espaços físicos passíveis de agendamento na instituição, mantendo sua localização, capacidade e disponibilidade.

| Atributo | Tipo (Lógico) | Restrições (Lógico) | Por que existe? |
| :--- | :--- | :--- | :--- |
| **`id`** | `int` | **PK** | Chave primária artificial usada pelas relações `reserva` e `sala_recurso`, desacoplando os relacionamentos de possíveis mudanças no código físico da sala. |
| **`codigo`** | `varchar(20)` | **NN**, **UNIQUE** | Código curto de identificação patrimonial/predial (ex.: `LAB-102`, `B2-204`). É obrigatório e único para garantir referência inequívoca na portaria, sinalização e buscas rápidas. |
| **`nome`** | `varchar(100)` | **NN** | Nome descritivo ou amigável do espaço (ex.: *Laboratório de Redes*, *Auditório Central*), facilitando a compreensão pelos usuários na interface além do código técnico. |
| **`bloco`** | `varchar(50)` | **NN** | Indica o prédio, ala ou bloco onde a sala se localiza, atributo essencial para filtragem espacial e orientação de quem vai utilizar o local. |
| **`capacidade`** | `int` | **NN** | Lotação máxima física de pessoas na sala. Obrigatório para validar que `reserva.qtd_participantes` não exceda a capacidade real do ambiente. |
| **`tipo_sala_id`** | `int` | **NN**, **FK** (`tipo_sala.id`) | Materializa o relacionamento obrigatório `classifica` (`(1,1)` no Conceitual), associando cada sala à sua categoria e herdando a regra de `duracao_maxima_horas` sem redundância (3FN). |
| **`ativa`** | `boolean` | **NN** | Controla se a sala está disponível para receber novas reservas (ou se está desativada/em manutenção). Assim como `usuario.ativo`, possibilita desativação lógica sem excluir reservas históricas vinculadas a ela. |

---

## 5. Entidade `recurso` (`Recurso`)

Catálogo mestre e normalizado dos tipos de equipamentos e infraestruturas existentes na instituição (1FN/3FN).

| Atributo | Tipo (Lógico) | Restrições (Lógico) | Por que existe? |
| :--- | :--- | :--- | :--- |
| **`id`** | `int` | **PK** | Chave primária artificial para vincular o recurso às salas em `sala_recurso` sem repetir nomes textuais. |
| **`nome`** | `varchar(80)` | **NN**, **UNIQUE** | Nome padronizado do equipamento ou item de infraestrutura (ex.: *Projetor Multimídia*, *Computador Desktop*, *Quadro Interativo*). É único para impedir duplicidade no catálogo e permitir buscas/filtros consistentes. |
| **`categoria`** | `varchar(50)` | **NN** | Agrupa recursos por natureza (ex.: *Audiovisual*, *Informática*, *Climatização*, *Mobiliário*), facilitando organização de inventário e filtros por grupo na escolha da sala. |
| **`descricao`** | `text` | Anulável | Especificações técnicas adicionais sobre o recurso (ex.: resolução mínima, modelo padrão). Opcional para não obrigar preenchimento quando o nome já é autossuficiente. |

---

## 6. Entidade Associativa `sala_recurso` (Relacionamento `Contém`)

Resolve o relacionamento muitos-para-muitos (`(0,n)` ↔ `(0,n)`) entre `Sala` e `Recurso` no modelo conceitual, garantindo atomicidade (1FN) e dependência da chave completa (2FN).

| Atributo | Tipo (Lógico) | Restrições (Lógico) | Por que existe? |
| :--- | :--- | :--- | :--- |
| **`sala_id`** | `int` | **PK**, **FK** (`sala.id`) | Identifica a sala que possui o equipamento. Compõe a chave primária composta para garantir que o mesmo recurso não seja cadastrado em linhas duplicadas para a mesma sala. |
| **`recurso_id`** | `int` | **PK**, **FK** (`recurso.id`) | Identifica qual recurso do catálogo está instalado na sala. Junto com `sala_id`, forma a chave composta `(sala_id, recurso_id)`. |
| **`quantidade`** | `int` | **NN** | Quantidade daquele equipamento disponível especificamente naquela sala (ex.: 30 computadores na sala A, 15 na sala B). É atributo próprio da relação `Contém` porque depende simultaneamente da sala e do recurso (2FN). |
| **`observacao`** | `varchar(200)` | Anulável | Notas específicas da instalação naquela sala (ex.: *"Projetor fixo no teto; cabo HDMI na mesa"*, *"2 máquinas sem placa de vídeo"*). Opcional, usada apenas quando há particularidades relevantes para o usuário ou manutenção. |

---

## 7. Entidade `reserva` (`Reserva`)

Entidade central transacional do sistema; materializa os relacionamentos `realiza` (com `usuario`) e `aloca` (com `sala`), controlando ocupação temporal e ciclo de vida do agendamento.

| Atributo | Tipo (Lógico) | Restrições (Lógico) | Por que existe? |
| :--- | :--- | :--- | :--- |
| **`id`** | `int` | **PK** | Chave primária artificial que identifica unicamente cada reserva, usada também para rastreamento nos registros de auditoria (`log_reserva.reserva_id`). |
| **`usuario_id`** | `int` | **NN**, **FK** (`usuario.id`) | Materializa o relacionamento `realiza` (`(1,1)` no Conceitual). Identifica o usuário solicitante/responsável pela reserva, permitindo verificar elegibilidade e limites de reservas por usuário sem duplicar dados cadastrais (3FN). |
| **`sala_id`** | `int` | **NN**, **FK** (`sala.id`) | Materializa o relacionamento `aloca` (`(1,1)` no Conceitual). Identifica a sala reservada para validar capacidade, disponibilidade (`ativa`), duração máxima pelo `tipo_sala` e conflitos de horário. |
| **`periodo`** | `tstzrange` | **NN** | Representa o intervalo contínuo de data/hora de início e término com fuso horário em um único valor atômico (1FN). O uso do tipo intervalar nativo `tstzrange` do PostgreSQL viabiliza consultas e restrições nativas de sobreposição temporal (`EXCLUDE USING gist`) para impedir duas reservas ativas no mesmo horário e sala. |
| **`qtd_participantes`** | `int` | **NN** | Número previsto de pessoas que utilizarão a sala na reserva. Necessário para validar a regra de lotação (`qtd_participantes <= sala.capacidade`) e subsidiar estatísticas de ocupação. |
| **`finalidade`** | `varchar(200)` | **NN** | Descreve o motivo do agendamento (ex.: *Aula de Banco de Dados*, *Reunião de Colegiado*, *Defesa de TCC*). Obrigatório para transparência administrativa e controle de uso dos espaços institucionais. |
| **`status`** | `status_reserva_enum` | **E**, **NN** | Controla o estado atual da reserva no seu ciclo de vida (ex.: ativa, cancelada, concluída) por meio de `ENUM`. Permite manter histórico de cancelamentos e conclusões sem apagar o registro e possibilita liberar automaticamente o horário na restrição de conflito quando o status deixa de ser ativo. |
| **`criado_em`** | `timestamptz` | **NN** | Timestamp com fuso horário da criação da reserva, útil para ordenação cronológica, auditoria e critérios de prioridade/desempate em solicitações. |
| **`atualizado_em`** | `timestamptz` | **NN** | Timestamp com fuso horário da última modificação na reserva (edição de horário, participantes, finalidade ou mudança de status), indicando quando o registro sofreu alteração mais recente. |

---

## 8. Entidade `log_reserva` (`Log_reserva`)

Tabela de auditoria imutável que registra a trilha completa de operações (`INSERT`, `UPDATE`, `DELETE`) ocorridas em `reserva` (materializando o relacionamento `gera` do modelo conceitual).

| Atributo | Tipo (Lógico) | Restrições (Lógico) | Por que existe? |
| :--- | :--- | :--- | :--- |
| **`id`** | `bigint` | **PK** | Chave primária sequencial de 64 bits (`bigint`) em vez de `int`, pois tabelas de auditoria acumulam múltiplas linhas por reserva ao longo do tempo e exigem ordenação estrita de eventos e maior capacidade de crescimento. |
| **`reserva_id`** | `int` | **NN**, **Ref. lógica** (`reserva.id`, sem FK física no DDL) | Identifica qual reserva sofreu a operação auditada. Permite reconstruir toda a linha do tempo de uma reserva específica; é obrigatório para garantir que nenhum log fique sem referência ao ID do agendamento afetado e **não possui `FOREIGN KEY` física** no PostgreSQL para preservar a auditoria mesmo após `DELETE` em `reserva`. |
| **`operacao`** | `operacao_log_enum` | **E**, **NN** | Registra o tipo de comando DML executado (`INSERT`, `UPDATE` ou `DELETE`) usando `ENUM`, classificando a natureza da modificação para consultas rápidas de auditoria. |
| **`status_anterior`** | `status_reserva_enum` | **E** (anulável) | Armazena o `status` da reserva imediatamente antes da operação. É anulável porque em operações de criação (`INSERT`) ainda não existia um estado anterior. |
| **`status_novo`** | `status_reserva_enum` | **E** (anulável) | Armazena o `status` da reserva após a operação. É anulável porque em operações de remoção física (`DELETE`) não existe mais um estado posterior. Junto com `status_anterior`, permite detectar facilmente transições de estado (como cancelamentos). |
| **`dados_snapshot`** | `jsonb` | Anulável | Guarda um retrato estruturado em JSON binário (`jsonb`) dos dados da reserva antes e/ou depois da alteração. Evita ter que replicar todas as colunas de `reserva` na tabela de auditoria e mantém o histórico preservado mesmo se a reserva for modificada diversas vezes ou removida. |
| **`usuario_banco`** | `name` | **NN** | Identificador interno do PostgreSQL (tipo `name`) que registra qual usuário/role de banco executou o comando DML, agregando rastreabilidade técnica no nível do SGBD além do solicitante de negócio. |
| **`data_hora`** | `timestamptz` | **NN** | Momento exato (com fuso horário) em que o evento de auditoria foi gravado, indispensável para perícia, conformidade e reconstrução cronológica dos fatos. |
