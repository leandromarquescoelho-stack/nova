-- Planilha de Clientes Disponíveis: coluna Região (zona da capital pelo CEP do cliente).
-- Lista só [id do cliente, zona] dos clientes da capital que têm zona (poucos KB); o site junta na hora de exportar.
create or replace function public.bi_cliente_zonas()
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare e record; res json;
begin
  select * into e from private.bi_escopo();
  if not e.ok then raise exception 'sem acesso ao painel'; end if;
  select coalesce(json_agg(json_build_array(c.id, c.zona)), '[]'::json) into res
    from public.bi_cliente c where c.zona is not null;
  return res;
end $function$;
revoke all on function public.bi_cliente_zonas() from public, anon;
grant execute on function public.bi_cliente_zonas() to authenticated;
