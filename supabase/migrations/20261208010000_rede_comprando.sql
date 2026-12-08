-- Clientes Disponíveis: coluna "Rede comprando". Para cada cliente parado há mais de 60 dias cujo CNPJ tem a mesma raiz
-- (8 primeiros dígitos) de outra unidade que comprou nos últimos 60 dias, devolve a unidade que comprou mais recentemente.
-- [cliente parado, código da unidade comprando, razão social, última compra, unidades da rede comprando]. Poucas linhas (~130).
create or replace function public.bi_rede_comprando()
 returns json language plpgsql stable security definer set search_path to '' set work_mem to '32MB'
as $function$
declare e record; res json;
begin
  select * into e from private.bi_escopo();
  if not e.ok then raise exception 'sem acesso ao painel'; end if;
  with r as (select r.cliente, r.ult, r.ref, c.codcli, coalesce(nullif(c.razao, ''), cd.razao) razao, left(cd.cnpj, 8) raiz
               from public.bi_cliente_resumo r join public.bi_cliente c on c.id = r.cliente
               join public.bi_cadastro cd on cd.codcli = c.codcli
              where cd.cnpj is not null),
       a as (select distinct on (raiz) raiz, codcli, razao, ult, count(*) over (partition by raiz) n
               from r where ref - ult <= 60 order by raiz, ult desc, codcli)
  select coalesce(json_agg(json_build_array(p.cliente, a.codcli, a.razao, a.ult, a.n)), '[]'::json) into res
    from r p join a on a.raiz = p.raiz
   where p.ref - p.ult > 60;
  return res;
end $function$;
revoke all on function public.bi_rede_comprando() from public, anon;
grant execute on function public.bi_rede_comprando() to authenticated;
