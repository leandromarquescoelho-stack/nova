-- Relatórios: "Faixa de consumo por cliente" (pedido do Leandro, igual ao relatório antigo MÉDIA DE CLIENTES POR FAIXAS DE CONSUMO).
-- Em cada mês do período, a compra de cada cliente (por canal e no total dos canais) cai numa faixa de R$; depois soma
-- clientes e vendas por faixa e pessoa (PF/PJ). A tela divide pelo número de meses para chegar às médias mensais.
-- Somente leitura na base; grava só no bi_cache. Respeita escopo, filtros e período travado (private.bi_where).
create or replace function public.bi_faixas_consumo(f jsonb, per jsonb)
 returns json language plpgsql volatile security definer set search_path to '' set work_mem to '64MB'
as $$
declare
  de date := (per->>'ini')::date; ate date := (per->>'fim')::date;
  lims int[] := array[500,1000,2000,3000,4000,5000,10000,15000,20000,25000,30000,35000,40000,45000,50000,100000,150000,300000,500000];
  cortes bigint[]; w text; ck text; res json; nm int;
begin
  if de is null or ate is null or ate < de then raise exception 'período inválido'; end if;
  if ate - de > 800 then raise exception 'período máximo de 26 meses'; end if;
  w := private.bi_where(coalesce(f, '{}'::jsonb)) || format(' and dia between %L and %L', de, ate);
  ck := md5(concat_ws('|', 'faixas1', w));
  select c.valor into res from public.bi_cache c where c.chave = ck;
  if found then return res; end if;
  perform pg_advisory_xact_lock(hashtextextended(ck, 0));
  select c.valor into res from public.bi_cache c where c.chave = ck;
  if found then return res; end if;

  -- faixa 0 = até 500,00; faixa 19 = acima de 500.000,00 (valores em centavos: acima de L reais = a partir de L*100+1)
  select array_agg(l::bigint * 100 + 1 order by l) into cortes from unnest(lims) l;
  select count(distinct date_trunc('month', d)) into nm from generate_series(de, ate, interval '1 day') d;

  execute format($q$
    with b as (
      select mes, canal, grouping(canal) tot, cliente, max(pessoa) pe, sum(fat)::bigint ft
        from public.bi_venda where %1$s
       group by grouping sets ((mes, canal, cliente), (mes, cliente))),
    g as (
      select case when tot = 1 then null else canal end cn, pe, width_bucket(ft, %2$L::bigint[]) fx, count(*)::bigint nc, sum(ft)::bigint ft
        from b where ft > 0 group by 1, 2, 3)
    select json_build_object('meses', %3$s, 'lims', %4$L::int[],
      'dados', coalesce((select json_agg(json_build_array(cn, pe, fx, nc, ft) order by cn nulls first, pe, fx) from g), '[]'::json),
      'nomes', json_build_object(
        'canal', private.bi_relatorio_nomes('canal', (select array_agg(distinct cn::text) from g where cn is not null)),
        'pessoa', private.bi_relatorio_nomes('pessoa', (select array_agg(distinct pe::text) from g where pe is not null))))$q$,
    w, cortes, nm, lims)
  into res;
  insert into public.bi_cache (chave, valor) values (ck, res) on conflict do nothing;
  return res;
end $$;

revoke all on function public.bi_faixas_consumo(jsonb, jsonb) from public, anon;
grant execute on function public.bi_faixas_consumo(jsonb, jsonb) to authenticated;
