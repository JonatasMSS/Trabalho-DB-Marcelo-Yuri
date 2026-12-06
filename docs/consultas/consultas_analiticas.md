# Consultas Analíticas e Evidências sobre o Seed (Issue #10)

**Arquivos relacionados:**
- Script com as cinco consultas analíticas: [`db/consultas_analiticas.sql`](../../db/consultas_analiticas.sql)
- Script de validação automatizada (somente leitura): [`db/test_consultas_analiticas.sql`](../../db/test_consultas_analiticas.sql)
- Schema principal: [`db/curupira_schema.sql`](../../db/curupira_schema.sql)
- Seed reproduzível (12.065 reservas): [`db/seed.sql`](../../db/seed.sql) e [`docs/dados/seed_e_amostras.md`](../dados/seed_e_amostras.md)

---

## 1. Visão Geral e Cobertura de Requisitos

As cinco consultas versionadas em [`db/consultas_analiticas.sql`](../../db/consultas_analiticas.sql) foram executadas sobre o banco `trabalho_db` (`postgres:16-alpine`) populado pelo seed reproduzível da Issue #8 (**12.065 reservas**: `10.033 CONCLUIDA`, `1.830 CANCELADA`, `202 ATIVA`; **24 salas**; **150 usuários**; **15 recursos**; **146 vínculos `sala_recurso`**; **12.120 registros em `log_reserva`**; data-base `2026-12-05`).

Em conjunto, as consultas cobrem **todas as 7 tabelas** do modelo relacional normalizado (3FN) e todos os recursos SQL exigidos pelo enunciado:

| # | Recurso SQL em Destaque | Tabelas Envolvidas | Pergunta Analítica | Linhas Retornadas |
| :-: | :--- | :--- | :--- | ---: |
| **1** | **`JOIN`** (`INNER JOIN` + `LEFT JOIN`) | `reserva`, `usuario`, `sala`, `tipo_sala`, `log_reserva` | Reservas ativas futuras com alta lotação (≥ 92%) e trilha de auditoria | **18** |
| **2** | **`GROUP BY` / `HAVING`** | `sala`, `tipo_sala`, `reserva` | Blocos/tipos de sala de alto volume (≥ 1.000 reservas) com cancelamento ≥ 14% | **3** *(de 6)* |
| **3** | **Subconsulta** (`EXISTS`, escalar e derivada) | `sala`, `tipo_sala`, `reserva`, `sala_recurso`, `recurso` | Salas com `Projetor Multimídia 4K` acima da média geral de horas concluídas | **13** *(de 24)* |
| **4** | **CTE** (`WITH` encadeado em 4 etapas) | `reserva` | Sazonalidade mensal (Período Letivo vs. Recesso/Férias) em meses completos | **11** |
| **5** | **Window Function** (`RANK() OVER`, `SUM() OVER`, `FIRST_VALUE() OVER`) | `sala`, `tipo_sala`, `reserva` | Ranking de ocupação por tipo de sala, ranking geral, participação (%) e distância para a líder | **24** |

---

## 2. Consulta 1 — `JOIN` (Múltiplos `INNER JOIN` e `LEFT JOIN`)

### Pergunta de negócio
> Quais reservas ativas futuras operam com alta lotação (**≥ 92% da capacidade** da sala), quem são os solicitantes, em qual infraestrutura ocorrerão e qual o registro de criação correspondente na auditoria?

### Decisões técnicas
- **Encadeamento de 4 `INNER JOIN`s** sobre chaves estrangeiras obrigatórias (`reserva → usuario` e `reserva → sala → tipo_sala`), reconstituindo o contexto completo a partir do modelo normalizado.
- **`LEFT JOIN` em `log_reserva`** filtrado por `lr.operacao = 'INSERT'` diretamente na cláusula `ON`: preserva a reserva na saída mesmo que a tabela de auditoria estivesse vazia (evitando transformá-lo acidentalmente em `INNER JOIN` via `WHERE`).
- **Fuso horário explícito:** `lower(r.periodo)` e `upper(r.periodo)` são convertidos com `AT TIME ZONE 'America/Sao_Paulo'`, impedindo deslocamento de data/hora em sessões UTC.

### SQL
```sql
SELECT
    r.id                                                                   AS reserva_id,
    (lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE              AS data_local,
    TO_CHAR(lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo', 'HH24:MI')
        || '-'
        || TO_CHAR(upper(r.periodo) AT TIME ZONE 'America/Sao_Paulo', 'HH24:MI')
                                                                           AS horario_local,
    ROUND(
        (EXTRACT(EPOCH FROM (upper(r.periodo) - lower(r.periodo))) / 3600.0)::NUMERIC,
        1
    )                                                                      AS duracao_horas,
    s.codigo                                                               AS sala_codigo,
    s.bloco,
    ts.nome                                                                AS tipo_sala,
    u.nome                                                                 AS solicitante,
    u.perfil,
    r.qtd_participantes,
    s.capacidade,
    ROUND(100.0 * r.qtd_participantes / s.capacidade, 1)                   AS lotacao_pct,
    lr.operacao                                                            AS auditoria_op,
    lr.dados_snapshot ->> 'evento'                                         AS auditoria_evento
FROM reserva r
INNER JOIN usuario u
    ON u.id = r.usuario_id
INNER JOIN sala s
    ON s.id = r.sala_id
INNER JOIN tipo_sala ts
    ON ts.id = s.tipo_sala_id
LEFT JOIN log_reserva lr
    ON lr.reserva_id = r.id
   AND lr.operacao = 'INSERT'
WHERE r.status = 'ATIVA'
  AND (r.qtd_participantes::NUMERIC / s.capacidade) >= 0.92
ORDER BY lotacao_pct DESC, lower(r.periodo) ASC, r.id ASC;
```

