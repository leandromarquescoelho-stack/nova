-- Consultoria de cliente (28/12): comparação mais justa com os clientes do mesmo tipo.
-- 1) Com "Agrupar filiais", os clientes do grupo também são somados pela raiz do CNPJ (antes o cliente vinha somado
--    e os outros, código a código, o que inflava a diferença).
-- 2) O grupo é sempre o tipo principal do cliente dentro dos filtros (antes, com tipos marcados no filtro, misturava todos).
-- 3) Novo bloco kpi.cmp: mediana do tipo, mediana dos 30 clientes de porte parecido e o percentil do cliente em cada indicador.
-- O resto da função não muda (só a chave do cache, ccon2). Somente leitura; grava só no bi_cache.
create or replace function public.bi_cliente_consultoria(f jsonb, per jsonb, lim integer default 20)
 returns json language plpgsql volatile security definer set search_path to '' set work_mem to '64MB'
as $$
declare
  fil boolean := coalesce((per->>'fil')::boolean, false);
  res jsonb := '{}'; ck text; cj json; d text; w text; wg text; parte json; fg jsonb; tc bigint; cl int[];
  de date := (per->>'ini')::date; ate date := (per->>'fim')::date;
  n int := least(greatest(coalesce(lim, 20), 3), 30);
  grao text := case when per->>'grao' in ('dia', 'mes') then per->>'grao'
                    when (per->>'fim')::date - (per->>'ini')::date <= 62 then 'dia' else 'mes' end;
