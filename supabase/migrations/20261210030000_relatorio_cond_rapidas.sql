-- Relatórios (pedido do Leandro): condições "faturamento acima de X" (R$, cfg.fat_min) e "peças acima de X" (cfg.qtd_min)
-- e, para não ficar lento, todas as condições (margem, faturamento, peças, saldo) viram uma tabela temporária calculada
-- uma vez só, em vez de subconsultas repetidas em cada etapa. O resto é igual a 20261210020000_relatorio_custo_medio.sql.
-- Somente leitura das tabelas do BI; grava só no bi_cache.
create or replace function public.bi_relatorio(f jsonb, per jsonb, cfg jsonb)
 returns json language plpgsql volatile security definer set search_path to '' set work_mem to '64MB'
as $$
declare
  de date := (per->>'ini')::date; ate date := (per->>'fim')::date;
  x text := cfg->>'x'; s text := nullif(cfg->>'s', '');
  cont boolean := coalesce((cfg->>'cont')::boolean, false);
  n int := least(greatest(coalesce((cfg->>'lim')::int, 20), 3), 5000);
  ns int := least(greatest(coalesce((cfg->>'slim')::int, 6), 2), 10);
  tempo text[] := array['dia','semana','mes','ano','dow'];
  cats text[] := array['loja','canal','emitente','origem','vendedor','linha','marca','categoria','subcategoria','montadora','classificacao',
                       'tipo_cliente','cidade','condicao','grupo_cliente','pessoa','grupo_peca','aplicacao','curva_gm','cliente','produto','equipe'];
  cesta boolean := coalesce((cfg->>'cesta')::boolean, false);
  itens text[] := array['produto','marca','categoria','subcategoria','linha','montadora','grupo_peca','aplicacao','curva_gm','classificacao','origem'];
  dx text; ds text; cq text;
  rk text := case when cfg->>'rank' = 'nn' then 'count(distinct (emitente, nf))' else 'sum(fat)' end;
  -- estoque (foto atual por loja e produto): só para eixos de loja e de produto; filtros de loja e de produto valem
  estoque boolean := coalesce((cfg->>'estoque')::boolean, false);
  ecols text[] := array['loja','produto','categoria','subcategoria','marca','montadora','linha','classificacao','grupo_peca','aplicacao','curva_gm'];
  est_ok boolean := false; esc record; ew text := 'true'; eex text; ees text; ebx text; ebs text; gq text; eids bigint[]; ek text; eqs text[];   -- quais são os "maiores": por faturamento ou por notas
  fil boolean := coalesce((cfg->>'filiais')::boolean, false) and 'cliente' in (x, coalesce(s, ''));
  -- condições sobre os itens do eixo X (pedido do Leandro): margem % mínima e saldo de estoque mínimo (nas lojas do estoque)
  mgmin numeric := nullif(cfg->>'mg_min', '')::numeric; estmin numeric := nullif(cfg->>'est_min', '')::numeric;
  fatmin numeric := nullif(cfg->>'fat_min', '')::numeric; qtdmin numeric := nullif(cfg->>'qtd_min', '')::numeric;
  hv text[] := '{}'; elojas bigint[]; w0 text;
  film text; dw int[]; eqm text; w text; ex text; es text; bx text; bs text; ck text; res json; topx text; tops text;