### Resultado obtido sobre o seed (18 linhas)

| `reserva_id` | `data_local` | `horario_local` | `duracao_horas` | `sala_codigo` | `bloco` | `tipo_sala` | `solicitante` | `perfil` | `qtd_participantes` | `capacidade` | `lotacao_pct` | `auditoria_op` | `auditoria_evento` |
| ---: | :--- | :---: | ---: | :--- | :--- | :--- | :--- | :--- | ---: | ---: | ---: | :--- | :--- |
| 12060 | `2026-12-17` | `10:00-12:00` | 2.0 | `REU-303` | Bloco D | Sala de Reunião | Camila Carvalho | `ALUNO` | 10 | 10 | 100.0% | `INSERT` | `CRIACAO` |
| 11991 | `2026-12-12` | `14:00-16:00` | 2.0 | `ESP-204` | Bloco C | Laboratório Especializado | Felipe Silva | `ALUNO` | 29 | 30 | 96.7% | `INSERT` | `CRIACAO` |
| 11987 | `2026-12-19` | `19:00-20:00` | 1.0 | `B-101` | Bloco B | Sala de Aula | Bruno Silva | `ALUNO` | 29 | 30 | 96.7% | `INSERT` | `CRIACAO` |
| 11934 | `2026-12-21` | `08:00-10:00` | 2.0 | `LAB-104` | Bloco C | Laboratório de Informática | Sofia Martins | `ALUNO` | 29 | 30 | 96.7% | `INSERT` | `CRIACAO` |
| 11997 | `2026-12-08` | `08:00-10:00` | 2.0 | `ESP-203` | Bloco C | Laboratório Especializado | Matheus Santos | `ALUNO` | 19 | 20 | 95.0% | `INSERT` | `CRIACAO` |
| 12032 | `2026-12-08` | `14:00-15:00` | 1.0 | `ESP-202` | Bloco C | Laboratório Especializado | Diego Almeida | `ALUNO` | 19 | 20 | 95.0% | `INSERT` | `CRIACAO` |
| 11867 | `2026-12-25` | `10:00-12:00` | 2.0 | `LAB-103` | Bloco C | Laboratório de Informática | Caio Souza | `ALUNO` | 38 | 40 | 95.0% | `INSERT` | `CRIACAO` |
| 12054 | `2026-12-16` | `19:00-21:00` | 2.0 | `AUD-01` | Prédio Central | Auditório | Beatriz Fernandes | `ALUNO` | 169 | 180 | 93.9% | `INSERT` | `CRIACAO` |
| 11978 | `2026-12-16` | `10:00-12:00` | 2.0 | `REU-304` | Bloco D | Sala de Reunião | Sofia Pereira | `TECNICO` | 15 | 16 | 93.8% | `INSERT` | `CRIACAO` |
| 11834 | `2026-12-06` | `08:00-10:00` | 2.0 | `LAB-101` | Bloco C | Laboratório de Informática | Prof. Carlos Eduardo Mendes | `PROFESSOR` | 28 | 30 | 93.3% | `INSERT` | `CRIACAO` |
| 11848 | `2026-12-10` | `08:00-09:00` | 1.0 | `LAB-104` | Bloco C | Laboratório de Informática | Camila Silva | `ALUNO` | 28 | 30 | 93.3% | `INSERT` | `CRIACAO` |
| 12011 | `2026-12-12` | `14:00-16:00` | 2.0 | `LAB-101` | Bloco C | Laboratório de Informática | Bruno Pereira | `ALUNO` | 28 | 30 | 93.3% | `INSERT` | `CRIACAO` |
| 11943 | `2026-12-14` | `10:00-12:00` | 2.0 | `AUD-02` | Prédio Central | Auditório | Bruno Ribeiro | `ALUNO` | 112 | 120 | 93.3% | `INSERT` | `CRIACAO` |
| 12043 | `2026-12-23` | `14:00-16:00` | 2.0 | `B-104` | Bloco B | Sala de Aula | João Pedro Lima | `ALUNO` | 56 | 60 | 93.3% | `INSERT` | `CRIACAO` |
| 12017 | `2026-12-15` | `16:00-17:00` | 1.0 | `AUD-01` | Prédio Central | Auditório | Henrique Costa | `ALUNO` | 167 | 180 | 92.8% | `INSERT` | `CRIACAO` |
| 11960 | `2026-12-16` | `10:00-12:00` | 2.0 | `A-102` | Bloco A | Sala de Aula | Caio Santos | `PROFESSOR` | 37 | 40 | 92.5% | `INSERT` | `CRIACAO` |
| 11868 | `2026-12-16` | `19:00-21:00` | 2.0 | `A-101` | Bloco A | Sala de Aula | Diego Souza | `ALUNO` | 37 | 40 | 92.5% | `INSERT` | `CRIACAO` |
| 12000 | `2026-12-14` | `14:00-15:00` | 1.0 | `A-103` | Bloco A | Sala de Aula | Patrícia Oliveira | `ALUNO` | 46 | 50 | 92.0% | `INSERT` | `CRIACAO` |

