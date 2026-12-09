# Demonstração de Disputa de Reserva em Duas Sessões Simultâneas

**Arquivos relacionados:**
- Roteiro automatizado e demonstração concorrente: [`tests/test_concorrencia_reservas.py`](../../tests/test_concorrencia_reservas.py)
- Schema base e constraint `ex_reserva_sem_conflito`: [`db/curupira_schema.sql`](../../db/curupira_schema.sql)
- Documentação da constraint GiST: [`docs/constraints/reserva_conflito_gist.md`](../constraints/reserva_conflito_gist.md)
- Documentação das funções transacionais: [`docs/functions/reserva_functions.md`](../functions/reserva_functions.md)

---

## 1. Objetivo

Comprovar de forma reproduzível que, quando **duas sessões independentes** no PostgreSQL tentam reservar a **mesma sala em períodos sobrepostos**, a proteção ocorre diretamente no SGBD:
- **Somente uma reserva ativa persiste** (inclusive após o `COMMIT` das transações);
- **A sessão concorrente falha** por conflito na constraint `ex_reserva_sem_conflito` (`SQLSTATE 23P01`), sem persistência parcial na tabela `reserva` nem na auditoria `log_reserva`.

---

## 2. Como Funcionam Transações e a Constraint `EXCLUDE`

### 2.1. Por que `SELECT` prévio na aplicação não resolve concorrência (TOCTOU)

No nível de isolamento padrão do PostgreSQL (**`READ COMMITTED`**), cada comando enxerga apenas dados **já confirmados (`COMMIT`)** no instante em que inicia. Se duas sessões executassem `SELECT ... FROM reserva WHERE sala_id = 1 AND periodo && ...` antes de inserir:
1. Ambas leriam `0` conflitos simultaneamente;
2. Ambas prosseguiriam para o `INSERT`;
3. Sem proteção estrutural no banco, **ambas gravariam reservas conflitantes** (*Time-Of-Check to Time-Of-Use*).

### 2.2. Como `EXCLUDE USING gist` arbitra duas sessões simultâneas

Na tabela `reserva` ([`db/curupira_schema.sql`](../../db/curupira_schema.sql)):

```sql
CONSTRAINT ex_reserva_sem_conflito
    EXCLUDE USING gist (
        sala_id WITH =,
        periodo WITH &&
    ) WHERE (status = 'ATIVA')
```

- **`btree_gist` + `sala_id WITH =` + `periodo WITH &&`:** combina igualdade escalar (`INT`) e sobreposição temporal (`TSTZRANGE`) em um único índice GiST.
- **Predicado parcial `WHERE (status = 'ATIVA')`:** apenas reservas ativas bloqueiam novos agendamentos; cancelamentos (`'CANCELADA'`) e conclusões (`'CONCLUIDA'`) liberam o horário automaticamente.
- **Serialização por lock de transação no índice GiST:**
  1. Quando a **Sessão A** executa `INSERT INTO reserva` (ou `criar_reserva(...)`) dentro de `BEGIN`, sua tupla é inserida no heap e no índice GiST com o identificador da transação (`XID_A`), ainda não confirmada.
  2. Quando a **Sessão B** tenta inserir um período sobreposto para a mesma sala antes do `COMMIT` de A, o índice GiST detecta a entrada conflitante de `XID_A` em andamento e coloca a Sessão B em **espera (`ShareLock` no `transactionid` de A)**.
  3. **Se a Sessão A fizer `COMMIT`:** a Sessão B é desbloqueada, reavalia a constraint sobre a tupla agora confirmada e **falha imediatamente com `SQLSTATE 23P01` (`exclusion_violation`)** na constraint `ex_reserva_sem_conflito`.
  4. **Se a Sessão A fizer `ROLLBACK`:** o bloqueio é liberado, o registro de A é descartado e a Sessão B conclui o `INSERT` e seu `COMMIT` com sucesso.

> **Observação sobre corrida no mesmo microssegundo:** quando duas sessões executam `INSERT` no índice GiST exatamente no mesmo instante, antes que uma finalize a verificação da outra, ambas podem aguardar mutuamente o `XID` uma da outra. Após `deadlock_timeout` (~1s), o detector de deadlock do PostgreSQL aborta uma das transações com `SQLSTATE 40P01` (`deadlock_detected`) e libera a outra para confirmar o `COMMIT`. Em ambos os desfechos (`23P01` ou `40P01`), **apenas uma reserva ativa persiste**.

