"""Demonstração e testes automatizados de disputa de reserva em duas sessões simultâneas.

Comprova em conexões reais e independentes do PostgreSQL (Issue #14):
1. Duas sessões simultâneas tentando reservar a mesma sala e período conflitante:
   a segunda sessão fica bloqueada aguardando o desfecho da primeira; após o
   ``COMMIT`` da primeira, a segunda falha com ``SQLSTATE 23P01``
   (``exclusion_violation`` na constraint ``ex_reserva_sem_conflito``),
   persistindo exatamente uma reserva ativa e um registro em ``log_reserva``.
2. O mesmo comportamento ocorre no fluxo de criação via ``criar_reserva(...)``
   (tanto em corrida simultânea com ``threading.Barrier`` quanto em transação
   escalonada).
3. Quando a primeira sessão executa ``ROLLBACK``, a segunda sessão é desbloqueada
   e conclui o agendamento com sucesso.

Execução via ``unittest``:
    .\\.venv\\Scripts\\python.exe -m unittest tests/test_concorrencia_reservas.py -v

Execução direta com linha do tempo detalhada:
    .\\.venv\\Scripts\\python.exe tests/test_concorrencia_reservas.py
"""

from __future__ import annotations

import os
import threading
import time
import unittest
from dataclasses import dataclass
from typing import Callable

import psycopg
from dotenv import load_dotenv

_DEFAULT_DSN = "postgresql://postgres:postgres@localhost:5432/trabalho_db"


@dataclass(frozen=True)
class ResultadoSessao:
    """Resultado observado de uma sessão concorrente no PostgreSQL."""

    nome: str
    pid: int
    sucesso: bool
    reserva_id: int | None = None
    sqlstate: str | None = None
    constraint: str | None = None
    mensagem: str | None = None
    duracao_ms: float = 0.0


def obter_dsn() -> str:
    """Retorna a URL de conexão administrativa/teste a partir do ambiente ou ``.env``."""
    load_dotenv()
    return (
        os.getenv("TEST_DATABASE_URL")
        or os.getenv("DATABASE_URL")
        or _DEFAULT_DSN
    ).strip()


def _executar_insercao_direta(
    conn: psycopg.Connection[tuple[object, ...]],
    usuario_id: int,
    sala_id: int,
    inicio: str,
    fim: str,
    finalidade: str,
) -> int:
    """Executa ``INSERT INTO reserva`` parametrizado e retorna o ID gerado."""
    row = conn.execute(
        """
        INSERT INTO reserva (usuario_id, sala_id, periodo, qtd_participantes, finalidade)
        VALUES (%s, %s, tstzrange(%s::timestamptz, %s::timestamptz, '[)'), 10, %s)
        RETURNING id;
        """,
        (usuario_id, sala_id, inicio, fim, finalidade),
    ).fetchone()
    assert row is not None
    return int(row[0])


def _executar_criar_reserva(
    conn: psycopg.Connection[tuple[object, ...]],
    usuario_id: int,
    sala_id: int,
    inicio: str,
    fim: str,
    finalidade: str,
) -> int:
    """Chama ``criar_reserva(...)`` e retorna o ID da reserva criada."""
    row = conn.execute(
        """
        SELECT id
        FROM criar_reserva(
            p_usuario_id        => %s::int,
            p_sala_id           => %s::int,
            p_inicio            => %s::timestamptz,
            p_fim               => %s::timestamptz,
            p_qtd_participantes => 10,
            p_finalidade        => %s::text
        );
        """,
        (usuario_id, sala_id, inicio, fim, finalidade),
    ).fetchone()
    assert row is not None
    return int(row[0])


