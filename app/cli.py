"""Interface de linha de comando (CLI) mínima para as quatro operações de reserva."""

from __future__ import annotations

import argparse
import json
import sys
from typing import Any, Sequence

from app.db import (
    ConfiguracaoBancoError,
    ErroBancoDados,
    cancelar_reserva,
    conectar_banco,
    consultar_agenda_dia,
    consultar_ocupacao_mensal,
    consultar_relatorio_ocupacao_mensal,
    criar_reserva,
    serializar_para_json,
)
from app.web import iniciar_servidor_web


def _imprimir_saida(dados: Any, *, como_json: bool, titulo: str) -> None:
    """Exibe resultados em JSON ou formato tabular simples."""
    if como_json:
        print(json.dumps(serializar_para_json(dados), ensure_ascii=False, indent=2))
        return

    print(f"=== {titulo} ===")
    if isinstance(dados, list):
        if not dados:
            print("Nenhum registro encontrado.")
            return
        for idx, item in enumerate(dados, start=1):
            print(f"[{idx}]")
            for chave, valor in item.items():
                print(f"  {chave}: {serializar_para_json(valor)}")
        return

    for chave, valor in dados.items():
        print(f"  {chave}: {serializar_para_json(valor)}")


def construir_parser() -> argparse.ArgumentParser:
    """Constrói o parser da CLI com os subcomandos das quatro operações.

    Returns:
        Instância configurada de :class:`argparse.ArgumentParser`.
    """
    parser = argparse.ArgumentParser(
        prog="python -m app",
        description="CLI mínima de reservas de salas (SQL parametrizado via role app_reservas).",
    )
    parser.add_argument(
        "--dsn",
        default=None,
        help="URL de conexão PostgreSQL opcional (sobrescreve APP_DATABASE_URL/DATABASE_URL).",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        dest="como_json",
        help="Imprime a saída em formato JSON.",
    )

    subparsers = parser.add_subparsers(dest="comando", required=True)

    # 1. Agenda de sala/dia
    p_agenda = subparsers.add_parser(
        "agenda",
        help="Consulta a agenda de uma sala em um dia específico (v_agenda_dia).",
    )
    grupo_sala = p_agenda.add_mutually_exclusive_group(required=True)
    grupo_sala.add_argument("--sala-id", type=int, help="ID numérico da sala.")
    grupo_sala.add_argument("--sala-codigo", type=str, help="Código da sala (ex.: LAB-101).")
    p_agenda.add_argument(
        "--data",
        required=True,
        help="Data da agenda no formato YYYY-MM-DD.",
    )

    # 2. Criar reserva
    p_criar = subparsers.add_parser(
        "criar",
        help="Cria uma nova reserva chamando a function criar_reserva(...).",
    )
    p_criar.add_argument("--usuario-id", type=int, required=True, help="ID do usuário solicitante.")
    p_criar.add_argument("--sala-id", type=int, required=True, help="ID da sala.")
    p_criar.add_argument(
        "--inicio",
        required=True,
        help="Início com fuso horário (ex.: '2026-12-20 14:00-03').",
    )
    p_criar.add_argument(
        "--fim",
        required=True,
        help="Fim com fuso horário (ex.: '2026-12-20 16:00-03').",
    )
    p_criar.add_argument(
        "--participantes",
        type=int,
        required=True,
        help="Quantidade prevista de participantes.",
    )
    p_criar.add_argument("--finalidade", required=True, help="Finalidade da reserva.")

    # 3. Cancelar reserva
    p_cancelar = subparsers.add_parser(
        "cancelar",
        help="Cancela uma reserva chamando a function cancelar_reserva(...).",
    )
    p_cancelar.add_argument("--reserva-id", type=int, required=True, help="ID da reserva.")
    p_cancelar.add_argument(
        "--usuario-id",
        type=int,
        default=None,
        help="ID opcional do usuário solicitante (titular ou ADMIN).",
    )

    # 4. Ocupação por sala/mês
    p_ocupacao = subparsers.add_parser(
        "ocupacao",
        help="Exibe o relatório mensal de ocupação (mv_ocupacao_mensal) ou a taxa em tempo real (taxa_ocupacao).",
    )
    p_ocupacao.add_argument(
        "--sala-id",
        type=int,
        default=None,
        help="ID opcional da sala (obrigatório quando --fonte function; omita com --fonte mv para listar todas).",
    )
    p_ocupacao.add_argument(
        "--mes",
        required=True,
        help="Mês de referência no formato YYYY-MM ou YYYY-MM-DD.",
    )
    p_ocupacao.add_argument(
        "--fonte",
        choices=("mv", "function"),
        default=None,
        help="Fonte de dados: 'mv' (mv_ocupacao_mensal) ou 'function' (taxa_ocupacao). Padrão: 'mv' sem --sala-id, 'function' com --sala-id.",
    )

    # 5. Servidor web HTML mínimo
    p_web = subparsers.add_parser(
        "web",
        help="Inicia a interface web HTML mínima com as quatro operações.",
    )
    p_web.add_argument("--host", default="127.0.0.1", help="Endereço de escuta (padrão: 127.0.0.1).")
    p_web.add_argument("--port", type=int, default=8000, help="Porta HTTP (padrão: 8000).")

    return parser


