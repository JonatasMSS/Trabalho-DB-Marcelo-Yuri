"""Camada de acesso ao PostgreSQL com SQL explícito parametrizado (sem ORM).

Todas as operações conectam usando a role de acesso mínimo ``app_reservas``
(via ``APP_DATABASE_URL`` ou ``DATABASE_URL``) e repassam integralmente os
erros retornados pelo banco de dados, sem replicar validações de negócio
(conflito de horário, limite por usuário ou capacidade) na aplicação.
"""

from __future__ import annotations

import logging
import os
import sys
from contextlib import contextmanager
from datetime import date, datetime
from decimal import Decimal
from typing import Any, Iterator

import psycopg
from dotenv import load_dotenv
from psycopg.rows import dict_row

logger = logging.getLogger(__name__)

_AGENDA_BASE_SQL = """
SELECT
    reserva_id,
    sala_id,
    sala_codigo,
    sala_nome,
    bloco,
    capacidade,
    tipo_sala,
    usuario_id,
    usuario_nome,
    data_local,
    inicio AT TIME ZONE 'America/Sao_Paulo' AS inicio_local,
    fim AT TIME ZONE 'America/Sao_Paulo' AS fim_local,
    qtd_participantes,
    finalidade,
    status
FROM v_agenda_dia
WHERE {filtro_coluna} = %s
  AND periodo && tstzrange(
      (%s::date::timestamp AT TIME ZONE 'America/Sao_Paulo'),
      ((%s::date + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo'),
      '[)'
  )
ORDER BY inicio ASC;
"""

_AGENDA_FILTRO_COLUNA: dict[str, str] = {
    "sala_id": "sala_id",
    "sala_codigo": "sala_codigo",
}

_CRIAR_RESERVA_SQL = """
SELECT
    id,
    usuario_id,
    sala_id,
    lower(periodo) AT TIME ZONE 'America/Sao_Paulo' AS inicio_local,
    upper(periodo) AT TIME ZONE 'America/Sao_Paulo' AS fim_local,
    qtd_participantes,
    finalidade,
    status,
    criado_em,
    atualizado_em
FROM criar_reserva(
    p_usuario_id        => %s::int,
    p_sala_id           => %s::int,
    p_inicio            => %s::timestamptz,
    p_fim               => %s::timestamptz,
    p_qtd_participantes => %s::int,
    p_finalidade        => %s::text
);
"""

_CANCELAR_RESERVA_SQL = """
SELECT
    id,
    usuario_id,
    sala_id,
    lower(periodo) AT TIME ZONE 'America/Sao_Paulo' AS inicio_local,
    upper(periodo) AT TIME ZONE 'America/Sao_Paulo' AS fim_local,
    qtd_participantes,
    finalidade,
    status,
    criado_em,
    atualizado_em
FROM cancelar_reserva(
    p_reserva_id => %s::int,
    p_usuario_id => %s::int
);
"""

_TAXA_OCUPACAO_SQL = """
SELECT *
FROM taxa_ocupacao(%s::int, %s::date);
"""

_RELATORIO_OCUPACAO_MV_BASE_SQL = """
SELECT
    mes_label,
    mes_referencia,
    sala_id,
    sala_codigo,
    sala_nome,
    bloco,
    tipo_sala,
    capacidade,
    sala_ativa,
    qtd_reservas_validas,
    qtd_reservas_ativas,
    qtd_reservas_concluidas,
    qtd_reservas_canceladas,
    horas_ocupadas,
    horas_disponiveis,
    taxa_ocupacao_pct
FROM mv_ocupacao_mensal
WHERE mes_referencia = date_trunc('month', %s::date)::date
{filtro_sala}
ORDER BY taxa_ocupacao_pct DESC, sala_codigo ASC;
"""


class ConfiguracaoBancoError(RuntimeError):
    """Erro lançado quando a string de conexão com o banco não está configurada."""


class ErroBancoDados(RuntimeError):
    """Encapsula erros retornados pelo PostgreSQL mantendo SQLSTATE e diagnósticos."""

    def __init__(
        self,
        mensagem: str,
        *,
        sqlstate: str | None = None,
        constraint: str | None = None,
        detail: str | None = None,
        hint: str | None = None,
    ) -> None:
        super().__init__(mensagem)
        self.sqlstate = sqlstate
        self.constraint = constraint
        self.detail = detail
        self.hint = hint


