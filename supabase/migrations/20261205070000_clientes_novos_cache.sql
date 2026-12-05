-- Clientes novos do vendedor: o cálculo (pesado na primeira vez) passa a ser um só para todos os vendedores com os mesmos
-- filtros; trocar de vendedor na Consultoria só filtra a lista já pronta. Antes cada vendedor refazia tudo e a primeira
-- chamada, com o banco frio, passava dos 8 s do site. Mesma regra, mesmos números. Somente leitura (grava só no bi_cache).
create or replace function public.bi_vend_clientes_novos(f jsonb, per jsonb)
 returns json language plpgsql volatile security definer set search_path to '' set work_mem to '64MB'
as $$
declare
  fg jsonb; w text; res json; ck text;
  de date := (per->>'ini')::date; ate date := (per->>'fim')::date;
  vs smallint[];
begin
  f := coalesce(f, '{}'::jsonb);
  fg := f - 'vendedor' - 'cliente';
  w := private.bi_where(fg) || format(' and dia between %L and %L', de, ate);
  vs := case when jsonb_typeof(f->'vendedor') = 'array'
             then array(select jsonb_array_elements_text(f->'vendedor')::smallint) end;
  ck := md5(concat_ws('|', 'cnov3', w));   -- um cálculo para todos os vendedores; o vendedor só filtra a lista no fim
  select c.valor into res from public.bi_cache c where c.chave = ck;
  if not found then
  perform pg_advisory_xact_lock(hashtextextended(ck, 0));
  select c.valor into res from public.bi_cache c where c.chave = ck;
  end if;
  if res is null then
  execute format($q$
    with nv as (
      select r.cliente, r.cidade, r.tipo_cliente, cd.desde
        from public.bi_cliente_resumo r join public.bi_cliente c on c.id = r.cliente
        left join public.bi_cadastro cd on cd.codcli = c.codcli
       where coalesce(cd.desde, r.pri) between $1 and $2
    ), v as (   -- compras dos clientes novos no período, dentro do escopo/filtros (sem o vendedor)
      select b.cliente, b.vendedor, b.dia, b.emitente, b.nf, b.fat, b.lb
        from public.bi_venda b where %s and b.cliente in (select cliente from nv)
    ), p as (select v.cliente, min(v.dia) pri from v group by 1),
    q as (   -- quem trouxe: maior venda no dia da primeira compra dentro do período
      select distinct on (v.cliente) v.cliente, v.vendedor
        from v join p on p.cliente = v.cliente and v.dia = p.pri
       group by v.cliente, v.vendedor order by v.cliente, sum(v.fat) desc
    ), t as (
      select q.cliente, q.vendedor, p.pri, nv.cidade, nv.tipo_cliente, nv.desde,
             sum(v.fat) filter (where v.vendedor = q.vendedor) fv, sum(v.fat) ft,
             sum(v.lb) filter (where v.vendedor = q.vendedor) lv,
             count(distinct v.dia) dias, count(distinct (v.emitente, v.nf)) nfs
        from q join p on p.cliente = q.cliente join nv on nv.cliente = q.cliente join v on v.cliente = q.cliente
       group by 1, 2, 3, 4, 5, 6
    )
    select json_build_object(
      'porv', coalesce((select json_agg(json_build_array(vendedor, n, ft, rec)) from
                 (select vendedor, count(*) n, sum(ft) ft, count(*) filter (where dias > 1) rec from t group by 1) x), '[]'::json),
      'itens', coalesce((select json_agg(json_build_array(t.vendedor, t.cliente,
                    coalesce(nullif(c.razao, ''), c.codcli, 'Cliente '||t.cliente), c.codcli, t.pri,
                    coalesce(t.fv, 0), t.ft, coalesce(t.lv, 0), t.dias, t.nfs,
                    (select d.valor from public.bi_dim d where d.tipo = 'cidade' and d.id = t.cidade),
                    (select d.valor from public.bi_dim d where d.tipo = 'tipo_cliente' and d.id = t.tipo_cliente),
                    t.desde)
                  order by t.ft desc)
                 from t left join public.bi_cliente c on c.id = t.cliente
                ), '[]'::json),
      'regra', 'cadastro')$q$, w)
    into res using de, ate;
  insert into public.bi_cache (chave, valor) values (ck, res) on conflict do nothing;
  end if;
  if vs is not null then
    res := json_build_object('porv', res->'porv', 'regra', res->'regra',
      'itens', coalesce((select json_agg(e) from json_array_elements(res->'itens') e where (e->>0)::smallint = any(vs)), '[]'::json));
  end if;
  return res;
end $$;
revoke all on function public.bi_vend_clientes_novos(jsonb, jsonb) from public, anon;
grant execute on function public.bi_vend_clientes_novos(jsonb, jsonb) to authenticated;
