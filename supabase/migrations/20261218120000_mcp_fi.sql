-- =============================================================================
-- MCP (F&I): simulações de financiamento, só para lojas com empresas.modulo_fi.
--
-- APLICAR ANTES do deploy do servidor. Compatível com o servidor antigo: só
-- acrescenta o campo modulo_fi em mcp_contexto e mcp_info_loja.
--
-- SECURITY INVOKER em todas as funções de dados, de propósito: fi_analise não filtra
-- empresa_id, quem separa as lojas é a RLS de fi_simulacoes. Chamada de dentro de uma
-- função SECURITY DEFINER, ela somaria TODAS as lojas.
--
-- Nunca sai daqui: entrada->negociacao (CPF, nascimento, e-mail, telefone, placa),
-- fi_fichas, fi_credenciais_bancarias, fi_codigos_verificacao, fi_dispositivos,
-- fi_ativacoes e a captura de tela da simulação.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- Contexto e info_loja passam a informar se a loja tem o módulo
-- -----------------------------------------------------------------------------
create or replace function public.mcp_contexto()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'user_id', p.uuid,
    'nome', p.full_name,
    'empresa_id', p.empresa_id,
    'empresa_nome', e.nome,
    'is_admin', coalesce(p.is_admin, false),
    'empresa_ativa', coalesce(e.ativo, false),
    'habilitado', coalesce(c.habilitado, false),
    'permite_conteudo_chat', coalesce(c.permite_conteudo_chat, false),
    'modulo_fi', coalesce(e.modulo_fi, false)
  )
  from public.profiles p
  join public.empresas e on e.id = p.empresa_id
  left join public.mcp_empresa_config c on c.empresa_id = p.empresa_id
  where p.uuid = auth.uid()
$$;

create or replace function public.mcp_info_loja()
returns jsonb
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  v_empresa uuid := public.mcp_exigir_admin();
begin
  return jsonb_build_object(
    'loja', (
      select jsonb_build_object('id', e.id, 'nome', e.nome, 'nicho', e.nicho)
      from public.empresas e where e.id = v_empresa
    ),
    'permissoes', (
      select jsonb_build_object(
        'conteudo_chat', coalesce(c.permite_conteudo_chat, false),
        'modulo_fi', coalesce(e.modulo_fi, false)
      )
      from public.mcp_empresa_config c
      join public.empresas e on e.id = c.empresa_id
      where c.empresa_id = v_empresa
    ),
    'pipelines', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', pl.id,
        'nome', pl.name,
        'ativo', pl.active,
        'etapas', coalesce((
          select jsonb_agg(jsonb_build_object(
            'id', s.id, 'nome', s.name, 'posicao', s.position, 'inicial', s.is_inicial
          ) order by s.position)
          from public.stages s
          where s.pipeline_id = pl.id and s.empresa_id = v_empresa
        ), '[]'::jsonb)
      ) order by pl.display_order nulls last, pl.name)
      from public.pipelines pl
      where pl.empresa_id = v_empresa
    ), '[]'::jsonb),
    'equipe', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', p.uuid,
        'nome', p.full_name,
        'admin', coalesce(p.is_admin, false),
        'participa_rodizio', coalesce(p.participa_rotacao, false)
      ) order by p.full_name)
      from public.profiles p
      where p.empresa_id = v_empresa
    ), '[]'::jsonb),
    'whatsapp', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', w.id,
        'nome', coalesce(w.display_name, w.name),
        'status', w.status,
        'ia_ativa', coalesce(w."IA", false)
      ) order by coalesce(w.display_name, w.name))
      from public.whatsapp_instances w
      where w.empresa_id = v_empresa
    ), '[]'::jsonb)
  );
end;
$$;

-- -----------------------------------------------------------------------------
-- mcp_exigir_fi: admin de loja habilitada E com o módulo F&I
-- -----------------------------------------------------------------------------
create or replace function public.mcp_exigir_fi()
returns uuid
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_empresa uuid := public.mcp_exigir_admin();
begin
  if not exists (
    select 1 from public.empresas e where e.id = v_empresa and e.modulo_fi
  ) then
    raise exception 'mcp: loja sem o módulo F&I' using errcode = '42501';
  end if;
  return v_empresa;
