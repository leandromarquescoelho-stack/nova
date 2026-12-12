-- Clientes > Consultoria, visão inicial mais rápida (pedido do Leandro: demorava no acesso de gerência). Sem cliente escolhido no
-- funil, o "grupo" das colunas de vendedor, marca, categoria e produto é o próprio recorte, então usa a soma já feita em vez de
-- ler a venda mais 4 vezes. Igual a 20261212040000_clientes_funil_tendencia.sql no resto. Somente leitura; grava só no bi_cache.
create or replace function public.bi_clientes_funil(f jsonb, per jsonb, lim integer default 12)
 returns json language plpgsql volatile security definer set search_path to '' set work_mem to '64MB'
as $$
declare
  fil boolean := coalesce((per->>'fil')::boolean, false); film text;
  res jsonb := '{}'; ck text; cj json; d text; w text; wg text; wp text; parte json; fg jsonb; gq text; gt text;
  de date := (per->>'ini')::date; ate date := (per->>'fim')::date;
  n int := least(greatest(coalesce(lim, 10), 3), 100);
  grao text := case when per->>'grao' in ('dia', 'mes') then per->>'grao'
                    when (per->>'fim')::date - (per->>'ini')::date <= 62 then 'dia' else 'mes' end;
begin
  f := coalesce(f, '{}'::jsonb);
  if grao = 'dia' and ate - de > 400 then grao := 'mes'; end if; -- por dia só até ~13 meses, para não pesar
  -- filiais agrupadas (opção na tela): o cliente escolhido no funil é a matriz do grupo e vale para todas as filiais
  if fil and jsonb_typeof(f->'cliente') = 'array' and jsonb_array_length(f->'cliente') > 0 then
    f := jsonb_set(f, '{cliente}', coalesce((
      select jsonb_agg(distinct c2.id) from public.bi_cliente c1 join public.bi_cadastro d1 on d1.codcli = c1.codcli and d1.cnpj is not null
        join public.bi_cadastro d2 on left(d2.cnpj, 8) = left(d1.cnpj, 8) join public.bi_cliente c2 on c2.codcli = d2.codcli
       where c1.id::text in (select jsonb_array_elements_text(f->'cliente'))), '[]'::jsonb) || (f->'cliente'));
  end if;
  ck := md5(concat_ws('|', 'cfun4', private.bi_where(f), f::text, de, ate, grao, n, fil));
  select c.valor into cj from public.bi_cache c where c.chave = ck;
  if found then return cj; end if;
  fg := f - 'cliente';
  foreach d in array array['cliente','vendedor','marca','categoria','produto'] loop
    w := private.bi_where(f, d) || format(' and dia between %L and %L', de, ate);
    -- período anterior do mesmo tamanho, para a tendência (esquentando, estável, esfriando) de clientes e vendedores
    wp := private.bi_where(f, d) || format(' and dia between %L and %L', de - (ate - de + 1), de - 1);
    if d = 'cliente' and fil then
      -- mesma raiz de CNPJ (8 primeiros dígitos) vira um cliente só, com o código da matriz (menor CNPJ do grupo)
      execute format($q$
        with t0 as (select cliente, sum(fat) ft, sum(qtd) qt, sum(lb) lt, count(distinct (emitente, nf)) nn
                      from public.bi_venda where %1$s group by 1),
             cr as (select t0.cliente, left(cd.cnpj, 8) raiz from t0 join public.bi_cliente c on c.id = t0.cliente
                      join public.bi_cadastro cd on cd.codcli = c.codcli where cd.cnpj is not null),
             rp as (select left(cd.cnpj, 8) raiz, (array_agg(c.id order by cd.cnpj, c.id))[1] rep
                      from public.bi_cadastro cd join public.bi_cliente c on c.codcli = cd.codcli
                     where cd.cnpj is not null and left(cd.cnpj, 8) in (select raiz from cr) group by 1),
             t1 as (select coalesce(rp.rep, t0.cliente) k, t0.* from t0 left join cr on cr.cliente = t0.cliente left join rp on rp.raiz = cr.raiz),
             t as (select k, sum(ft) ft, sum(qt) qt, sum(lt) lt, count(*) nfil, sum(nn) nn from t1 group by k),
             tot as (select coalesce(sum(ft), 0) ft, count(*) filter (where ft > 0) n from t),
             top as (select * from t where ft > 0 order by ft desc limit %2$s),
             pk as (select distinct top.k, coalesce(c2.id, top.k) cid from top join public.bi_cliente c on c.id = top.k
                      left join public.bi_cadastro cd on cd.codcli = c.codcli and cd.cnpj is not null
                      left join public.bi_cadastro cd2 on left(cd2.cnpj, 8) = left(cd.cnpj, 8)
                      left join public.bi_cliente c2 on c2.codcli = cd2.codcli),
             pv as (select pk.k, sum(fat) ft from public.bi_venda join pk on pk.cid = cliente where %3$s group by 1)
        select json_build_object('tot', (select ft from tot), 'n', (select n from tot), 'fil', true,
          'itens', coalesce((select json_agg(json_build_array(top.k, coalesce(nullif(c.razao, ''), c.codcli, 'Cliente '||top.k)
                                                             || case when top.nfil > 1 then ' (+' || (top.nfil - 1) || case when top.nfil > 2 then ' filiais)' else ' filial)' end else '' end,
                                                             c.codcli, top.ft, top.qt, top.lt, top.nn, coalesce(pv.ft, 0)) order by top.ft desc)
                             from top left join public.bi_cliente c on c.id = top.k left join pv on pv.k = top.k), '[]'::json))$q$, w, n, wp)
      into parte;
    elsif d = 'cliente' then
      execute format($q$
        with t as (select cliente k, sum(fat) ft, sum(qtd) qt, sum(lb) lt, count(distinct (emitente, nf)) nn
                   from public.bi_venda where %1$s group by 1),
             tot as (select coalesce(sum(ft), 0) ft, count(*) filter (where ft > 0) n from t),
             top as (select * from t where ft > 0 order by ft desc limit %2$s),
             pv as (select cliente k, sum(fat) ft from public.bi_venda where %3$s and cliente = any(array(select k from top)) group by 1)
        select json_build_object('tot', (select ft from tot), 'n', (select n from tot),
          'itens', coalesce((select json_agg(json_build_array(top.k, coalesce(nullif(c.razao, ''), c.codcli, 'Cliente '||top.k), c.codcli,
                                                             top.ft, top.qt, top.lt, top.nn, coalesce(pv.ft, 0)) order by top.ft desc)
                             from top left join public.bi_cliente c on c.id = top.k left join pv on pv.k = top.k), '[]'::json))$q$, w, n, wp)
      into parte;
    else
      wg := private.bi_where(fg, d) || format(' and dia between %L and %L', de, ate);
      -- sem cliente escolhido, o "grupo" é o próprio recorte: reaproveita a soma em vez de ler a venda de novo
      if wg = w then gq := 'select k, ft from t'; gt := '(select ft from tot)';
      else gq := format('select %1$I k, sum(fat) ft from public.bi_venda where %2$s and %1$I = any(array(select k from top)) group by 1', d, wg);
           gt := format('(select coalesce(sum(fat), 0) from public.bi_venda where %s)', wg); end if;
      execute format($q$
        with t as (select %1$I k, sum(fat) ft, sum(qtd) qt, sum(lb) lt from public.bi_venda where %2$s group by 1),
             tot as (select coalesce(sum(ft), 0) ft, count(*) filter (where ft > 0) n from t),
             top as (select * from t where ft > 0 order by ft desc limit %3$s),
             g as (%4$s),
             pv as (select %1$I k, sum(fat) ft from public.bi_venda where %8$s and %7$s and %1$I = any(array(select k from top)) group by 1)
        select json_build_object('tot', (select ft from tot), 'n', (select n from tot),
          'gtot', %9$s,
          'itens', coalesce((select json_agg(json_build_array(top.k, %5$s, %6$s, top.ft, top.qt, top.lt, coalesce(g.ft, 0), case when %8$s then coalesce(pv.ft, 0) end) order by top.ft desc)
                             from top left join g on g.k = top.k left join pv on pv.k = top.k), '[]'::json))$q$,
        d, w, n, gq,
        case when d = 'produto'
             then '(select coalesce(nullif(p.nome, ''''), p.pn) from public.bi_produto p where p.id = top.k)'
             else format('(select x.valor from public.bi_dim x where x.tipo = %L and x.id = top.k)', d) end,
        case when d = 'produto' then '(select p.pn from public.bi_produto p where p.id = top.k)' else 'null' end,
        wp, (d = 'vendedor')::text, gt)
      into parte;
    end if;
    res := res || jsonb_build_object(d, parte);
  end loop;
  -- vendas do período com todas as seleções: por dia ou por mês, conforme o tamanho do período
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
revoke all on function public.bi_clientes_funil(jsonb, jsonb, integer) from public, anon;
grant execute on function public.bi_clientes_funil(jsonb, jsonb, integer) to authenticated;
