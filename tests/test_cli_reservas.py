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
from datetime import date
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
        with patch("app.db.load_dotenv"):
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
                self.assertEqual(
                    db.obter_database_url(),
                    "postgresql://app_reservas:x@localhost:5432/trabalho_db",
                )

    def test_obter_database_url_sem_config_lanca_erro(self) -> None:
        with patch("app.db.load_dotenv"):
            with patch.dict(os.environ, {}, clear=True):
                with self.assertRaises(db.ConfiguracaoBancoError):
                    db.obter_database_url()

    def test_queries_explicitas_usam_placeholders_parametrizados(self) -> None:
        self.assertIn("FROM v_agenda_dia", db._AGENDA_BASE_SQL)
        self.assertIn("%s", db._AGENDA_BASE_SQL)
        self.assertIn("FROM criar_reserva(", db._CRIAR_RESERVA_SQL)
        self.assertEqual(db._CRIAR_RESERVA_SQL.count("%s"), 6)
        self.assertIn("FROM cancelar_reserva(", db._CANCELAR_RESERVA_SQL)
        self.assertEqual(db._CANCELAR_RESERVA_SQL.count("%s"), 2)
        self.assertIn("FROM taxa_ocupacao(%s::int, %s::date)", db._TAXA_OCUPACAO_SQL)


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


class TestWebInterface(unittest.TestCase):
    """Testes unitários do servidor HTTP mínimo e página HTML."""

    def test_get_root_retorna_html_e_post_repassa_erro_409(self) -> None:
        servidor = criar_servidor_http(host="127.0.0.1", port=0, dsn="postgresql://unused")
        thread = threading.Thread(target=servidor.serve_forever, daemon=True)
        thread.start()
        base_url = f"http://127.0.0.1:{servidor.server_address[1]}"

        try:
            with urllib.request.urlopen(f"{base_url}/") as resp:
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
                req = urllib.request.Request(
                    f"{base_url}/api/reservas",
                    data=json.dumps(
                        {
                            "usuario_id": 1,
                            "sala_id": 1,
                            "inicio": "2026-12-20 14:00-03",
                            "fim": "2026-12-20 16:00-03",
                            "qtd_participantes": 5,
                            "finalidade": "Conflito",
                        }
                    ).encode("utf-8"),
                    headers={"Content-Type": "application/json"},
                    method="POST",
                )
                with self.assertRaises(urllib.error.HTTPError) as ctx:
                    urllib.request.urlopen(req)
                self.assertEqual(ctx.exception.code, 409)
                payload = json.loads(ctx.exception.read().decode("utf-8"))
                self.assertEqual(payload["sqlstate"], "23P01")
        finally:
            servidor.shutdown()
            servidor.server_close()
            thread.join(timeout=2)