### Explicação dos resultados
- Das **202 reservas ativas futuras** do seed, **18 (8,9%)** estão agendadas com lotação igual ou superior a **92%**, exigindo atenção operacional (climatização, acessibilidade e checagem de equipamentos antes do uso).
- A reserva `12060` (`REU-303`) atinge exatamente o teto de **100,0%** (`10/10` participantes), sem jamais excedê-lo — confirmando que a regra de capacidade (`qtd_participantes <= sala.capacidade`) foi respeitada em toda a carga.
- A reserva curada `11834` do `Prof. Carlos Eduardo Mendes` na `LAB-101` (`2026-12-06`, `08:00-10:00`, `28/30 = 93,3%`) aparece na listagem com sua respectiva trilha de auditoria.
- **100% das 18 linhas** exibem `auditoria_op = INSERT` e `auditoria_evento = CRIACAO` sem duplicação de `reserva_id`, comprovando que a trigger `trg_auditar_reserva` registrou a criação de todas as reservas.

---

## 3. Consulta 2 — `GROUP BY` e `HAVING`

### Pergunta de negócio
> Entre os grupos de **bloco** e **tipo de sala** com alto volume operacional (**≥ 1.000 reservas** registradas), quais apresentam **taxa de cancelamento ≥ 14%**, indicando maior desperdício de agenda ou necessidade de confirmação prévia?

### Decisões técnicas
- Agrupamento bidimensional em `GROUP BY s.bloco, ts.nome`, combinando agregação condicional padrão SQL (`COUNT(...) FILTER (WHERE ...)`) para separar `CONCLUIDA`, `ATIVA` e `CANCELADA` em uma única varredura.
- `horas_ocupadas` e `lotacao_media_pct` aplicam `FILTER (WHERE r.status <> 'CANCELADA')`, garantindo que cancelamentos **não inflam** o tempo efetivo de uso da sala.
- A cláusula **`HAVING`** aplica dois filtros sobre métricas agregadas (`COUNT(r.id) >= 1000` e `taxa_cancelamento_pct >= 14.0`), o que **não pode ser expresso no `WHERE`** porque depende do resultado final de cada grupo.

### SQL
```sql
SELECT
    s.bloco,
    ts.nome                                                                AS tipo_sala,
    COUNT(DISTINCT s.id)                                                   AS qtd_salas,
    COUNT(r.id)                                                            AS total_reservas,
    COUNT(r.id) FILTER (WHERE r.status = 'CONCLUIDA')                      AS concluidas,
    COUNT(r.id) FILTER (WHERE r.status = 'ATIVA')                          AS ativas,
    COUNT(r.id) FILTER (WHERE r.status = 'CANCELADA')                      AS canceladas,
    ROUND(
        100.0 * COUNT(r.id) FILTER (WHERE r.status = 'CANCELADA')
        / NULLIF(COUNT(r.id), 0),
        2
    )                                                                      AS taxa_cancelamento_pct,
    ROUND(
        COALESCE(
            SUM(EXTRACT(EPOCH FROM (upper(r.periodo) - lower(r.periodo))) / 3600.0)
            FILTER (WHERE r.status <> 'CANCELADA'),
            0
        )::NUMERIC,
        2
    )                                                                      AS horas_ocupadas,
    ROUND(
        AVG(100.0 * r.qtd_participantes / s.capacidade)
        FILTER (WHERE r.status <> 'CANCELADA')::NUMERIC,
        1
    )                                                                      AS lotacao_media_pct
FROM sala s
INNER JOIN tipo_sala ts
    ON ts.id = s.tipo_sala_id
LEFT JOIN reserva r
    ON r.sala_id = s.id
GROUP BY s.bloco, ts.nome
HAVING COUNT(r.id) >= 1000
   AND (
       100.0 * COUNT(r.id) FILTER (WHERE r.status = 'CANCELADA')
       / NULLIF(COUNT(r.id), 0)
   ) >= 14.0
ORDER BY taxa_cancelamento_pct DESC, horas_ocupadas DESC;
```

### Resultado obtido sobre o seed (3 grupos filtrados de 6 totais)

| `bloco` | `tipo_sala` | `qtd_salas` | `total_reservas` | `concluidas` | `ativas` | `canceladas` | `taxa_cancelamento_pct` | `horas_ocupadas` | `lotacao_media_pct` |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Bloco C | Laboratório Especializado | 4 | 1.824 | 1.477 | 27 | 320 | **17.54%** | 2.713,00 | 65.0% |
| Bloco D | Sala de Reunião | 4 | 1.824 | 1.502 | 36 | 286 | **15.68%** | 2.546,00 | 67.2% |
| Bloco B | Sala de Aula | 4 | 2.188 | 1.832 | 35 | 321 | **14.67%** | 3.485,00 | 63.2% |

### Explicação dos resultados
- O campus possui **6 combinações** distintas de `(bloco, tipo_sala)`. A cláusula `HAVING` eliminou exatamente **3 grupos** por razões distintas e complementares:
  1. `Prédio Central / Auditório` (**591 reservas**, **27,58%** de cancelamento): apesar da maior taxa relativa de cancelamento, foi excluído pelo critério de volume (`< 1.000` reservas), evitando que eventos esporádicos distorçam prioridades operacionais de alto giro.
  2. `Bloco C / Laboratório de Informática` (**3.539 reservas**, **12,63%** de cancelamento): é o grupo mais demandado do campus (`5.628,00h` ocupadas), mas possui a menor taxa de cancelamento (`< 14%`).
  3. `Bloco A / Sala de Aula` (**2.099 reservas**, **13,96%** de cancelamento): ficou apenas `0,04` ponto percentual abaixo do limiar de `14,0%`.
