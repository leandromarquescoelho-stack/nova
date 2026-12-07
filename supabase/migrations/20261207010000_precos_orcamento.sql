-- Guia Preços para muita gente (orçamento):
-- 1) busca de produto com índice de trechos (pg_trgm): a busca no meio do nome deixa de ler o cadastro inteiro a cada tecla
-- 2) modo "Orçamento": quem tem só a aba Preços > Orçamento (profiles.abas com 'precos.orcamento' e sem 'precos.simulador')
--    vê preço de tabela e saldo por loja; o banco não devolve custo e não roda as vendas por emitente (custo, margem e a consulta mais pesada)
-- Quem tem a guia Preços sem escolher abas (como hoje) continua com o simulador completo.

create extension if not exists pg_trgm with schema extensions;

create index if not exists bi_produto_pn_trgm on public.bi_produto using gin (upper(pn) extensions.gin_trgm_ops);
create index if not exists bi_produto_nome_trgm on public.bi_produto using gin (upper(nome) extensions.gin_trgm_ops);
analyze public.bi_produto;

-- simulador liberado: BI, ou a guia Preços sem abas escolhidas, ou com a aba Simulador marcada
create or replace function private.bi_preco_custo_ok()
 returns boolean language sql stable security definer set search_path to ''
as $function$
  select exists (select 1 from public.profiles p where p.id = auth.uid() and private.bi_mfa_ok() and p.active
                 and (p.role = 'bi' or ('precos' = any(coalesce(p.abas, '{}'))
                      and ('precos.simulador' = any(coalesce(p.abas, '{}'))
                           or not exists (select 1 from unnest(coalesce(p.abas, '{}')) a where a like 'precos.%')))))
$function$;
revoke all on function private.bi_preco_custo_ok() from public, anon;

-- busca: com 2 letras só o início do código; a partir de 3, código ou trecho do nome pelo índice
create or replace function public.bi_preco_busca(termo text)
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare t text := upper(btrim(coalesce(termo, ''))); res json;
begin
  if not private.bi_aba_liberada('precos') then raise exception 'sem acesso aos preços'; end if;
  if length(t) < 2 then return '[]'::json; end if;
  if length(t) < 3 then   -- 2 letras: só início do código (o índice de trechos precisa de 3)
    select coalesce(json_agg(json_build_array(id, pn, nome) order by ordem, pn), '[]'::json) into res from (
      select p.id, p.pn, p.nome, case when upper(p.pn) = t then 0 else 1 end ordem
        from public.bi_produto p where upper(p.pn) like t || '%'
       order by 4, p.pn limit 30) x;
    return res;
  end if;
  select coalesce(json_agg(json_build_array(id, pn, nome) order by ordem, pn), '[]'::json) into res from (
    select p.id, p.pn, p.nome, case when upper(p.pn) = t then 0 when upper(p.pn) like t || '%' then 1 else 2 end ordem
      from public.bi_produto p
     where upper(p.pn) like t || '%' or upper(p.nome) like '%' || t || '%'
     order by 4, p.pn limit 30) x;
  return res;
end $function$;
revoke all on function public.bi_preco_busca(text) from public, anon;
grant execute on function public.bi_preco_busca(text) to authenticated;

create or replace function public.bi_preco_produto(p_produto integer)
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare e record; res json; ck boolean;
begin
  if not private.bi_aba_liberada('precos') then raise exception 'sem acesso aos preços'; end if;
  select * into e from private.bi_escopo();
  if not e.ok then raise exception 'sem acesso ao painel'; end if;
  ck := private.bi_preco_custo_ok();
  -- lojas: [loja, saldo, custo unitário (null no modo Orçamento), preço de tabela]
  select json_build_object('id', p.id, 'pn', p.pn, 'nome', p.nome, 'clsf', c.clsf, 'orcamento', not ck,
           'impostos', case when ck then (select json_build_array(k.pis, k.cofins, k.icms) from public.bi_clsf k where k.codigo = c.clsf) end,
           'lojas', (select coalesce(json_agg(json_build_array(d.valor, s.est_fis,
                              case when ck then coalesce(nullif(s.custo_u, 0), case when s.est_fis > 0 and s.custo > 0 then s.custo / s.est_fis end) end,
                              s.preco_tab) order by d.valor), '[]'::json)
                       from public.bi_estoque s join public.bi_dim d on d.tipo = 'loja' and d.id = s.loja
                      where s.produto = p.id and (e.todas or e.lojas is null or s.loja = any(e.lojas))))
    into res
    from public.bi_produto p
    left join lateral (select s.clsf from public.bi_estoque s where s.produto = p.id and s.clsf is not null and s.clsf <> '' limit 1) c on true
   where p.id = p_produto;
  return res;
end $function$;
revoke all on function public.bi_preco_produto(integer) from public, anon;
grant execute on function public.bi_preco_produto(integer) to authenticated;

create or replace function public.bi_preco_vendas(f jsonb, p_produto integer)
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare w text; ate date; res json;
begin
  if not private.bi_aba_liberada('precos') then raise exception 'sem acesso aos preços'; end if;
  if not private.bi_preco_custo_ok() then raise exception 'sem acesso ao simulador de preços'; end if;   -- modo Orçamento: sem custo, margem e vendas
  w := private.bi_where(coalesce(f, '{}'::jsonb) - 'produto');
  select max(dia) into ate from public.bi_venda;
  -- [emitente, quantidade, faturamento, custo, lucro bruto, meses com venda]
  execute format('select coalesce(json_agg(json_build_array(e, q, fa, cu, lb, m) order by fa desc), ''[]'') from (
      select coalesce(d.valor, ''(sem emitente)'') e, sum(v.qtd) q, sum(v.fat) fa, sum(v.custo) cu, sum(v.lb) lb,
             count(distinct date_trunc(''month'', v.dia)) m
        from public.bi_venda v left join public.bi_dim d on d.tipo = ''emitente'' and d.id = v.emitente
       where v.produto = $1 and v.dia > $2 - interval ''6 months'' and %s
       group by 1) x', w) into res using p_produto, ate;
  return json_build_object('ate', ate, 'de', (ate - interval '6 months' + interval '1 day')::date, 'linhas', res);
end $function$;
revoke all on function public.bi_preco_vendas(jsonb, integer) from public, anon;
grant execute on function public.bi_preco_vendas(jsonb, integer) to authenticated;