end;
$$;

-- Situação da simulação, igual a fi_analise
create or replace function public.mcp__fi_situacao(p_status text, p_resultado jsonb)
returns text
language sql
immutable
as $$
  select case
    when p_status = 'concluida' and p_resultado->>'status' = 'aprovado' then 'aprovado'
    when p_status = 'concluida' and p_resultado->>'status' = 'reprovado' then 'reprovado'
    when p_status = 'erro' then 'erro'
    else 'andamento'
  end
$$;

-- Tipo do erro com as mesmas correções da etiqueta do CRM (features/fi/utils/situacao.ts)
create or replace function public.mcp__fi_tipo_erro(p_erro text, p_tipo text)
returns text
language sql
immutable
as $$
  select case
    when p_erro ~* 'usu[aá]rio e/?ou senha inv[aá]lid|usu[aá]rio ou senha recusad|o safra n[aã]o concluiu o login'
      or p_erro ~* 'credenciais encontram-se expiradas|^o safra n[aã]o abriu a [aá]rea logada$' then 'credencial'
    when p_erro ~* 'an[aá]lise pendente|ainda n[aã]o foi conclu[ií]da'
      or p_erro ~* 'celular em uso|celular.{0,60}outro cpf' then 'dados'
    when p_erro ~* 'internet do computador da loja falhou' then 'internet_da_loja'
    else coalesce(p_tipo, 'inesperado')
  end
$$;

-- -----------------------------------------------------------------------------
-- fi_resumo: os números da tela de Análise do F&I + do crédito à venda
-- -----------------------------------------------------------------------------
create or replace function public.mcp_fi_resumo(
  p_inicio date,
  p_fim date,
  p_vendedor uuid default null
) returns jsonb
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  v_empresa uuid := public.mcp_exigir_fi();
  v_periodo tstzrange := public.mcp_periodo(p_inicio, p_fim);
begin
  return public.fi_analise(p_inicio, p_fim, p_vendedor) || jsonb_build_object(
    'primeira_simulacao_da_loja', (
      select min(s.created_at) from public.fi_simulacoes s where s.empresa_id = v_empresa
    ),
    -- Situação ATUAL do lead de cada cliente simulado no período
    'credito_x_venda', (
      with clientes as (
        select s.lead_id,
               bool_or(public.mcp__fi_situacao(s.status, s.resultado) = 'aprovado') as aprovado,
               bool_or(public.mcp__fi_situacao(s.status, s.resultado) = 'reprovado') as reprovado
        from public.fi_simulacoes s
        where s.empresa_id = v_empresa
          and s.status <> 'cancelada'
          and s.created_at <@ v_periodo
          and (p_vendedor is null or s.profile_id = p_vendedor)
        group by s.lead_id
      ),
      base as (
        select case when c.aprovado then 'com_credito_aprovado'
                    when c.reprovado then 'so_reprovado'
                    else 'sem_resposta_de_banco' end as grupo,
               l.status = 'venda_confirmada' and l.sold_at is not null as vendido,
               l.status = 'perdido' and l.lost_at is not null as perdido,
               l.sold_at is null and l.lost_at is null as em_aberto
        from clientes c
        join public.leads l on l.id = c.lead_id and l.empresa_id = v_empresa
      )
      select coalesce(jsonb_object_agg(grupo, jsonb_build_object(
        'clientes', n, 'vendidos', v, 'perdidos', p, 'em_aberto', a
      )), '{}'::jsonb)
      from (
        select grupo, count(*) n, count(*) filter (where vendido) v,
               count(*) filter (where perdido) p, count(*) filter (where em_aberto) a
        from base group by grupo
      ) g
    )
  );
end;
$$;

-- -----------------------------------------------------------------------------
-- fi_bancos: comparação entre bancos
-- -----------------------------------------------------------------------------
create or replace function public.mcp_fi_bancos(
  p_inicio date,
  p_fim date,
  p_vendedor uuid default null
) returns jsonb
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  v_empresa uuid := public.mcp_exigir_fi();
  v_periodo tstzrange := public.mcp_periodo(p_inicio, p_fim);