- Entre os 3 grupos retidos, **`Bloco C / Laboratório Especializado`** lidera em taxa de cancelamento (**17,54%**, 320 cancelamentos em 1.824 reservas), seguido de **`Bloco D / Sala de Reunião`** (**15,68%**, mas com a maior lotação média de assentos: **67,2%**) e **`Bloco B / Sala de Aula`** (**14,67%**, maior volume absoluto de horas ocupadas entre os três: **3.485,00h**).
- A diferença nas taxas de cancelamento reflete fielmente o modelo de dados: como cancelamentos históricos ocorrem de maneira relativamente uniforme entre salas, categorias com menor probabilidade de ocupação concluída (`Laboratório Especializado` e `Sala de Reunião`) acumulam proporção mais alta de cancelamentos frente ao total.

---

## 4. Consulta 3 — Subconsulta (`EXISTS` correlacionada, escalar e tabela derivada)

### Pergunta de negócio
> Quais salas equipadas com **`Projetor Multimídia 4K`** acumularam mais horas de reservas concluídas do que a **média geral de todas as 24 salas** do campus?

### Decisões técnicas
Esta consulta emprega três formas clássicas de subconsulta, cada uma resolvendo um problema prático específico:
1. **Subconsulta correlacionada com `EXISTS` no `WHERE`:** verifica a existência do recurso `'Projetor Multimídia 4K'` na tabela associativa N:N (`sala_recurso` + `recurso`). Usar `EXISTS` em vez de um `JOIN` direto com `sala_recurso` **evita a multiplicação cartesiana (*fan-out*)** das linhas de `reserva`, que inflaria erroneamente `COUNT(r.id)` e `SUM(horas)`.
2. **Subconsulta escalar correlacionada no `SELECT`:** conta quantos tipos de recursos distintos (`qtd_recursos_distintos`) cada sala possui em `sala_recurso`, também sem causar *fan-out* na agregação de reservas.
3. **Subconsulta escalar no `HAVING` sobre tabela derivada no `FROM`:** calcula a média institucional de horas concluídas considerando **todas as 24 salas** (`LEFT JOIN reserva`), inclusive salas com menor uso ou inativas (`754,00h`), e filtra apenas as salas que superam esse benchmark.

### SQL
```sql
SELECT
    s.codigo                                                               AS sala_codigo,
    s.nome                                                                 AS sala_nome,
    s.bloco,
    ts.nome                                                                AS tipo_sala,
    s.ativa,
    s.capacidade,
    (
        SELECT COUNT(*)
        FROM sala_recurso sr_cnt
        WHERE sr_cnt.sala_id = s.id
    )                                                                      AS qtd_recursos_distintos,
    COUNT(r.id)                                                            AS reservas_concluidas,
    ROUND(
        SUM(EXTRACT(EPOCH FROM (upper(r.periodo) - lower(r.periodo))) / 3600.0)::NUMERIC,
        2
    )                                                                      AS horas_concluidas
FROM sala s
INNER JOIN tipo_sala ts
    ON ts.id = s.tipo_sala_id
INNER JOIN reserva r
    ON r.sala_id = s.id
   AND r.status = 'CONCLUIDA'
WHERE EXISTS (
    SELECT 1
    FROM sala_recurso sr
    INNER JOIN recurso rec
        ON rec.id = sr.recurso_id
    WHERE sr.sala_id = s.id
      AND rec.nome = 'Projetor Multimídia 4K'
)
GROUP BY s.id, s.codigo, s.nome, s.bloco, ts.nome, s.ativa, s.capacidade
HAVING SUM(EXTRACT(EPOCH FROM (upper(r.periodo) - lower(r.periodo))) / 3600.0) > (
    SELECT AVG(todas_salas.horas_sala)
    FROM (
        SELECT
            s2.id,
            COALESCE(
                SUM(EXTRACT(EPOCH FROM (upper(r2.periodo) - lower(r2.periodo))) / 3600.0)
                FILTER (WHERE r2.status = 'CONCLUIDA'),
                0
            ) AS horas_sala
        FROM sala s2
        LEFT JOIN reserva r2
            ON r2.sala_id = s2.id
        GROUP BY s2.id
    ) AS todas_salas
)
ORDER BY horas_concluidas DESC, s.codigo ASC;
```

### Resultado obtido sobre o seed (13 salas acima da média geral de `754,00h`)