### 2.3. Fluxo Temporal da Disputa

```mermaid
sequenceDiagram
    participant SA as Sessão A (BEGIN)
    participant PG as PostgreSQL (Heap + GiST EXCLUDE)
    participant SB as Sessão B (BEGIN)

    SA->>PG: INSERT / criar_reserva(sala=1, [14:00, 16:00))
    PG-->>SA: Tupla inserida na transação XID_A (ainda sem COMMIT)
    SB->>PG: INSERT / criar_reserva(sala=1, [15:00, 17:00))
    PG--xSB: Detecta XID_A ativo no índice GiST -> BLOQUEIA aguardando XID_A
    SA->>PG: COMMIT
    PG-->>SA: Reserva A confirmada (ATIVA) + log_reserva gravado
    PG--xSB: Desbloqueia e reavalia ex_reserva_sem_conflito -> ERRO 23P01
    SB->>PG: ROLLBACK
```

---

## 3. Roteiro Reproduzível Manual (Dois Terminais `psql`)

Suba o banco e garanta que existam dois usuários ativos (`id = 1` e `id = 2`) e uma sala (`id = 1`, `ativa = TRUE`). Em seguida, abra **dois terminais distintos** conectados ao mesmo banco:

### Terminal 1 (Sessão A)
```sql
SELECT pg_backend_pid();
BEGIN;

-- Opção 1: INSERT direto na tabela reserva
INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
VALUES (1, 1, tstzrange('2026-12-29 14:00-03', '2026-12-29 16:00-03', '[)'), 10, 'Sessao A');

-- Opção 2: pelo fluxo da aplicação (`db/reserva_functions.sql`)
-- SELECT * FROM criar_reserva(1, 1, '2026-12-29 14:00-03', '2026-12-29 16:00-03', 10, 'Sessao A');

-- NÃO dê COMMIT ainda! Execute primeiro o Terminal 2 para observar o bloqueio.
```

### Terminal 2 (Sessão B — outro usuário, executar enquanto o Terminal 1 ainda está em aberto)
```sql
SELECT pg_backend_pid();
BEGIN;

INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
VALUES (2, 1, tstzrange('2026-12-29 15:00-03', '2026-12-29 17:00-03', '[)'), 8, 'Sessao B');
-- O Terminal 2 ficará TRAVADO aguardando o desfecho da Sessão A.
```

### Desfecho no Terminal 1 e no Terminal 2
1. Volte ao **Terminal 1** e execute:
   ```sql
   COMMIT;
   ```
2. Observe imediatamente no **Terminal 2**:
   ```text
   ERROR:  conflicting key value violates exclusion constraint "ex_reserva_sem_conflito"
   DETAIL:  Key (sala_id, periodo)=(1, ["2026-12-29 18:00:00+00","2026-12-29 20:00:00+00")) conflicts with existing key (sala_id, periodo)=(1, ["2026-12-29 17:00:00+00","2026-12-29 19:00:00+00")).
   ```
   *(Ou, via `criar_reserva(...)`: `ERROR: Conflito de horário: a sala "..." (id=1) já possui uma reserva ativa conflitante...` com `SQLSTATE 23P01`.)*
3. Encerre a transação abortada no **Terminal 2**:
   ```sql
   ROLLBACK;
   ```
4. Confirme após ambos os commits/rollbacks que apenas a reserva da Sessão A persistiu:
   ```sql
   SELECT id, usuario_id, sala_id, periodo, finalidade, status
   FROM reserva
   WHERE sala_id = 1
     AND periodo && tstzrange('2026-12-29 14:00-03', '2026-12-29 17:00-03', '[)');
   ```

---

## 4. Roteiro Reproduzível Automatizado (Python + `psycopg`)

O arquivo [`tests/test_concorrencia_reservas.py`](../../tests/test_concorrencia_reservas.py) automatiza a disputa em **duas conexões reais independentes** (threads separadas com PIDs distintos no PostgreSQL) e limpa os registros de teste ao final.

