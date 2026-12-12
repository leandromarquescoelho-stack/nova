-- Clientes (pedido do Leandro, 12/12): consultoria de cliente e opção de agrupar filiais por CNPJ na Análise de clientes.
-- Somente leitura; grava só no bi_cache.

-- Consultoria de cliente (pedido do Leandro): funil do cliente (vendedores, marcas, categorias, produtos) comparado com os
-- clientes do mesmo tipo, indicadores do cliente x média do grupo, produtos que o grupo compra e ele não, e vendas por mês/dia.
-- per.fil soma as filiais (mesma raiz de CNPJ). Somente leitura; grava só no bi_cache.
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
  ck := md5(concat_ws('|', 'ccon1', private.bi_where(f), f::text, de, ate, grao, n, fil));
  select c.valor into cj from public.bi_cache c where c.chave = ck;
  if found then return cj; end if;
  -- grupo de comparação: clientes do tipo em que este cliente mais comprou (ou o tipo escolhido nos filtros), mesmos filtros
  fg := f - 'cliente';
  if not coalesce(jsonb_typeof(f->'tipo_cliente') = 'array' and jsonb_array_length(f->'tipo_cliente') > 0, false) then
    execute format('select tipo_cliente from public.bi_venda where %s and dia between %L and %L and tipo_cliente is not null group by 1 order by sum(fat) desc limit 1',
                   private.bi_where(f), de, ate) into tc;
    if tc is not null then fg := fg || jsonb_build_object('tipo_cliente', jsonb_build_array(tc)); end if;
  end if;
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
  -- indicadores: o cliente (filiais somadas) e os clientes do grupo um a um (média, mediana e posição dele)
  w := private.bi_where(f) || format(' and dia between %L and %L', de, ate);
  wg := private.bi_where(fg) || format(' and dia between %L and %L', de, ate);
  execute format($q$
    with m as (select sum(fat) ft, sum(lb) lt, sum(qtd) qt, count(distinct (emitente, nf)) nn, count(distinct dia) nd,
                      count(distinct produto) np, count(distinct marca) nm, count(distinct vendedor) nv, max(dia) ult, min(dia) pri
                 from public.bi_venda where %1$s),
         c as (select cliente, sum(fat) ft, sum(lb) lt, count(distinct (emitente, nf)) nn, count(distinct dia) nd, count(distinct produto) np
                 from public.bi_venda where %2$s and not (cliente = any(%3$L::int[])) group by 1 having sum(fat) > 0)
    select json_build_object(
      'cli', (select json_build_array(ft, lt, qt, nn, nd, np, nm, nv, ult, pri) from m),
      'grp', (select json_build_array(count(*), avg(ft), percentile_cont(0.5) within group (order by ft), sum(lt)::numeric / nullif(sum(ft), 0),
                                      avg(nn), avg(nd), avg(np), sum(ft)::numeric / nullif(sum(nn), 0),
                                      count(*) filter (where ft > (select ft from m)) + 1) from c))$q$, w, wg, cl)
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

-- Análise de clientes: o.fil soma as filiais (mesma raiz de CNPJ) na matriz, com "(+N filiais)" no nome. Sem ele, igual a antes.
create or replace function public.bi_clientes(f jsonb, per jsonb, o jsonb)
 returns json language plpgsql volatile security definer set search_path to '' set work_mem to '64MB'
as $function$
declare w text; wv text; res json; ck text; ow text[] := array['true']; ids bigint[]; ord text; lim int; eqs text[];
  i1 date := (per->>'ini')::date; i2 date := (per->>'fim')::date; fc jsonb := '{}'::jsonb; k text;
  -- data de referência do resumo (gravada por bi_clientes_atualizar); antes ficava repetida em cada linha
  rf date := coalesce((select (c.valor->>'ref')::date from public.bi_config c where c.chave = 'clientes_resumo'),
                      (select max(r.ref) from public.bi_cliente_resumo r));
