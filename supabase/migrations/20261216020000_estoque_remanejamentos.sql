-- Aba Estoque > Remanejamentos: sugere o que mudar de filial com os parâmetros escolhidos na tela.
-- p = {lojas:[ids], sem_mov:dias, excesso:dias, alvo:dias, janela:dias, min_valor:R$, pend:true|false, coord:{"id":[lat,lon]}, f:{filtros de produto}}
--   pend = usar o pedido pendente (já comprado, ainda não chegou): soma ao estoque de quem recebe e de quem cede
--          (quem cede só cede o que tem fisicamente). PEND de 1000 ou mais é bloqueio de reposição e não conta.
--   quem cede:   loja da lista com saldo e (sem venda nem compra há mais de sem_mov dias, ou estoque acima de excesso dias da própria venda);
--                guarda excesso dias da própria venda e cede o resto.
--   quem recebe: loja da lista que vendeu o item em 2 dias ou mais na janela e cujo estoque cobre menos que alvo dias; pede o que falta para alvo dias.
--   ordem:       a filial mais próxima atende primeiro (distância em linha reta pelas coordenadas das lojas); empate = quem mais precisa.
-- Venda pela loja que fatura (emitente). Perfis com lojas definidas veem as sugestões em que a loja deles cede ou recebe.
create or replace function public.bi_estoque_remanejar(p jsonb default '{}'::jsonb)
 returns json language plpgsql security definer set search_path to '' set work_mem to '64MB'
as $function$
declare e record; res json; ck text; d0 date; ew text[] := array['true']; k text; arr jsonb; ids bigint[]; sc smallint[]; lf smallint[];
        f jsonb; up boolean; sm int; ex int; al int; ja int; mv numeric; rw record; q numeric;