begin
  return coalesce((
    with base as (
      select s.id, s.banco, s.lead_id, s.lote_id,
             public.mcp__fi_situacao(s.status, s.resultado) as situacao,
             public.mcp__fi_tipo_erro(s.erro, s.erro_tipo) as tipo_erro,
             nullif(s.resultado->>'taxa_mensal', '')::numeric as taxa,
             nullif(s.resultado->>'valor_financiado', '')::numeric as financiado,
             extract(epoch from s.concluido_em - s.iniciado_em) as segundos
      from public.fi_simulacoes s
      where s.empresa_id = v_empresa
        and s.status <> 'cancelada'
        and s.created_at <@ v_periodo
        and (p_vendedor is null or s.profile_id = p_vendedor)
    ),
    -- Só compara taxa dentro do mesmo lote (mesmo cliente, carro e entrada)
    com_taxa as (
      select id, banco, taxa,
             min(taxa) over (partition by lote_id) as menor,
             count(*) over (partition by lote_id) as concorrentes
      from base
      where situacao = 'aprovado' and taxa > 0 and lote_id is not null
    ),
    disputas as (
      select banco, count(*) as disputas, count(*) filter (where taxa = menor) as vitorias
      from com_taxa where concorrentes > 1 group by banco
    ),
    exclusivos as (
      select banco, count(*) as clientes
      from (
        select lead_id, min(banco) as banco from base
        where situacao = 'aprovado' group by lead_id having count(distinct banco) = 1
      ) x group by banco
    ),
    erros as (
      select banco, jsonb_object_agg(tipo_erro, n) as tipos
      from (select banco, tipo_erro, count(*) n from base where situacao = 'erro' group by 1, 2) x
      group by banco
    ),
    bancos as (
      select banco, count(*) as simulacoes,
             count(*) filter (where situacao = 'aprovado') as aprovadas,
             count(*) filter (where situacao = 'reprovado') as reprovadas,
             count(*) filter (where situacao = 'erro') as erros,
             count(*) filter (where situacao = 'andamento') as andamento,
             round(avg(taxa) filter (where situacao = 'aprovado' and taxa > 0), 2) as taxa_media,
             count(*) filter (where situacao = 'aprovado' and taxa > 0) as com_taxa,
             round(avg(financiado) filter (where situacao = 'aprovado'), 2) as financiado_medio,
             round((percentile_cont(0.5) within group (order by segundos)
                    filter (where situacao in ('aprovado', 'reprovado')))::numeric) as segundos_mediana
      from base group by banco
    )
    select jsonb_agg(jsonb_build_object(
      'banco', coalesce(fb.nome, b.banco),
      'simulacoes', b.simulacoes,
      'aprovadas', b.aprovadas,
      'reprovadas', b.reprovadas,
      'erros', b.erros,
      'em_andamento', b.andamento,
      -- Erro não é resposta do banco: fica fora da taxa de aprovação
      'aprovacao_pct', round(100.0 * b.aprovadas / nullif(b.aprovadas + b.reprovadas, 0), 1),
      'falha_pct', round(100.0 * b.erros / b.simulacoes, 1),
      'erros_por_tipo', coalesce(e.tipos, '{}'::jsonb),
      'taxa_mensal_media_pct', b.taxa_media,
      'aprovadas_com_taxa_informada', b.com_taxa,
      'financiado_medio', b.financiado_medio,
      'disputas_de_taxa', coalesce(d.disputas, 0),
      'vezes_com_a_menor_taxa', coalesce(d.vitorias, 0),
      'clientes_aprovados_so_neste_banco', coalesce(x.clientes, 0),
      'tempo_mediano_resposta_seg', b.segundos_mediana
    ) order by b.simulacoes desc, b.banco)
    from bancos b
    left join public.fi_bancos fb on fb.codigo = b.banco
    left join disputas d on d.banco = b.banco
    left join exclusivos x on x.banco = b.banco
    left join erros e on e.banco = b.banco
  ), '[]'::jsonb);
end;
$$;