def serializar_para_json(valor: Any) -> Any:
    """Converte tipos Python/PostgreSQL (datetime, date, Decimal) para JSON válido."""
    if isinstance(valor, (datetime, date)):
        return valor.isoformat()
    if isinstance(valor, Decimal):
        return float(valor)
    if isinstance(valor, dict):
        return {k: serializar_para_json(v) for k, v in valor.items()}
    if isinstance(valor, list):
        return [serializar_para_json(item) for item in valor]
    return valor


def obter_database_url(dsn: str | None = None) -> str:
    """Resolve a URL de conexão priorizando argumento explícito, APP_DATABASE_URL e DATABASE_URL.

    Args:
        dsn: String de conexão explícita opcional (ex.: passada via ``--dsn``).

    Returns:
        String de conexão PostgreSQL não vazia.

    Raises:
        ConfiguracaoBancoError: Se nenhuma URL de conexão estiver definida.
    """
    if not (dsn and dsn.strip()):
        load_dotenv()
    url = dsn or os.getenv("APP_DATABASE_URL") or os.getenv("DATABASE_URL")
    if not url or not url.strip():
        raise ConfiguracaoBancoError(
            "String de conexão não configurada. Defina APP_DATABASE_URL ou DATABASE_URL no arquivo .env "
            "(ex.: postgresql://app_reservas:app_reservas_dev@localhost:5432/trabalho_db)."
        )
    return url.strip()


def formatar_erro_postgres(err: psycopg.Error) -> ErroBancoDados:
    """Extrai mensagem primária, SQLSTATE, constraint, detail e hint de um psycopg.Error.

    Args:
        err: Exceção lançada pelo driver ``psycopg``.

    Returns:
        Instância de :class:`ErroBancoDados` pronta para exibição pela CLI.
    """
    diag = getattr(err, "diag", None)
    sqlstate = getattr(err, "sqlstate", None)
    primary = (getattr(diag, "message_primary", None) if diag else None) or str(err).strip()
    constraint = getattr(diag, "constraint_name", None) if diag else None
    detail = getattr(diag, "message_detail", None) if diag else None
    hint = getattr(diag, "message_hint", None) if diag else None

    partes = [primary]
    if sqlstate:
        partes[0] = f"[SQLSTATE {sqlstate}] {primary}"
    if constraint:
        partes.append(f"Constraint: {constraint}")
    if detail:
        partes.append(f"Detalhe: {detail}")
    if hint:
        partes.append(f"Dica: {hint}")

    return ErroBancoDados(
        "\n".join(partes),
        sqlstate=sqlstate,
        constraint=constraint,
        detail=detail,
        hint=hint,
    )


def _abrir_conexao(dsn: str | None = None) -> psycopg.Connection[dict[str, Any]]:
    """Abre a conexão crua com ``autocommit=True`` e ``dict_row``."""
    url = obter_database_url(dsn)
    try:
        # autocommit=True evita que o SELECT inicial abra transação externa,
        # garantindo que `with conn.transaction():` faça COMMIT real ao concluir.
        return psycopg.connect(url, autocommit=True, row_factory=dict_row)
    except psycopg.Error as err:
        raise formatar_erro_postgres(err) from err


def obter_role_atual(conn: psycopg.Connection[dict[str, Any]]) -> str | None:
    """Consulta a role efetiva (``current_user``) no PostgreSQL."""
    try:
        row = conn.execute("SELECT current_user AS role_atual;").fetchone()
    except psycopg.Error as err:
        logger.debug("Erro ao consultar current_user", exc_info=err)
        raise formatar_erro_postgres(err) from err
    return row["role_atual"] if row else None


def _avisar_se_role_divergente(role_atual: str | None) -> None:
    if role_atual != "app_reservas":
        print(
            f"Aviso: conectado como role '{role_atual}', esperado 'app_reservas'.",
            file=sys.stderr,
        )


def consultar_status_conexao(dsn: str | None = None) -> dict[str, Any]:
    """Abre uma conexão única para consultar ``current_user`` sem consulta duplicada."""
    conn = _abrir_conexao(dsn)
    try:
        role_atual = obter_role_atual(conn)
        _avisar_se_role_divergente(role_atual)
        return {"role": role_atual}
    finally:
        conn.close()