begin
  f := coalesce(f, '{}'::jsonb); o := coalesce(o, '{}'::jsonb);
  foreach k in array array['loja','canal','vendedor','tipo_cliente','cidade','grupo_cliente','pessoa','cliente','equipe','funcao'] loop
    if f ? k then fc := fc || jsonb_build_object(k, f->k); end if;
  end loop;
  w := private.bi_where(fc, 'trava');                 -- sobre o resumo do cliente (inclui o escopo do perfil)
  wv := private.bi_where(f, 'vendedor');     -- sobre as vendas do período
  ck := md5(concat_ws('|', 'clientes3', w, wv, i1, i2, o));
  select c.valor into res from public.bi_cache c where c.chave = ck;
  if found then return res; end if;
  if jsonb_typeof(o->'vend') = 'array' and jsonb_array_length(o->'vend') > 0 then
    select array_agg(x::bigint) into ids from jsonb_array_elements_text(o->'vend') x; ow := ow || format('resp = any(%L::smallint[])', ids); end if;
  if jsonb_typeof(o->'equipe') = 'array' and jsonb_array_length(o->'equipe') > 0 then
    select array_agg(x) into eqs from jsonb_array_elements_text(o->'equipe') x; ow := ow || format('equipe = any(%L::text[])', eqs); end if;
  if jsonb_typeof(o->'tipo') = 'array' and jsonb_array_length(o->'tipo') > 0 then
    select array_agg(x::bigint) into ids from jsonb_array_elements_text(o->'tipo') x; ow := ow || format('tc = any(%L::smallint[])', ids); end if;
  if jsonb_typeof(o->'grupo') = 'array' and jsonb_array_length(o->'grupo') > 0 then
    select array_agg(x::bigint) into ids from jsonb_array_elements_text(o->'grupo') x; ow := ow || format('gc = any(%L::smallint[])', ids); end if;
  if jsonb_typeof(o->'pessoa') = 'array' and jsonb_array_length(o->'pessoa') > 0 then
    select array_agg(x::bigint) into ids from jsonb_array_elements_text(o->'pessoa') x; ow := ow || format('pe = any(%L::smallint[])', ids); end if;
  if jsonb_typeof(o->'cidade') = 'array' and jsonb_array_length(o->'cidade') > 0 then
    select array_agg(x::bigint) into ids from jsonb_array_elements_text(o->'cidade') x; ow := ow || format('ci = any(%L::smallint[])', ids); end if;
  -- bairro (mapa por bairro): clientes cujo CEP fica no bairro, dentro dos municípios pedidos
  if coalesce(o->>'bairro', '') <> '' then
    ow := ow || format('cliente in (select c2.id from public.bi_cliente c2 join public.bi_cep e on e.cep = c2.cep where upper(trim(e.bairro)) = upper(trim(%L)))', o->>'bairro');
  end if;
  if coalesce(o->>'busca', '') <> '' then
    ow := ow || format('(razao ilike %L or codcli ilike %L)', '%' || (o->>'busca') || '%', (o->>'busca') || '%');
  end if;
  ord := case o->>'ordem' when 'dias' then 'dias desc, f12 desc nulls last' when 'dias_asc' then 'dias asc, fp desc nulls last'
                          when 'media' then 'med desc nulls last' when 'margem' then 'mg desc nulls last'
                          when 'f12' then 'f12 desc nulls last' else 'fp desc nulls last, f12 desc nulls last' end;
  lim := least(greatest(coalesce((o->>'limite')::int, 300), 1), 50000);
  execute format($q$
    with p as (select cliente, sum(fat) fp, sum(lb) lp from public.bi_venda where %1$s and dia between $1 and $2 group by cliente),
    c as (select r.cliente, r.ult, r.pri, r.pri12, r.ncomp, r.f12, r.l12, r.f90, r.f180, $3 ref, r.ecom,
                 r.tipo_cliente tc, r.grupo_cliente gc, r.pessoa pe, r.cidade ci, r.vendedor
          from public.bi_cliente_resumo r where %2$s),
    b as (select c.cliente, c.ult, c.pri, c.pri12, c.ncomp, c.f12, c.l12, c.f90, c.f180, c.ref, c.ecom, c.tc, c.gc, c.pe, c.ci,
                 p.fp, p.lp, coalesce(c.vendedor, -1) resp, ve.equipe, cl.razao, cl.codcli, 1 nfil
          from c left join p on p.cliente = c.cliente
          left join public.bi_dim dv on dv.tipo = 'vendedor' and dv.id = c.vendedor
          left join public.bi_vendedor_equipe ve on ve.vendedor = dv.valor
          left join public.bi_cliente cl on cl.id = c.cliente),
    y0 as (select * from b where %3$s),
    -- filiais agrupadas (o.fil): mesma raiz de CNPJ vira um cliente só, com o código da matriz (menor CNPJ do grupo)
    cr as (select y0.cliente, left(cd.cnpj, 8) raiz from y0 join public.bi_cadastro cd on cd.codcli = y0.codcli where cd.cnpj is not null),
    rp as (select left(cd.cnpj, 8) raiz, (array_agg(c2.id order by cd.cnpj, c2.id))[1] rep
             from public.bi_cadastro cd join public.bi_cliente c2 on c2.codcli = cd.codcli
            where cd.cnpj is not null and left(cd.cnpj, 8) in (select raiz from cr) group by 1),
    g as (%7$s),
    x as (select g.*, (g.ref - g.ult) dias,
                 g.f12 / greatest(1, least(12, ceil((g.ref - coalesce(g.pri12, g.ult) + 1) / 30.4375))) med,
                 case when g.f12 > 0 then g.l12::numeric / g.f12 end mg,
                 case when g.ncomp > 1 then (g.ult - g.pri12)::numeric / (g.ncomp - 1) end intv,
                 case when g.ref - g.ult > 60 and g.ecom and g.ncomp <= 3 then 'ocasional'
                      when g.ref - g.ult > 60 then 'disponivel'
                      when g.ref - g.pri <= 60 then 'novo'
                      when coalesce(g.f180, 0) > 0 and coalesce(g.f90, 0) < 0.6 * g.f180 then 'esfriando'
                      when g.ncomp > 2 and (g.ref - g.ult) > 2 * (g.ult - g.pri12)::numeric / (g.ncomp - 1) and (g.ref - g.ult) > 15 then 'esfriando'
                      when coalesce(g.f180, 0) > 0 and coalesce(g.f90, 0) > 1.3 * g.f180 then 'esquentando'
                      else 'estavel' end termo
          from g),
    y as (select * from x where %8$s),
    t as (select * from y where %4$s)
    select json_build_object(
      'ref', $3,
      'total', (select count(*) from t),
      'resumo', (select json_object_agg(termo, json_build_array(n, fp, f12)) from (
                   select termo, count(*) n, coalesce(sum(fp), 0) fp, coalesce(sum(f12), 0) f12 from y group by termo) z),
      'disp', (select json_build_array(count(*), coalesce(sum(f12), 0)) from y where termo = 'disponivel'),
      'linhas', (select coalesce(json_agg(json_build_array(cliente, codcli, razao, resp, equipe, tc, gc, pe, ci,
                         fp, lp, f12, med, round(mg * 1000) / 10, ult, dias, ncomp, round(intv), termo, f90, f180, nfil)), '[]')
                 from (select * from t order by %5$s limit %6$s) z)
    )$q$, wv, w, array_to_string(ow, ' and '),
         case when jsonb_typeof(o->'termo') = 'array' and jsonb_array_length(o->'termo') > 0
              then format('termo = any(%L::text[])', (select array_agg(x) from jsonb_array_elements_text(o->'termo') x)) else 'true' end,
         ord, lim,
         case when coalesce((o->>'fil')::boolean, false) then $g$
           select a.*, coalesce(nullif(cl.razao, ''), cl.codcli, 'Cliente ' || a.cliente)
                       || case when a.nfil > 1 then ' (+' || (a.nfil - 1) || case when a.nfil > 2 then ' filiais)' else ' filial)' end else '' end razao, cl.codcli
           from (select coalesce(rp.rep, y0.cliente) cliente, max(y0.ult) ult, min(y0.pri) pri, min(y0.pri12) pri12, sum(y0.ncomp)::int ncomp,
                        sum(y0.f12) f12, sum(y0.l12) l12, sum(y0.f90) f90, sum(y0.f180) f180, max(y0.ref) ref, bool_and(y0.ecom) ecom,
                        (array_agg(y0.tc order by y0.f12 desc nulls last))[1] tc, (array_agg(y0.gc order by y0.f12 desc nulls last))[1] gc,
                        (array_agg(y0.pe order by y0.f12 desc nulls last))[1] pe, (array_agg(y0.ci order by y0.f12 desc nulls last))[1] ci,
                        (array_agg(y0.resp order by y0.f12 desc nulls last))[1] resp, (array_agg(y0.equipe order by y0.f12 desc nulls last))[1] equipe,
                        sum(y0.fp) fp, sum(y0.lp) lp, count(*)::int nfil
                   from y0 left join cr on cr.cliente = y0.cliente left join rp on rp.raiz = cr.raiz group by 1) a
           left join public.bi_cliente cl on cl.id = a.cliente$g$
         else 'select * from y0' end,
         case when coalesce((o->>'disp')::boolean, false) then $t$termo = 'disponivel'$t$ else 'true' end)
  into res using i1, i2, rf;
  if lim <= 300 then
    insert into public.bi_cache (chave, valor) values (ck, res) on conflict do nothing;
  end if;
  return res;
end $function$;