begin
  if f is null or jsonb_typeof(f->'cliente') <> 'array' or jsonb_array_length(f->'cliente') = 0 then raise exception 'informe o cliente'; end if;
  if jsonb_array_length(f->'cliente') > 200 then raise exception 'clientes demais'; end if;
  if grao = 'dia' and ate - de > 400 then grao := 'mes'; end if;
  if fil then
    f := jsonb_set(f, '{cliente}', coalesce((
      select jsonb_agg(distinct c2.id) from public.bi_cliente c1 join public.bi_cadastro d1 on d1.codcli = c1.codcli and d1.cnpj is not null
        join public.bi_cadastro d2 on left(d2.cnpj, 8) = left(d1.cnpj, 8) join public.bi_cliente c2 on c2.codcli = d2.codcli
       where c1.id::text in (select jsonb_array_elements_text(f->'cliente'))), '[]'::jsonb) || (f->'cliente'));
  end if;
  select array_agg(distinct x::int) into cl from jsonb_array_elements_text(f->'cliente') x;
  ck := md5(concat_ws('|', 'ccon2', private.bi_where(f), f::text, de, ate, grao, n, fil));
  select c.valor into cj from public.bi_cache c where c.chave = ck;
  if found then return cj; end if;
  -- grupo de comparação: clientes do tipo em que este cliente mais comprou, dentro dos filtros (com vários tipos marcados
  -- no filtro, o grupo continua sendo só o tipo principal dele, e não a mistura dos tipos marcados)
  fg := f - 'cliente';
  execute format('select tipo_cliente from public.bi_venda where %s and dia between %L and %L and tipo_cliente is not null group by 1 order by sum(fat) desc limit 1',
                 private.bi_where(f), de, ate) into tc;
  if tc is not null then fg := fg || jsonb_build_object('tipo_cliente', jsonb_build_array(tc)); end if;
  res := jsonb_build_object('tipo', tc, 'ids', to_jsonb(cl));
  foreach d in array array['vendedor','marca','categoria','produto'] loop
    w := private.bi_where(f, d) || format(' and dia between %L and %L', de, ate);
    wg := private.bi_where(fg, d) || format(' and dia between %L and %L', de, ate);
    execute format($q$
      with t as (select %1$I k, sum(fat) ft, sum(qtd) qt, sum(lb) lt from public.bi_venda where %2$s group by 1),
           tot as (select coalesce(sum(ft), 0) ft, count(*) filter (where ft > 0) n from t),
           top as (select * from t where ft > 0 order by ft desc limit %3$s),
           g as (select %1$I k, sum(fat) ft from public.bi_venda where %4$s and %1$I = any(array(select k from top)) group by 1)
      select json_build_object('tot', (select ft from tot), 'n', (select n from tot),
        'gtot', (select coalesce(sum(fat), 0) from public.bi_venda where %4$s),
        'itens', coalesce((select json_agg(json_build_array(top.k, %5$s, %6$s, top.ft, top.qt, top.lt, coalesce(g.ft, 0)) order by top.ft desc)
                           from top left join g on g.k = top.k), '[]'::json))$q$,
      d, w, n, wg,
      case when d = 'produto'
           then '(select coalesce(nullif(p.nome, ''''), p.pn) from public.bi_produto p where p.id = top.k)'
           else format('(select x.valor from public.bi_dim x where x.tipo = %L and x.id = top.k)', d) end,
      case when d = 'produto' then '(select p.pn from public.bi_produto p where p.id = top.k)' else 'null' end)
    into parte;
    res := res || jsonb_build_object(d, parte);
  end loop;
  -- indicadores: o cliente (filiais somadas) e os clientes do grupo um a um. Com fil, cada cliente do grupo também é
  -- a raiz de CNPJ (matriz + filiais), para comparar igual com igual. Além do grupo todo (média, mediana e posição),
  -- devolve 'cmp': mediana do tipo, mediana dos 30 clientes de porte mais parecido (faturamento mais próximo, em escala
  -- logarítmica) e o percentil do cliente em cada indicador. A média simples é puxada pelos poucos clientes muito grandes.
  w := private.bi_where(f) || format(' and dia between %L and %L', de, ate);
  wg := private.bi_where(fg) || format(' and dia between %L and %L', de, ate);
  execute format($q$
    with m0 as (select sum(fat) ft, sum(lb) lt, sum(qtd) qt, count(distinct (emitente, nf)) nn, count(distinct dia) nd,
                      count(distinct produto) np, count(distinct marca) nm, count(distinct vendedor) nv, max(dia) ult, min(dia) pri
                 from public.bi_venda where %1$s),
         m as (select m0.*, m0.ft::numeric / nullif(m0.nn, 0) tk, m0.lt::numeric / nullif(m0.ft, 0) mg from m0),
         mp as (select c2.id cc_id, min(left(d.cnpj, 8)) cc_raiz from public.bi_cliente c2 join public.bi_cadastro d on d.codcli = c2.codcli
                 where %4$L and d.cnpj is not null group by 1),
         c as (select case when %4$L then coalesce('r' || mp.cc_raiz, 'c' || cliente) else 'c' || cliente end k,
                      sum(fat) ft, sum(lb) lt, count(distinct (emitente, nf)) nn, count(distinct dia) nd, count(distinct produto) np
                 from public.bi_venda left join mp on mp.cc_id = cliente
                where %2$s and not (cliente = any(%3$L::int[])) group by 1 having sum(fat) > 0),
         g as (select c.*, c.ft::numeric / nullif(c.nn, 0) tk, c.lt::numeric / nullif(c.ft, 0) mg from c),
         par as (select g.* from g, m where m.ft > 0 order by abs(ln(g.ft::numeric / m.ft)), g.ft desc limit 30)
    select json_build_object(
      'cli', (select json_build_array(ft, lt, qt, nn, nd, np, nm, nv, ult, pri) from m),
      'grp', (select json_build_array(count(*), avg(ft), percentile_cont(0.5) within group (order by ft), sum(lt)::numeric / nullif(sum(ft), 0),
                                      avg(nn), avg(nd), avg(np), sum(ft)::numeric / nullif(sum(nn), 0),
                                      count(*) filter (where ft > (select ft from m)) + 1) from g),
      'cmp', json_build_object(
        'n', (select count(*) from g), 'npar', (select count(*) from par),
        'pmin', (select min(ft) from par), 'pmax', (select max(ft) from par),
        -- ordem dos indicadores nas três listas: faturamento, margem, notas, dias com compra, produtos diferentes, ticket por nota
        'med', (select json_build_array(percentile_cont(0.5) within group (order by ft), percentile_cont(0.5) within group (order by mg),
                                        percentile_cont(0.5) within group (order by nn), percentile_cont(0.5) within group (order by nd),
                                        percentile_cont(0.5) within group (order by np), percentile_cont(0.5) within group (order by tk)) from g),
        'par', (select json_build_array(percentile_cont(0.5) within group (order by ft), percentile_cont(0.5) within group (order by mg),
                                        percentile_cont(0.5) within group (order by nn), percentile_cont(0.5) within group (order by nd),
                                        percentile_cont(0.5) within group (order by np), percentile_cont(0.5) within group (order by tk)) from par),
        -- percentil: parcela dos clientes do tipo com valor menor que o do cliente (empate conta metade)
        'pos', (select json_build_array(avg(case when g.ft < m.ft then 1 when g.ft = m.ft then .5 else 0 end),
                                        avg(case when g.mg < m.mg then 1 when g.mg = m.mg then .5 when g.mg is null or m.mg is null then null else 0 end),
                                        avg(case when g.nn < m.nn then 1 when g.nn = m.nn then .5 else 0 end),
                                        avg(case when g.nd < m.nd then 1 when g.nd = m.nd then .5 else 0 end),
                                        avg(case when g.np < m.np then 1 when g.np = m.np then .5 else 0 end),
                                        avg(case when g.tk < m.tk then 1 when g.tk = m.tk then .5 when g.tk is null or m.tk is null then null else 0 end))
                  from g, m where m.ft > 0)))$q$, w, wg, cl, fil)
  into parte;
  res := res || jsonb_build_object('kpi', parte);
  -- produtos que mais clientes do grupo compram e este cliente não comprou no período (com as seleções de marca e categoria)
  w := private.bi_where(f, 'produto') || format(' and dia between %L and %L', de, ate);
  wg := private.bi_where(fg, 'produto') || format(' and dia between %L and %L', de, ate);
  execute format($q$
    with g as (select produto k, count(distinct cliente) nc, sum(fat) ft from public.bi_venda where %1$s group by 1 having sum(fat) > 0 order by 2 desc limit 400),
         m as (select distinct produto k from public.bi_venda where %2$s),
         top as (select g.* from g where g.nc >= 3 and not exists (select 1 from m where m.k = g.k) order by g.nc desc, g.ft desc limit 15)
    select json_build_object('ncli', (select count(distinct cliente) from public.bi_venda where %1$s),
      'itens', coalesce((select json_agg(json_build_array(top.k, coalesce(nullif(p.nome, ''), p.pn), p.pn, top.nc, top.ft) order by top.nc desc, top.ft desc)
                         from top left join public.bi_produto p on p.id = top.k), '[]'::json))$q$, wg, w)
  into parte;
  res := res || jsonb_build_object('gap', parte);
  w := private.bi_where(f) || format(' and dia between %L and %L', de, ate);
  execute format($q$
    select json_build_object('grao', %L, 'pts', coalesce(json_agg(json_build_array(k, ft, qt, lt) order by k), '[]'::json))
    from (select %s k, sum(fat) ft, sum(qtd) qt, sum(lb) lt from public.bi_venda where %s group by 1) s$q$,
    grao, case when grao = 'dia' then 'dia::text' else 'mes' end, w)
  into parte;
  res := res || jsonb_build_object('serie', parte);
  insert into public.bi_cache (chave, valor) values (ck, res::json) on conflict do nothing;
  return res;
end $$;
revoke all on function public.bi_cliente_consultoria(jsonb, jsonb, integer) from public, anon;
grant execute on function public.bi_cliente_consultoria(jsonb, jsonb, integer) to authenticated;
