# Documentação das Triggers de Regras de Negócio (`reserva`)

**Arquivos relacionados:**
- Definição das triggers e índice parcial: [`db/regras_negocio_reserva_triggers.sql`](../../db/regras_negocio_reserva_triggers.sql)
- Roteiro de testes automatizados em SQL direto: [`tests/test_regras_negocio_reserva_triggers.sql`](../../tests/test_regras_negocio_reserva_triggers.sql)
- Schema principal do banco (`main`): [`db/curupira_schema.sql`](../../db/curupira_schema.sql)
- Auditoria de reservas (`main`): [`db/log_reserva_trigger.sql`](../../db/log_reserva_trigger.sql)

---

## 1. Visão Geral e Justificativa Arquitetural

As regras operacionais de agendamento do sistema **Curupira** são aplicadas diretamente no núcleo **PostgreSQL** por meio de **3 triggers `BEFORE INSERT OR UPDATE`** na tabela `reserva`:

1. **`trg_reserva_01_capacidade_e_elegibilidade`** — Garante que a sala e o usuário estejam ativos (`sala.ativa = TRUE`, `usuario.ativo = TRUE`) e que `reserva.qtd_participantes` não ultrapasse `sala.capacidade`.
2. **`trg_reserva_02_duracao_maxima`** — Garante que o intervalo `reserva.periodo` seja finito e positivo, e que sua duração não ultrapasse `tipo_sala.duracao_maxima_horas`.
3. **`trg_reserva_03_limite_ativas_futuras`** — Limita cada usuário a no máximo **3** reservas simultaneamente com `status = 'ATIVA'` e término no futuro (`upper(periodo) > clock_timestamp()`).

### Por que implementar via Trigger (e não via `CHECK` ou código de aplicação)?
- **Limitação de `CHECK` constraints:** No PostgreSQL, uma `CHECK` constraint só pode inspecionar colunas da própria linha. Validar `sala.capacidade`, `sala.ativa`, `usuario.ativo`, `tipo_sala.duracao_maxima_horas` exige junção com outras tabelas (`sala`, `tipo_sala`, `usuario`), e validar o máximo de 3 reservas por usuário exige agregação (`COUNT(*)`) sobre múltiplas linhas de `reserva`.
- **Fonte única de verdade (sem duplicação na aplicação):** Ao aplicar as regras no SGBD com `RAISE EXCEPTION`, qualquer `INSERT` ou `UPDATE` inválido é bloqueado mesmo quando executado via SQL direto, migrações, scripts administrativos ou múltiplos clientes concorrentes — dispensando a duplicação dessa lógica na camada Python.

---

## 2. Contrato dos Campos Utilizados

As triggers operam exclusivamente sobre os campos já definidos em `db/curupira_schema.sql`:

| Tabela | Coluna | Tipo | Papel no Contrato das Regras |
| :--- | :--- | :--- | :--- |
| `reserva` | `id` | `SERIAL` | Ignora a própria linha (`r.id <> NEW.id`) durante `UPDATE` na contagem do limite por usuário. |
| `reserva` | `usuario_id` | `INT NOT NULL` | Identifica o solicitante para verificar `usuario.ativo` e contabilizar o limite de 3 reservas. |
| `reserva` | `sala_id` | `INT NOT NULL` | Identifica a sala para verificar `sala.ativa`, `sala.capacidade` e `tipo_sala.duracao_maxima_horas`. |
| `reserva` | `periodo` | `TSTZRANGE NOT NULL` | Intervalo da reserva; `upper(periodo) - lower(periodo)` define a duração e `upper(periodo) > clock_timestamp()` define se ainda está vigente/futura. |
| `reserva` | `qtd_participantes` | `INT NOT NULL` | Quantidade de pessoas informada; deve satisfazer `qtd_participantes <= sala.capacidade`. |
| `reserva` | `status` | `status_reserva_enum` | Regras de disponibilidade, capacidade, duração máxima e limite por usuário só bloqueiam linhas com `NEW.status = 'ATIVA'`; a validação de `periodo` não nulo, não vazio e finito (`trg_reserva_02_duracao_maxima`) executa para **qualquer** status (`ATIVA`, `CANCELADA`, `CONCLUIDA`), permitindo transições válidas de cancelamento e conclusão. |
| `sala` | `capacidade` | `INT NOT NULL` | Limite superior de participantes aceito pela sala (`1..500`). |
| `sala` | `ativa` | `BOOLEAN NOT NULL` | Impede novas reservas ativas ou transferências para salas desativadas (`FALSE`). |
| `tipo_sala` | `duracao_maxima_horas` | `INT NOT NULL` | Teto de duração por reserva para salas daquele tipo (`1..12` horas). |
| `usuario` | `ativo` | `BOOLEAN NOT NULL` | Impede novas reservas ativas ou transferências para usuários inativos (`FALSE`). |

