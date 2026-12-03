-- Consultoria: clientes novos trazidos pelo vendedor
-- Maratona: sugestão do que vender e para quem oferecer, por categoria e vendedor
-- Somente leitura das tabelas do BI (funções de consulta); nada é gravado além do bi_cache.

-- Cliente novo = primeira compra (bi_cliente_resumo.pri, sem compra nos 2 anos anteriores) dentro do período.
-- Quem trouxe = vendedor com maior faturamento para o cliente no dia da primeira compra.
create or replace function public.bi_vend_clientes_novos(f jsonb, per jsonb)
 returns json language plpgsql stable security definer set search_path to '' set work_mem to '64MB'
as $$
declare
  fg jsonb; w text; res json;
  de date := (per->>'ini')::date; ate date := (per->>'fim')::date;
  vs smallint[];
begin
  f := coalesce(f, '{}'::jsonb);
  fg := f - 'vendedor' - 'cliente';
  w := private.bi_where(fg) || format(' and dia between %L and %L', de, ate);
  vs := case when jsonb_typeof(f->'vendedor') = 'array'
             then array(select jsonb_array_elements_text(f->'vendedor')::smallint) end;
  execute format($q$
    with nv as (
      select r.cliente, r.pri, r.cidade, r.tipo_cliente from public.bi_cliente_resumo r where r.pri between $1 and $2
    ), v as (   -- compras dos clientes novos no período, dentro do escopo/filtros (sem o vendedor)
      select b.cliente, b.vendedor, b.dia, b.emitente, b.nf, b.fat, b.lb
        from public.bi_venda b where %s and b.cliente in (select cliente from nv)
    ), q as (   -- quem trouxe: maior venda no dia da primeira compra
      select distinct on (v.cliente) v.cliente, v.vendedor
        from v join nv on nv.cliente = v.cliente and v.dia = nv.pri
       group by v.cliente, v.vendedor order by v.cliente, sum(v.fat) desc
    ), t as (
      select q.cliente, q.vendedor, nv.pri, nv.cidade, nv.tipo_cliente,
             sum(v.fat) filter (where v.vendedor = q.vendedor) fv, sum(v.fat) ft,
             sum(v.lb) filter (where v.vendedor = q.vendedor) lv,
             count(distinct v.dia) dias, count(distinct (v.emitente, v.nf)) nfs
        from q join nv on nv.cliente = q.cliente join v on v.cliente = q.cliente
       group by 1, 2, 3, 4, 5
    )
    select json_build_object(
      'porv', coalesce((select json_agg(json_build_array(vendedor, n, ft, rec)) from
                 (select vendedor, count(*) n, sum(ft) ft, count(*) filter (where dias > 1) rec from t group by 1) x), '[]'::json),
      'itens', coalesce((select json_agg(json_build_array(t.vendedor, t.cliente,
                    coalesce(nullif(c.razao, ''), c.codcli, 'Cliente '||t.cliente), c.codcli, t.pri,
                    coalesce(t.fv, 0), t.ft, coalesce(t.lv, 0), t.dias, t.nfs,
                    (select d.valor from public.bi_dim d where d.tipo = 'cidade' and d.id = t.cidade),
                    (select d.valor from public.bi_dim d where d.tipo = 'tipo_cliente' and d.id = t.tipo_cliente))
                  order by t.ft desc)
                 from t left join public.bi_cliente c on c.id = t.cliente
                where $3 is null or t.vendedor = any($3)), '[]'::json))$q$, w)
    into res using de, ate, vs;
  return res;
end $$;
revoke all on function public.bi_vend_clientes_novos(jsonb, jsonb) from public, anon;
grant execute on function public.bi_vend_clientes_novos(jsonb, jsonb) to authenticated;


-- Sugestão da Maratona para um vendedor e uma categoria da campanha (mesmas regras de categoria da bi_maratona)
-- produtos: o que mais sai na categoria no atacado (6 meses), quanto o vendedor já vende de cada um e o estoque
-- recompra: clientes do vendedor que compram a categoria e ainda não compraram o normal neste mês
-- cruzada: clientes do vendedor que não compraram a categoria nos 6 meses
create or replace function public.bi_maratona_sugestao(f jsonb, p_mes int, p_vend int, p_cod text)
 returns json language plpgsql volatile security definer set search_path to '' set work_mem to '64MB'