begin
  if de is null or ate is null or ate < de then raise exception 'período inválido'; end if;
  if x is null or not (x = any(tempo) or x = any(cats)) then raise exception 'eixo X inválido'; end if;
  if s is not null and (not (s = any(tempo) or s = any(cats)) or s = x) then raise exception 'legenda inválida'; end if;
  if 'dia' in (x, coalesce(s, '')) and ate - de > 400 then raise exception 'por dia, o período pode ter no máximo 13 meses'; end if;
  w := private.bi_where(coalesce(f, '{}'::jsonb)) || format(' and dia between %L and %L', de, ate);
  -- dias da semana escolhidos na tela (1 = segunda ... 6 = sábado, 7 = domingo)
  if jsonb_typeof(cfg->'dow') = 'array' and jsonb_array_length(cfg->'dow') > 0 then
    select array_agg(distinct v::int order by v::int) into dw from jsonb_array_elements_text(cfg->'dow') v where v ~ '^[1-7]$';
    if dw is not null then w := w || format(' and extract(isodow from dia)::int = any(%L::int[])', dw); end if;
  end if;
  -- lojas somadas no estoque, escolhidas na medida (sem escolha: as do filtro de loja, ou todas do escopo)
  if jsonb_typeof(cfg->'est_lojas') = 'array' and jsonb_array_length(cfg->'est_lojas') > 0 then
    select array_agg(distinct v::bigint order by v::bigint) into elojas from jsonb_array_elements_text(cfg->'est_lojas') v where v ~ '^[0-9]+$';
  end if;
  -- sem lojas escolhidas na medida, o estoque segue o filtro de emitente (mesmo nome da loja do estoque; emitente sem
  -- estoque próprio, como a MATRIZ, não soma nada)
  if elojas is null and jsonb_typeof(f->'emitente') = 'array' and jsonb_array_length(f->'emitente') > 0 then
    select coalesce(array_agg(distinct dl.id::bigint), '{-1}') into elojas
      from public.bi_dim de join public.bi_dim dl on dl.tipo = 'loja' and upper(trim(dl.valor)) = upper(trim(de.valor))
     where de.tipo = 'emitente' and de.id::text in (select jsonb_array_elements_text(f->'emitente'));
  end if;
  if estmin is not null then
    if not (x = any(ecols)) then raise exception 'saldo de estoque mínimo só com eixo X de loja ou de produto'; end if;
    estoque := true;
  end if;
  if (mgmin is not null or fatmin is not null or qtdmin is not null) and not (x = any(cats)) then raise exception 'margem, faturamento e peças mínimos só com eixo X de categoria'; end if;
  ck := md5(concat_ws('|', 'rel6', w, x, s, cont, n, ns, case when fil then 'fil' end, case when cesta then 'cesta' end, rk, case when estoque then 'est' end, cfg->>'rank',
                      elojas::text, mgmin::text, estmin::text, fatmin::text, qtdmin::text));
  select c.valor into res from public.bi_cache c where c.chave = ck;
  if found then return res; end if;
  perform pg_advisory_xact_lock(hashtextextended(ck, 0));   -- muitos acessos: só um calcula, os outros leem do cache
  select c.valor into res from public.bi_cache c where c.chave = ck;
  if found then return res; end if;

  -- equipe não fica na venda: vem do cadastro atual do vendedor (bi_vendedor_equipe); sem equipe = 0
  if 'equipe' in (x, coalesce(s, '')) then
    select coalesce(jsonb_object_agg(dv.id, de.id), '{}')::text into eqm
      from public.bi_dim dv join public.bi_vendedor_equipe ve on ve.vendedor = dv.valor
      join public.bi_dim de on de.tipo = 'equipe' and de.valor = ve.equipe
     where dv.tipo = 'vendedor';
  end if;
  -- filiais agrupadas: clientes com a mesma raiz de CNPJ (8 primeiros dígitos) viram um só, com o código da matriz
  -- (menor CNPJ do grupo, normalmente o /0001); cliente sem CNPJ ou sem filial fica como está
  if fil then
    if to_regclass('pg_temp.rl_fil') is not null then drop table pg_temp.rl_fil; end if;
    create temp table rl_fil on commit drop as
      with c as (select c.id, cd.cnpj, left(cd.cnpj, 8) raiz from public.bi_cliente c join public.bi_cadastro cd on cd.codcli = c.codcli
                  where cd.cnpj is not null),
           g as (select raiz, (array_agg(id order by cnpj, id))[1] rep, count(*) n from c group by raiz having count(*) > 1)
      select c.id, g.rep, g.n from c join g using (raiz);
    select coalesce(jsonb_object_agg(id, rep), '{}')::text into film from pg_temp.rl_fil;
  end if;

  -- expressão de cada eixo; o tempo vira texto/número ordenável, a categoria fica com o id
  ex := case x when 'dia' then 'dia::text' when 'semana' then 'date_trunc(''week'', dia)::date::text' when 'mes' then 'mes::int'
               when 'ano' then '(2000 + mes / 100)::int' when 'dow' then 'extract(isodow from dia)::int'
               when 'equipe' then format('coalesce((%L::jsonb ->> vendedor::text)::bigint, 0)', eqm)
               when 'cliente' then case when fil then format('coalesce((%L::jsonb ->> cliente::text)::int, cliente)', film) else 'cliente' end
               else format('%I', x) end;
  es := case s when 'dia' then 'dia::text' when 'semana' then 'date_trunc(''week'', dia)::date::text' when 'mes' then 'mes::int'
               when 'ano' then '(2000 + mes / 100)::int' when 'dow' then 'extract(isodow from dia)::int'
               when 'equipe' then format('coalesce((%L::jsonb ->> vendedor::text)::bigint, 0)', eqm)
               when 'cliente' then case when fil then format('coalesce((%L::jsonb ->> cliente::text)::int, cliente)', film) else 'cliente' end
               else case when s is not null then format('%I', s) end end;
  -- categoria: só os maiores por faturamento; o resto vira chave nula ("Outros")
  -- estoque: expressão dos eixos na foto do estoque e filtros que valem para ela (escopo de loja do usuário incluso)
  est_ok := estoque and x = any(ecols) and (s is null or s = any(ecols));
  if est_ok then
    select * into esc from private.bi_escopo();
    select p.equipes into eqs from public.profiles p where p.id = auth.uid();
    if not esc.todas and (esc.vendedor is not null or coalesce(cardinality(eqs), 0) > 0) then est_ok := false; end if;   -- vendedor não vê estoque por aqui
  end if;
  if est_ok then
    if not esc.todas and esc.lojas is not null then ew := ew || format(' and e.loja = any(%L::smallint[])', esc.lojas); end if;
    if elojas is not null then ew := ew || format(' and e.loja = any(%L::bigint[])', elojas); end if;
    foreach ek in array ecols loop
      if ek = 'loja' and elojas is not null then continue; end if;
      if jsonb_typeof(f -> ek) = 'array' and jsonb_array_length(f -> ek) > 0 then
        select array_agg(v::bigint) into eids from jsonb_array_elements_text(f -> ek) v;
        ew := ew || format(' and %s = any(%L::bigint[])', case ek when 'loja' then 'e.loja' when 'produto' then 'e.produto' else 'p.' || ek end, eids);
      end if;
    end loop;
    eex := case x when 'loja' then 'e.loja' when 'produto' then 'e.produto' else 'p.' || x end;
    ees := case when s is null then 'null' when s = 'loja' then 'e.loja' when s = 'produto' then 'e.produto' else 'p.' || s end;
  end if;
  if estmin is not null and not est_ok then raise exception 'saldo de estoque não disponível para este usuário'; end if;

  -- condições: o item do eixo X só entra se a margem dele no período (com os filtros) e/ou o saldo de estoque
  -- (nas lojas do estoque) passarem do mínimo; vale para os maiores, Outros, cesta e estoque
  -- rápido: os itens que passam ficam numa tabela temporária, calculada uma vez só (uma leitura da venda para margem,
  -- faturamento e peças juntos; uma do estoque), e as consultas seguintes só cruzam com ela
  w0 := w;
  if mgmin is not null then hv := hv || format('sum(fat) > 0 and sum(lb) * 100.0 >= %s * sum(fat)', mgmin); end if;
  if fatmin is not null then hv := hv || format('sum(fat) >= %s * 100', fatmin); end if;
  if qtdmin is not null then hv := hv || format('sum(qtd) >= %s', qtdmin); end if;
  if cardinality(hv) > 0 or estmin is not null then
    if to_regclass('pg_temp.rl_ok') is not null then drop table pg_temp.rl_ok; end if;
    create temp table rl_ok (k bigint primary key) on commit drop;
    if cardinality(hv) > 0 then
      execute format('insert into pg_temp.rl_ok select %1$s from public.bi_venda where %2$s group by 1 having %3$s', ex, w0, array_to_string(hv, ' and '));
      if estmin is not null then
        execute format('delete from pg_temp.rl_ok where k not in (select %1$s from public.bi_estoque e join public.bi_produto p on p.id = e.produto where %2$s group by 1 having sum(e.est_fis) >= %3$s)', eex, ew, estmin);
      end if;
    else
      execute format('insert into pg_temp.rl_ok select %1$s from public.bi_estoque e join public.bi_produto p on p.id = e.produto where %2$s group by 1 having sum(e.est_fis) >= %3$s', eex, ew, estmin);
    end if;
    analyze pg_temp.rl_ok;
    w := w || format(' and %s in (select k from pg_temp.rl_ok)', ex);
    if est_ok then ew := ew || format(' and %s in (select k from pg_temp.rl_ok)', eex); end if;   -- o estoque também só dos itens que passam
  end if;

  bx := ex; bs := coalesce(es, 'null');
  if x = any(cats) and est_ok and cfg->>'rank' = 'est' then   -- "maiores" = os de maior estoque a custo (aparecem mesmo sem venda)
    execute format('select coalesce(array_agg(k)::text, ''{}'') from (select %1$s k from public.bi_estoque e join public.bi_produto p on p.id = e.produto where %2$s group by 1 having sum(e.est_fis) >= %4$s order by sum(e.custo) desc nulls last limit %3$s) t', eex, ew, n, coalesce(estmin, -1e18)) into topx;
    bx := format('case when %1$s = any(%2$L::bigint[]) then %1$s end', ex, topx);
  elsif x = any(cats) then
    execute format('select coalesce(array_agg(k)::text, ''{}'') from (select %1$s k from public.bi_venda where %2$s group by 1 order by %4$s desc limit %3$s) t', ex, w, n, rk) into topx;
    bx := format('case when %1$s = any(%2$L::bigint[]) then %1$s end', ex, topx);
  end if;
  if s is not null and s = any(cats) then
    execute format('select coalesce(array_agg(k)::text, ''{}'') from (select %1$s k from public.bi_venda where %2$s group by 1 order by sum(fat) desc limit %3$s) t', es, w, ns) into tops;
    bs := format('case when %1$s = any(%2$L::bigint[]) then %1$s end', es, tops);
    ebs := format('case when %1$s = any(%2$L::bigint[]) then %1$s end', ees, tops);
  elsif s is not null then
    bs := es;
  end if;

  -- cesta (pedido do Leandro, produtos "chamariz"): para cada item, quantas notas o têm, de quantas possíveis, e o valor
  -- somado dessas notas inteiras. As notas possíveis são contadas pelos eixos que valem para a nota toda (loja, canal,
  -- mês...); eixo de item (produto, marca...) não divide o total. Linhas: [.., den, cesta]
  cq := 'g as (select g0.*, null::bigint den, null::bigint cesta from g0)';
  if cesta then
    dx := case when x = any(itens) then 'null::int' else bx end;
    ds := case when s is null or s = any(itens) then 'null::int' else bs end;
    cq := format($c$
    nt as (select emitente, nf, sum(fat) tot from public.bi_venda where %1$s group by 1, 2),
    dn as (select d.xk, d.sk, sum(nt.tot)::bigint cesta
             from (select distinct %2$s xk, %3$s sk, emitente, nf from public.bi_venda where %1$s) d join nt using (emitente, nf) group by 1, 2),
    dd as (select %4$s dk, %5$s dsk, count(distinct (emitente, nf))::bigint n from public.bi_venda where %1$s group by 1, 2),
    g as (select g0.*, dd.n den, dn.cesta from g0
            left join dn on dn.xk is not distinct from g0.xk and dn.sk is not distinct from g0.sk
            left join dd on dd.dk::text is not distinct from (case when %6$L then null else g0.xk end)::text
                        and dd.dsk::text is not distinct from (case when %7$L then null else g0.sk end)::text)$c$,
      w, bx, bs, dx, ds, x = any(itens), s is null or s = any(itens));
  end if;

  -- estoque junto da venda: itens só com estoque (sem venda no período) também entram. Linhas: [.., est_v (centavos), est_q]
  gq := 'gf as (select g.*, null::bigint ev, null::numeric eq, null::numeric cm from g)';
  if est_ok then
    ebx := case when x = any(cats) then format('case when %1$s = any(%2$L::bigint[]) then %1$s end', eex, topx) else eex end;
    ebs := coalesce(ebs, ees);
    gq := format($e$
    gp as (select %1$s xk, %2$s sk, e.produto, sum(e.custo) ev, sum(e.est_fis) eq,
                  max(coalesce(e.custo_u, case when e.est_fis > 0 then e.custo / e.est_fis end)) cm
             from public.bi_estoque e join public.bi_produto p on p.id = e.produto where %3$s group by 1, 2, 3),
    ge as (select xk, sk, round(sum(ev) * 100)::bigint ev, sum(eq) eq,
                  round(coalesce(sum(cm * greatest(eq, 0)) filter (where cm is not null) / nullif(sum(greatest(eq, 0)) filter (where cm is not null), 0), avg(cm)), 4) cm
             from gp group by 1, 2),
    gf as (select coalesce(g.xk, ge.xk) xk, coalesce(g.sk, ge.sk) sk, g.ft, g.qt, g.lt, g.nn, g.nc, g.np, g.nd, g.den, g.cesta, ge.ev, ge.eq, ge.cm
             from g full join ge on coalesce(g.xk::text, '-') = coalesce(ge.xk::text, '-') and coalesce(g.sk::text, '-') = coalesce(ge.sk::text, '-'))$e$,
      ebx, ebs, ew);
  end if;

  execute format($q$
    with g0 as (
      select %1$s xk, %2$s sk, sum(fat)::bigint ft, sum(qtd)::bigint qt, sum(lb)::bigint lt, %3$s
      from public.bi_venda where %4$s group by 1, 2),
    %8$s,
    %9$s
    select json_build_object('x', %5$L, 's', %6$L, 'cont', %7$L::boolean,
      'dados', coalesce((select json_agg(json_build_array(xk, sk, ft, qt, lt, nn, nc, np, nd, den, cesta, ev, eq, cm) order by xk nulls last, sk nulls last) from gf), '[]'::json),
      'nx', (select count(distinct xk) from gf), 'est', %10$L::boolean)$q$,
    bx, bs,
    case when cont then 'count(distinct (emitente, nf)) nn, count(distinct cliente) nc, count(distinct produto) np, count(distinct dia) nd'
         else 'null::int nn, null::int nc, null::int np, null::int nd' end,
    w, x, s, cont, cq, gq, est_ok)
  into res;

  res := (res::jsonb || '{"v":6}'::jsonb)::json;   -- versão: a tela sabe que lojas do estoque e condições valem
  -- nomes das categorias usadas (eixo X e legenda)
  res := (res::jsonb || jsonb_build_object('nomes', jsonb_build_object(
    'x', private.bi_relatorio_nomes(x, (select array_agg(distinct (e->>0)) from jsonb_array_elements(res::jsonb->'dados') e where e->>0 is not null)),
    's', private.bi_relatorio_nomes(s, (select array_agg(distinct (e->>1)) from jsonb_array_elements(res::jsonb->'dados') e where e->>1 is not null)))))::json;
  -- matriz com filiais agrupadas: o nome ganha "(+N filiais)"; o lado que não é cliente fica como estava
  if fil then
    res := (res::jsonb || jsonb_build_object('fil', true, 'nomes', (res::jsonb->'nomes') || coalesce((
      select jsonb_object_agg(z.lado, coalesce((select jsonb_object_agg(e.k, case when g.n is null then e.v #>> '{}'
                       else (e.v #>> '{}') || ' (+' || (g.n - 1) || case when g.n > 2 then ' filiais)' else ' filial)' end end)
                  from jsonb_each(z.nm) e(k, v) left join (select distinct f.rep, f.n from pg_temp.rl_fil f) g on g.rep::text = e.k), '{}'::jsonb))
        from jsonb_each(res::jsonb->'nomes') z(lado, nm)
       where (z.lado = 'x' and x = 'cliente') or (z.lado = 's' and s = 'cliente')), '{}'::jsonb)))::json;
  end if;
  insert into public.bi_cache (chave, valor) values (ck, res) on conflict do nothing;
  return res;
end $$;

revoke all on function public.bi_relatorio(jsonb, jsonb, jsonb) from public, anon;
grant execute on function public.bi_relatorio(jsonb, jsonb, jsonb) to authenticated;