---

## 3. Ordem de Execução e Fluxo das Triggers

No PostgreSQL, triggers `BEFORE` de um mesmo evento executam em **ordem alfabética** pelo nome da trigger. Os nomes `trg_reserva_01_*`, `trg_reserva_02_*` e `trg_reserva_03_*` impõem uma sequência determinística:

```mermaid
flowchart TD
    A["INSERT ou UPDATE em reserva"] --> B{"NEW.status = 'ATIVA'?"}
    B -->|Não - CANCELADA / CONCLUIDA| D2["02: trg_reserva_02_duracao_maxima<br/>Valida periodo não nulo, não vazio e finito<br/>(pula 01, duração máxima e 03)"]
    D2 -->|Violação| ERR2["RAISE EXCEPTION"]
    D2 -->|OK| F["Grava linha e dispara constraints/AFTER triggers<br/>(ex: trg_auditar_reserva)"]
    B -->|Sim| C["01: trg_reserva_01_capacidade_e_elegibilidade<br/>sala.ativa? usuario.ativo?<br/>qtd_participantes <= sala.capacidade?"]
    C -->|Violação| ERR1["RAISE EXCEPTION"]
    C -->|OK| D["02: trg_reserva_02_duracao_maxima<br/>periodo finito e > 0?<br/>duracao <= tipo_sala.duracao_maxima_horas?"]
    D -->|Violação| ERR2
    D -->|OK| E["03: trg_reserva_03_limite_ativas_futuras<br/>Trava pg_advisory_xact_lock por usuario_id<br/>COUNT reservas ATIVA com upper(periodo) > agora < 3?"]
    E -->|Violação| ERR3["RAISE EXCEPTION"]
    E -->|OK| F
```

### Integração com `trg_auditar_reserva`
Como as três triggers são **`BEFORE`**, qualquer violação aborta a operação antes da gravação na tabela `reserva` e antes da execução da trigger `AFTER` de auditoria (`trg_auditar_reserva`). Tentativas bloqueadas não geram registros indevidos em `log_reserva`.

---

## 4. Detalhamento de Cada Regra

### 4.1. Regra 1 — Capacidade da sala e elegibilidade (`trg_reserva_01_capacidade_e_elegibilidade`)
- **Função:** `fn_validar_capacidade_e_elegibilidade_reserva()`
- **Condições verificadas quando `NEW.status = 'ATIVA'`:**
  1. Se for criação (`INSERT`), reativação (`OLD.status <> 'ATIVA'`) ou troca de `sala_id`, exige `sala.ativa = TRUE`.
  2. Exige `NEW.qtd_participantes <= sala.capacidade`.
  3. Se for criação (`INSERT`), reativação (`OLD.status <> 'ATIVA'`) ou troca de `usuario_id`, exige `usuario.ativo = TRUE`.
- **Degradação limpa para FK:** Caso `sala_id` ou `usuario_id` não exista, a função retorna `NEW` para que a `FOREIGN KEY` nativa (`fk_reserva_sala` / `fk_reserva_usuario`) dispare o erro referencial padrão (`23503`).
- **Mensagens de erro:**
  - `Regra de disponibilidade violada: a sala "..." (...) está inativa e não pode receber reservas ativas.`
  - `Regra de capacidade violada: a reserva solicita ... participante(s), mas a sala "..." (...) suporta no máximo ....`
  - `Regra de elegibilidade violada: o usuário "..." (id=...) está inativo e não pode possuir novas reservas ativas.`

