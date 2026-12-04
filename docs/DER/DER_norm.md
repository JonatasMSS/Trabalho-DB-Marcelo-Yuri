# Processo de Normalização do Modelo (1FN, 2FN e 3FN)
**Projeto:** Sistema de Reserva de Salas e Laboratórios  

---

## 1. Introdução: Do Modelo Conceitual ao Relacional Normalizado

A normalização é um processo formal aplicado durante a conversão do **Modelo Conceitual (DER)** para o **Modelo Lógico/Relacional** com o objetivo de eliminar redundâncias de dados e evitar **anomalias de inserção, atualização e exclusão**.

Abaixo está detalhado o passo a passo de como o nosso esquema de **7 tabelas** (`usuario`, `tipo_sala`, `sala`, `recurso`, `sala_recurso`, `reserva` e `log_reserva`) foi estruturado para atingir integralmente a **Terceira Forma Normal (3FN)**.

---

## 2. Primeira Forma Normal (1FN)

> **Regra:** Uma relação está na 1FN se, e somente se, todos os seus atributos contêm apenas valores **atômicos** (indivisíveis), não existindo grupos repetitivos ou atributos multivalorados em uma mesma tupla.

### Aplicação no Projeto:
1. **Decomposição do relacionamento N:N (`SALA` $\leftrightarrow$ `RECURSO`):**
   * No modelo conceitual, uma sala contém múltiplos recursos (ex.: *Projetor*, *Computadores*, *Ar-condicionado*). Se armazenássemos isso em uma única coluna dentro da tabela `sala` (como `"Projetor (1), PC (30)"`), violaríamos a 1FN por falta de atomicidade.
   * **Solução:** Criamos a entidade independente `recurso` e a tabela associativa `sala_recurso`, onde cada linha registra atomicamente um único tipo de equipamento e sua respectiva `quantidade` naquela sala.
2. **Atomicidade do intervalo de tempo (`tstzrange`):**
   * Na tabela `reserva`, a coluna `periodo` utiliza o tipo nativo `TSTZRANGE` do PostgreSQL, que representa um único valor atômico de domínio intervalar contínuo (necessário para a constraint de exclusão espacial/temporal `EXCLUDE USING gist`).
3. **Chaves Primárias definidas:**
   * Todas as 7 tabelas possuem chaves primárias explícitas (`id` ou a chave composta `(sala_id, recurso_id)`), garantindo a unicidade de cada registro.

---

## 3. Segunda Forma Normal (2FN)

> **Regra:** Uma relação está na 2FN se já estiver na 1FN e **todos os atributos não-chave dependerem funcionalmente da totalidade da chave primária** (ausência de dependências parciais).

### Aplicação no Projeto:
1. **Tabelas com Chave Primária Simples:**
   * As tabelas `usuario`, `tipo_sala`, `sala`, `recurso`, `reserva` e `log_reserva` possuem chaves primárias simples de uma única coluna (`id`). Por definição matemática, não é possível existir dependência parcial quando a chave não é composta, logo todas atendem automaticamente à 2FN.
2. **Tabela com Chave Primária Composta (`sala_recurso`):**
   * A única tabela com chave composta é `sala_recurso (sala_id, recurso_id)`.
   * Seus atributos não-chave são `quantidade` e `observacao`.
   * **Verificação:** A `quantidade` (ex.: *30 unidades*) não depende apenas de `sala_id` (pois a sala tem vários itens diferentes) e nem apenas de `recurso_id` (pois outras salas têm quantidades diferentes de computadores). Ela depende da **combinação completa** `(sala_id, recurso_id)`. Portanto, não há dependência parcial.

---

## 4. Terceira Forma Normal (3FN)

> **Regra:** Uma relação está na 3FN se já estiver na 2FN e **nenhum atributo não-chave depender transitivamente da chave primária** (ou seja, nenhum atributo não-chave pode determinar outro atributo não-chave).

### Aplicação no Projeto:
1. **Extração da tabela `tipo_sala` (Eliminação de Dependência Transitiva):**
   * **Cenário sem 3FN:** Se mantivéssemos o nome da categoria (ex.: *"Laboratório de Informática"*) e a regra de negócio `duracao_maxima_horas` (ex.: *4 horas*) diretamente dentro da tabela `sala`, teríamos a seguinte cadeia de dependência:
     $$\text{sala.id} \rightarrow \text{sala.tipo} \rightarrow \text{duracao\_maxima\_horas}$$
   * Isso geraria redundância (repetir a duração máxima em dezenas de salas do mesmo tipo) e **anomalia de atualização** (alterar a duração permitida para laboratórios exigiria atualizar múltiplos registros na tabela `sala`, correndo risco de inconsistência).
   * **Solução na 3FN:** Extraímos `tipo_sala` para uma tabela própria (`id`, `nome`, `descricao`, `duracao_maxima_horas`) e mantivemos apenas a chave estrangeira `tipo_sala_id` na tabela `sala`. Agora, cada atributo não-chave depende diretamente e exclusivamente da chave primária de sua respectiva tabela.
2. **Isolamento de dados cadastrais na tabela `reserva`:**
   * A tabela `reserva` armazena apenas as chaves estrangeiras `usuario_id` e `sala_id`. Dados como `nome` ou `perfil` do usuário e `capacidade` ou `bloco` da sala não são replicados na reserva, evitando dependências transitivas como `reserva.id -> usuario_id -> usuario.perfil`.

---

## 5. Resumo da Validação do Esquema

| Tabela | Chave Primária (PK) | Chaves Estrangeiras (FK) | Status | Justificativa Principal |
| :--- | :--- | :--- | :--- | :--- |
| **`usuario`** | `id` | — | **3FN** | PK simples; atributos atômicos sem dependências transitivas. |
| **`tipo_sala`** | `id` | — | **3FN** | PK simples; isola regras específicas de cada categoria de sala. |
| **`sala`** | `id` | `tipo_sala_id` | **3FN** | Elimina dependência transitiva ao referenciar `tipo_sala`. |
| **`recurso`** | `id` | — | **3FN** | Catálogo atômico de equipamentos disponíveis. |
| **`sala_recurso`** | `(sala_id, recurso_id)` | `sala_id`, `recurso_id` | **3FN** | Resolve N:N (1FN); atributos dependem da PK inteira (2FN). |
| **`reserva`** | `id` | `usuario_id`, `sala_id` | **3FN** | Referencia entidades mestre sem duplicar dados cadastrais. |
| **`log_reserva`** | `id` | — *(auditoria)* | **3FN** | Registra eventos imutáveis da operação sobre reservas. |