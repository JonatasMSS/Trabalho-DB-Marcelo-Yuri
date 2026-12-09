"""Servidor HTTP mínimo para servir a interface HTML e expor as 4 operações em JSON."""

from __future__ import annotations

import json
from functools import partial
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, urlparse

from app.db import (
    ConfiguracaoBancoError,
    ErroBancoDados,
    cancelar_reserva,
    conectar_banco,
    consultar_agenda_dia,
    consultar_ocupacao_mensal,
    consultar_relatorio_ocupacao_mensal,
    consultar_status_conexao,
    criar_reserva,
    normalizar_mes,
    serializar_para_json,
)

_HTML_PATH = Path(__file__).with_name("index.html")


def _exigir_campo(dados: dict[str, Any], campo: str) -> Any:
    if campo not in dados:
        raise ValueError(f"Campo obrigatório ausente: {campo}")
    return dados[campo]


def _converter_inteiro(valor: Any, campo: str) -> int:
    if isinstance(valor, bool):
        raise ValueError(f"Campo '{campo}' deve ser um número inteiro válido.")
    if isinstance(valor, int):
        return valor
    if isinstance(valor, str) and valor.strip():
        try:
            return int(valor.strip())
        except ValueError as exc:
            raise ValueError(f"Campo '{campo}' deve ser um número inteiro válido.") from exc
    raise ValueError(f"Campo '{campo}' deve ser um número inteiro válido.")


def _extrair_int_obrigatorio(dados: dict[str, Any], campo: str) -> int:
    return _converter_inteiro(_exigir_campo(dados, campo), campo)


def _extrair_int_opcional(dados: dict[str, Any], campo: str) -> int | None:
    valor = dados.get(campo)
    if valor is None:
        return None
    if isinstance(valor, str) and not valor.strip():
        return None
    return _converter_inteiro(valor, campo)


def _extrair_texto_ou_none(dados: dict[str, Any], campo: str) -> str | None:
    valor = _exigir_campo(dados, campo)
    if valor is None:
        return None
    if isinstance(valor, str):
        return valor
    raise ValueError(f"Campo '{campo}' deve ser uma string ou null.")


def _status_http_para_erro(err: ErroBancoDados) -> HTTPStatus:
    """Mapeia SQLSTATEs comuns para códigos HTTP sem esconder o erro original."""
    sqlstate = err.sqlstate or ""
    if sqlstate == "23P01":
        return HTTPStatus.CONFLICT
    if sqlstate == "42501":
        return HTTPStatus.FORBIDDEN
    if sqlstate == "P0002":
        return HTTPStatus.NOT_FOUND
    if sqlstate in {"22023", "22007", "22P02", "23503", "23514", "55000", "P0001"}:
        return HTTPStatus.BAD_REQUEST
    return HTTPStatus.INTERNAL_SERVER_ERROR