### 4.2. Regra 2 — Duração máxima por tipo de sala (`trg_reserva_02_duracao_maxima`)
- **Função:** `fn_validar_duracao_maxima_reserva()`
- **Por que valida limites do `TSTZRANGE` (para qualquer `status`):** Mesmo após o endurecimento de `ck_reserva_periodo_valido` com `lower_inf`, `upper_inf` e `isfinite`, validar `NEW.periodo IS NULL`, `isempty(NEW.periodo)`, `lower_inf(NEW.periodo)`, `upper_inf(NEW.periodo)`, `NOT isfinite(lower(NEW.periodo))` e `NOT isfinite(upper(NEW.periodo))` antes do retorno antecipado de `NEW.status <> 'ATIVA'` garante erro padronizado (`Regra de período violada`) tanto para limites abertos (`NULL`) quanto para timestamps `'±infinity'`, independentemente do status (`ATIVA`, `CANCELADA` ou `CONCLUIDA`). A verificação de duração positiva e teto por tipo de sala segue restrita a `NEW.status = 'ATIVA'`.
- **Cálculo:**
  ```sql
  v_duracao := upper(NEW.periodo) - lower(NEW.periodo);
  v_duracao_maxima := make_interval(hours => v_duracao_maxima_horas);
  IF v_duracao > v_duracao_maxima THEN
      RAISE EXCEPTION ...
  END IF;
  ```
- **Limite exato:** Uma reserva de exatamente `4 hours` em um `tipo_sala` com `duracao_maxima_horas = 4` é **permitida** (`4 hours > 4 hours` é falso). Qualquer excedente (ex.: `4 hours 1 minute`) é bloqueado no `INSERT` e no `UPDATE` (seja aumentando `periodo`, seja trocando `sala_id` para um tipo com teto menor).

### 4.3. Regra 3 — Limite de até 3 reservas ativas futuras por usuário (`trg_reserva_03_limite_ativas_futuras`)
- **Função:** `fn_validar_limite_reservas_ativas_futuras()`
- **Definição de reserva ativa futura:** Registro com `status = 'ATIVA'` e `upper(periodo) > clock_timestamp()` (reservas em curso ou futuras cujo término ainda não ocorreu). Reservas passadas (`upper(periodo) <= clock_timestamp()`), `'CANCELADA'` ou `'CONCLUIDA'` **não** consomem a cota.
- **Proteção no `UPDATE`:** A cláusula `AND (TG_OP = 'INSERT' OR r.id <> NEW.id)` evita que a própria linha atualizada seja contada duas vezes quando o usuário já está no limite de 3 e edita campos como `finalidade`, `qtd_participantes` ou `periodo`. Por outro lado, reativar uma reserva `'CANCELADA'`, trazer uma reserva passada para o futuro ou transferir `usuario_id` para quem já possui 3 ativas futuras é bloqueado.
- **Proteção contra concorrência:**
  - Antes da contagem, a função adquire `pg_advisory_xact_lock(hashtext('fn_validar_limite_reservas_ativas_futuras'), NEW.usuario_id)`.
  - Isso serializa apenas transações concorrentes do **mesmo usuário** durante a transação corrente (liberada automaticamente no `COMMIT`/`ROLLBACK`), evitando que duas sessões simultâneas em `READ COMMITTED` leiam `COUNT(*) = 2` e insiram a 3ª e a 4ª reservas ao mesmo tempo.
- **Índice de suporte:** `idx_reserva_usuario_ativas` em `reserva (usuario_id) WHERE status = 'ATIVA'`.

---

## 5. Cobertura de Testes (Válido, Limite e Violação)

O script [`tests/test_regras_negocio_reserva_triggers.sql`](../../tests/test_regras_negocio_reserva_triggers.sql) executa tudo em transação com `ROLLBACK` ao final:

