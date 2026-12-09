"""Testes unitários e de integração da CLI mínima de reservas (`app`)."""

from __future__ import annotations

import io
import json
import os
import threading
import unittest
import urllib.error
import urllib.request
from contextlib import contextmanager, redirect_stderr, redirect_stdout
from datetime import date, datetime, timedelta, timezone
from decimal import Decimal
from types import SimpleNamespace
from typing import Any, Iterator
from unittest.mock import MagicMock, patch

import psycopg

from app import db
from app.cli import executar_cli
from app.web import criar_servidor_http


def _make_fake_pg_error(
    exc_cls: type[psycopg.Error],
    message: str,
    *,
    sqlstate: str,
    constraint_name: str | None = None,
    message_detail: str | None = None,
    message_hint: str | None = None,
) -> psycopg.Error:
    """Cria uma subclasse de psycopg.Error com diag e sqlstate simulados para testes unitários."""
    fake_diag = SimpleNamespace(
        message_primary=message,
        constraint_name=constraint_name,
        message_detail=message_detail,
        message_hint=message_hint,
    )

    class _FakePgError(exc_cls):  # type: ignore[valid-type, misc]
        @property
        def diag(self) -> Any:
            return fake_diag

        @property
        def sqlstate(self) -> str:
            return sqlstate

    return _FakePgError(message)


class TestDbHelpers(unittest.TestCase):
    """Testes unitários da camada de acesso SQL e formatação de erros."""

    def test_normalizar_mes_aceita_ano_mes_e_data_completa(self) -> None:
        self.assertEqual(db.normalizar_mes("2026-12"), date(2026, 12, 1))
        self.assertEqual(db.normalizar_mes("2026-12-15"), date(2026, 12, 15))

    def test_normalizar_mes_invalido_lanca_value_error(self) -> None:
        with self.assertRaises(ValueError):
            db.normalizar_mes("12/2026")

    def test_formatar_erro_postgres_preserva_diagnosticos(self) -> None:
        err = _make_fake_pg_error(
            psycopg.errors.ExclusionViolation,
            "Conflito de horário: a sala já possui reserva ativa.",
            sqlstate="23P01",
            constraint_name="ex_reserva_sem_conflito",
            message_detail="Key (sala_id, periodo) conflicts.",
            message_hint="Escolha outro horário.",
        )

        erro_formatado = db.formatar_erro_postgres(err)
        self.assertEqual(erro_formatado.sqlstate, "23P01")
        self.assertEqual(erro_formatado.constraint, "ex_reserva_sem_conflito")
        self.assertIn("[SQLSTATE 23P01]", str(erro_formatado))
        self.assertIn("Constraint: ex_reserva_sem_conflito", str(erro_formatado))
        self.assertIn("Dica: Escolha outro horário.", str(erro_formatado))

    def test_obter_database_url_prioriza_dsn_e_app_database_url(self) -> None:
        with patch("app.db.load_dotenv") as mock_load_dotenv:
            with patch.dict(
                os.environ,
                {
                    "APP_DATABASE_URL": "postgresql://app_reservas:x@localhost:5432/trabalho_db",
                    "DATABASE_URL": "postgresql://postgres:x@localhost:5432/trabalho_db",
                },
                clear=True,
            ):
                self.assertEqual(
                    db.obter_database_url("postgresql://custom@localhost/db"),
                    "postgresql://custom@localhost/db",
                )
                mock_load_dotenv.assert_not_called()
                self.assertEqual(
                    db.obter_database_url(),
                    "postgresql://app_reservas:x@localhost:5432/trabalho_db",
                )
                mock_load_dotenv.assert_called_once()

    def test_consultar_status_conexao_converte_psycopg_error_em_erro_banco(self) -> None:
        fake_conn = MagicMock()
        fake_conn.execute.side_effect = _make_fake_pg_error(
            psycopg.errors.OperationalError,
            "Conexão perdida durante SELECT current_user.",
            sqlstate="08006",
        )
        with patch("app.db._abrir_conexao", return_value=fake_conn):
            with self.assertRaises(db.ErroBancoDados) as ctx:
                db.consultar_status_conexao("postgresql://unused")
        self.assertEqual(ctx.exception.sqlstate, "08006")
        fake_conn.execute.assert_called_once()
        fake_conn.close.assert_called_once()

    def test_obter_database_url_sem_config_lanca_erro(self) -> None:
        with patch("app.db.load_dotenv"):
            with patch.dict(os.environ, {}, clear=True):
                with self.assertRaises(db.ConfiguracaoBancoError):
                    db.obter_database_url()

    def test_queries_explicitas_usam_placeholders_parametrizados(self) -> None:
        self.assertIn("FROM v_agenda_dia", db._AGENDA_BASE_SQL)
        self.assertIn("periodo && tstzrange(", db._AGENDA_BASE_SQL)
        self.assertEqual(db._AGENDA_BASE_SQL.count("%s"), 3)
        self.assertIn("FROM criar_reserva(", db._CRIAR_RESERVA_SQL)
        self.assertEqual(db._CRIAR_RESERVA_SQL.count("%s"), 6)
        self.assertIn("FROM cancelar_reserva(", db._CANCELAR_RESERVA_SQL)
        self.assertEqual(db._CANCELAR_RESERVA_SQL.count("%s"), 2)
        self.assertIn("FROM taxa_ocupacao(%s::int, %s::date)", db._TAXA_OCUPACAO_SQL)
        self.assertIn("FROM mv_ocupacao_mensal", db._RELATORIO_OCUPACAO_MV_BASE_SQL)
        self.assertIn("%s::date", db._RELATORIO_OCUPACAO_MV_BASE_SQL)