begin
  p := coalesce(p, '{}'::jsonb); f := coalesce(p->'f', '{}'::jsonb);
  select * into e from private.bi_escopo();
  if not coalesce(e.ok, false) then raise exception 'sem acesso'; end if;
  sc := case when e.todas or e.lojas is null then null else e.lojas end;
  if jsonb_typeof(p->'lojas') = 'array' and jsonb_array_length(p->'lojas') > 0 then
    select array_agg(x::smallint order by x::smallint) into lf from jsonb_array_elements_text(p->'lojas') x;
  end if;
  sm := greatest(coalesce(nullif(p->>'sem_mov', '')::int, 180), 1);
  ex := greatest(coalesce(nullif(p->>'excesso', '')::int, 120), 1);
  al := least(greatest(coalesce(nullif(p->>'alvo', '')::int, 45), 1), ex);
  ja := least(greatest(coalesce(nullif(p->>'janela', '')::int, 90), 30), 365);
  up := coalesce((p->>'pend')::boolean, false);
  mv := greatest(coalesce(nullif(p->>'min_valor', '')::numeric, 150), 0);
  foreach k in array array['linha','marca','categoria','subcategoria','montadora','classificacao','grupo_peca','aplicacao','curva_gm'] loop
    arr := f -> k;
    if jsonb_typeof(arr) = 'array' and jsonb_array_length(arr) > 0 then
      select array_agg(x::bigint) into ids from jsonb_array_elements_text(arr) x;
      ew := ew || format('p.%I = any(%L::smallint[])', k, ids);
    end if;
  end loop;
  if jsonb_typeof(f->'produto') = 'array' and jsonb_array_length(f->'produto') > 0 then
    select array_agg(x::bigint) into ids from jsonb_array_elements_text(f->'produto') x;
    ew := ew || format('p.id = any(%L::int[])', ids);
  end if;
  d0 := (select max(v.dia) from public.bi_venda_det v);
  ck := md5(concat_ws('|', 'reman2', coalesce(sc::text, '*'), coalesce(lf::text, '*'), up, sm, ex, al, ja, mv,
                      coalesce(p->'coord', '{}'::jsonb)::text, array_to_string(ew, ' and '), d0));
  select c.valor into res from public.bi_cache c where c.chave = ck;
  if found then return res; end if;

  drop table if exists pg_temp.rm_b, pg_temp.rm_par, pg_temp.rm_out, pg_temp.rm_falta, pg_temp.rm_sobra;
  execute format($q$
    create temp table rm_b on commit drop as
    with lj as (select d.id loja, m.id emit from public.bi_dim d
                  join public.bi_dim m on m.tipo = 'emitente' and m.valor = d.valor
                 where d.tipo = 'loja' and d.id in (select distinct s.loja from public.bi_estoque s)
                   and ($3::smallint[] is null or d.id = any($3))),
    dem as (select lj.loja, v.produto, sum(v.qtd) q, count(distinct v.dia) filter (where v.qtd > 0) dd
              from public.bi_venda_det v join lj on lj.emit = v.emitente join public.bi_produto p on p.id = v.produto
             where v.dia > $1 - $2 and v.dia <= $1 and %1$s group by 1, 2),
    st as (select s.loja, s.produto, s.est_fis est, coalesce(s.custo_u, s.custo / nullif(s.est_fis, 0)) cu,
                  $1 - greatest(s.dt_ult_vend, s.dt_ult_comp) sem,
                  case when $4 and s.pend > 0 and s.pend < 1000 then s.pend else 0 end pe
             from public.bi_estoque s join public.bi_produto p on p.id = s.produto
             where s.loja in (select loja from lj) and %1$s)
    select coalesce(st.loja, dem.loja) loja, coalesce(st.produto, dem.produto) produto, greatest(coalesce(st.est, 0), 0) est,
           st.cu, st.sem, coalesce(st.pe, 0) pe, greatest(coalesce(dem.q, 0), 0) qj, greatest(coalesce(dem.q, 0), 0) / $2::numeric md, coalesce(dem.dd, 0) dd
      from st full join dem on dem.loja = st.loja and dem.produto = st.produto$q$, array_to_string(ew, ' and '))
  using d0, ja, lf, up;

  create temp table rm_par on commit drop as
  with co as (select x.key::smallint loja, (x.value->>0)::float8 la, (x.value->>1)::float8 lo
                from jsonb_each(case when jsonb_typeof(p->'coord') = 'object' then p->'coord' else '{}'::jsonb end) x
               where jsonb_typeof(x.value) = 'array'),
  rec as (select loja, produto, est, pe, qj, dd, ceil(md * al - est - pe) falta from pg_temp.rm_b
           where dd >= 2 and qj >= 2 and est + pe < md * al and ceil(md * al - est - pe) >= 1),
  doa as (select loja, produto, est, pe, cu, sem, qj, md, least(est, floor(est + pe - ceil(md * ex))) sobra,
                 case when coalesce(sem, 99999) > sm then 'p' else 'e' end mot
            from pg_temp.rm_b
           where est > 0 and cu > 0 and least(est, floor(est + pe - ceil(md * ex))) >= 1
             and (coalesce(sem, 99999) > sm or (md > 0 and (est + pe) / md > ex)))
  select d.produto, d.loja de, r.loja para, d.cu, d.est est_de, d.qj qj_de, d.sem sem_de, d.mot, r.est est_para, r.qj qj_para, r.dd dd_para, d.pe pe_de, r.pe pe_para,
         case when a.la is not null and b.la is not null then round((6371 * 2 * asin(sqrt(
              power(sin(radians(b.la - a.la) / 2), 2) + cos(radians(a.la)) * cos(radians(b.la)) * power(sin(radians(b.lo - a.lo) / 2), 2))))::numeric) end km
    from doa d join rec r on r.produto = d.produto and r.loja <> d.loja
    left join co a on a.loja = d.loja left join co b on b.loja = r.loja;

  create temp table rm_out (produto int, de smallint, para smallint, qt numeric, cu numeric, est_de numeric, qj_de numeric, sem_de int, mot text,
                            est_para numeric, qj_para numeric, dd_para int, km numeric, pe_de numeric, pe_para numeric) on commit drop;
  -- saldos que vão sendo consumidos: a filial mais próxima atende primeiro
  create temp table rm_falta on commit drop as select loja, produto, ceil(md * al - est - pe) v from pg_temp.rm_b where dd >= 2 and qj >= 2 and est + pe < md * al;
  create temp table rm_sobra on commit drop as select loja, produto, least(est, floor(est + pe - ceil(md * ex))) v from pg_temp.rm_b where est > 0;
  create index on pg_temp.rm_falta (produto, loja); create index on pg_temp.rm_sobra (produto, loja);
  for rw in select * from pg_temp.rm_par order by produto, km nulls last, (est_para / nullif(qj_para, 0)) nulls first, de, para loop
    select least(fa.v, so.v) into q from pg_temp.rm_falta fa, pg_temp.rm_sobra so
     where fa.produto = rw.produto and fa.loja = rw.para and so.produto = rw.produto and so.loja = rw.de;
    if q is null or q < 1 or q * rw.cu < mv then continue; end if;
    update pg_temp.rm_falta set v = v - q where produto = rw.produto and loja = rw.para;
    update pg_temp.rm_sobra set v = v - q where produto = rw.produto and loja = rw.de;
    insert into pg_temp.rm_out values (rw.produto, rw.de, rw.para, q, rw.cu, rw.est_de, rw.qj_de, rw.sem_de, rw.mot, rw.est_para, rw.qj_para, rw.dd_para, rw.km, rw.pe_de, rw.pe_para);
  end loop;

  select json_build_object('dia', d0, 'janela', ja, 'n', count(*), 'pecas', coalesce(sum(o.qt), 0), 'valor', coalesce(round(sum(o.qt * o.cu), 2), 0),
           -- excesso que sobrou depois das sugestões: nenhuma filial da lista precisa dele
           'sem_destino', (select json_build_array(count(*), coalesce(round(sum(s.v * b.cu), 2), 0))
                             from pg_temp.rm_sobra s join pg_temp.rm_b b on b.loja = s.loja and b.produto = s.produto
                            where s.v >= 1 and b.cu > 0 and (coalesce(b.sem, 99999) > sm or (b.md > 0 and (b.est + b.pe) / b.md > ex))
                              and (sc is null or s.loja = any(sc))),
           'itens', coalesce((select json_agg(json_build_array(x.produto, pp.pn, pp.nome, x.de, x.para, x.qt, round(x.cu, 2), x.est_de, x.qj_de, x.sem_de, x.mot,
                                  x.est_para, x.qj_para, x.dd_para, x.km, x.pe_de, x.pe_para) order by x.qt * x.cu desc)
                                from (select * from pg_temp.rm_out o2 where sc is null or o2.de = any(sc) or o2.para = any(sc)
                                       order by o2.qt * o2.cu desc limit 3000) x
                                join public.bi_produto pp on pp.id = x.produto), '[]'::json))
    into res
    from pg_temp.rm_out o where sc is null or o.de = any(sc) or o.para = any(sc);
  insert into public.bi_cache (chave, valor) values (ck, res) on conflict do nothing;
  return res;
end $function$;
revoke all on function public.bi_estoque_remanejar(jsonb) from public, anon;
grant execute on function public.bi_estoque_remanejar(jsonb) to authenticated;