| `sala_codigo` | `sala_nome` | `bloco` | `tipo_sala` | `ativa` | `capacidade` | `qtd_recursos_distintos` | `reservas_concluidas` | `horas_concluidas` |
| :--- | :--- | :--- | :--- | :---: | ---: | ---: | ---: | ---: |
| `LAB-105` | Laboratório de Ciência de Dados | Bloco C | Laboratório de Informática | `true` | 25 | 7 | 557 | **1.009,00** |
| `LAB-101` | Laboratório de Banco de Dados | Bloco C | Laboratório de Informática | `true` | 30 | 7 | 538 | **975,00** |
| `LAB-103` | Laboratório de Programação II | Bloco C | Laboratório de Informática | `true` | 40 | 7 | 519 | **933,00** |
| `LAB-104` | Laboratório de Engenharia SW | Bloco C | Laboratório de Informática | `true` | 30 | 7 | 513 | **928,00** |
| `LAB-102` | Laboratório de Programação I | Bloco C | Laboratório de Informática | `true` | 35 | 7 | 496 | **905,00** |
| `B-104` | Sala de Aula B-104 | Bloco B | Sala de Aula | `true` | 60 | 5 | 472 | **889,00** |
| `A-103` | Sala de Aula A-103 | Bloco A | Sala de Aula | `true` | 50 | 5 | 487 | **883,00** |
| `B-102` | Sala de Aula B-102 | Bloco B | Sala de Aula | `true` | 45 | 5 | 455 | **868,00** |
| `B-101` | Sala de Aula B-101 | Bloco B | Sala de Aula | `true` | 30 | 5 | 458 | **860,00** |
| `A-101` | Sala de Aula A-101 | Bloco A | Sala de Aula | `true` | 40 | 5 | 457 | **835,00** |
| `A-102` | Sala de Aula A-102 | Bloco A | Sala de Aula | `true` | 40 | 5 | 458 | **831,00** |
| `B-103` | Sala de Aula B-103 | Bloco B | Sala de Aula | `true` | 50 | 5 | 447 | **809,00** |
| `LAB-106` | Laboratório C-106 (Manutenção) | Bloco C | Laboratório de Informática | `false` | 20 | 7 | 419 | **799,00** |

### Explicação dos resultados
- A média geral de horas concluídas entre as 24 salas do campus é exatamente **`754,00h`**.
- Das 24 salas cadastradas, **20 possuem `Projetor Multimídia 4K`** (apenas as 4 `Salas de Reunião` do Bloco D utilizam `Quadro Interativo Digital` em vez de projetor, sendo descartadas pelo `EXISTS`).
- Entre essas 20 salas, **13 superaram a média institucional** — correspondendo a **todos os 6 Laboratórios de Informática** (`799h` a `1.009h`, com `7` recursos distintos cada) e **7 das 8 Salas de Aula** (`809h` a `889h`, com `5` recursos distintos cada).
- As **7 salas com projetor que ficaram abaixo de `754,00h`** têm justificativa direta no domínio:
  - Os 4 `Laboratórios Especializados` (`ESP-201..204`, `667h–690h` totais) e os 2 `Auditórios` (`AUD-01/02`, `386h–388h` totais) têm taxa de utilização estruturalmente menor que laboratórios de informática e salas expositivas.
  - A sala `A-104` (`ativa = false`, em reforma há 60 dias) acumulou `686,00h` concluídas e ficou abaixo da média; já o `LAB-106` (também inativo há 60 dias) tinha demanda histórica tão alta que ainda se manteve acima da média global (`799,00h`), evidenciando impacto significativo da sua indisponibilidade para o Bloco C.

---

## 5. Consulta 4 — CTE (*Common Table Expressions* encadeadas com `WITH`)

### Pergunta de negócio
> Como se comporta a **sazonalidade mensal** das reservas nos meses calendário completos do histórico, comparando **Período Letivo** e **Recesso/Férias** (janeiro, julho e dezembro) frente à média de horas concluídas de cada período?

### Decisões técnicas
- O pipeline analítico é dividido em **4 CTEs encadeadas**, tornando a lógica modular e legível sem subconsultas profundamente aninhadas:
  1. `limites_historico`: identifica dinamicamente o primeiro e o último **mês calendário completo** com reservas `CONCLUIDA`, descartando meses parciais de borda (`2025-12` e `2026-12` na data-base `2026-12-05`) para evitar distorções estatísticas — independentemente da data em que `db/seed.sql` for executado.
  2. `reservas_mensais`: agrega total de reservas, concluídas, canceladas e horas concluídas por mês local (`America/Sao_Paulo`).
  3. `meses_classificados`: rotula meses `1`, `7` e `12` como `'Recesso/Férias'` e os demais como `'Período Letivo'`, calculando a taxa mensal de cancelamento.
  4. `media_por_periodo`: calcula a média de horas concluídas por categoria de período acadêmico, permitindo o `JOIN` final com `desvio_horas_vs_periodo` e `variacao_pct`.