class TestCliSemValidacaoLocal(unittest.TestCase):
    """Garante que a CLI repassa entradas e erros diretamente ao PostgreSQL."""

    def test_criar_nao_valida_capacidade_ou_datas_na_aplicacao(self) -> None:
        fake_conn = MagicMock()
        fake_conn.transaction.return_value.__enter__ = MagicMock(return_value=None)
        fake_conn.transaction.return_value.__exit__ = MagicMock(return_value=False)

        pg_err = _make_fake_pg_error(
            psycopg.errors.CheckViolation,
            "Regra de capacidade violada no banco.",
            sqlstate="23514",
            message_hint="Reduza qtd_participantes.",
        )
        fake_conn.execute.side_effect = pg_err

        @contextmanager
        def fake_conectar(_dsn: str | None = None) -> Iterator[Any]:
            yield fake_conn

        stderr = io.StringIO()
        with patch("app.cli.conectar_banco", fake_conectar):
            with redirect_stderr(stderr):
                code = executar_cli(
                    [
                        "criar",
                        "--usuario-id",
                        "1",
                        "--sala-id",
                        "1",
                        "--inicio",
                        "2026-12-20 18:00-03",
                        "--fim",
                        "2026-12-20 14:00-03",
                        "--participantes",
                        "9999",
                        "--finalidade",
                        "Teste sem validacao local",
                    ]
                )

        self.assertEqual(code, 1)
        fake_conn.execute.assert_called_once()
        self.assertIn("[SQLSTATE 23514] Regra de capacidade violada no banco.", stderr.getvalue())

    def test_subcomandos_agenda_cancelar_e_ocupacao(self) -> None:
        fake_conn = MagicMock()
        fake_conn.transaction.return_value.__enter__ = MagicMock(return_value=None)
        fake_conn.transaction.return_value.__exit__ = MagicMock(return_value=False)

        @contextmanager
        def fake_conectar(_dsn: str | None = None) -> Iterator[Any]:
            yield fake_conn

        # agenda
        fake_conn.execute.return_value.fetchall.return_value = [
            {
                "reserva_id": 10,
                "sala_id": 1,
                "sala_codigo": "A-101",
                "inicio_local": datetime(2026, 12, 23, 14, 0, tzinfo=timezone.utc),
                "status": "ATIVA",
            }
        ]
        out_agenda = io.StringIO()
        with patch("app.cli.conectar_banco", fake_conectar), redirect_stdout(out_agenda):
            code = executar_cli(["--json", "agenda", "--sala-codigo", "A-101", "--data", "2026-12-23"])
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out_agenda.getvalue())[0]["sala_codigo"], "A-101")

        # cancelar
        fake_conn.execute.return_value.fetchone.return_value = {
            "id": 10,
            "usuario_id": 1,
            "sala_id": 1,
            "status": "CANCELADA",
        }
        out_cancelar = io.StringIO()
        with patch("app.cli.conectar_banco", fake_conectar), redirect_stdout(out_cancelar):
            code = executar_cli(["--json", "cancelar", "--reserva-id", "10", "--usuario-id", "1"])
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out_cancelar.getvalue())["status"], "CANCELADA")

        # ocupacao (function)
        fake_conn.execute.return_value.fetchall.return_value = [
            {"taxa_ocupacao": Decimal("12.50")}
        ]
        out_ocupacao = io.StringIO()
        with patch("app.cli.conectar_banco", fake_conectar), redirect_stdout(out_ocupacao):
            code = executar_cli(["--json", "ocupacao", "--sala-id", "1", "--mes", "2026-12"])
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out_ocupacao.getvalue())[0]["taxa_ocupacao"], 12.5)

        # ocupacao (materialized view — relatório mensal completo sem --sala-id)
        fake_conn.execute.return_value.fetchall.return_value = [
            {"sala_codigo": "LAB-101", "taxa_ocupacao_pct": Decimal("30.00")}
        ]
        out_mv = io.StringIO()
        with patch("app.cli.conectar_banco", fake_conectar), redirect_stdout(out_mv):
            code = executar_cli(["--json", "ocupacao", "--mes", "2026-11"])
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out_mv.getvalue())[0]["taxa_ocupacao_pct"], 30.0)


