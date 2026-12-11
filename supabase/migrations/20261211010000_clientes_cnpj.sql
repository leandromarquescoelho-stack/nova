-- Clientes › Análise de clientes: opção "com CNPJ" no Exportar Excel (pedido do Leandro).
-- Devolve [[id do cliente, cnpj]] só dos clientes pedidos (os da lista exportada). Somente leitura.
create or replace function public.bi_clientes_cnpj(p_ids integer[])
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare e record; res json;
begin
  select * into e from private.bi_escopo();
  if not e.ok then raise exception 'sem acesso ao painel'; end if;
  if coalesce(cardinality(p_ids), 0) > 20000 then raise exception 'lista grande demais'; end if;
  select coalesce(json_agg(json_build_array(c.id, cd.cnpj)), '[]'::json) into res
    from public.bi_cliente c join public.bi_cadastro cd on cd.codcli = c.codcli
   where c.id = any(p_ids) and cd.cnpj is not null;
  return res;
end $function$;
revoke all on function public.bi_clientes_cnpj(integer[]) from public, anon;
grant execute on function public.bi_clientes_cnpj(integer[]) to authenticated;