### SQL
```sql
WITH limites_historico AS (
    SELECT
        CASE
            WHEN EXTRACT(DAY FROM MIN(lower(periodo) AT TIME ZONE 'America/Sao_Paulo')) = 1
                THEN date_trunc('month', MIN(lower(periodo) AT TIME ZONE 'America/Sao_Paulo'))::DATE
            ELSE (date_trunc('month', MIN(lower(periodo) AT TIME ZONE 'America/Sao_Paulo')) + INTERVAL '1 month')::DATE
        END AS primeiro_mes_completo,
        date_trunc('month', (MAX(lower(periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE + 1))::DATE
            AS limite_superior_exclusivo
    FROM reserva
    WHERE status = 'CONCLUIDA'
),
reservas_mensais AS (
    SELECT
        date_trunc('month', lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE AS mes_ref,
        EXTRACT(MONTH FROM lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::INT   AS num_mes,
        COUNT(*)                                                                     AS total_reservas,
        COUNT(*) FILTER (WHERE r.status = 'CONCLUIDA')                               AS concluidas,
        COUNT(*) FILTER (WHERE r.status = 'CANCELADA')                               AS canceladas,
        ROUND(
            SUM(EXTRACT(EPOCH FROM (upper(r.periodo) - lower(r.periodo))) / 3600.0)
            FILTER (WHERE r.status = 'CONCLUIDA')::NUMERIC,
            2
        )                                                                            AS horas_concluidas
    FROM reserva r
    CROSS JOIN limites_historico lh
    WHERE r.status IN ('CONCLUIDA', 'CANCELADA')
      AND (lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE >= lh.primeiro_mes_completo
      AND (lower(r.periodo) AT TIME ZONE 'America/Sao_Paulo')::DATE <  lh.limite_superior_exclusivo
    GROUP BY 1, 2
),
meses_classificados AS (
    SELECT
        TO_CHAR(mes_ref, 'YYYY-MM')                                                  AS ano_mes,
        CASE
            WHEN num_mes IN (1, 7, 12) THEN 'Recesso/Férias'
            ELSE 'Período Letivo'
        END                                                                          AS periodo_academico,
        total_reservas,
        concluidas,
        canceladas,
        ROUND(100.0 * canceladas / NULLIF(total_reservas, 0), 2)                     AS taxa_cancelamento_pct,
        horas_concluidas
    FROM reservas_mensais
),
media_por_periodo AS (
    SELECT
        periodo_academico,
        ROUND(AVG(horas_concluidas), 2)                                              AS media_horas_periodo,
        ROUND(AVG(taxa_cancelamento_pct), 2)                                         AS media_cancelamento_periodo_pct
    FROM meses_classificados
    GROUP BY periodo_academico
)
SELECT
    mc.ano_mes,
    mc.periodo_academico,
    mc.total_reservas,
    mc.concluidas,
    mc.canceladas,
    mc.taxa_cancelamento_pct,
    mc.horas_concluidas,
    mp.media_horas_periodo,
    ROUND(mc.horas_concluidas - mp.media_horas_periodo, 2)                           AS desvio_horas_vs_periodo,
    ROUND(
        100.0 * (mc.horas_concluidas - mp.media_horas_periodo)
        / NULLIF(mp.media_horas_periodo, 0),
        1
    )                                                                                AS variacao_pct
FROM meses_classificados mc
INNER JOIN media_por_periodo mp
    ON mp.periodo_academico = mc.periodo_academico
ORDER BY mc.ano_mes ASC;
```

### Resultado obtido sobre o seed (11 meses calendário completos: `2026-01` a `2026-11`)

| `ano_mes` | `periodo_academico` | `total_reservas` | `concluidas` | `canceladas` | `taxa_cancelamento_pct` | `horas_concluidas` | `media_horas_periodo` | `desvio_horas_vs_periodo` | `variacao_pct` |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `2026-01` | Recesso/Férias | 844 | 674 | 170 | **20.14%** | 1.250,00 | 1.202,50 | +47,50 | +4.0% |
| `2026-02` | Período Letivo | 973 | 828 | 145 | 14.90% | 1.457,00 | 1.612,33 | -155,33 | **-9.6%** |
| `2026-03` | Período Letivo | 1.070 | 912 | 158 | 14.77% | 1.679,00 | 1.612,33 | +66,67 | +4.1% |
| `2026-04` | Período Letivo | 1.063 | 904 | 159 | 14.96% | 1.632,00 | 1.612,33 | +19,67 | +1.2% |
| `2026-05` | Período Letivo | 1.098 | 939 | 159 | 14.48% | **1.701,00** | 1.612,33 | +88,67 | **+5.5%** |
| `2026-06` | Período Letivo | 1.094 | 937 | 157 | 14.35% | 1.696,00 | 1.612,33 | +83,67 | +5.2% |
| `2026-07` | Recesso/Férias | 775 | 631 | 144 | **18.58%** | 1.155,00 | 1.202,50 | -47,50 | -4.0% |
| `2026-08` | Período Letivo | 1.078 | 929 | 149 | 13.82% | 1.652,00 | 1.612,33 | +39,67 | +2.5% |
| `2026-09` | Período Letivo | 1.053 | 907 | 146 | 13.87% | 1.643,00 | 1.612,33 | +30,67 | +1.9% |
| `2026-10` | Período Letivo | 1.037 | 905 | 132 | **12.73%** | 1.609,00 | 1.612,33 | -3,33 | -0.2% |
| `2026-11` | Período Letivo | 947 | 806 | 141 | 14.89% | 1.442,00 | 1.612,33 | -170,33 | **-10.6%** |

### Explicação dos resultados
- **Contraste claro entre períodos acadêmicos:** a média mensal de horas concluídas no **Período Letivo (`1.612,33h`)** é **34,1% superior** à de **Recesso/Férias (`1.202,50h`)** — ou seja, meses de férias caem cerca de **25,4%** em volume efetivo de uso, enquanto a taxa de cancelamento sobe de **13%–15%** para **18,6%–20,1%**.
- **Pico de utilização:** **maio (`2026-05`)** registra o maior volume do ano com **1.701,00h concluídas** (+5,5% acima da média letiva) e 939 reservas concluídas, seguido de perto por **junho (`2026-06`, 1.696,00h)**.
- **Explicação das duas quedas dentro do Período Letivo:**
  1. **`2026-02` (`-9,6%`, `1.457,00h`):** efeito de calendário — fevereiro tem apenas 28 dias (menos dias úteis de segunda a sábado do que meses de 30–31 dias).
  2. **`2026-11` (`-10,6%`, `1.442,00h`):** efeito operacional real refletido nos dados do seed — as salas `A-104` e `LAB-106` foram inativadas nos últimos 60 dias e o auditório `AUD-02` permaneceu sem reservas no mês anterior.