def executar_disputa_escalonada(
    dsn: str,
    *,
    acao_sql: Callable[
        [psycopg.Connection[tuple[object, ...]], int, int, str, str, str],
        int,
    ],
    usuario_a_id: int,
    usuario_b_id: int,
    sala_id: int,
    inicio_a: str,
    fim_a: str,
    inicio_b: str,
    fim_b: str,
    confirmar_sessao_a: bool = True,
    verbose: bool = False,
) -> tuple[ResultadoSessao, ResultadoSessao]:
    """Orquestra duas sessões reais em paralelo com bloqueio determinístico na constraint EXCLUDE.

    A Sessão A abre ``BEGIN`` e executa a inserção sem fazer ``COMMIT`` imediato.
    Em seguida, a Sessão B abre ``BEGIN`` e tenta inserir período sobreposto na mesma
    sala, ficando bloqueada no índice GiST até a Sessão A confirmar (``COMMIT``) ou
    desfazer (``ROLLBACK``).

    Args:
        dsn: String de conexão PostgreSQL.
        acao_sql: Função que executa o comando de inserção/criação na conexão.
        usuario_a_id: ID do usuário da Sessão A.
        usuario_b_id: ID do usuário da Sessão B.
        sala_id: ID da sala disputada.
        inicio_a: Início da reserva da Sessão A.
        fim_a: Fim da reserva da Sessão A.
        inicio_b: Início da reserva da Sessão B.
        fim_b: Fim da reserva da Sessão B.
        confirmar_sessao_a: ``True`` para ``COMMIT`` na Sessão A; ``False`` para ``ROLLBACK``.
        verbose: Se ``True``, imprime a linha do tempo detalhada com PIDs e horários.

    Returns:
        Tupla ``(resultado_sessao_a, resultado_sessao_b)``.
    """
    a_inseriu = threading.Event()
    b_iniciou_tentativa = threading.Event()
    resultados: dict[str, ResultadoSessao] = {}

    def log(msg: str) -> None:
        if verbose:
            print(msg, flush=True)

    def worker_a() -> None:
        t0 = time.perf_counter()
        with psycopg.connect(dsn) as conn_a:
            pid_row = conn_a.execute("SELECT pg_backend_pid();").fetchone()
            pid_a = int(pid_row[0]) if pid_row else -1
            conn_a.execute("BEGIN;")
            reserva_id = acao_sql(
                conn_a, usuario_a_id, sala_id, inicio_a, fim_a, "Sessao A - Disputa"
            )
            log(f"[Sessão A | PID={pid_a}] INSERT/criar_reserva executado (id={reserva_id}), aguardando Sessão B tentar...")
            a_inseriu.set()

            # Aguarda a Sessão B iniciar sua tentativa e entrar em espera no lock do GiST
            b_iniciou_tentativa.wait(timeout=5.0)
            time.sleep(0.25)

            if confirmar_sessao_a:
                conn_a.execute("COMMIT;")
                log(f"[Sessão A | PID={pid_a}] COMMIT realizado para reserva id={reserva_id}.")
                sucesso = True
            else:
                conn_a.execute("ROLLBACK;")
                log(f"[Sessão A | PID={pid_a}] ROLLBACK realizado; lock liberado.")
                sucesso = False

            resultados["A"] = ResultadoSessao(
                nome="Sessão A",
                pid=pid_a,
                sucesso=sucesso,
                reserva_id=reserva_id if confirmar_sessao_a else None,
                duracao_ms=(time.perf_counter() - t0) * 1000.0,
            )

    def worker_b() -> None:
        a_inseriu.wait(timeout=5.0)
        t0 = time.perf_counter()
        with psycopg.connect(dsn) as conn_b:
            pid_row = conn_b.execute("SELECT pg_backend_pid();").fetchone()
            pid_b = int(pid_row[0]) if pid_row else -1
            conn_b.execute("BEGIN;")
            log(f"[Sessão B | PID={pid_b}] Tentando período sobreposto na mesma sala (vai bloquear até A decidir)...")
            b_iniciou_tentativa.set()
            try:
                reserva_id = acao_sql(
                    conn_b, usuario_b_id, sala_id, inicio_b, fim_b, "Sessao B - Disputa"
                )
                conn_b.execute("COMMIT;")
                duracao = (time.perf_counter() - t0) * 1000.0
                log(f"[Sessão B | PID={pid_b}] COMMIT concluído com sucesso (id={reserva_id}, {duracao:.1f} ms).")
                resultados["B"] = ResultadoSessao(
                    nome="Sessão B",
                    pid=pid_b,
                    sucesso=True,
                    reserva_id=reserva_id,
                    duracao_ms=duracao,
                )
            except psycopg.Error as err:
                duracao = (time.perf_counter() - t0) * 1000.0
                sqlstate = getattr(err, "sqlstate", None)
                constraint = err.diag.constraint_name if getattr(err, "diag", None) else None
                msg = err.diag.message_primary if getattr(err, "diag", None) else str(err)
                conn_b.execute("ROLLBACK;")
                log(
                    f"[Sessão B | PID={pid_b}] FALHOU após desbloqueio ({duracao:.1f} ms): "
                    f"SQLSTATE={sqlstate}, constraint={constraint} -> {msg}"
                )
                resultados["B"] = ResultadoSessao(
                    nome="Sessão B",
                    pid=pid_b,
                    sucesso=False,
                    sqlstate=sqlstate,
                    constraint=constraint,
                    mensagem=msg,
                    duracao_ms=duracao,
                )

    t_a = threading.Thread(target=worker_a, name="sessao-a")
    t_b = threading.Thread(target=worker_b, name="sessao-b")
    t_a.start()
    t_b.start()
    t_a.join(timeout=15.0)
    t_b.join(timeout=15.0)

    if "A" not in resultados or "B" not in resultados:
        raise TimeoutError("Uma das sessões concorrentes não concluiu dentro do tempo limite.")

    return resultados["A"], resultados["B"]