@contextmanager
def conectar_banco(dsn: str | None = None) -> Iterator[psycopg.Connection[dict[str, Any]]]:
    """Abre conexão com o PostgreSQL utilizando ``dict_row`` e verifica a role ativa.

    Args:
        dsn: String de conexão explícita opcional.

    Yields:
        Conexão ativa ``psycopg.Connection`` configurada com ``row_factory=dict_row``.

    Raises:
        ConfiguracaoBancoError: Se a URL de conexão não estiver configurada.
        ErroBancoDados: Em falhas de conexão ou autenticação no PostgreSQL.
    """
    conn = _abrir_conexao(dsn)
    try:
        role_atual = obter_role_atual(conn)
        _avisar_se_role_divergente(role_atual)
        yield conn
    finally:
        conn.close()


def normalizar_mes(mes: str) -> date:
    """Converte entrada ``YYYY-MM`` ou ``YYYY-MM-DD`` em ``date`` para passagem ao SQL.

    Args:
        mes: Mês no formato ``YYYY-MM`` ou data ``YYYY-MM-DD``.

    Returns:
        Objeto ``date`` correspondente (1º dia do mês quando informado ``YYYY-MM``).

    Raises:
        ValueError: Se o formato de data/mês for sintaticamente inválido.
    """
    valor = mes.strip()
    if len(valor) == 7 and valor[4] == "-":
        return datetime.strptime(f"{valor}-01", "%Y-%m-%d").date()
    return date.fromisoformat(valor)


def consultar_agenda_dia(
    conn: psycopg.Connection[dict[str, Any]],
    *,
    data_agenda: str,
    sala_id: int | None = None,
    sala_codigo: str | None = None,
) -> list[dict[str, Any]]:
    """Consulta a agenda diária de uma sala na view ``v_agenda_dia``.

    Args:
        conn: Conexão ativa com o PostgreSQL.
        data_agenda: Data civil no formato ``YYYY-MM-DD``.
        sala_id: Identificador numérico da sala (mutuamente exclusivo com ``sala_codigo``).
        sala_codigo: Código único da sala (ex.: ``LAB-101``).

    Returns:
        Lista de reservas não canceladas da sala na data informada.

    Raises:
        ValueError: Se nem ``sala_id`` nem ``sala_codigo`` forem informados (ou ambos).
        ErroBancoDados: Se o PostgreSQL retornar erro de permissão, tipo ou view ausente.
    """
    if (sala_id is None) == (sala_codigo is None):
        raise ValueError("Informe exatamente um identificador de sala: sala_id ou sala_codigo.")

    chave = "sala_id" if sala_id is not None else "sala_codigo"
    valor: int | str = sala_id if sala_id is not None else str(sala_codigo)
    query = _AGENDA_BASE_SQL.format(filtro_coluna=_AGENDA_FILTRO_COLUNA[chave])

    try:
        return conn.execute(query, (valor, data_agenda, data_agenda)).fetchall()
    except psycopg.Error as err:
        logger.debug("Erro ao consultar v_agenda_dia", exc_info=err)
        raise formatar_erro_postgres(err) from err


def criar_reserva(
    conn: psycopg.Connection[dict[str, Any]],
    *,
    usuario_id: int,
    sala_id: int,
    inicio: str | None,
    fim: str | None,
    qtd_participantes: int,
    finalidade: str | None,
) -> dict[str, Any]:
    """Cria uma reserva chamando ``criar_reserva(...)`` sem validações de regra no cliente.

    Args:
        conn: Conexão ativa com o PostgreSQL.
        usuario_id: ID do usuário solicitante.
        sala_id: ID da sala desejada.
        inicio: Data/hora de início (string compatível com ``TIMESTAMPTZ``).
        fim: Data/hora de término (string compatível com ``TIMESTAMPTZ``).
        qtd_participantes: Quantidade prevista de participantes.
        finalidade: Descrição da finalidade da reserva.

    Returns:
        Dicionário com os dados da reserva criada retornados pelo banco.

    Raises:
        ErroBancoDados: Qualquer violação de parâmetro, FK, capacidade, duração,
            limite de reservas ativas ou conflito de horário (``23P01``).
    """
    try:
        with conn.transaction():
            row = conn.execute(
                _CRIAR_RESERVA_SQL,
                (usuario_id, sala_id, inicio, fim, qtd_participantes, finalidade),
            ).fetchone()
    except psycopg.Error as err:
        logger.debug("Erro do banco em criar_reserva", exc_info=err)
        raise formatar_erro_postgres(err) from err

    if row is None:
        raise ErroBancoDados("criar_reserva não retornou nenhum registro.")
    return row