@unittest.skipUnless(
    os.getenv("TEST_APP_DATABASE_URL"),
    "Defina TEST_APP_DATABASE_URL para executar os testes reais com PostgreSQL e role app_reservas.",
)
class TestCliIntegracaoPostgres(unittest.TestCase):
    """Testes end-to-end reais com PostgreSQL e role ``app_reservas``."""

    dsn: str
    usuario_id: int
    sala_id: int
    sala_codigo: str

    @classmethod
    def setUpClass(cls) -> None:
        cls.dsn = os.environ["TEST_APP_DATABASE_URL"]
        cls.usuario_id = int(os.environ.get("TEST_USUARIO_ID", "1"))
        cls.sala_id = int(os.environ.get("TEST_SALA_ID", "1"))
        cls.sala_codigo = os.environ.get("TEST_SALA_CODIGO", "LAB-101")

    def _run_cli(self, argv: list[str]) -> tuple[int, str, str]:
        stdout = io.StringIO()
        stderr = io.StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr):
            code = executar_cli(["--dsn", self.dsn, "--json", *argv])
        return code, stdout.getvalue(), stderr.getvalue()

    def test_quatro_operacoes_e_repasso_de_erros_reais(self) -> None:
        # 1. Criar reserva com sucesso como app_reservas
        code, out, err = self._run_cli(
            [
                "criar",
                "--usuario-id",
                str(self.usuario_id),
                "--sala-id",
                str(self.sala_id),
                "--inicio",
                "2026-12-22 14:00-03",
                "--fim",
                "2026-12-22 16:00-03",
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

        # 2. Repasse de erro real de conflito (23P01 - ex_reserva_sem_conflito)
        code, _, err = self._run_cli(
            [
                "criar",
                "--usuario-id",
                str(self.usuario_id),
                "--sala-id",
                str(self.sala_id),
                "--inicio",
                "2026-12-22 15:00-03",
                "--fim",
                "2026-12-22 17:00-03",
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
                "2026-12-22 18:00-03",
                "--fim",
                "2026-12-22 19:00-03",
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
            ["agenda", "--sala-codigo", self.sala_codigo, "--data", "2026-12-22"]
        )
        self.assertEqual(code, 0, msg=err)
        agenda = json.loads(out)
        self.assertTrue(any(item["reserva_id"] == reserva_id for item in agenda))

        # 5. Consultar ocupacao mensal via taxa_ocupacao
        code, out, err = self._run_cli(
            ["ocupacao", "--sala-id", str(self.sala_id), "--mes", "2026-12"]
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
            ["agenda", "--sala-id", str(self.sala_id), "--data", "2026-12-22"]
        )
        self.assertEqual(code, 0, msg=err)
        agenda_pos = json.loads(out)
        self.assertFalse(any(item["reserva_id"] == reserva_id for item in agenda_pos))

    def test_interface_web_quatro_operacoes_e_erro_409_reais(self) -> None:
        servidor = criar_servidor_http(host="127.0.0.1", port=0, dsn=self.dsn)
        thread = threading.Thread(target=servidor.serve_forever, daemon=True)
        thread.start()
        base_url = f"http://127.0.0.1:{servidor.server_address[1]}"

        try:
            with urllib.request.urlopen(f"{base_url}/api/status") as resp:
                status_data = json.loads(resp.read().decode("utf-8"))
                self.assertEqual(status_data["role"], "app_reservas")

            # Criar via POST
            req_criar = urllib.request.Request(
                f"{base_url}/api/reservas",
                data=json.dumps(
                    {
                        "usuario_id": self.usuario_id,
                        "sala_id": self.sala_id,
                        "inicio": "2026-12-24 09:00-03",
                        "fim": "2026-12-24 11:00-03",
                        "qtd_participantes": 8,
                        "finalidade": "Teste Web Real",
                    }
                ).encode("utf-8"),
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            with urllib.request.urlopen(req_criar) as resp:
                self.assertEqual(resp.status, 201)
                criada = json.loads(resp.read().decode("utf-8"))
                reserva_id = int(criada["id"])

            # Conflito real retorna HTTP 409 com SQLSTATE 23P01
            req_conflito = urllib.request.Request(
                f"{base_url}/api/reservas",
                data=json.dumps(
                    {
                        "usuario_id": self.usuario_id,
                        "sala_id": self.sala_id,
                        "inicio": "2026-12-24 10:00-03",
                        "fim": "2026-12-24 12:00-03",
                        "qtd_participantes": 4,
                        "finalidade": "Conflito Web",
                    }
                ).encode("utf-8"),
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                urllib.request.urlopen(req_conflito)
            self.assertEqual(ctx.exception.code, 409)

            # Agenda via GET
            with urllib.request.urlopen(
                f"{base_url}/api/agenda?sala_id={self.sala_id}&data=2026-12-24"
            ) as resp:
                agenda = json.loads(resp.read().decode("utf-8"))
                self.assertTrue(any(r["reserva_id"] == reserva_id for r in agenda))

            # Ocupacao via GET
            with urllib.request.urlopen(
                f"{base_url}/api/ocupacao?sala_id={self.sala_id}&mes=2026-12"
            ) as resp:
                ocupacao = json.loads(resp.read().decode("utf-8"))
                self.assertGreaterEqual(len(ocupacao), 1)

            # Cancelar via POST
            req_cancelar = urllib.request.Request(
                f"{base_url}/api/reservas/cancelar",
                data=json.dumps({"reserva_id": reserva_id, "usuario_id": self.usuario_id}).encode("utf-8"),
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            with urllib.request.urlopen(req_cancelar) as resp:
                cancelada = json.loads(resp.read().decode("utf-8"))
                self.assertEqual(cancelada["status"], "CANCELADA")
        finally:
            servidor.shutdown()
            servidor.server_close()
            thread.join(timeout=2)