### Executar via `unittest`
```powershell
.\.venv\Scripts\python.exe -m unittest tests/test_concorrencia_reservas.py -v
```

Cobertura validada:
1. `test_disputa_insert_direto_apos_commit_persiste_apenas_uma_reserva`: Sessão A executa `INSERT` em transação aberta -> Sessão B bloqueia no período sobreposto -> Sessão A faz `COMMIT` -> Sessão B falha com `SQLSTATE 23P01` (`ex_reserva_sem_conflito`) -> confirma `COUNT(*) = 1` em `reserva` e `COUNT(*) = 1` em `log_reserva`.
2. `test_disputa_rollback_sessao_a_libera_sessao_b`: Sessão A executa `INSERT` -> Sessão B bloqueia -> Sessão A faz `ROLLBACK` -> Sessão B desbloqueia e confirma sua reserva com sucesso.
3. `test_disputa_pelo_fluxo_criar_reserva_simultaneo_e_escalonado`: quando `criar_reserva(...)` está instalada no banco, valida tanto a disputa escalonada pré/pós-`COMMIT` (`23P01`) quanto a corrida simultânea sincronizada por `threading.Barrier(2)`.

### Executar demonstração com linha do tempo
```powershell
.\.venv\Scripts\python.exe tests/test_concorrencia_reservas.py
```

---

## 5. Evidências Registradas

Saída real observada na execução contra o PostgreSQL 16 em Docker (`tests/test_concorrencia_reservas.py`):

### 5.1. Suíte automatizada (`unittest`)
```text
test_disputa_insert_direto_apos_commit_persiste_apenas_uma_reserva ... ok
test_disputa_pelo_fluxo_criar_reserva_simultaneo_e_escalonado ... ok
test_disputa_rollback_sessao_a_libera_sessao_b ... ok

----------------------------------------------------------------------
Ran 3 tests in 1.255s

OK
```

### 5.2. Linha do tempo com PIDs reais, bloqueio, `COMMIT` e erro `23P01`
```text
=== CENÁRIO 1: Disputa via INSERT direto (Sessão A faz COMMIT, Sessão B falha) ===
[Sessão A | PID=14477] INSERT/criar_reserva executado (id=9), aguardando Sessão B tentar...
[Sessão B | PID=14478] Tentando período sobreposto na mesma sala (vai bloquear até A decidir)...
[Sessão A | PID=14477] COMMIT realizado para reserva id=9.
[Sessão B | PID=14478] FALHOU após desbloqueio (265.0 ms): SQLSTATE=23P01, constraint=ex_reserva_sem_conflito -> conflicting key value violates exclusion constraint "ex_reserva_sem_conflito"

=== CENÁRIO 2A: Disputa escalonada via criar_reserva() (Sessão A faz COMMIT, Sessão B recebe 23P01) ===
[Sessão A | PID=14479] INSERT/criar_reserva executado (id=11), aguardando Sessão B tentar...
[Sessão B | PID=14480] Tentando período sobreposto na mesma sala (vai bloquear até A decidir)...
[Sessão A | PID=14479] COMMIT realizado para reserva id=11.
[Sessão B | PID=14480] FALHOU após desbloqueio (288.4 ms): SQLSTATE=23P01, constraint=ex_reserva_sem_conflito -> Conflito de horário: a sala "CONC-101" (id=2) já possui uma reserva ativa conflitante com o período [2026-12-28 12:00:00+00, 2026-12-28 14:00:00+00).

=== CENÁRIO 2B: Disputa simultânea via criar_reserva() com Barrier(2) ===
[Sessão A | PID=14482] VENCEU criar_reserva (id=14, 12.2 ms).
[Sessão B | PID=14481] BLOQUEADA (13.6 ms): SQLSTATE=23P01, constraint=ex_reserva_sem_conflito -> Conflito de horário: a sala "CONC-101" (id=2) já possui uma reserva ativa conflitante com o período [2026-12-28 17:00:00+00, 2026-12-28 19:00:00+00).
```

Em todas as execuções, os **PIDs são distintos** (`14477`/`14478`, `14479`/`14480`, `14482`/`14481`), a segunda sessão permanece bloqueada até a decisão transacional da primeira e **somente uma reserva ativa permanece gravada após o `COMMIT`**.
