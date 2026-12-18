"""F&I: simulações de financiamento (exige `empresas.modulo_fi`)."""

from typing import Annotated, Any, Literal
from uuid import UUID

from fastmcp import FastMCP
from fastmcp.exceptions import ToolError
from pydantic import Field

from app.core.access import MSG_SEM_MODULO_FI, TAG_MODULO_FI
from app.core.consulta import consultar
from app.tools.comercial import Fim, Inicio, Limite, VendedorId, _periodo
from app.tools.contexto import LEITURA
from app.utils import mascara

TAGS = {"fi", TAG_MODULO_FI}


async def _consultar_fi(funcao: str, params: dict[str, Any]) -> Any:
    return await consultar(funcao, params, msg_negado=MSG_SEM_MODULO_FI)


def registrar(mcp: FastMCP) -> None:
    @mcp.tool(annotations=LEITURA, tags=TAGS)
    async def fi_resumo(
        inicio: Inicio = None, fim: Fim = None, vendedor_id: VendedorId = None
    ) -> dict:
        """Visão geral do F&I no período, com os mesmos números da tela de Análise do
        CRM: simulações aprovadas, reprovadas, com erro e em andamento; clientes
        simulados e aprovados; valor financiado, parcela e taxa médios; por dia, por
        banco e por vendedor (quem simulou). `vendedor_id` filtra quem simulou.

        Cada cliente costuma ser simulado em vários bancos: para falar de pessoas use
        `clientes`, não `totais`. `volume_aprovado` soma a maior oferta de cada cliente.
        `erros` são falhas técnicas, de cadastro ou de dados, não recusa de crédito.
        `credito_x_venda` mostra a situação ATUAL do lead (vendido, perdido, em aberto)
        conforme o resultado do crédito; a venda pode ter sido à vista.
        Veja `primeira_simulacao_da_loja`: antes dessa data não há dados."""
        return await _consultar_fi(
            "mcp_fi_resumo", {**_periodo(inicio, fim), "p_vendedor": vendedor_id}
        )

    @mcp.tool(annotations=LEITURA, tags=TAGS)
    async def fi_bancos(
        inicio: Inicio = None, fim: Fim = None, vendedor_id: VendedorId = None
    ) -> list:
        """Compara os bancos no período: aprovação, taxa média, valor financiado médio,
        tempo de resposta e falhas por tipo.

        - `aprovacao_pct` considera só respostas do banco (aprovadas + reprovadas). Alguns
          bancos quase não reprovam na simulação e deixam a análise para a proposta, então
          aprovação perto de 100% não significa crédito garantido.
        - Para dizer qual banco é mais barato, use `vezes_com_a_menor_taxa` sobre
          `disputas_de_taxa` (mesmo cliente, carro e entrada). A taxa média mistura clientes
          diferentes. Taxa nula = o banco não informa a taxa na simulação.
        - `erros_por_tipo`: portal (instabilidade do site do banco), credencial (senha
          recusada ou vencida), cadastro (cadastro da loja no banco), dados (cliente,
          veículo ou valores), computador e internet_da_loja (conexão da loja),
          fora_do_horario, inesperado. Credencial e cadastro a própria loja resolve."""
        return await _consultar_fi(
            "mcp_fi_bancos", {**_periodo(inicio, fim), "p_vendedor": vendedor_id}
        )

    @mcp.tool(annotations=LEITURA, tags=TAGS)
    async def fi_clientes(
        inicio: Inicio = None,
        fim: Fim = None,
        situacao: Literal[
            "aprovados_em_aberto",
            "aprovados_perdidos",
            "aprovados",
            "reprovados",
            "sem_resposta",
            "todos",
        ] = "aprovados_em_aberto",
        vendedor_id: VendedorId = None,
        limite: Limite = 50,
        offset: Annotated[int, Field(ge=0, description="Paginação: itens a pular.")] = 0,
    ) -> dict:
        """Clientes simulados no período (um por linha, mais recentes primeiro), com os
        bancos que aprovaram, maior valor financiado, menor taxa, etapa e responsável.

        O padrão, "aprovados_em_aberto", são as oportunidades quentes: crédito
        pré-aprovado e venda ainda não fechada. "aprovados_perdidos" tinham crédito e
        foram perdidos. "reprovados" = nenhum banco aprovou e ao menos um recusou.
        "sem_resposta" = só erros ou simulações em andamento (vale simular de novo).
        `vendedor_id` filtra quem simulou. Condições por banco: `fi_simulacoes_lead`.

        Resultado de crédito é informação delicada: use só para orientar o atendimento."""
        return await _consultar_fi(
            "mcp_fi_clientes",
            {
                **_periodo(inicio, fim),
                "p_situacao": situacao,
                "p_vendedor": vendedor_id,
                "p_limite": limite,
                "p_offset": offset,
            },
        )

    @mcp.tool(annotations=LEITURA, tags=TAGS)
    async def fi_simulacoes_lead(
        lead_id: Annotated[UUID, Field(description="Id do lead (de `fi_clientes` ou `buscar_lead`).")],
    ) -> dict:
        """Condições que cada banco ofereceu a um lead (30 simulações mais recentes):
        valor financiado, entrada, entrada mínima, taxa, CET, parcelas por prazo,
        retorno da loja e, quando não aprovou, a mensagem do banco. Simulações com o
        mesmo `lote` usaram os mesmos dados e podem ser comparadas entre si.

        Parcela com situação "avaliar" ainda depende de análise do banco. As condições
        valem para o dia da simulação: confirme antes de prometer ao cliente."""
        resultado = await _consultar_fi("mcp_fi_simulacoes_lead", {"p_lead_id": lead_id})
        if resultado is None:
            raise ToolError("Lead não encontrado nesta loja.")
        for simulacao in resultado.get("simulacoes", []):
            simulacao["mensagem"] = mascara.texto(simulacao.get("mensagem"))
        return resultado
