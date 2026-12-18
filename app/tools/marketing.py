"""Marketing: anúncios do Meta, campanhas de WhatsApp e demanda x estoque."""

from typing import Annotated, Literal

from fastmcp import FastMCP
from pydantic import Field

from app.core.consulta import consultar
from app.tools.comercial import Comparar, Fim, Inicio, Limite, _consultar_comparando, _periodo
from app.tools.contexto import LEITURA

TAGS = {"marketing"}

CampanhaId = Annotated[str | None, Field(description="Filtra por `campanha_id` (de `desempenho_anuncios`).")]
ConjuntoId = Annotated[str | None, Field(description="Filtra por `conjunto_id` (de `desempenho_anuncios`).")]
AnuncioId = Annotated[str | None, Field(description="Filtra por `anuncio_id` (de `desempenho_anuncios`).")]
Plataforma = Annotated[
    str | None, Field(description='Filtra por plataforma, como vem em `desempenho_anuncios` (ex.: "instagram").')
]


def _filtros(
    campanha_id: str | None, conjunto_id: str | None, anuncio_id: str | None, plataforma: str | None
) -> dict[str, list[str] | None]:
    return {
        "p_campanhas": [campanha_id] if campanha_id else None,
        "p_conjuntos": [conjunto_id] if conjunto_id else None,
        "p_anuncios": [anuncio_id] if anuncio_id else None,
        "p_plataformas": [plataforma.strip().lower()] if plataforma else None,
    }