def executar_corrida_simultanea_criar_reserva(
    dsn: str,
    *,
    usuario_a_id: int,
    usuario_b_id: int,
    sala_id: int,
    inicio: str,
    fim: str,
    verbose: bool = False,
) -> tuple[ResultadoSessao, ResultadoSessao]:
    """Dispara ``criar_reserva(...)`` ao mesmo tempo em duas sessões sincronizadas por Barrier."""
    barreira = threading.Barrier(2)
    resultados: dict[str, ResultadoSessao] = {}

    def correr(nome: str, usuario_id: int) -> None:
        with psycopg.connect(dsn, autocommit=True) as conn:
            pid_row = conn.execute("SELECT pg_backend_pid();").fetchone()
            pid = int(pid_row[0]) if pid_row else -1
            barreira.wait(timeout=5.0)
            t0 = time.perf_counter()
            try:
                with conn.transaction():
                    reserva_id = _executar_criar_reserva(
                        conn, usuario_id, sala_id, inicio, fim, f"{nome} - Corrida Barrier"
                    )
                duracao = (time.perf_counter() - t0) * 1000.0
                if verbose:
                    print(f"[{nome} | PID={pid}] VENCEU criar_reserva (id={reserva_id}, {duracao:.1f} ms).", flush=True)
                resultados[nome] = ResultadoSessao(
                    nome=nome,
                    pid=pid,
                    sucesso=True,
                    reserva_id=reserva_id,
                    duracao_ms=duracao,
                )
            except psycopg.Error as err:
                duracao = (time.perf_counter() - t0) * 1000.0
                sqlstate = getattr(err, "sqlstate", None)
                constraint = err.diag.constraint_name if getattr(err, "diag", None) else None
                msg = err.diag.message_primary if getattr(err, "diag", None) else str(err)
                if verbose:
                    print(
                        f"[{nome} | PID={pid}] BLOQUEADA ({duracao:.1f} ms): "
                        f"SQLSTATE={sqlstate}, constraint={constraint} -> {msg}",
                        flush=True,
                    )
                resultados[nome] = ResultadoSessao(
                    nome=nome,
                    pid=pid,
                    sucesso=False,
                    sqlstate=sqlstate,
                    constraint=constraint,
                    mensagem=msg,
                    duracao_ms=duracao,
                )

    t1 = threading.Thread(target=correr, args=("Sessão A", usuario_a_id))
    t2 = threading.Thread(target=correr, args=("Sessão B", usuario_b_id))
    t1.start()
    t2.start()
    t1.join(timeout=15.0)
    t2.join(timeout=15.0)

    return resultados["Sessão A"], resultados["Sessão B"]