_LOCAL_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def _requisicao_json(
    url: str,
    *,
    method: str = "GET",
    body: dict[str, Any] | bytes | None = None,
) -> tuple[int, dict[str, Any] | list[Any]]:
    raw = json.dumps(body).encode("utf-8") if isinstance(body, dict) else body
    req = urllib.request.Request(
        url,
        data=raw,
        headers={"Content-Type": "application/json"},
        method=method,
    )
    try:
        with _LOCAL_OPENER.open(req) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as err:
        return err.code, json.loads(err.read().decode("utf-8"))


class TestWebInterface(unittest.TestCase):
    """Testes unitários do servidor HTTP mínimo e página HTML."""

    @contextmanager
    def _servidor_web(self) -> Iterator[str]:
        servidor = criar_servidor_http(host="127.0.0.1", port=0, dsn="postgresql://unused")
        thread = threading.Thread(target=servidor.serve_forever, daemon=True)
        thread.start()
        try:
            yield f"http://127.0.0.1:{servidor.server_address[1]}"
        finally:
            servidor.shutdown()
            servidor.server_close()
            thread.join(timeout=2)

    def test_get_root_retorna_html_e_post_repassa_erro_409(self) -> None:
        with self._servidor_web() as base_url:
            with _LOCAL_OPENER.open(f"{base_url}/") as resp:
                self.assertEqual(resp.status, 200)
                self.assertIn("text/html", resp.headers.get("Content-Type", ""))
                html = resp.read().decode("utf-8")
                self.assertIn("CURUPIRA", html)
                self.assertNotIn("Visualização Mínima", html)
                self.assertNotIn("Interface Mínima", html)
                self.assertIn("Criar Reserva", html)
                self.assertIn("Cancelar Reserva", html)
                self.assertIn("Ocupação por Sala / Mês", html)
                self.assertIn("Agenda de Sala / Dia", html)
                self.assertIn("carregarAgenda", html)
                self.assertIn("atualizarFeedback: false", html)
                self.assertNotIn("requestSubmit()", html)

            conflito = db.ErroBancoDados(
                "[SQLSTATE 23P01] Conflito de horário.",
                sqlstate="23P01",
                constraint="ex_reserva_sem_conflito",
            )

            @contextmanager
            def fake_conectar(_dsn: str | None = None) -> Iterator[Any]:
                yield MagicMock()

            with patch("app.web.conectar_banco", fake_conectar), patch(
                "app.web.criar_reserva", side_effect=conflito
            ):
                status, payload = _requisicao_json(
                    f"{base_url}/api/reservas",
                    method="POST",
                    body={
                        "usuario_id": 1,
                        "sala_id": 1,
                        "inicio": "2026-12-20 14:00-03",
                        "fim": "2026-12-20 16:00-03",
                        "qtd_participantes": 5,
                        "finalidade": "Conflito",
                    },
                )
                self.assertEqual(status, 409)
                assert isinstance(payload, dict)
                self.assertEqual(payload["sqlstate"], "23P01")

    def test_rotas_leitura_e_status_com_mock(self) -> None:
        @contextmanager
        def fake_conectar(_dsn: str | None = None) -> Iterator[Any]:
            yield MagicMock()

        with self._servidor_web() as base_url:
            with patch("app.web.consultar_status_conexao", return_value={"role": "app_reservas"}):
                status, payload = _requisicao_json(f"{base_url}/api/status")
                self.assertEqual(status, 200)
                self.assertEqual(payload, {"role": "app_reservas"})

            with patch(
                "app.web.consultar_status_conexao",
                side_effect=db.ErroBancoDados("Falha de conexão", sqlstate="08006"),
            ):
                status, payload = _requisicao_json(f"{base_url}/api/status")
                self.assertEqual(status, 500)
                assert isinstance(payload, dict)
                self.assertEqual(payload["sqlstate"], "08006")

            with patch("app.web.consultar_status_conexao", side_effect=RuntimeError("boom")):
                status, _ = _requisicao_json(f"{base_url}/api/status")
                self.assertEqual(status, 500)

            with patch("app.web.conectar_banco", fake_conectar), patch(
                "app.web.consultar_agenda_dia",
                return_value=[{"reserva_id": 1, "sala_codigo": "A-101"}],
            ) as mock_agenda:
                status, payload = _requisicao_json(
                    f"{base_url}/api/agenda?sala_codigo=A-101&data=2026-12-23"
                )
                self.assertEqual(status, 200)
                self.assertEqual(payload, [{"reserva_id": 1, "sala_codigo": "A-101"}])
                mock_agenda.assert_called_once()

            status, _ = _requisicao_json(f"{base_url}/api/agenda?sala_id=1")
            self.assertEqual(status, 400)

            with patch("app.web.conectar_banco", fake_conectar), patch(
                "app.web.consultar_ocupacao_mensal",
                return_value=[{"taxa_ocupacao": Decimal("5.25")}],
            ):
                status, payload = _requisicao_json(
                    f"{base_url}/api/ocupacao?sala_id=1&mes=2026-12"
                )
                self.assertEqual(status, 200)
                self.assertEqual(payload, [{"taxa_ocupacao": 5.25}])

            status, _ = _requisicao_json(f"{base_url}/api/ocupacao?sala_id=1")
            self.assertEqual(status, 400)

            with patch("app.web.conectar_banco", fake_conectar), patch(
                "app.web.consultar_relatorio_ocupacao_mensal",
                return_value=[{"sala_codigo": "LAB-101", "taxa_ocupacao_pct": Decimal("30.00")}],
            ):
                status, payload = _requisicao_json(f"{base_url}/api/relatorio-ocupacao?mes=2026-11")
                self.assertEqual(status, 200)
                self.assertEqual(payload, [{"sala_codigo": "LAB-101", "taxa_ocupacao_pct": 30.0}])

            status, _ = _requisicao_json(f"{base_url}/api/relatorio-ocupacao")
            self.assertEqual(status, 400)

    def test_post_payloads_invalidos_nao_abrem_banco_e_preservam_none(self) -> None:
        @contextmanager
        def fake_conectar(_dsn: str | None = None) -> Iterator[Any]:
            yield MagicMock()

        with self._servidor_web() as base_url:
            with patch("app.web.conectar_banco") as mock_conectar:
                # bool em campo inteiro -> 400 sem abrir conexão
                status, _ = _requisicao_json(
                    f"{base_url}/api/reservas",
                    method="POST",
                    body={
                        "usuario_id": True,
                        "sala_id": 1,
                        "inicio": "2026-12-20 14:00-03",
                        "fim": "2026-12-20 16:00-03",
                        "qtd_participantes": 5,
                        "finalidade": "Teste bool",
                    },
                )
                self.assertEqual(status, 400)
                mock_conectar.assert_not_called()

                # campo obrigatório ausente -> 400 sem abrir conexão
                status, _ = _requisicao_json(
                    f"{base_url}/api/reservas",
                    method="POST",
                    body={"usuario_id": 1},
                )
                self.assertEqual(status, 400)
                mock_conectar.assert_not_called()

                # bool em cancelar -> 400 sem abrir conexão
                status, _ = _requisicao_json(
                    f"{base_url}/api/reservas/cancelar",
                    method="POST",
                    body={"reserva_id": False, "usuario_id": 1},
                )
                self.assertEqual(status, 400)
                mock_conectar.assert_not_called()

            # finalidade: null deve preservar None (não virar "None") e ser rejeitado pelo banco (22023)
            with patch("app.web.conectar_banco", fake_conectar), patch(
                "app.web.criar_reserva",
                side_effect=db.ErroBancoDados("Parâmetro inválido", sqlstate="22023"),
            ) as mock_criar:
                status, _ = _requisicao_json(
                    f"{base_url}/api/reservas",
                    method="POST",
                    body={
                        "usuario_id": 1,
                        "sala_id": 1,
                        "inicio": "2026-12-20 14:00-03",
                        "fim": "2026-12-20 16:00-03",
                        "qtd_participantes": 5,
                        "finalidade": None,
                    },
                )
                self.assertEqual(status, 400)
                self.assertIsNone(mock_criar.call_args.kwargs["finalidade"])

            # cancelar com usuario_id="" ou null passa None para cancelar_reserva
            with patch("app.web.conectar_banco", fake_conectar), patch(
                "app.web.cancelar_reserva",
                return_value={"id": 1, "status": "CANCELADA"},
            ) as mock_cancelar:
                status, payload = _requisicao_json(
                    f"{base_url}/api/reservas/cancelar",
                    method="POST",
                    body={"reserva_id": 1, "usuario_id": ""},
                )
                self.assertEqual(status, 200)
                self.assertEqual(payload, {"id": 1, "status": "CANCELADA"})
                self.assertIsNone(mock_cancelar.call_args.kwargs["usuario_id"])

                status, _ = _requisicao_json(
                    f"{base_url}/api/reservas/cancelar",
                    method="POST",
                    body={"reserva_id": 1, "usuario_id": None},
                )
                self.assertEqual(status, 200)
                self.assertIsNone(mock_cancelar.call_args_list[-1].kwargs["usuario_id"])