class ReservasRequestHandler(BaseHTTPRequestHandler):
    """Manipulador HTTP mínimo reutilizando as funções SQL parametrizadas de ``app.db``."""

    def __init__(self, *args: Any, dsn: str | None = None, **kwargs: Any) -> None:
        self.dsn = dsn
        super().__init__(*args, **kwargs)

    def _enviar_json(self, status: HTTPStatus, payload: Any) -> None:
        corpo = json.dumps(serializar_para_json(payload), ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(corpo)))
        self.end_headers()
        self.wfile.write(corpo)

    def _enviar_html(self, status: HTTPStatus, html: bytes) -> None:
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(html)))
        self.end_headers()
        self.wfile.write(html)

    def _ler_json(self) -> dict[str, Any]:
        tamanho = int(self.headers.get("Content-Length", "0"))
        bruto = self.rfile.read(tamanho) if tamanho > 0 else b"{}"
        try:
            dados = json.loads(bruto.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise ValueError("Corpo JSON inválido.") from exc
        if not isinstance(dados, dict):
            raise ValueError("O corpo da requisição deve ser um objeto JSON.")
        return dados

    def _tratar_erro(self, exc: Exception) -> None:
        if isinstance(exc, ErroBancoDados):
            self._enviar_json(_status_http_para_erro(exc), {"erro": str(exc), "sqlstate": exc.sqlstate})
        elif isinstance(exc, ConfiguracaoBancoError):
            self._enviar_json(HTTPStatus.INTERNAL_SERVER_ERROR, {"erro": str(exc)})
        elif isinstance(exc, (ValueError, TypeError)):
            self._enviar_json(HTTPStatus.BAD_REQUEST, {"erro": str(exc)})
        else:
            self._enviar_json(
                HTTPStatus.INTERNAL_SERVER_ERROR,
                {"erro": str(exc) or "Erro interno inesperado."},
            )

    def do_GET(self) -> None:  # noqa: N802
        """Serve a página HTML em ``/`` e os endpoints de leitura em ``/api/*``."""
        parsed = urlparse(self.path)
        query = parse_qs(parsed.query)

        if parsed.path == "/":
            self._enviar_html(HTTPStatus.OK, _HTML_PATH.read_bytes())
            return

        try:
            if parsed.path == "/api/status":
                status = consultar_status_conexao(self.dsn)
                self._enviar_json(HTTPStatus.OK, status)
                return

            if parsed.path == "/api/agenda":
                data_agenda = (query.get("data") or [""])[0].strip()
                sala_id_raw = (query.get("sala_id") or [""])[0].strip()
                sala_codigo_raw = (query.get("sala_codigo") or [""])[0].strip()
                if not data_agenda:
                    raise ValueError("Parâmetro 'data' é obrigatório (YYYY-MM-DD).")

                sala_id = int(sala_id_raw) if sala_id_raw else None
                sala_codigo = sala_codigo_raw or None
                if (sala_id is None) == (sala_codigo is None):
                    raise ValueError("Informe exatamente um identificador de sala: sala_id ou sala_codigo.")

                with conectar_banco(self.dsn) as conn:
                    rows = consultar_agenda_dia(
                        conn,
                        data_agenda=data_agenda,
                        sala_id=sala_id,
                        sala_codigo=sala_codigo,
                    )
                self._enviar_json(HTTPStatus.OK, rows)
                return

            if parsed.path == "/api/ocupacao":
                sala_id_raw = (query.get("sala_id") or [""])[0].strip()
                mes = (query.get("mes") or [""])[0].strip()
                if not sala_id_raw or not mes:
                    raise ValueError("Parâmetros 'sala_id' e 'mes' são obrigatórios.")

                sala_id = int(sala_id_raw)
                normalizar_mes(mes)

                with conectar_banco(self.dsn) as conn:
                    rows = consultar_ocupacao_mensal(
                        conn,
                        sala_id=sala_id,
                        mes=mes,
                    )
                self._enviar_json(HTTPStatus.OK, rows)
                return

            if parsed.path == "/api/relatorio-ocupacao":
                mes = (query.get("mes") or [""])[0].strip()
                sala_id_raw = (query.get("sala_id") or [""])[0].strip()
                if not mes:
                    raise ValueError("Parâmetro 'mes' é obrigatório (YYYY-MM ou YYYY-MM-DD).")

                sala_id = int(sala_id_raw) if sala_id_raw else None
                normalizar_mes(mes)

                with conectar_banco(self.dsn) as conn:
                    rows = consultar_relatorio_ocupacao_mensal(
                        conn,
                        mes=mes,
                        sala_id=sala_id,
                    )
                self._enviar_json(HTTPStatus.OK, rows)
                return

            self._enviar_json(HTTPStatus.NOT_FOUND, {"erro": "Rota não encontrada."})
        except Exception as exc:  # noqa: BLE001
            self._tratar_erro(exc)

    def do_POST(self) -> None:  # noqa: N802
        """Expõe criação e cancelamento de reservas sem validações de negócio locais."""
        parsed = urlparse(self.path)
        try:
            dados = self._ler_json()
            if parsed.path == "/api/reservas":
                usuario_id = _extrair_int_obrigatorio(dados, "usuario_id")
                sala_id = _extrair_int_obrigatorio(dados, "sala_id")
                inicio = _extrair_texto_ou_none(dados, "inicio")
                fim = _extrair_texto_ou_none(dados, "fim")
                qtd_participantes = _extrair_int_obrigatorio(dados, "qtd_participantes")
                finalidade = _extrair_texto_ou_none(dados, "finalidade")

                with conectar_banco(self.dsn) as conn:
                    res = criar_reserva(
                        conn,
                        usuario_id=usuario_id,
                        sala_id=sala_id,
                        inicio=inicio,
                        fim=fim,
                        qtd_participantes=qtd_participantes,
                        finalidade=finalidade,
                    )
                self._enviar_json(HTTPStatus.CREATED, res)
                return

            if parsed.path == "/api/reservas/cancelar":
                reserva_id = _extrair_int_obrigatorio(dados, "reserva_id")
                usuario_id = _extrair_int_opcional(dados, "usuario_id")

                with conectar_banco(self.dsn) as conn:
                    res = cancelar_reserva(
                        conn,
                        reserva_id=reserva_id,
                        usuario_id=usuario_id,
                    )
                self._enviar_json(HTTPStatus.OK, res)
                return

            self._enviar_json(HTTPStatus.NOT_FOUND, {"erro": "Rota não encontrada."})
        except Exception as exc:  # noqa: BLE001
            self._tratar_erro(exc)

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
        """Silencia logs padrão em testes; servidor exibe apenas inicialização."""
        return


def criar_servidor_http(
    host: str = "127.0.0.1",
    port: int = 8000,
    dsn: str | None = None,
) -> ThreadingHTTPServer:
    """Instancia o servidor HTTP mínimo configurado com a interface HTML.

    Args:
        host: Endereço de escuta HTTP (padrão ``127.0.0.1``).
        port: Porta TCP de escuta (padrão ``8000``).
        dsn: String de conexão opcional repassada ao PostgreSQL.

    Returns:
        Instância de :class:`http.server.ThreadingHTTPServer`.
    """
    handler_cls = partial(ReservasRequestHandler, dsn=dsn)
    return ThreadingHTTPServer((host, port), handler_cls)


def iniciar_servidor_web(host: str = "127.0.0.1", port: int = 8000, dsn: str | None = None) -> None:
    """Inicia o servidor web em loop até interrupção por Ctrl+C."""
    servidor = criar_servidor_http(host=host, port=port, dsn=dsn)
    porta_real = servidor.server_address[1]
    print(f"Interface web disponível em http://{host}:{porta_real} (Ctrl+C para encerrar)")
    try:
        servidor.serve_forever()
    except KeyboardInterrupt:
        print("\nServidor encerrado.")
    finally:
        servidor.server_close()