def registrar(mcp: FastMCP) -> None:
    @mcp.tool(annotations=LEITURA, tags=TAGS)
    async def desempenho_anuncios(
        inicio: Inicio = None,
        fim: Fim = None,
        agrupar_por: Literal["anuncio", "conjunto", "campanha", "plataforma"] = "anuncio",
        campanha_id: CampanhaId = None,
        conjunto_id: ConjuntoId = None,
        anuncio_id: AnuncioId = None,
        plataforma: Plataforma = None,
        comparar_com_anterior: Comparar = False,
        limite: Annotated[int, Field(ge=1, le=100, description="Máximo de grupos.")] = 30,
    ) -> dict:
        """Tráfego do Meta (Facebook/Instagram) que levou o cliente ao WhatsApp, com os
        mesmos números da tela Meta Ads do CRM: cliques, leads, vendas, receita, perdas,
        em aberto e conversão, no total e por anúncio, conjunto, campanha ou plataforma.
        Por anúncio, traz também título e texto: use para comparar o que dizem os
        anúncios que vendem e os que não vendem.

        - O período é o do CLIQUE. Vendas e perdas contam até hoje, então períodos
          recentes têm conversão menor, e vendas antigas de outros anúncios não aparecem.
        - Um lead que clicou em dois anúncios conta em cada um: NÃO some os grupos, use
          `totais`.
        - "Clique" aqui é conversa iniciada no WhatsApp, não o clique do Gerenciador de
          Anúncios. O CRM não tem gasto, impressões, CPM nem CTR do Meta: não calcule custo
          por lead com estes dados. Investimento cadastrado à mão: `leads_por_origem`.
        - `pct_leads_com_campanha_identificada` baixo: o Meta não enviou campanha nem
          conjunto para esta loja; analise por anúncio e diga isso.
        - Peso do tráfego pago: `leads_novos_vindos_de_anuncio` sobre `leads_novos_da_loja`.
        - Com `comparar_com_anterior`, o período anterior teve mais tempo para vender."""
        params = {
            "p_agrupar": agrupar_por,
            "p_limite": limite,
            **_filtros(campanha_id, conjunto_id, anuncio_id, plataforma),
        }
        if comparar_com_anterior:
            return await _consultar_comparando(
                "mcp_desempenho_anuncios", params, inicio, fim, lambda r: r.get("totais") or {}
            )
        return await consultar("mcp_desempenho_anuncios", {**_periodo(inicio, fim), **params})

    @mcp.tool(annotations=LEITURA, tags=TAGS)
    async def evolucao_anuncios(
        inicio: Inicio = None,
        fim: Fim = None,
        granularidade: Literal["dia", "semana", "mes"] = "dia",
        campanha_id: CampanhaId = None,
        conjunto_id: ConjuntoId = None,
        anuncio_id: AnuncioId = None,
        plataforma: Plataforma = None,
    ) -> dict:
        """Evolução dos leads vindos de anúncios do Meta por dia, semana (começa na
        segunda) ou mês, no total e nas 10 maiores campanhas identificadas. Use para
        achar quedas, picos e campanhas que pararam.

        Datas sem leads não aparecem na série: considere zero. A primeira e a última
        semana ou mês podem estar incompletas. Um lead que voltou a clicar em outra data
        conta nas duas, então não some a série: o total está em `desempenho_anuncios`."""
        return await consultar(
            "mcp_evolucao_anuncios",
            {
                **_periodo(inicio, fim),
                "p_granularidade": granularidade,
                **_filtros(campanha_id, conjunto_id, anuncio_id, plataforma),
            },
        )

    @mcp.tool(annotations=LEITURA, tags=TAGS)
    async def leads_de_anuncios(
        inicio: Inicio = None,
        fim: Fim = None,
        situacao: Literal["todos", "em_aberto", "vendidos", "perdidos"] = "todos",
        campanha_id: CampanhaId = None,
        conjunto_id: ConjuntoId = None,
        anuncio_id: AnuncioId = None,
        plataforma: Plataforma = None,
        limite: Limite = 50,
        offset: Annotated[int, Field(ge=0, description="Paginação: itens a pular.")] = 0,
    ) -> dict:
        """Lista os leads que vieram dos anúncios do Meta (cliques mais recentes
        primeiro), com anúncio, campanha, plataforma, etapa, responsável, valor da venda e
        motivo da perda. Cada lead aparece uma vez, com o último anúncio em que clicou
        dentro dos filtros. Use com `anuncio_id` para entender por que um anúncio traz
        leads que não compram; a ficha completa está em `detalhar_lead`."""
        return await consultar(
            "mcp_leads_de_anuncios",
            {
                **_periodo(inicio, fim),
                "p_situacao": situacao,
                **_filtros(campanha_id, conjunto_id, anuncio_id, plataforma),
                "p_limite": limite,
                "p_offset": offset,
            },
        )

    @mcp.tool(annotations=LEITURA, tags=TAGS)
    async def resultado_campanhas(
        inicio: Inicio = None,
        fim: Fim = None,
        horas_resposta: Annotated[
            int, Field(ge=1, le=168, description="Janela para considerar que o cliente respondeu.")
        ] = 72,
    ) -> dict:
        """Resultado das campanhas de disparo em massa no WhatsApp iniciadas no
        período: destinatários, leads que receberam, falhas de envio, quantos
        clientes responderam dentro da janela e quantos desses leads foram vendidos
        depois do envio. Campanhas em andamento ou pausadas ainda não enviaram para
        todos os destinatários.

        "vendas_depois" não prova que a campanha causou a venda; use como indício.
        Falha alta costuma indicar números inválidos ou instância desconectada."""
        return await consultar(
            "mcp_resultado_campanhas",
            {**_periodo(inicio, fim), "p_horas_resposta": horas_resposta},
        )

    @mcp.tool(annotations=LEITURA, tags=TAGS)
    async def demanda_x_estoque(
        inicio: Inicio = None,
        fim: Fim = None,
        limite: Annotated[int, Field(ge=1, le=100, description="Máximo de modelos por lista.")] = 30,
    ) -> dict:
        """Cruza os modelos de carro que os clientes procuraram com o estoque:
        modelos mais procurados (e quantos há disponíveis), procurados que a loja
        não tem disponível e disponíveis que ninguém procurou no período.

        Sinais de interesse: o título do anúncio do Meta que o cliente clicou (reflete
        o que a loja anunciou) e o carro informado à IA de qualificação (pedido
        espontâneo). O modelo é reconhecido pelo nome (ex.: "prisma", "t-cross").
        Se `sinais_com_modelo_identificado` for pequeno perto de `sinais_de_interesse`,
        os anúncios são institucionais e não há dado suficiente: diga isso em vez de
        concluir sobre a demanda."""
        return await consultar(
            "mcp_demanda_estoque", {**_periodo(inicio, fim), "p_limite": limite}
        )
