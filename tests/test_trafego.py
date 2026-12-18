import pytest
from fastmcp import Client

from app.server import criar_servidor

PERIODO = {"inicio": "2026-12-01", "fim": "2026-12-15"}
SEM_FILTRO = {"p_campanhas": None, "p_conjuntos": None, "p_anuncios": None, "p_plataformas": None}


def _params(fake_banco, funcao):
    return [c[2] for c in fake_banco["chamadas"] if c[0] == funcao]


@pytest.mark.parametrize(
    ("ferramenta", "extras"),
    [
        ("desempenho_anuncios", {"p_agrupar": "anuncio", "p_limite": 30}),
        ("evolucao_anuncios", {"p_granularidade": "dia"}),
        ("leads_de_anuncios", {"p_situacao": "todos", "p_limite": 50, "p_offset": 0}),
    ],
)
async def test_filtros_viram_listas(fake_banco, ferramenta, extras):
    funcao = f"mcp_{ferramenta}"
    fake_banco["respostas"][funcao] = {}
    base = {"p_inicio": "2026-12-01", "p_fim": "2026-12-15", **extras}
    async with Client(criar_servidor()) as client:
        await client.call_tool(ferramenta, PERIODO)
        await client.call_tool(
            ferramenta,
            {**PERIODO, "campanha_id": "c1", "conjunto_id": "j1", "anuncio_id": "120", "plataforma": " Instagram "},
        )
    sem, com = _params(fake_banco, funcao)
    assert sem == {**base, **SEM_FILTRO}
    assert com == {
        **base, "p_campanhas": ["c1"], "p_conjuntos": ["j1"], "p_anuncios": ["120"],
        "p_plataformas": ["instagram"],
    }


async def test_desempenho_compara_totais(fake_banco):
    fake_banco["respostas"]["mcp_desempenho_anuncios"] = {"totais": {"cliques": 10, "leads": 8}}
    async with Client(criar_servidor()) as client:
        r = await client.call_tool("desempenho_anuncios", {**PERIODO, "comparar_com_anterior": True})
    metricas = r.data["comparacao_periodo_anterior"]["metricas"]
    assert metricas["leads"]["atual"] == 8 and metricas["cliques"]["variacao_pct"] == 0.0
    assert [p["p_inicio"] for p in _params(fake_banco, "mcp_desempenho_anuncios")] == ["2026-12-01", "2026-11-16"]


async def test_leads_de_anuncios_mascara_telefone(fake_banco):
    fake_banco["respostas"]["mcp_leads_de_anuncios"] = {"leads": [{"telefone": "5547996769409"}]}
    async with Client(criar_servidor()) as client:
        r = await client.call_tool("leads_de_anuncios", {"situacao": "perdidos"})
    assert r.data["leads"][0]["telefone"] == "(47) 9****-9409"


@pytest.mark.parametrize(
    ("ferramenta", "args"),
    [("evolucao_anuncios", {"granularidade": "hora"}), ("leads_de_anuncios", {"situacao": "x"})],
)
async def test_opcao_invalida_nao_chama_banco(fake_banco, ferramenta, args):
    async with Client(criar_servidor()) as client:
        r = await client.call_tool(ferramenta, args, raise_on_error=False)
    assert r.is_error and not _params(fake_banco, f"mcp_{ferramenta}")
