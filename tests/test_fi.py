import pytest
from fastmcp import Client

from app.core import access, supabase
from app.server import criar_servidor

FERRAMENTAS_FI = {"fi_resumo", "fi_bancos", "fi_clientes", "fi_simulacoes_lead"}
LEAD = "0b7e8c2a-1d3f-4a5b-9c6d-7e8f9a0b1c2d"
VENDEDOR = "1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d"
PERIODO = {"inicio": "2026-12-01", "fim": "2026-12-15"}


@pytest.fixture
def loja_com_fi(fake_banco):
    fake_banco["contexto"]["modulo_fi"] = True
    return fake_banco


def _params(fake_banco, funcao):
    return [c[2] for c in fake_banco["chamadas"] if c[0] == funcao][-1]


def _funcoes(fake_banco):
    return [c[0] for c in fake_banco["chamadas"]]


async def test_loja_sem_modulo_nao_ve_ferramentas(fake_banco):
    async with Client(criar_servidor()) as client:
        nomes = {t.name for t in await client.list_tools()}
    assert not nomes & FERRAMENTAS_FI


@pytest.mark.parametrize(
    ("ferramenta", "args"),
    [("fi_resumo", {}), ("fi_bancos", {}), ("fi_clientes", {}), ("fi_simulacoes_lead", {"lead_id": LEAD})],
)
async def test_loja_sem_modulo_e_barrada_ao_chamar(fake_banco, ferramenta, args):
    async with Client(criar_servidor()) as client:
        r = await client.call_tool(ferramenta, args, raise_on_error=False)
    assert r.is_error and access.MSG_SEM_MODULO_FI in r.content[0].text
    assert f"mcp_{ferramenta}" not in _funcoes(fake_banco)


async def test_banco_antigo_sem_o_campo_fica_bloqueado(fake_banco):
    # Servidor novo com a migration ainda não aplicada: mcp_contexto não traz modulo_fi
    del fake_banco["contexto"]["modulo_fi"]
    async with Client(criar_servidor()) as client:
        nomes = {t.name for t in await client.list_tools()}
    assert "info_loja" in nomes and not nomes & FERRAMENTAS_FI


async def test_loja_com_modulo_ve_fi_mas_nao_conteudo_de_chat(loja_com_fi):
    async with Client(criar_servidor()) as client:
        ferramentas = {t.name: t for t in await client.list_tools()}
    assert FERRAMENTAS_FI <= set(ferramentas)
    assert all(ferramentas[n].annotations.read_only_hint for n in FERRAMENTAS_FI)
    assert "ler_conversa" not in ferramentas


async def test_banco_nega_com_cache_desatualizado(loja_com_fi):
    # O módulo foi desligado, mas o servidor ainda está com o contexto em cache
    loja_com_fi["respostas"]["mcp_fi_resumo"] = supabase.AcessoNegadoBanco("mcp: loja sem o módulo F&I")
    async with Client(criar_servidor()) as client:
        r = await client.call_tool("fi_resumo", {}, raise_on_error=False)
    assert r.is_error and access.MSG_SEM_MODULO_FI in r.content[0].text


async def test_parametros(loja_com_fi):
    loja_com_fi["respostas"] |= {"mcp_fi_resumo": {}, "mcp_fi_bancos": [], "mcp_fi_clientes": {}}
    base = {"p_inicio": "2026-12-01", "p_fim": "2026-12-15", "p_vendedor": VENDEDOR}
    async with Client(criar_servidor()) as client:
        for nome in ("fi_resumo", "fi_bancos", "fi_clientes"):
            await client.call_tool(nome, {**PERIODO, "vendedor_id": VENDEDOR})
    assert _params(loja_com_fi, "mcp_fi_resumo") == base
    assert _params(loja_com_fi, "mcp_fi_bancos") == base
    assert _params(loja_com_fi, "mcp_fi_clientes") == {
        **base, "p_situacao": "aprovados_em_aberto", "p_limite": 50, "p_offset": 0,
    }


async def test_clientes_mascara_telefone_e_valida_situacao(loja_com_fi):
    loja_com_fi["respostas"]["mcp_fi_clientes"] = {"clientes": [{"telefone": "5547996769409"}]}
    async with Client(criar_servidor()) as client:
        r = await client.call_tool("fi_clientes", {"situacao": "todos"})
        invalida = await client.call_tool("fi_clientes", {"situacao": "x"}, raise_on_error=False)
    assert r.data["clientes"][0]["telefone"] == "(47) 9****-9409"
    assert invalida.is_error


async def test_simulacoes_do_lead_mascara_mensagem_do_banco(loja_com_fi):
    loja_com_fi["respostas"]["mcp_fi_simulacoes_lead"] = {
        "simulacoes": [{"mensagem": "Celular em uso pelo CPF 123.456.789-09"}, {"mensagem": None}],
    }
    async with Client(criar_servidor()) as client:
        r = await client.call_tool("fi_simulacoes_lead", {"lead_id": LEAD})
    assert "123.456" not in r.data["simulacoes"][0]["mensagem"]
    assert r.data["simulacoes"][1]["mensagem"] is None


async def test_simulacoes_de_lead_de_outra_loja(loja_com_fi):
    loja_com_fi["respostas"]["mcp_fi_simulacoes_lead"] = None
    async with Client(criar_servidor()) as client:
        r = await client.call_tool("fi_simulacoes_lead", {"lead_id": LEAD}, raise_on_error=False)
    assert r.is_error and "não encontrado" in r.content[0].text