as $function$
declare w text; res json; ck text; m0 smallint; ms smallint[]; d0 date; lm text; atc smallint; vloja smallint; ok boolean;
begin
  f := coalesce(f, '{}'::jsonb);
  f := jsonb_strip_nulls(jsonb_build_object('loja', f->'loja', 'equipe', f->'equipe', 'funcao', f->'funcao'))
       || jsonb_build_object('vendedor', jsonb_build_array(p_vend));
  w := private.bi_where(f);
  if not exists (select 1 from public.bi_maratona_cat k where k.cod = p_cod) then raise exception 'categoria inválida'; end if;
  m0 := coalesce(p_mes::smallint, (select max(v.mes) from public.bi_venda v));
  d0 := make_date(2000 + m0 / 100, m0 % 100, 1);
  ms := array(select ((extract(year from x) - 2000) * 100 + extract(month from x))::smallint
                from generate_series(d0 - interval '5 month', d0 - interval '1 month', interval '1 month') x order by x);
  lm := coalesce((select c.linha_mes from public.bi_maratona_cfg c where c.mes <= m0 order by c.mes desc limit 1), 'CF');
  ck := md5(concat_ws('|', 'mrsug1', w, m0, lm, p_cod, (select categoria from public.bi_maratona_cat where cod = p_cod)));
  select c.valor into res from public.bi_cache c where c.chave = ck;
  if found then return res; end if;

  -- o vendedor precisa estar visível para quem pergunta
  execute format('select exists (select 1 from public.bi_venda where mes between $1 and $2 and %s)', w) into ok using ms[1], m0;
  if not ok then raise exception 'vendedor fora do seu acesso'; end if;

  atc := (select id from public.bi_dim where tipo = 'canal' and valor = 'ATACADO');
  if to_regclass('pg_temp.sg_raw') is not null then drop table sg_raw; end if;
  create temp table sg_raw on commit drop as
    select v.cliente, v.vendedor, v.produto, v.mes, v.loja, v.classificacao, v.categoria, v.linha, v.marca, v.grupo_peca, v.aplicacao, v.montadora,
           coalesce(p.grupo_peca, -1)::smallint pgrupo, coalesce(p.aplicacao, -1)::smallint papl, sum(v.fat) fat, sum(v.qtd) qtd
      from public.bi_venda v left join public.bi_produto p on p.id = v.produto
     where v.canal = atc and v.mes between ms[1] and m0
     group by 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14;
  analyze sg_raw;

  -- combinações de atributos que caem na categoria pedida (mesma regra da bi_maratona)
  if to_regclass('pg_temp.sg_cc') is not null then drop table sg_cc; end if;
  create temp table sg_cc on commit drop as
  with k as (select * from public.bi_maratona_cat where cod = p_cod),
  cmb as (select distinct classificacao, categoria, linha, marca, grupo_peca, aplicacao, montadora, pgrupo, papl from sg_raw),
  cr as (
    select c.*, kd.valor catnome,
           case when cl.valor in ('ALTERNATIVOS', 'IMPORTADOS') then case when l.valor = lm then 'LINHA' else 'ALT' end
                when cl.valor = 'GM - LUBRIFICANTES' then 'LUB'
                when cl.valor = 'GM - PEÇAS' and (m.valor = 'ACDELCO' or gv.valor = 'ACDELCO' or gp.valor = 'ACDELCO') then
                  case when kd.valor = 'ADITIVOS & FLUIDOS' then 'ADIT'
                       when coalesce(nullif(av.valor, 'N/D'), nullif(ap.valor, 'N/D'), case when mo.valor like 'CHEVROLET%' then 'CHEVROLET' else 'MULTIMARCAS' end) = 'CHEVROLET' then 'ACD_CHEV'
                       else 'ACD_MULTI' end
                when cl.valor = 'GM - PEÇAS' then 'GM' end regra
      from cmb c
      left join public.bi_dim cl on cl.tipo = 'classificacao' and cl.id = c.classificacao
      left join public.bi_dim kd on kd.tipo = 'categoria' and kd.id = c.categoria
      left join public.bi_dim l on l.tipo = 'linha' and l.id = c.linha
      left join public.bi_dim m on m.tipo = 'marca' and m.id = c.marca
      left join public.bi_dim mo on mo.tipo = 'montadora' and mo.id = c.montadora
      left join public.bi_dim gv on gv.tipo = 'grupo_peca' and gv.id = c.grupo_peca
      left join public.bi_dim av on av.tipo = 'aplicacao' and av.id = c.aplicacao
      left join public.bi_dim gp on gp.tipo = 'grupo_peca' and gp.id = c.pgrupo
      left join public.bi_dim ap on ap.tipo = 'aplicacao' and ap.id = c.papl
  )
  select cr.classificacao, cr.categoria, cr.linha, cr.marca, cr.grupo_peca, cr.aplicacao, cr.montadora, cr.pgrupo, cr.papl
    from cr join k on (k.regra = 'GM' and cr.regra = 'GM' and trim(k.categoria) = trim(cr.catnome))
                   or (k.regra <> 'GM' and cr.regra = k.regra);

  if to_regclass('pg_temp.sg_cat') is not null then drop table sg_cat; end if;
  create temp table sg_cat on commit drop as
    select r.cliente, r.vendedor, r.produto, r.mes, r.loja, r.fat, r.qtd
      from sg_raw r join sg_cc using (classificacao, categoria, linha, marca, grupo_peca, aplicacao, montadora, pgrupo, papl);
  analyze sg_cat;

  -- loja principal do vendedor e seus clientes (qualquer compra no atacado com ele nos 6 meses)
  vloja := (select loja from sg_raw where vendedor = p_vend group by loja order by sum(fat) desc limit 1);
  if to_regclass('pg_temp.sg_cli') is not null then drop table sg_cli; end if;
  create temp table sg_cli on commit drop as
    select cliente, sum(fat) fat, max(mes) ult from sg_raw where vendedor = p_vend group by cliente;

  with pr as (
    select produto, sum(fat) filter (where mes <> m0) f5, count(distinct vendedor) nv, count(distinct cliente) nc,
           sum(fat) filter (where vendedor = p_vend and mes <> m0) fv5, sum(fat) filter (where vendedor = p_vend and mes = m0) fv0,
           sum(qtd) filter (where mes <> m0) q5
      from sg_cat group by produto order by sum(fat) filter (where mes <> m0) desc nulls last limit 80
  ), pe as (   -- primeiro o que tem estoque e é comprado por vários clientes (venda recorrente), depois o resto
    select pr.*, (select coalesce(sum(e.est_fis), 0) from public.bi_estoque e where e.produto = pr.produto) et,
           (select coalesce(sum(e.est_fis), 0) from public.bi_estoque e where e.produto = pr.produto and e.loja = vloja) el
      from pr
  ), top as (
    select * from pe order by (et > 0) desc, (nc >= 3) desc, f5 desc nulls last limit 15
  ), prod as (
    select json_agg(json_build_array(top.produto, p.pn, p.nome, coalesce(top.f5, 0), top.nv, top.nc, coalesce(top.fv5, 0), coalesce(top.fv0, 0),
                    top.et, top.el, coalesce(top.q5, 0))
                    order by (top.et > 0) desc, (top.nc >= 3) desc, top.f5 desc nulls last) j
      from top left join public.bi_produto p on p.id = top.produto
  ), cc as (   -- compra da categoria pelos clientes do vendedor (com qualquer vendedor)
    select s.cliente, sum(s.fat) filter (where s.mes <> m0) / 5.0 med, coalesce(sum(s.fat) filter (where s.mes = m0), 0) cur,
           count(distinct s.mes) filter (where s.mes <> m0) nm, coalesce(sum(s.fat) filter (where s.vendedor = p_vend), 0) comv
      from sg_cat s where s.cliente in (select cliente from sg_cli) group by s.cliente
  ), rec as (
    select cc.* from cc where cc.med > cc.cur order by cc.med - cc.cur desc limit 25
  ), recj as (
    select json_agg(json_build_array(rec.cliente, coalesce(nullif(c.razao, ''), c.codcli, 'Cliente '||rec.cliente), c.codcli,
                    round(rec.med), rec.cur, rec.nm, rec.comv,
                    (select json_agg(x.nm) from (select coalesce(p.nome, p.pn) nm from sg_cat s left join public.bi_produto p on p.id = s.produto
                                                 where s.cliente = rec.cliente and s.mes <> m0 group by p.pn, p.nome order by sum(s.fat) desc limit 2) x))
                    order by rec.med - rec.cur desc) j
      from rec left join public.bi_cliente c on c.id = rec.cliente
  ), cruz as (
    select sc.* from sg_cli sc where not exists (select 1 from cc where cc.cliente = sc.cliente) order by sc.fat desc limit 25
  ), cruzj as (
    select json_agg(json_build_array(cruz.cliente, coalesce(nullif(c.razao, ''), c.codcli, 'Cliente '||cruz.cliente), c.codcli, cruz.fat, cruz.ult,
                    (select d.valor from public.bi_dim d join public.bi_cliente_resumo r on r.cidade = d.id and d.tipo = 'cidade' where r.cliente = cruz.cliente))
                    order by cruz.fat desc) j
      from cruz left join public.bi_cliente c on c.id = cruz.cliente
  )
  select json_build_object('mes', m0, 'cod', p_cod, 'vend', p_vend, 'loja', vloja,
           'nclientes', (select count(*) from sg_cli),
           'ncompram', (select count(*) from cc),
           'produtos', coalesce((select j from prod), '[]'::json),
           'recompra', coalesce((select j from recj), '[]'::json),
           'cruzada', coalesce((select j from cruzj), '[]'::json))
    into res;
  insert into public.bi_cache (chave, valor) values (ck, res) on conflict do nothing;
  return res;
end $function$;
revoke all on function public.bi_maratona_sugestao(jsonb, int, int, text) from public, anon;
grant execute on function public.bi_maratona_sugestao(jsonb, int, int, text) to authenticated;