-- -----------------------------------------------------------------------------
-- fi_clientes: clientes simulados no período (uma linha por lead)
-- -----------------------------------------------------------------------------
create or replace function public.mcp_fi_clientes(
  p_inicio date,
  p_fim date,
  p_situacao text default 'aprovados_em_aberto',
  p_vendedor uuid default null,
  p_limite integer default 50,
  p_offset integer default 0
) returns jsonb
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  v_empresa uuid := public.mcp_exigir_fi();
  v_periodo tstzrange := public.mcp_periodo(p_inicio, p_fim);
  v_limite integer := least(greatest(coalesce(p_limite, 50), 1), 200);
  v_offset integer := greatest(coalesce(p_offset, 0), 0);
begin
  if p_situacao is null or p_situacao not in ('todos', 'aprovados', 'aprovados_em_aberto', 'aprovados_perdidos',
                                              'reprovados', 'sem_resposta') then
    raise exception 'mcp: situacao deve ser todos, aprovados, aprovados_em_aberto, aprovados_perdidos, reprovados ou sem_resposta'
      using errcode = '22023';
  end if;

  return (
    with base as (
      select s.lead_id, s.profile_id, s.created_at,
             coalesce(fb.nome, s.banco) as banco,
             public.mcp__fi_situacao(s.status, s.resultado) as situacao,
             nullif(s.resultado->>'valor_financiado', '')::numeric as financiado,
             nullif(s.resultado->>'taxa_mensal', '')::numeric as taxa
      from public.fi_simulacoes s
      left join public.fi_bancos fb on fb.codigo = s.banco
      where s.empresa_id = v_empresa
        and s.status <> 'cancelada'
        and s.created_at <@ v_periodo
        and (p_vendedor is null or s.profile_id = p_vendedor)
    ),
    clientes as (
      select lead_id,
             count(distinct banco) as bancos,
             array_agg(distinct banco) filter (where situacao = 'aprovado') as aprovaram,
             count(distinct banco) filter (where situacao = 'reprovado') as reprovaram,
             max(financiado) filter (where situacao = 'aprovado') as maior_financiado,
             min(taxa) filter (where situacao = 'aprovado' and taxa > 0) as menor_taxa,
             max(created_at) as ultima_em,
             (array_agg(profile_id order by created_at desc))[1] as simulado_por
      from base group by lead_id
    ),
    filtrados as (
      select c.*, l.name, l.phone, l.stage_id, l.responsible_uuid,
             case when l.status = 'venda_confirmada' and l.sold_at is not null then 'vendido'
                  when l.status = 'perdido' and l.lost_at is not null then 'perdido'
                  else 'em aberto' end as status_lead
      from clientes c
      join public.leads l on l.id = c.lead_id and l.empresa_id = v_empresa
      where case p_situacao
              when 'todos' then true
              when 'aprovados' then c.aprovaram is not null
              when 'aprovados_em_aberto' then c.aprovaram is not null and l.sold_at is null and l.lost_at is null
              when 'aprovados_perdidos' then c.aprovaram is not null and l.status = 'perdido' and l.lost_at is not null
              when 'reprovados' then c.aprovaram is null and c.reprovaram > 0
              when 'sem_resposta' then c.aprovaram is null and c.reprovaram = 0
            end
    )
    select jsonb_build_object(
      'situacao', p_situacao,
      'total', (select count(*) from filtrados),
      'limite', v_limite,
      'offset', v_offset,
      'clientes', coalesce((
        select jsonb_agg(jsonb_build_object(
          'lead_id', f.lead_id,
          'nome', coalesce(nullif(trim(f.name), ''), 'Sem nome'),
          'telefone', f.phone,
          'status_lead', f.status_lead,
          'etapa', st.name,
          'responsavel', coalesce(r.full_name, 'Sem responsável'),
          'simulado_por', sp.full_name,
          'ultima_simulacao_em', f.ultima_em,
          'dias_desde_a_simulacao', floor(extract(epoch from now() - f.ultima_em) / 86400)::int,
          'bancos_simulados', f.bancos,
          'bancos_que_aprovaram', coalesce(to_jsonb(f.aprovaram), '[]'::jsonb),
          'bancos_que_reprovaram', f.reprovaram,
          'maior_valor_financiado', f.maior_financiado,
          'menor_taxa_mensal_pct', f.menor_taxa
        ) order by f.ultima_em desc, f.lead_id)
        from (select * from filtrados order by ultima_em desc, lead_id limit v_limite offset v_offset) f
        left join public.stages st on st.id = f.stage_id
        left join public.profiles r on r.uuid = f.responsible_uuid
        left join public.profiles sp on sp.uuid = f.simulado_por
      ), '[]'::jsonb)
    )
  );
