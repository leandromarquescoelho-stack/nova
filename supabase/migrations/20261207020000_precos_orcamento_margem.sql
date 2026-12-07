-- Preços > Orçamento: margem da loja escolhida para o preço digitado, calculada no banco (o custo não sai do banco)
-- e busca mais econômica: código a partir de 3 caracteres, trecho do nome a partir de 4.
-- Rode depois de 20261207010000_precos_orcamento.sql.

create or replace function public.bi_preco_busca(termo text)
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare t text := upper(btrim(coalesce(termo, ''))); res json;
begin
  if not private.bi_aba_liberada('precos') then raise exception 'sem acesso aos preços'; end if;
  if length(t) < 3 then return '[]'::json; end if;
  if length(t) < 4 then   -- 3 caracteres: só início do código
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

-- margem = (preço − impostos − custo) ÷ preço, com os impostos da classificação fiscal do item (igual ao simulador)
create or replace function public.bi_preco_margem(p_produto integer, p_loja text, p_preco numeric)
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare e record; cu numeric; k record; cl text; carga numeric;
begin
  if not private.bi_aba_liberada('precos') then raise exception 'sem acesso aos preços'; end if;
  select * into e from private.bi_escopo();
  if not e.ok then raise exception 'sem acesso ao painel'; end if;
  if coalesce(p_preco, 0) <= 0 then return json_build_object('margem', null, 'motivo', 'preco'); end if;
  select coalesce(nullif(s.custo_u, 0), case when s.est_fis > 0 and s.custo > 0 then s.custo / s.est_fis end) into cu
    from public.bi_estoque s join public.bi_dim d on d.tipo = 'loja' and d.id = s.loja
   where s.produto = p_produto and d.valor = p_loja and (e.todas or e.lojas is null or s.loja = any(e.lojas));
  if coalesce(cu, 0) <= 0 then return json_build_object('margem', null, 'motivo', 'custo'); end if;
  select s.clsf into cl from public.bi_estoque s where s.produto = p_produto and s.clsf is not null and s.clsf <> '' limit 1;
  select x.pis, x.cofins, x.icms into k from public.bi_clsf x where x.codigo = cl limit 1;
  if not found then return json_build_object('margem', null, 'motivo', 'clsf'); end if;
  carga := k.icms + k.pis*(1 - k.icms) + k.cofins*(1 - k.icms);
  return json_build_object('margem', trunc((p_preco - p_preco*carga - cu)/p_preco*10000)/100, 'motivo', null);
end $function$;
revoke all on function public.bi_preco_margem(integer, text, numeric) from public, anon;
grant execute on function public.bi_preco_margem(integer, text, numeric) to authenticated;