class TestDisputaDuasSessoes(unittest.TestCase):
    """Testes de concorrência real com duas sessões simultâneas no PostgreSQL."""

    dsn: str
    usuario_a_id: int
    usuario_b_id: int
    tipo_sala_id: int
    sala_id: int
    tem_criar_reserva: bool

    @classmethod
    def setUpClass(cls) -> None:
        cls.dsn = obter_dsn()
        with psycopg.connect(cls.dsn, autocommit=True) as conn:
            with conn.transaction():
                row_ua = conn.execute(
                    """
                    INSERT INTO usuario (idVinculo, nome, email, perfil)
                    VALUES ('CONC2026A', 'Usuario Concorrencia A', 'conc.a@instituicao.edu.br', 'ALUNO')
                    RETURNING id;
                    """
                ).fetchone()
                row_ub = conn.execute(
                    """
                    INSERT INTO usuario (idVinculo, nome, email, perfil)
                    VALUES ('CONC2026B', 'Usuario Concorrencia B', 'conc.b@instituicao.edu.br', 'PROFESSOR')
                    RETURNING id;
                    """
                ).fetchone()
                row_ts = conn.execute(
                    """
                    INSERT INTO tipo_sala (nome, descricao, duracao_maxima_horas)
                    VALUES ('Tipo Concorrencia Teste', 'Isolado para teste de disputa', 4)
                    RETURNING id;
                    """
                ).fetchone()
                assert row_ua and row_ub and row_ts
                cls.usuario_a_id = int(row_ua[0])
                cls.usuario_b_id = int(row_ub[0])
                cls.tipo_sala_id = int(row_ts[0])

                row_sala = conn.execute(
                    """
                    INSERT INTO sala (codigo, nome, bloco, capacidade, tipo_sala_id)
                    VALUES ('CONC-101', 'Sala Teste Concorrencia', 'Bloco C', 30, %s)
                    RETURNING id;
                    """,
                    (cls.tipo_sala_id,),
                ).fetchone()
                assert row_sala
                cls.sala_id = int(row_sala[0])

                fn_row = conn.execute(
                    """
                    SELECT EXISTS (
                        SELECT 1
                        FROM pg_proc p
                        JOIN pg_namespace n ON n.oid = p.pronamespace
                        WHERE n.nspname = 'public'
                          AND p.proname = 'criar_reserva'
                    );
                    """
                ).fetchone()
                cls.tem_criar_reserva = bool(fn_row and fn_row[0])

    @classmethod
    def tearDownClass(cls) -> None:
        with psycopg.connect(cls.dsn, autocommit=True) as conn:
            with conn.transaction():
                conn.execute(
                    """
                    DELETE FROM log_reserva
                    WHERE reserva_id IN (SELECT id FROM reserva WHERE sala_id = %s);
                    """,
                    (cls.sala_id,),
                )
                conn.execute("DELETE FROM reserva WHERE sala_id = %s;", (cls.sala_id,))
                conn.execute("DELETE FROM sala WHERE id = %s;", (cls.sala_id,))
                conn.execute("DELETE FROM tipo_sala WHERE id = %s;", (cls.tipo_sala_id,))
                conn.execute(
                    "DELETE FROM usuario WHERE id IN (%s, %s);",
                    (cls.usuario_a_id, cls.usuario_b_id),
                )

    def _limpar_reservas_sala(self) -> None:
        with psycopg.connect(self.dsn, autocommit=True) as conn:
            with conn.transaction():
                conn.execute(
                    """
                    DELETE FROM log_reserva
                    WHERE reserva_id IN (SELECT id FROM reserva WHERE sala_id = %s);
                    """,
                    (self.sala_id,),
                )
                conn.execute("DELETE FROM reserva WHERE sala_id = %s;", (self.sala_id,))

    def test_disputa_insert_direto_apos_commit_persiste_apenas_uma_reserva(self) -> None:
        self._limpar_reservas_sala()
        res_a, res_b = executar_disputa_escalonada(
            self.dsn,
            acao_sql=_executar_insercao_direta,
            usuario_a_id=self.usuario_a_id,
            usuario_b_id=self.usuario_b_id,
            sala_id=self.sala_id,
            inicio_a="2026-12-27 14:00-03",
            fim_a="2026-12-27 16:00-03",
            inicio_b="2026-12-27 15:00-03",
            fim_b="2026-12-27 17:00-03",
            confirmar_sessao_a=True,
        )

        self.assertNotEqual(res_a.pid, res_b.pid)
        self.assertTrue(res_a.sucesso)
        self.assertIsNotNone(res_a.reserva_id)
        self.assertFalse(res_b.sucesso)
        self.assertEqual(res_b.sqlstate, "23P01")
        self.assertEqual(res_b.constraint, "ex_reserva_sem_conflito")

        with psycopg.connect(self.dsn) as conn:
            total_ativas = conn.execute(
                "SELECT COUNT(*) FROM reserva WHERE sala_id = %s AND status = 'ATIVA';",
                (self.sala_id,),
            ).fetchone()
            total_logs = conn.execute(
                """
                SELECT COUNT(*)
                FROM log_reserva
                WHERE reserva_id IN (SELECT id FROM reserva WHERE sala_id = %s)
                  AND operacao = 'INSERT';
                """,
                (self.sala_id,),
            ).fetchone()
            self.assertEqual(total_ativas[0], 1)
            self.assertEqual(total_logs[0], 1)

    def test_disputa_rollback_sessao_a_libera_sessao_b(self) -> None:
        self._limpar_reservas_sala()
        res_a, res_b = executar_disputa_escalonada(
            self.dsn,
            acao_sql=_executar_insercao_direta,
            usuario_a_id=self.usuario_a_id,
            usuario_b_id=self.usuario_b_id,
            sala_id=self.sala_id,
            inicio_a="2026-12-27 18:00-03",
            fim_a="2026-12-27 20:00-03",
            inicio_b="2026-12-27 18:30-03",
            fim_b="2026-12-27 20:30-03",
            confirmar_sessao_a=False,
        )

        self.assertFalse(res_a.sucesso)
        self.assertTrue(res_b.sucesso)
        self.assertIsNotNone(res_b.reserva_id)

        with psycopg.connect(self.dsn) as conn:
            rows = conn.execute(
                "SELECT id FROM reserva WHERE sala_id = %s AND status = 'ATIVA';",
                (self.sala_id,),
            ).fetchall()
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0][0], res_b.reserva_id)

    def test_disputa_pelo_fluxo_criar_reserva_simultaneo_e_escalonado(self) -> None:
        if not self.tem_criar_reserva:
            self.skipTest("Function criar_reserva (Issue #6) não instalada neste banco.")

        self._limpar_reservas_sala()
        # 1. Disputa escalonada determinística via criar_reserva
        res_a, res_b = executar_disputa_escalonada(
            self.dsn,
            acao_sql=_executar_criar_reserva,
            usuario_a_id=self.usuario_a_id,
            usuario_b_id=self.usuario_b_id,
            sala_id=self.sala_id,
            inicio_a="2026-12-28 08:00-03",
            fim_a="2026-12-28 10:00-03",
            inicio_b="2026-12-28 09:00-03",
            fim_b="2026-12-28 11:00-03",
            confirmar_sessao_a=True,
        )
        self.assertTrue(res_a.sucesso)
        self.assertFalse(res_b.sucesso)
        self.assertEqual(res_b.sqlstate, "23P01")
        self.assertEqual(res_b.constraint, "ex_reserva_sem_conflito")

        # 2. Corrida simultânea com threading.Barrier(2) via criar_reserva
        self._limpar_reservas_sala()
        corr_a, corr_b = executar_corrida_simultanea_criar_reserva(
            self.dsn,
            usuario_a_id=self.usuario_a_id,
            usuario_b_id=self.usuario_b_id,
            sala_id=self.sala_id,
            inicio="2026-12-28 14:00-03",
            fim="2026-12-28 16:00-03",
        )
        sucessos = [r for r in (corr_a, corr_b) if r.sucesso]
        falhas = [r for r in (corr_a, corr_b) if not r.sucesso]

        self.assertEqual(len(sucessos), 1)
        self.assertEqual(len(falhas), 1)
        # Em corrida simultânea no mesmo microssegundo sobre índice GiST, o PostgreSQL
        # pode abortar a perdedora por conflito direto (23P01) ou por deadlock mútuo
        # de XID no índice (40P01); em ambos os casos, apenas 1 reserva persiste.
        self.assertIn(falhas[0].sqlstate, {"23P01", "40P01"})
        if falhas[0].sqlstate == "23P01":
            self.assertEqual(falhas[0].constraint, "ex_reserva_sem_conflito")

        with psycopg.connect(self.dsn) as conn:
            total = conn.execute(
                "SELECT COUNT(*) FROM reserva WHERE sala_id = %s AND status = 'ATIVA';",
                (self.sala_id,),
            ).fetchone()
            self.assertEqual(total[0], 1)