end;
$$;

-- -----------------------------------------------------------------------------
-- fi_simulacoes_lead: condições oferecidas por banco a um lead (30 mais recentes)
-- -----------------------------------------------------------------------------
create or replace function public.mcp_fi_simulacoes_lead(p_lead_id uuid)
returns jsonb
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  v_empresa uuid := public.mcp_exigir_fi();
begin
  if not exists (select 1 from public.leads l where l.id = p_lead_id and l.empresa_id = v_empresa) then
    return null;
  end if;

  return jsonb_build_object(
    'lead_id', p_lead_id,
    'lead', (select name from public.leads where id = p_lead_id and empresa_id = v_empresa),
    'total_de_simulacoes', (
      select count(*) from public.fi_simulacoes s
      where s.lead_id = p_lead_id and s.empresa_id = v_empresa and s.status <> 'cancelada'
    ),
    'simulacoes', coalesce((
      -- Campos escolhidos um a um: entrada->negociacao tem CPF e nunca é devolvida
      select jsonb_agg(jsonb_build_object(
        'lote', s.lote_id,
        'simulado_em', s.created_at,
        'simulado_por', p.full_name,
        'banco', coalesce(fb.nome, s.banco),
        'situacao', x.situacao,
        'tipo_erro', case when x.situacao = 'erro' then public.mcp__fi_tipo_erro(s.erro, s.erro_tipo) end,
        'mensagem', left(coalesce(s.resultado->>'mensagem', s.erro), 300),
        'veiculo', s.resultado->>'veiculo',
        'valor_veiculo', nullif(s.resultado->>'valor_veiculo', '')::numeric,
        'entrada', nullif(s.resultado->>'entrada', '')::numeric,
        'entrada_minima', nullif(s.resultado->>'entrada_minima', '')::numeric,
        'valor_financiado', nullif(s.resultado->>'valor_financiado', '')::numeric,
        'taxa_mensal_pct', nullif(s.resultado->>'taxa_mensal', '')::numeric,
        'cet_mensal_pct', nullif(s.resultado->>'cet_mensal', '')::numeric,
        'retorno', s.resultado->>'retorno',
        'prazo_selecionado', s.resultado->'prazo_selecionado',
        'parcelas', coalesce((
          select jsonb_agg(jsonb_build_object(
            'prazo', pc->'prazo', 'valor', nullif(pc->>'valor', '')::numeric, 'situacao', pc->>'situacao'
          ) order by (pc->>'prazo')::int)
          from jsonb_array_elements(
            case when jsonb_typeof(s.resultado->'parcelas') = 'array' then s.resultado->'parcelas'
                 else '[]'::jsonb end) pc
        ), '[]'::jsonb)
      ) order by s.created_at desc, s.banco)
      from (
        select * from public.fi_simulacoes
        where lead_id = p_lead_id and empresa_id = v_empresa and status <> 'cancelada'
        order by created_at desc, banco limit 30
      ) s
      cross join lateral (select public.mcp__fi_situacao(s.status, s.resultado) as situacao) x
      left join public.fi_bancos fb on fb.codigo = s.banco
      left join public.profiles p on p.uuid = s.profile_id
    ), '[]'::jsonb)
  );
end;
$$;

-- -----------------------------------------------------------------------------
-- Permissões (as auxiliares são puras; authenticated precisa delas por INVOKER)
-- -----------------------------------------------------------------------------
do $$
declare
  f text;
begin
  foreach f in array array[
    'public.mcp_contexto()',
    'public.mcp_info_loja()',
    'public.mcp_exigir_fi()',
    'public.mcp__fi_situacao(text, jsonb)',
    'public.mcp__fi_tipo_erro(text, text)',
    'public.mcp_fi_resumo(date, date, uuid)',
    'public.mcp_fi_bancos(date, date, uuid)',
    'public.mcp_fi_clientes(date, date, text, uuid, integer, integer)',
    'public.mcp_fi_simulacoes_lead(uuid)'
  ] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end;
$$;
