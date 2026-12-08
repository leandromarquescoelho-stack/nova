-- Eventos que afetam a venda (aba "eventos" do arquivo infobi: colunas DATE_EVENT e EVENT), pedido do Leandro.
-- Ex.: falha de sistema, queda de energia, Black Friday, mudança de loja. A carga troca a tabela inteira a cada arquivo.
-- O painel marca esses dias (Dias úteis: impacto de cada evento na venda) e os tira da base dos pesos da projeção.
-- Espaço: algumas dezenas de linhas (poucos KB).
create table if not exists public.bi_evento (
  dia date not null,
  evento text not null,
  primary key (dia, evento)
);
alter table public.bi_evento enable row level security;
revoke all on public.bi_evento from anon, authenticated;
grant select, insert, delete on public.bi_evento to carga;

-- [[dia, evento]] em ordem de data
create or replace function public.bi_eventos()
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare e record; res json;
begin
  select * into e from private.bi_escopo();
  if not e.ok then raise exception 'sem acesso ao painel'; end if;
  select coalesce(json_agg(json_build_array(v.dia, v.evento) order by v.dia, v.evento), '[]'::json) into res from public.bi_evento v;
  return res;
end $function$;
revoke all on function public.bi_eventos() from public, anon;
grant execute on function public.bi_eventos() to authenticated;