def _executar_demonstracao_cli() -> None:
    """Executa uma demonstração com saída detalhada da disputa em duas sessões."""
    suite_cls = TestDisputaDuasSessoes
    suite_cls.setUpClass()
    try:
        print("=== CENÁRIO 1: Disputa via INSERT direto (Sessão A faz COMMIT, Sessão B falha) ===")
        res_a, res_b = executar_disputa_escalonada(
            suite_cls.dsn,
            acao_sql=_executar_insercao_direta,
            usuario_a_id=suite_cls.usuario_a_id,
            usuario_b_id=suite_cls.usuario_b_id,
            sala_id=suite_cls.sala_id,
            inicio_a="2026-12-27 14:00-03",
            fim_a="2026-12-27 16:00-03",
            inicio_b="2026-12-27 15:00-03",
            fim_b="2026-12-27 17:00-03",
            confirmar_sessao_a=True,
            verbose=True,
        )
        print(f"Resultado final -> Sessão A: {res_a} | Sessão B: {res_b}\n")

        if suite_cls.tem_criar_reserva:
            print("=== CENÁRIO 2A: Disputa escalonada via criar_reserva() (Sessão A faz COMMIT, Sessão B recebe 23P01) ===")
            cr_a, cr_b = executar_disputa_escalonada(
                suite_cls.dsn,
                acao_sql=_executar_criar_reserva,
                usuario_a_id=suite_cls.usuario_a_id,
                usuario_b_id=suite_cls.usuario_b_id,
                sala_id=suite_cls.sala_id,
                inicio_a="2026-12-28 08:00-03",
                fim_a="2026-12-28 10:00-03",
                inicio_b="2026-12-28 09:00-03",
                fim_b="2026-12-28 11:00-03",
                confirmar_sessao_a=True,
                verbose=True,
            )
            print(f"Resultado final -> Sessão A: {cr_a} | Sessão B: {cr_b}\n")

            print("=== CENÁRIO 2B: Disputa simultânea via criar_reserva() com Barrier(2) ===")
            corr_a, corr_b = executar_corrida_simultanea_criar_reserva(
                suite_cls.dsn,
                usuario_a_id=suite_cls.usuario_a_id,
                usuario_b_id=suite_cls.usuario_b_id,
                sala_id=suite_cls.sala_id,
                inicio="2026-12-28 14:00-03",
                fim="2026-12-28 16:00-03",
                verbose=True,
            )
            print(f"Resultado final -> {corr_a} | {corr_b}\n")
    finally:
        suite_cls.tearDownClass()


if __name__ == "__main__":
    _executar_demonstracao_cli()