@unittest.skipUnless(
    os.getenv("TEST_APP_DATABASE_URL"),
    "Defina TEST_APP_DATABASE_URL para executar os testes reais com PostgreSQL e role app_reservas.",
)
class TestCliIntegracaoPostgres(unittest.TestCase):
    """Testes end-to-end reais com PostgreSQL e role ``app_reservas``."""

    dsn: str
    usuario_id: int
    usuario_conflito_id: int
    sala_id: int
    sala_codigo: str

    @classmethod
    def setUpClass(cls) -> None:
        cls.dsn = os.environ["TEST_APP_DATABASE_URL"]
        cls.usuario_id = int(os.environ.get("TEST_USUARIO_ID", "1"))
        cls.usuario_conflito_id = int(os.environ.get("TEST_USUARIO_CONFLITO_ID", "2"))
        cls.sala_id = int(os.environ.get("TEST_SALA_ID", "1"))
        cls.sala_codigo = os.environ.get("TEST_SALA_CODIGO", "A-101")

    def _cancelar_se_ativa(self, reserva_id: int) -> None:
        try:
            with db.conectar_banco(self.dsn) as conn:
                db.cancelar_reserva(conn, reserva_id=reserva_id, usuario_id=self.usuario_id)
        except db.ErroBancoDados as err:
            if err.sqlstate not in {"55000", "P0002"}:
                raise

    def _run_cli(self, argv: list[str]) -> tuple[int, str, str]:
        stdout = io.StringIO()
        stderr = io.StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr):
            code = executar_cli(["--dsn", self.dsn, "--json", *argv])
        return code, stdout.getvalue(), stderr.getvalue()

    def test_quatro_operacoes_e_repasso_de_erros_reais(self) -> None:
        data_teste = (date.today() + timedelta(days=45)).isoformat()
        mes_teste = data_teste[:7]

        # 1. Criar reserva com sucesso como app_reservas
        code, out, err = self._run_cli(
            [
                "criar",
                "--usuario-id",
                str(self.usuario_id),
                "--sala-id",
                str(self.sala_id),
                "--inicio",
                f"{data_teste} 14:00-03",
                "--fim",
                f"{data_teste} 16:00-03",
                "--participantes",
                "10",
                "--finalidade",
                "Seminario CLI Integracao",
            ]
        )
        self.assertEqual(code, 0, msg=err)
        criada = json.loads(out)
        self.assertEqual(criada["status"], "ATIVA")
        reserva_id = int(criada["id"])
        self.addCleanup(self._cancelar_se_ativa, reserva_id)

        # 2. Repasse de erro real de conflito (23P01 - ex_reserva_sem_conflito)
        # Usa outro usuário ativo (< 3 reservas futuras no seed) para não bater no limite antes da constraint GiST
        code, _, err = self._run_cli(
            [
                "criar",
                "--usuario-id",
                str(self.usuario_conflito_id),
                "--sala-id",
                str(self.sala_id),
                "--inicio",
                f"{data_teste} 15:00-03",
                "--fim",
                f"{data_teste} 17:00-03",
                "--participantes",
                "5",
                "--finalidade",
                "Conflito esperado",
            ]
        )
        self.assertEqual(code, 1)
        self.assertIn("23P01", err)
        self.assertIn("ex_reserva_sem_conflito", err)

        # 3. Repasse de erro real de capacidade (23514)
        code, _, err = self._run_cli(
            [
                "criar",
                "--usuario-id",
                str(self.usuario_id),
                "--sala-id",
                str(self.sala_id),
                "--inicio",
                f"{data_teste} 18:00-03",
                "--fim",
                f"{data_teste} 19:00-03",
                "--participantes",
                "9999",
                "--finalidade",
                "Excesso capacidade",
            ]
        )
        self.assertEqual(code, 1)
        self.assertIn("23514", err)

        # 4. Consultar agenda de sala/dia via v_agenda_dia (por sala_codigo e sala_id)
        code, out, err = self._run_cli(
            ["agenda", "--sala-codigo", self.sala_codigo, "--data", data_teste]
        )
        self.assertEqual(code, 0, msg=err)
        agenda = json.loads(out)
        self.assertTrue(any(item["reserva_id"] == reserva_id for item in agenda))

        # 5. Consultar ocupacao mensal via taxa_ocupacao
        code, out, err = self._run_cli(
            ["ocupacao", "--sala-id", str(self.sala_id), "--mes", mes_teste]
        )
        self.assertEqual(code, 0, msg=err)
        ocupacao = json.loads(out)
        self.assertGreaterEqual(len(ocupacao), 1)

        # 6. Cancelar reserva via cancelar_reserva
        code, out, err = self._run_cli(
            ["cancelar", "--reserva-id", str(reserva_id), "--usuario-id", str(self.usuario_id)]
        )
        self.assertEqual(code, 0, msg=err)
        cancelada = json.loads(out)
        self.assertEqual(cancelada["status"], "CANCELADA")

        # 7. Repasse de erro real ao cancelar reserva ja cancelada (55000)
        code, _, err = self._run_cli(
            ["cancelar", "--reserva-id", str(reserva_id), "--usuario-id", str(self.usuario_id)]
        )
        self.assertEqual(code, 1)
        self.assertIn("55000", err)

        # 8. Agenda nao deve mais listar a reserva cancelada
        code, out, err = self._run_cli(
            ["agenda", "--sala-id", str(self.sala_id), "--data", data_teste]
        )
        self.assertEqual(code, 0, msg=err)
        agenda_pos = json.loads(out)
        self.assertFalse(any(item["reserva_id"] == reserva_id for item in agenda_pos))

    def test_interface_web_quatro_operacoes_e_erro_409_reais(self) -> None:
        data_teste = (date.today() + timedelta(days=47)).isoformat()
        mes_teste = data_teste[:7]
        servidor = criar_servidor_http(host="127.0.0.1", port=0, dsn=self.dsn)
        thread = threading.Thread(target=servidor.serve_forever, daemon=True)
        thread.start()
        base_url = f"http://127.0.0.1:{servidor.server_address[1]}"

        try:
            with _LOCAL_OPENER.open(f"{base_url}/api/status") as resp:
                status_data = json.loads(resp.read().decode("utf-8"))
                self.assertEqual(status_data["role"], "app_reservas")

            # Criar via POST
            req_criar = urllib.request.Request(
                f"{base_url}/api/reservas",
                data=json.dumps(
                    {
                        "usuario_id": self.usuario_id,
                        "sala_id": self.sala_id,
                        "inicio": f"{data_teste} 09:00-03",
                        "fim": f"{data_teste} 11:00-03",
                        "qtd_participantes": 8,
                        "finalidade": "Teste Web Real",
                    }
                ).encode("utf-8"),
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            with _LOCAL_OPENER.open(req_criar) as resp:
                self.assertEqual(resp.status, 201)
                criada = json.loads(resp.read().decode("utf-8"))
                reserva_id = int(criada["id"])
                self.addCleanup(self._cancelar_se_ativa, reserva_id)

            # Conflito real retorna HTTP 409 com SQLSTATE 23P01
            status, payload = _requisicao_json(
                f"{base_url}/api/reservas",
                method="POST",
                body={
                    "usuario_id": self.usuario_conflito_id,
                    "sala_id": self.sala_id,
                    "inicio": f"{data_teste} 10:00-03",
                    "fim": f"{data_teste} 12:00-03",
                    "qtd_participantes": 4,
                    "finalidade": "Conflito Web",
                },
            )
            self.assertEqual(status, 409, msg=payload)

            # Agenda via GET
            with _LOCAL_OPENER.open(
                f"{base_url}/api/agenda?sala_id={self.sala_id}&data={data_teste}"
            ) as resp:
                agenda = json.loads(resp.read().decode("utf-8"))
                self.assertTrue(any(r["reserva_id"] == reserva_id for r in agenda))

            # Ocupacao via GET (function) e Relatorio via GET (materialized view mv_ocupacao_mensal)
            with _LOCAL_OPENER.open(
                f"{base_url}/api/ocupacao?sala_id={self.sala_id}&mes={mes_teste}"
            ) as resp:
                ocupacao = json.loads(resp.read().decode("utf-8"))
                self.assertGreaterEqual(len(ocupacao), 1)

            mes_seed = date.today().strftime("%Y-%m")
            with _LOCAL_OPENER.open(
                f"{base_url}/api/relatorio-ocupacao?mes={mes_seed}"
            ) as resp:
                relatorio_mv = json.loads(resp.read().decode("utf-8"))
                self.assertGreaterEqual(len(relatorio_mv), 1)
                self.assertIn("taxa_ocupacao_pct", relatorio_mv[0])

            # Cancelar via POST
            req_cancelar = urllib.request.Request(
                f"{base_url}/api/reservas/cancelar",
                data=json.dumps({"reserva_id": reserva_id, "usuario_id": self.usuario_id}).encode("utf-8"),
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            with _LOCAL_OPENER.open(req_cancelar) as resp:
                cancelada = json.loads(resp.read().decode("utf-8"))
                self.assertEqual(cancelada["status"], "CANCELADA")
        finally:
            servidor.shutdown()
            servidor.server_close()
            thread.join(timeout=2)