---

## 6. Consulta 5 — Window Function (`RANK() OVER`, `SUM() OVER`, `FIRST_VALUE() OVER`)

### Pergunta de negócio
> Qual o **ranking de ocupação** (horas válidas: `ATIVA` + `CONCLUIDA`) de cada uma das **24 salas** dentro da sua própria categoria (`tipo_sala`) e no ranking geral do campus, qual a **participação percentual** de cada sala na categoria e qual a **diferença de horas para a sala líder** do mesmo tipo?

### Decisões técnicas
- A CTE `resumo_salas` agrega os dados no grão de 1 linha por sala (usando `LEFT JOIN reserva` para garantir que nenhuma sala desapareça mesmo com 0 reservas).
- Sobre esse conjunto, **quatro funções de janela** operam simultaneamente sem colapsar as 24 linhas:
  - `RANK() OVER (PARTITION BY tipo_sala ORDER BY horas_ocupadas DESC)`: posição da sala dentro do seu `tipo_sala`.
  - `RANK() OVER (ORDER BY horas_ocupadas DESC)`: posição global da sala no campus inteiro.
  - `SUM(horas_ocupadas) OVER (PARTITION BY tipo_sala)`: denominador dinâmico por categoria para calcular a participação percentual (`participacao_tipo_pct`), cuja soma fecha em **100%** por tipo.
  - `FIRST_VALUE(horas_ocupadas) OVER (PARTITION BY tipo_sala ORDER BY horas_ocupadas DESC)`: identifica a carga horária da líder da categoria para calcular o gap `dif_para_lider_tipo`.

### SQL
```sql
WITH resumo_salas AS (
    SELECT
        s.id                                                               AS sala_id,
        s.codigo                                                           AS sala_codigo,
        s.bloco,
        ts.nome                                                            AS tipo_sala,
        s.ativa,
        COUNT(r.id) FILTER (WHERE r.status <> 'CANCELADA')                 AS reservas_validas,
        ROUND(
            COALESCE(
                SUM(EXTRACT(EPOCH FROM (upper(r.periodo) - lower(r.periodo))) / 3600.0)
                FILTER (WHERE r.status <> 'CANCELADA'),
                0
            )::NUMERIC,
            2
        )                                                                  AS horas_ocupadas
    FROM sala s
    INNER JOIN tipo_sala ts
        ON ts.id = s.tipo_sala_id
    LEFT JOIN reserva r
        ON r.sala_id = s.id
    GROUP BY s.id, s.codigo, s.bloco, ts.nome, s.ativa
)
SELECT
    tipo_sala,
    RANK() OVER (
        PARTITION BY tipo_sala
        ORDER BY horas_ocupadas DESC
    )                                                                      AS rank_no_tipo,
    RANK() OVER (
        ORDER BY horas_ocupadas DESC
    )                                                                      AS rank_geral,
    sala_codigo,
    bloco,
    ativa,
    reservas_validas,
    horas_ocupadas,
    ROUND(
        100.0 * horas_ocupadas
        / NULLIF(SUM(horas_ocupadas) OVER (PARTITION BY tipo_sala), 0),
        2
    )                                                                      AS participacao_tipo_pct,
    ROUND(
        horas_ocupadas - FIRST_VALUE(horas_ocupadas) OVER (
            PARTITION BY tipo_sala
            ORDER BY horas_ocupadas DESC
        ),
        2
    )                                                                      AS dif_para_lider_tipo
FROM resumo_salas
ORDER BY tipo_sala ASC, rank_no_tipo ASC, sala_codigo ASC;
```

### Resultado obtido sobre o seed (todas as 24 salas ranqueadas)

