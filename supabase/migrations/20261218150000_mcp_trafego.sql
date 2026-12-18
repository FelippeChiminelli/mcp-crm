-- =============================================================================
-- MCP (tráfego): mesmos números da tela Analytics > Meta Ads.
--
-- Usa as funções da própria tela (get_meta_ads_summary / get_meta_ads_timeline), que
-- tiram a empresa de auth.uid() e contam o lead uma vez em CADA grupo em que clicou.
-- A versão anterior de mcp_desempenho_anuncios contava só o primeiro anúncio.
--
-- APLICAR ANTES do deploy do servidor. O servidor antigo continua funcionando: os
-- parâmetros novos têm valor padrão. A versão antiga da função é removida porque duas
-- assinaturas compatíveis com a mesma chamada deixariam o PostgREST sem saber qual usar.
--
-- SECURITY DEFINER porque _meta_ads_filtered é privada; a empresa vem SEMPRE de
-- mcp_exigir_admin().
-- =============================================================================

drop function if exists public.mcp_desempenho_anuncios(date, date, text, integer);

-- -----------------------------------------------------------------------------
-- desempenho_anuncios: totais + grupos por campanha, conjunto, anúncio ou plataforma
-- -----------------------------------------------------------------------------
create or replace function public.mcp_desempenho_anuncios(
  p_inicio date,
  p_fim date,
  p_agrupar text default 'anuncio',
  p_limite integer default 30,
  p_campanhas text[] default null,
  p_conjuntos text[] default null,
  p_anuncios text[] default null,
  p_plataformas text[] default null
) returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_empresa uuid := public.mcp_exigir_admin();
  v_periodo tstzrange := public.mcp_periodo(p_inicio, p_fim);
  v_limite integer := least(greatest(coalesce(p_limite, 30), 1), 100);
  v_nivel text := case p_agrupar when 'anuncio' then 'ad' when 'conjunto' then 'adset'
                                 when 'campanha' then 'campaign' when 'plataforma' then 'platform' end;
  v_sem_id constant text := '(sem identificação)';
begin
  if v_nivel is null then
    raise exception 'mcp: agrupar deve ser anuncio, conjunto, campanha ou plataforma' using errcode = '22023';
  end if;

  return (
    with s as materialized (
      select * from public.get_meta_ads_summary(
        p_inicio, p_fim, p_plataformas, p_campanhas, p_conjuntos, p_anuncios)
    ),
    t as (select * from s where level = 'total'),
    g as (
      select * from s where level = v_nivel
      order by leads desc, sales desc, clicks desc, ad_id, adset_id, campaign_id, platform
      limit v_limite
    )
    select jsonb_build_object(
      'periodo', jsonb_build_object('inicio', p_inicio, 'fim', p_fim),
      'agrupado_por', p_agrupar,
      'totais', jsonb_build_object(
        'cliques', coalesce((select clicks from t), 0),
        'leads', coalesce((select leads from t), 0),
        'vendas', coalesce((select sales from t), 0),
        'receita', coalesce((select revenue from t), 0),
        'perdas', coalesce((select losses from t), 0),
        'em_aberto', coalesce((select open_leads from t), 0),
        'taxa_conversao_pct', (select conversion_rate from t)
      ),
      -- Peso do tráfego: só leads criados no período (quem clicou pode ser lead antigo)
      'leads_novos_da_loja', (
        select count(*) from public.leads l
        where l.empresa_id = v_empresa and l.created_at <@ v_periodo
      ),
      'leads_novos_vindos_de_anuncio', (
        select count(distinct f.lead_id)
        from public._meta_ads_filtered(
          v_empresa, p_inicio, p_fim, p_plataformas, p_campanhas, p_conjuntos, p_anuncios) f
        join public.leads l on l.id = f.lead_id
        where l.empresa_id = v_empresa and l.created_at <@ v_periodo
      ),
      'pct_leads_com_campanha_identificada', (
        select round(100.0 * coalesce(sum(leads) filter (where campaign_id <> v_sem_id), 0) / nullif(sum(leads), 0), 1)
        from s where level = 'campaign'
      ),
      'total_de_grupos', (select count(*) from s where level = v_nivel),
      'grupos', coalesce((
        select jsonb_agg(
          case v_nivel when 'platform' then jsonb_build_object('plataforma', g.platform)
          else jsonb_strip_nulls(jsonb_build_object(
            'campanha', g.campaign_name, 'campanha_id', g.campaign_id,
            'conjunto', g.adset_name, 'conjunto_id', g.adset_id,
            'anuncio', g.ad_name, 'anuncio_id', g.ad_id,
            'titulo', g.title_ads, 'texto', left(g.body_ads, 600)
          )) end
          || jsonb_build_object(
            'cliques', g.clicks, 'leads', g.leads, 'vendas', g.sales, 'receita', g.revenue,
            'perdas', g.losses, 'em_aberto', g.open_leads, 'taxa_conversao_pct', g.conversion_rate
          )
          order by g.leads desc, g.sales desc, g.clicks desc, g.ad_id, g.adset_id, g.campaign_id, g.platform
        ) from g
      ), '[]'::jsonb)
    )
  );
end;
$$;

-- -----------------------------------------------------------------------------
-- evolucao_anuncios: leads por dia, semana ou mês, no total e por campanha
-- -----------------------------------------------------------------------------
create or replace function public.mcp_evolucao_anuncios(
  p_inicio date,
  p_fim date,
  p_granularidade text default 'dia',
  p_campanhas text[] default null,
  p_conjuntos text[] default null,
  p_anuncios text[] default null,
  p_plataformas text[] default null
) returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_empresa uuid := public.mcp_exigir_admin();
  v_periodo tstzrange := public.mcp_periodo(p_inicio, p_fim);  -- valida o período
  v_passo text := case p_granularidade when 'dia' then 'day' when 'semana' then 'week' when 'mes' then 'month' end;
