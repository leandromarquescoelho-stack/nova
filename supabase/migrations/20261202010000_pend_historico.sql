-- 1) Pedido pendente (coluna PEND da aba estoque): quantidade já comprada que ainda não chegou.
--    Valores altos (1000 ou mais) são o bloqueio de reposição do sistema (peça que não se compra mais).
-- 2) Histórico mensal resumido (aba "his" do arquivo, últimos 60 meses): base da OnePage em Vendas.
--    A carga troca a tabela inteira a cada arquivo novo (~7 mil linhas, ~1 MB).

alter table public.bi_estoque add column if not exists pend numeric;

create table if not exists public.bi_venda_mes (
  comp date not null,              -- 1º dia do mês
  canal text not null,
  loja text not null,
  emitente text not null,
  origem text not null,
  custo numeric(14,2) not null default 0,
  fat numeric(14,2) not null default 0,
  lb numeric(14,2) not null default 0
);
create index if not exists bi_venda_mes_comp on public.bi_venda_mes (comp);
alter table public.bi_venda_mes enable row level security;
revoke all on public.bi_venda_mes from anon, authenticated;

-- estoque item a item: passa a trazer o pendente
create or replace function public.bi_estoque_itens()
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare e record;
begin
  select * into e from private.bi_escopo();
  if not e.ok then raise exception 'sem acesso ao painel'; end if;
  return (select json_build_object(
      'loja', coalesce(json_agg(s.loja), '[]'), 'produto', coalesce(json_agg(s.produto), '[]'),
      'est', coalesce(json_agg(s.est_fis), '[]'), 'custo', coalesce(json_agg(s.custo), '[]'),
      'vend', coalesce(json_agg(s.dt_ult_vend), '[]'), 'comp', coalesce(json_agg(s.dt_ult_comp), '[]'),
      'parado', coalesce(json_agg(s.parado), '[]'),
      'custo_u', coalesce(json_agg(s.custo_u), '[]'), 'clsf', coalesce(json_agg(s.clsf), '[]'),
      'pend', coalesce(json_agg(s.pend), '[]'),
      'impostos', (select coalesce(json_object_agg(c.codigo, json_build_array(c.pis, c.cofins, c.icms)), '{}'::json) from public.bi_clsf c))
    from public.bi_estoque s
    where e.todas or e.lojas is null or s.loja = any(e.lojas));
end $function$;

-- OnePage: faturamento, LB e custo por mês x canal x loja, com o acesso de quem chama (lojas e canais).
-- O histórico não tem vendedor, então o perfil vendedor não acessa.
-- ult = último dia de venda na carga (diz se o último mês está fechado)
create or replace function public.bi_onepage()
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare e record; lj text[]; cn text[];
begin
  select * into e from private.bi_escopo();
  if not e.ok then raise exception 'sem acesso ao painel'; end if;
  if e.vendedor is not null then raise exception 'a OnePage não está liberada para o perfil vendedor'; end if;
  if not e.todas and e.lojas is not null then
    lj := array(select d.valor from public.bi_dim d where d.tipo = 'loja' and d.id = any(e.lojas));
  end if;
  if not e.todas and e.canais is not null then
    cn := array(select d.valor from public.bi_dim d where d.tipo = 'canal' and d.id = any(e.canais));
  end if;
  return json_build_object(
    'ult', (select max(v.dia) from public.bi_venda_det v),
    'r', coalesce((select json_agg(json_build_array(to_char(x.comp, 'YYYY-MM'), x.canal, x.loja, round(x.fat), round(x.lb), round(x.custo)) order by x.comp)
                   from (select m.comp, m.canal, m.loja, sum(m.fat) fat, sum(m.lb) lb, sum(m.custo) custo
                           from public.bi_venda_mes m
                          where (lj is null or m.loja = any(lj)) and (cn is null or m.canal = any(cn))
                          group by 1, 2, 3) x), '[]'::json));
end $function$;

revoke all on function public.bi_onepage() from public, anon;
grant execute on function public.bi_onepage() to authenticated;