def cancelar_reserva(
    conn: psycopg.Connection[dict[str, Any]],
    *,
    reserva_id: int,
    usuario_id: int | None = None,
) -> dict[str, Any]:
    """Cancela uma reserva chamando ``cancelar_reserva(...)`` no PostgreSQL.

    Args:
        conn: Conexão ativa com o PostgreSQL.
        reserva_id: Identificador da reserva a cancelar.
        usuario_id: ID opcional do usuário solicitante (validado no banco).

    Returns:
        Dicionário com o registro atualizado da reserva cancelada.

    Raises:
        ErroBancoDados: Qualquer erro retornado pelo banco (inexistente ``P0002``,
            já cancelada/concluída ``55000``, sem permissão ``42501``, etc.).
    """
    try:
        with conn.transaction():
            row = conn.execute(
                _CANCELAR_RESERVA_SQL,
                (reserva_id, usuario_id),
            ).fetchone()
    except psycopg.Error as err:
        logger.debug("Erro do banco em cancelar_reserva", exc_info=err)
        raise formatar_erro_postgres(err) from err

    if row is None:
        raise ErroBancoDados("cancelar_reserva não retornou nenhum registro.")
    return row


def consultar_ocupacao_mensal(
    conn: psycopg.Connection[dict[str, Any]],
    *,
    sala_id: int,
    mes: str,
) -> list[dict[str, Any]]:
    """Consulta a taxa de ocupação mensal chamando ``taxa_ocupacao(sala, mes)``.

    Args:
        conn: Conexão ativa com o PostgreSQL.
        sala_id: Identificador da sala.
        mes: Mês de referência no formato ``YYYY-MM`` ou ``YYYY-MM-DD``.

    Returns:
        Linhas retornadas pela function ``taxa_ocupacao`` no PostgreSQL.

    Raises:
        ValueError: Se ``mes`` não estiver em formato ``YYYY-MM`` ou ``YYYY-MM-DD``.
        ErroBancoDados: Se o PostgreSQL retornar erro na chamada da function.
    """
    data_mes = normalizar_mes(mes)
    try:
        return conn.execute(_TAXA_OCUPACAO_SQL, (sala_id, data_mes)).fetchall()
    except psycopg.Error as err:
        logger.debug("Erro ao consultar taxa_ocupacao", exc_info=err)
        raise formatar_erro_postgres(err) from err


def consultar_relatorio_ocupacao_mensal(
    conn: psycopg.Connection[dict[str, Any]],
    *,
    mes: str,
    sala_id: int | None = None,
) -> list[dict[str, Any]]:
    """Consulta o relatório mensal de ocupação na materialized view ``mv_ocupacao_mensal``.

    Args:
        conn: Conexão ativa com o PostgreSQL (role ``app_reservas``).
        mes: Mês de referência no formato ``YYYY-MM`` ou ``YYYY-MM-DD``.
        sala_id: ID opcional de uma sala; quando ``None``, retorna todas as salas do mês.

    Returns:
        Lista de linhas da materialized view ``mv_ocupacao_mensal`` ordenadas por ocupação.
    """
    data_mes = normalizar_mes(mes)
    if sala_id is not None:
        query = _RELATORIO_OCUPACAO_MV_BASE_SQL.format(filtro_sala="  AND sala_id = %s::int\n")
        params: tuple[Any, ...] = (data_mes, sala_id)
    else:
        query = _RELATORIO_OCUPACAO_MV_BASE_SQL.format(filtro_sala="")
        params = (data_mes,)

    try:
        return conn.execute(query, params).fetchall()
    except psycopg.Error as err:
        logger.debug("Erro ao consultar mv_ocupacao_mensal", exc_info=err)
        raise formatar_erro_postgres(err) from err