| `tipo_sala` | `rank_no_tipo` | `rank_geral` | `sala_codigo` | `bloco` | `ativa` | `reservas_validas` | `horas_ocupadas` | `participacao_tipo_pct` | `dif_para_lider_tipo` |
| :--- | :---: | :---: | :--- | :--- | :---: | ---: | ---: | ---: | ---: |
| Auditório | **1** | 23 | `AUD-01` | Prédio Central | `true` | 216 | 388,00 | 50.13% | 0,00 |
| Auditório | **2** | 24 | `AUD-02` | Prédio Central | `true` | 212 | 386,00 | 49.87% | -2,00 |
| Laboratório Especializado | **1** | 14 | `ESP-201` | Bloco C | `true` | 377 | 690,00 | 25.43% | 0,00 |
| Laboratório Especializado | **2** | 16 | `ESP-204` | Bloco C | `true` | 387 | 681,00 | 25.10% | -9,00 |
| Laboratório Especializado | **3** | 17 | `ESP-203` | Bloco C | `true` | 371 | 675,00 | 24.88% | -15,00 |
| Laboratório Especializado | **4** | 18 | `ESP-202` | Bloco C | `true` | 369 | 667,00 | 24.59% | -23,00 |
| Laboratório de Informática | **1** | **1** | `LAB-105` | Bloco C | `true` | 565 | **1.023,00** | 18.18% | 0,00 |
| Laboratório de Informática | **2** | **2** | `LAB-101` | Bloco C | `true` | 553 | 997,00 | 17.71% | -26,00 |
| Laboratório de Informática | **3** | **3** | `LAB-103` | Bloco C | `true` | 530 | 951,00 | 16.90% | -72,00 |
| Laboratório de Informática | **4** | **4** | `LAB-104` | Bloco C | `true` | 521 | 940,00 | 16.70% | -83,00 |
| Laboratório de Informática | **5** | **5** | `LAB-102` | Bloco C | `true` | 504 | 918,00 | 16.31% | -105,00 |
| Laboratório de Informática | **6** | 13 | `LAB-106` | Bloco C | `false` | 419 | 799,00 | 14.20% | **-224,00** |
| Sala de Aula | **1** | 6 | `B-104` | Bloco B | `true` | 479 | 900,00 | 13.29% | 0,00 |
| Sala de Aula | **2** | 7 | `A-103` | Bloco A | `true` | 495 | 897,00 | 13.25% | -3,00 |
| Sala de Aula | **3** | 8 | `B-102` | Bloco B | `true` | 462 | 879,00 | 12.98% | -21,00 |
| Sala de Aula | **4** | 9 | `B-101` | Bloco B | `true` | 467 | 875,00 | 12.92% | -25,00 |
| Sala de Aula | **5** | 10 | `A-102` | Bloco A | `true` | 471 | 852,00 | 12.58% | -48,00 |
| Sala de Aula | **6** | 11 | `A-101` | Bloco A | `true` | 468 | 851,00 | 12.57% | -49,00 |
| Sala de Aula | **7** | 12 | `B-103` | Bloco B | `true` | 459 | 831,00 | 12.27% | -69,00 |
| Sala de Aula | **8** | 15 | `A-104` | Bloco A | `false` | 372 | 686,00 | 10.13% | **-214,00** |
| Sala de Reunião | **1** | 19 | `REU-304` | Bloco D | `true` | 399 | 651,00 | 25.57% | 0,00 |
| Sala de Reunião | **2** | 20 | `REU-302` | Bloco D | `true` | 387 | 639,00 | 25.10% | -12,00 |
| Sala de Reunião | **3** | 21 | `REU-301` | Bloco D | `true` | 373 | 637,00 | 25.02% | -14,00 |
| Sala de Reunião | **4** | 22 | `REU-303` | Bloco D | `true` | 379 | 619,00 | 24.31% | -32,00 |

### Explicação dos resultados
- **Domínio absoluto dos Laboratórios de Informática:** os 5 laboratórios ativos (`LAB-105`, `LAB-101`, `LAB-103`, `LAB-104`, `LAB-102`) ocupam integralmente o **Top 5 geral** do campus (`918h` a `1.023h`), liderados pelo `LAB-105` (`1.023,00h`, `18,18%` da categoria).
- **Impacto mensurável das salas inativas (soft delete):** tanto `LAB-106` (`-224,00h` vs. `LAB-105`, última do seu tipo) quanto `A-104` (`-214,00h` vs. `B-104`, última das salas de aula) destacam-se visualmente na coluna `dif_para_lider_tipo` por estarem interditadas há 60 dias.
- **Horas ocupadas vs. contagem simples de reservas:** note que `ESP-201` (`377` reservas, `690,00h`) supera `ESP-204` (`387` reservas, `681,00h`), e `B-104` (`479` reservas, `900,00h`) supera `A-103` (`495` reservas, `897,00h`). Isso demonstra por que ranquear por **duração efetiva** (usando `upper(periodo) - lower(periodo)`) captura melhor o uso real do espaço do que contar apenas quantidade de agendamentos.
- **Equilíbrio entre salas ativas da mesma categoria:** exceto pelas duas salas inativas, a participação percentual dentro de cada tipo é homogênea (ex.: `~25%` para cada um dos 4 laboratórios especializados e das 4 salas de reunião; `50,13%` vs. `49,87%` entre `AUD-01` e `AUD-02`).

---

## 7. Como Reproduzir e Validar via Docker

### Pré-requisitos
Banco `trabalho_db` em execução com [`db/curupira_schema.sql`](../../db/curupira_schema.sql), [`db/log_reserva_trigger.sql`](../../db/log_reserva_trigger.sql) e [`db/seed.sql`](../../db/seed.sql) aplicados.

### Comandos (PowerShell — Windows)
```powershell
# 1. Executar as cinco consultas analíticas (somente leitura)
Get-Content db/consultas_analiticas.sql -Raw -Encoding UTF8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db

# 2. Executar as asserções automatizadas de consistência das cinco consultas
Get-Content db/test_consultas_analiticas.sql -Raw -Encoding UTF8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db
```

### Comandos (Bash — Linux/macOS)
```bash
# 1. Executar as cinco consultas analíticas (somente leitura)
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db/consultas_analiticas.sql

# 2. Executar as asserções automatizadas de consistência das cinco consultas
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db/test_consultas_analiticas.sql
```

### Saída esperada da validação automatizada
```text
NOTICE:  OK [Consultas Analíticas #10]: Q1(JOIN)=18 linhas | Q2(GROUP BY/HAVING)=3/6 grupos | Q3(Subconsulta)=13 salas (> 754.00h) | Q4(CTE)=11 meses (letivo=1612.33h vs recesso=1202.50h) | Q5(Window)=24 salas ranqueadas em 5 categorias.
DO
```