| Regra | Caso Válido | Caso Limite | Casos de Violação (`INSERT` e `UPDATE`) |
| :--- | :--- | :--- | :--- |
| **1. Capacidade e Elegibilidade** | 15 participantes em sala de 30; `UPDATE` de `finalidade` após desativação da sala/usuário; cancelamento permitido | 30 participantes em sala de 30 (`UPDATE`) | `INSERT` com 31; `UPDATE` para 31; `UPDATE` trocando para sala de 10; `INSERT` em sala inativa; `INSERT` para usuário inativo; `UPDATE` trocando `sala_id`/`usuario_id` para registro inativo |
| **2. Duração Máxima** | 2h em sala de máx. 4h | 4h exatas em sala de máx. 4h (`UPDATE`); 2h exatas em sala de máx. 2h (`INSERT`) | `INSERT` de 4h01min; `INSERT` com fim aberto (`NULL`) ou `'±infinity'` em `ATIVA`, `CANCELADA` e `CONCLUIDA`; `UPDATE` de `periodo` para 5h ou infinito/`'infinity'` em `CANCELADA`; `UPDATE` trocando para sala de máx. 2h |
| **3. Limite de 3 Ativas Futuras** | 1ª e 2ª ativas futuras; passada/cancelada/concluída não contam; `UPDATE` na 3ª; nova vaga após cancelar 1 | 3ª reserva ativa futura permitida | `INSERT` da 4ª; `UPDATE` reativando `'CANCELADA'`; `UPDATE` movendo passada para o futuro; `UPDATE` transferindo `usuario_id` para quem já tem 3 |

---

## 6. Como Executar via Docker

> [!IMPORTANT]
> No **Windows PowerShell 5.1**, `Get-Content arquivo.sql -Raw | docker compose exec -T db psql ...` lê e envia o stream em Windows-1252/ASCII por padrão, gravando mensagens `RAISE EXCEPTION` com mojibake (`duraÃ§Ã£o`, `usuÃ¡rio`) e quebrando validações de texto em UTF-8. Utilize redirecionamento binário via `cmd /c`, **Git Bash** ou **PowerShell 7+ (`pwsh`)**.

### Windows (`cmd /c` a partir do PowerShell ou Prompt de Comando)

```powershell
# 1. Subir o PostgreSQL (caso ainda não esteja rodando)
if (-not (Test-Path .env)) { Copy-Item .env.example .env }
docker compose up -d

# 2. Garantir que o schema principal esteja aplicado (leitura direta do arquivo na main)
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db\curupira_schema.sql"

# 3. Instalar as triggers de regras de negócio (UTF-8 preservado)
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db\regras_negocio_reserva_triggers.sql"

# 4. Rodar o roteiro de testes (válido, limite e violação)
cmd /c "docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < tests\test_regras_negocio_reserva_triggers.sql"
```

### Git Bash / Linux / macOS (`bash`)

```bash
# 1. Subir o PostgreSQL (caso ainda não esteja rodando)
[ -f .env ] || cp .env.example .env
docker compose up -d

# 2. Aplicar o schema principal (caso o banco ainda esteja vazio)
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db/curupira_schema.sql

# 3. Instalar as triggers de regras de negócio
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < db/regras_negocio_reserva_triggers.sql

# 4. Rodar o roteiro de testes (válido, limite e violação)
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db < tests/test_regras_negocio_reserva_triggers.sql
```

### PowerShell 7+ (`pwsh`)

No **PowerShell 7+**, o encoding padrão de entrada/saída é UTF-8 sem BOM (`-Encoding utf8`), permitindo o pipeline com `Get-Content`:

```powershell
Get-Content db/curupira_schema.sql -Raw -Encoding utf8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db
Get-Content db/regras_negocio_reserva_triggers.sql -Raw -Encoding utf8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db
Get-Content tests/test_regras_negocio_reserva_triggers.sql -Raw -Encoding utf8 | docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d trabalho_db
```
