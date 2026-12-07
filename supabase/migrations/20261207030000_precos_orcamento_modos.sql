-- Preços > Orçamento: informar preço, margem ou desconto sobre a tabela da loja; o banco devolve os três (o custo não sai do banco).
-- Rode depois de 20261207010000 e 20261207020000.
create or replace function public.bi_preco_orc(p_produto integer, p_loja text, p_modo text, p_valor numeric)
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare e record; cu numeric; tab numeric; cl text; k record; carga numeric; preco numeric; mg numeric; mot text; den numeric;
begin
  if not private.bi_aba_liberada('precos') then raise exception 'sem acesso aos preços'; end if;
  select * into e from private.bi_escopo();
  if not e.ok then raise exception 'sem acesso ao painel'; end if;
  if p_valor is null or p_modo not in ('preco', 'margem', 'desc') then return json_build_object('motivo', 'valor'); end if;
  select coalesce(nullif(s.custo_u, 0), case when s.est_fis > 0 and s.custo > 0 then s.custo / s.est_fis end), nullif(s.preco_tab, 0) into cu, tab
    from public.bi_estoque s join public.bi_dim d on d.tipo = 'loja' and d.id = s.loja
   where s.produto = p_produto and d.valor = p_loja and (e.todas or e.lojas is null or s.loja = any(e.lojas));
  select s.clsf into cl from public.bi_estoque s where s.produto = p_produto and s.clsf is not null and s.clsf <> '' limit 1;
  select x.pis, x.cofins, x.icms into k from public.bi_clsf x where x.codigo = cl limit 1;
  if found then carga := k.icms + k.pis*(1 - k.icms) + k.cofins*(1 - k.icms); end if;
  if coalesce(cu, 0) <= 0 then mot := 'custo'; elsif carga is null then mot := 'clsf'; end if;

  if p_modo = 'preco' then preco := p_valor;
  elsif p_modo = 'desc' then
    if tab is null then return json_build_object('motivo', 'tabela'); end if;
    preco := round(tab*(1 - p_valor/100), 2);
  else   -- margem desejada: preço = custo ÷ (1 − impostos − margem), arredondado para cima no centavo (igual ao simulador)
    if mot is not null then return json_build_object('motivo', mot); end if;
    den := 1 - carga - p_valor/100;
    if den <= 0.0001 then return json_build_object('motivo', 'inviavel'); end if;
    preco := ceil(cu/den*100 - 0.000001)/100;
  end if;
  if preco <= 0 then return json_build_object('motivo', 'valor'); end if;
  if mot is null then mg := trunc((preco - preco*carga - cu)/preco*10000)/100; end if;
  return json_build_object('preco', preco, 'margem', mg, 'tabela', tab,
                           'desconto', case when tab is not null then round((1 - preco/tab)*100, 2) end, 'motivo', mot);
end $function$;
revoke all on function public.bi_preco_orc(integer, text, text, numeric) from public, anon;
grant execute on function public.bi_preco_orc(integer, text, text, numeric) to authenticated;