def executar_cli(argv: Sequence[str] | None = None) -> int:
    """Executa a CLI com os argumentos fornecidos e retorna o código de saída.

    Args:
        argv: Lista opcional de argumentos (usa ``sys.argv[1:]`` quando ``None``).

    Returns:
        ``0`` em sucesso; ``1`` para erros de banco/configuração; ``2`` para argumentos inválidos.
    """
    parser = construir_parser()
    args = parser.parse_args(argv)

    if args.comando == "web":
        iniciar_servidor_web(host=args.host, port=args.port, dsn=args.dsn)
        return 0

    try:
        with conectar_banco(args.dsn) as conn:
            if args.comando == "agenda":
                resultado = consultar_agenda_dia(
                    conn,
                    data_agenda=args.data,
                    sala_id=args.sala_id,
                    sala_codigo=args.sala_codigo,
                )
                _imprimir_saida(resultado, como_json=args.como_json, titulo="Agenda da Sala")

            elif args.comando == "criar":
                resultado = criar_reserva(
                    conn,
                    usuario_id=args.usuario_id,
                    sala_id=args.sala_id,
                    inicio=args.inicio,
                    fim=args.fim,
                    qtd_participantes=args.participantes,
                    finalidade=args.finalidade,
                )
                _imprimir_saida(resultado, como_json=args.como_json, titulo="Reserva Criada")

            elif args.comando == "cancelar":
                resultado = cancelar_reserva(
                    conn,
                    reserva_id=args.reserva_id,
                    usuario_id=args.usuario_id,
                )
                _imprimir_saida(resultado, como_json=args.como_json, titulo="Reserva Cancelada")

            elif args.comando == "ocupacao":
                fonte = args.fonte or ("mv" if args.sala_id is None else "function")
                if fonte == "mv":
                    resultado = consultar_relatorio_ocupacao_mensal(
                        conn,
                        mes=args.mes,
                        sala_id=args.sala_id,
                    )
                    _imprimir_saida(
                        resultado,
                        como_json=args.como_json,
                        titulo="Relatório Mensal de Ocupação (mv_ocupacao_mensal)",
                    )
                else:
                    if args.sala_id is None:
                        raise ValueError("Informe --sala-id quando usar --fonte function.")
                    resultado = consultar_ocupacao_mensal(
                        conn,
                        sala_id=args.sala_id,
                        mes=args.mes,
                    )
                    _imprimir_saida(
                        resultado,
                        como_json=args.como_json,
                        titulo="Ocupação Mensal da Sala (taxa_ocupacao)",
                    )

    except (ConfiguracaoBancoError, ErroBancoDados) as err:
        print(f"Erro: {err}", file=sys.stderr)
        return 1
    except ValueError as err:
        print(f"Erro de entrada: {err}", file=sys.stderr)
        return 2

    return 0


def main() -> None:
    """Ponto de entrada de script para ``python -m app``."""
    raise SystemExit(executar_cli())
