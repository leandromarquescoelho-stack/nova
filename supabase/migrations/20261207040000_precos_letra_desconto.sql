-- Preços: letra de desconto do produto (LETRA_GM do estoque, gravada como curva_gm) ao lado do preço de tabela, no simulador e no orçamento.
-- Rode depois de 20261207010000_precos_orcamento.sql.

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
           'letra', (select nullif(nullif(btrim(d.valor), ''), 'N/D') from public.bi_dim d where d.tipo = 'curva_gm' and d.id = p.curva_gm),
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