begin
  if v_passo is null then
    raise exception 'mcp: granularidade deve ser dia, semana ou mes' using errcode = '22023';
  end if;

  return (
    with s as materialized (
      select * from public.get_meta_ads_timeline(
        p_inicio, p_fim, p_plataformas, p_campanhas, p_conjuntos, p_anuncios, v_passo)
    ),
    campanhas as (
      select campaign_id, max(campaign_name) as nome, sum(leads) as soma,
             jsonb_agg(jsonb_build_object('data', day, 'leads', leads) order by day) as serie
      from s
      where campaign_id is not null and campaign_id <> '(sem identificação)'
      group by campaign_id
      order by soma desc, campaign_id
      limit 10
    )
    select jsonb_build_object(
      'granularidade', p_granularidade,
      'total', coalesce((
        select jsonb_agg(jsonb_build_object('data', day, 'leads', leads) order by day)
        from s where campaign_id is null
      ), '[]'::jsonb),
      'maiores_campanhas', coalesce((
        select jsonb_agg(jsonb_build_object('campanha', nome, 'campanha_id', campaign_id, 'serie', serie)
                         order by soma desc, campaign_id)
        from campanhas
      ), '[]'::jsonb)
    )
  );
end;
$$;

-- -----------------------------------------------------------------------------
-- leads_de_anuncios: quem veio dos anúncios (um por lead, pelo último clique)
--
-- Não usa get_meta_ads_leads: lá "open" é "status not in (...)", que descarta leads
-- com status nulo e mostra menos gente do que o card "em aberto".
-- -----------------------------------------------------------------------------
create or replace function public.mcp_leads_de_anuncios(
  p_inicio date,
  p_fim date,
  p_situacao text default 'todos',
  p_campanhas text[] default null,
  p_conjuntos text[] default null,
  p_anuncios text[] default null,
  p_plataformas text[] default null,
  p_limite integer default 50,
  p_offset integer default 0
) returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_empresa uuid := public.mcp_exigir_admin();
  v_periodo tstzrange := public.mcp_periodo(p_inicio, p_fim);  -- valida o período
  v_limite integer := least(greatest(coalesce(p_limite, 50), 1), 200);
  v_offset integer := greatest(coalesce(p_offset, 0), 0);
begin
  if p_situacao is null or p_situacao not in ('todos', 'em_aberto', 'vendidos', 'perdidos') then
    raise exception 'mcp: situacao deve ser todos, em_aberto, vendidos ou perdidos' using errcode = '22023';
  end if;

  return (
    with cliques as materialized (
      select * from public._meta_ads_filtered(
        v_empresa, p_inicio, p_fim, p_plataformas, p_campanhas, p_conjuntos, p_anuncios)
    ),
    por_lead as (
      select distinct on (c.lead_id) c.*, count(*) over (partition by c.lead_id) as cliques,
             case c.lead_status when 'venda_confirmada' then 'vendidos' when 'perdido' then 'perdidos'
                                else 'em_aberto' end as situacao
      from cliques c
      order by c.lead_id, c.clicked_at desc
    ),
    filtrados as (
      select * from por_lead where p_situacao = 'todos' or situacao = p_situacao
    )
    select jsonb_build_object(
      'situacao', p_situacao,
      'total', (select count(*) from filtrados),
      'limite', v_limite,
      'offset', v_offset,
      'leads', coalesce((
        select jsonb_agg(jsonb_build_object(
          'lead_id', f.lead_id,
          'nome', coalesce(nullif(trim(l.name), ''), 'Sem nome'),
          'telefone', l.phone,
          'situacao', case f.situacao when 'vendidos' then 'vendido' when 'perdidos' then 'perdido'
                                      else 'em aberto' end,
          'etapa', s.name,
          'responsavel', coalesce(p.full_name, 'Sem responsável'),
          'valor_venda', case when f.situacao = 'vendidos' then l.sold_value end,
          'motivo_perda', case when f.situacao = 'perdidos'
                               then coalesce(lr.name::text, l.loss_reason_category) end,
          'ultimo_clique_em', f.clicked_at,
          'cliques', f.cliques,
          'anuncio', f.ad_name,
          'anuncio_id', f.ad_key,
          'campanha', f.campaign_name,
          'plataforma', f.platform
        ) order by f.clicked_at desc, f.lead_id)
        from (select * from filtrados order by clicked_at desc, lead_id limit v_limite offset v_offset) f
        join public.leads l on l.id = f.lead_id and l.empresa_id = v_empresa
        left join public.stages s on s.id = l.stage_id
        left join public.profiles p on p.uuid = l.responsible_uuid
        left join public.loss_reasons lr on lr.id::text = l.loss_reason_category and lr.empresa_id = v_empresa
      ), '[]'::jsonb)
    )
  );
end;
$$;

-- -----------------------------------------------------------------------------
-- Permissões
-- -----------------------------------------------------------------------------
do $$
declare
  f text;
begin
  foreach f in array array[
    'public.mcp_desempenho_anuncios(date, date, text, integer, text[], text[], text[], text[])',
    'public.mcp_evolucao_anuncios(date, date, text, text[], text[], text[], text[])',
    'public.mcp_leads_de_anuncios(date, date, text, text[], text[], text[], text[], integer, integer)'
  ] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end;
$$;

-- Faz a API enxergar as novas assinaturas na hora
notify pgrst, 'reload schema';
