-- Muitos acessos ao mesmo tempo (pedido do Leandro: preparar todas as telas, não só a Maratona).
-- Somente leitura das tabelas do BI; grava apenas no bi_cache (limpo a cada carga). Mesmas assinaturas e mesmos acessos.
--  1. Maratona: o cálculo pesado (metas de todos os participantes) vira um só por mês e carga, em private.bi_maratona_base.
--     public.bi_maratona só aplica o recorte de quem pergunta (os vendedores que essa pessoa enxerga), então 100 pessoas
--     com escopos diferentes não refazem 100 cálculos.
--  2. Sugestão da Maratona: o cache passa a ser por vendedor e categoria (não por quem pergunta); o acesso é checado antes.
--  3. Consultoria, clientes novos: ganha cache (antes recalculava a cada abertura).
--  4. Todas as telas com cache: depois de uma carga, só a primeira pessoa calcula cada resultado; as demais esperam
--     esse cálculo e leem do cache, em vez de todos calcularem a mesma coisa juntos e estourarem o tempo.
--  5. Aquecimento: a cada 5 minutos a Maratona do mês é calculada se ainda não estiver no cache (custo quase zero quando já está).

-- 1. Maratona ------------------------------------------------------------------------------------------------------
create or replace function private.bi_maratona_base(p_mes int)
 returns json language plpgsql volatile security definer set search_path to ''
as $function$
declare res json; ck text; m0 smallint; ms smallint[]; d0 date; lm text; lm_def boolean; vis smallint[]; cats json; vend json; atc smallint; vpart smallint[];
begin
  m0 := coalesce(p_mes::smallint, (select max(v.mes) from public.bi_venda v));
  d0 := make_date(2000 + m0 / 100, m0 % 100, 1);
  ms := array(select ((extract(year from x) - 2000) * 100 + extract(month from x))::smallint
                from generate_series(d0 - interval '5 month', d0 - interval '1 month', interval '1 month') x order by x);
  -- linha do mês: a do mês; sem ela (atraso), a do último mês anterior; sem nenhuma, CF
  lm_def := exists (select 1 from public.bi_maratona_cfg c where c.mes = m0);
  lm := coalesce((select c.linha_mes from public.bi_maratona_cfg c where c.mes <= m0 order by c.mes desc limit 1), 'CF');
  -- categorias com os pontos e o crescimento do mês (ou do último mês anterior com config; sem nenhum, os da tabela)
  if to_regclass('pg_temp.mr_cat') is not null then drop table mr_cat; end if;
  create temp table mr_cat on commit drop as
    select k.cod, k.nome, k.regra, k.categoria, k.ordem, coalesce(p.pontos, k.pontos) pontos, coalesce(p.cresc, k.cresc) cresc
      from public.bi_maratona_cat k
      left join lateral (select x.pontos, x.cresc from public.bi_maratona_peso x where x.cod = k.cod and x.mes <= m0 order by x.mes desc limit 1) p on true;
  ck := md5(concat_ws('|', 'maratona3', m0, lm, (select string_agg(concat_ws(':', cod, cresc, pontos, categoria), ',' order by cod) from mr_cat), lm_def));
  select c.valor into res from public.bi_cache c where c.chave = ck;
  if found then return res; end if;
  perform pg_advisory_xact_lock(hashtextextended(ck, 0));   -- só uma pessoa calcula; as outras esperam e leem do cache
  select c.valor into res from public.bi_cache c where c.chave = ck;
  if found then return res; end if;

  -- todos os participantes: o recorte de quem pergunta é aplicado depois, em public.bi_maratona
  vis := array(select d.id from public.bi_dim d where d.tipo = 'vendedor');

  -- vendas do atacado dos 6 meses por vendedor participante, mês e categoria da campanha
  atc := (select id from public.bi_dim where tipo = 'canal' and valor = 'ATACADO');
  vpart := array(select d.id from public.bi_dim d join public.bi_vendedor_equipe ve on ve.vendedor = d.valor
                 where d.tipo = 'vendedor' and ve.funcao like 'SELLER%');
  if to_regclass('pg_temp.mr_raw') is not null then drop table mr_raw; end if;
  create temp table mr_raw on commit drop as
    select v.vendedor, v.mes, v.loja, v.classificacao, v.categoria, v.linha, v.marca, v.grupo_peca, v.aplicacao, v.montadora,
           coalesce(p.grupo_peca, -1)::smallint pgrupo, coalesce(p.aplicacao, -1)::smallint papl, sum(v.fat) fat
      from public.bi_venda v left join public.bi_produto p on p.id = v.produto
     where v.canal = atc and v.mes between ms[1] and m0
     group by 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12;
  analyze mr_raw;
  if to_regclass('pg_temp.mr_base') is not null then drop table mr_base; end if;
  create temp table mr_base on commit drop as
  with gm as (
    select d.id categoria, k.cod from public.bi_dim d join mr_cat k on k.regra = 'GM' and trim(k.categoria) = trim(d.valor)
     where d.tipo = 'categoria'
  ), cmb as (   -- cada combinação de atributos vira uma regra da campanha (poucas combinações, muitas linhas)
    select distinct classificacao, categoria, linha, marca, grupo_peca, aplicacao, montadora, pgrupo, papl from mr_raw
  ), cr as (
    select c.*,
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
  ), cc as (
    select cr.classificacao, cr.categoria, cr.linha, cr.marca, cr.grupo_peca, cr.aplicacao, cr.montadora, cr.pgrupo, cr.papl, coalesce(gm.cod, k.cod) cod
      from cr left join gm on cr.regra = 'GM' and gm.categoria = cr.categoria
      left join mr_cat k on cr.regra <> 'GM' and k.regra = cr.regra
     where coalesce(gm.cod, k.cod) is not null
  )
  select r.vendedor, r.mes, cc.cod, sum(r.fat)::numeric / 100 fat
    from mr_raw r join cc using (classificacao, categoria, linha, marca, grupo_peca, aplicacao, montadora, pgrupo, papl)
   where r.vendedor = any(vpart)
   group by 1, 2, 3;
  analyze mr_base;

  -- loja principal de cada vendedor (maior venda no atacado nos 6 meses)
  if to_regclass('pg_temp.mr_loja') is not null then drop table mr_loja; end if;
  create temp table mr_loja on commit drop as
    select distinct on (vendedor) vendedor, loja from (select vendedor, loja, sum(fat) ft from mr_raw group by 1, 2) x order by vendedor, ft desc;

  -- meta mínima por categoria
  if to_regclass('pg_temp.mr_piso') is not null then drop table mr_piso; end if;
  create temp table mr_piso on commit drop as
    with med as (
      select k.cod, m.mes, coalesce(a.md, 0) md
        from mr_cat k cross join unnest(ms) m(mes)
        left join (select b.cod, b.mes, avg(b.fat) md from mr_base b group by 1, 2) a on a.cod = k.cod and a.mes = m.mes
    )
    select k.cod, k.cresc, ceil((sum(med.md) - min(med.md) - max(med.md)) / 3 * (1 + k.cresc) / 10) * 10 piso
      from mr_cat k join med on med.cod = k.cod group by k.cod, k.cresc;

  select json_agg(json_build_array(k.cod, k.nome, k.pontos, k.cresc, p.piso) order by k.ordem) into cats
    from mr_cat k join mr_piso p on p.cod = k.cod;

  with part as (
    select d.id vendedor, ve.funcao, ve.equipe from public.bi_dim d join public.bi_vendedor_equipe ve on ve.vendedor = d.valor
     where d.tipo = 'vendedor' and ve.funcao like 'SELLER%' and d.id = any(vis)
  ), hist as (
    select b.vendedor, b.cod, count(*) n, sum(b.fat) s, min(b.fat) mn, max(b.fat) mx
      from mr_base b where b.mes = any(ms) group by 1, 2
  ), meta as (
    select pt.vendedor, k.cod, k.ordem,
           greatest(p.piso, round(coalesce(case when h.n >= 4 then (h.s - h.mn - h.mx) / (h.n - 2) when h.n > 0 then h.s / h.n end, 0) * (1 + k.cresc), -1)) meta,
           coalesce(cur.fat, 0) vend
      from part pt cross join mr_cat k join mr_piso p on p.cod = k.cod
      left join hist h on h.vendedor = pt.vendedor and h.cod = k.cod
      left join mr_base cur on cur.vendedor = pt.vendedor and cur.cod = k.cod and cur.mes = m0
  ), porv as (
    select m.vendedor, json_agg(m.meta order by m.ordem) metas, json_agg(round(m.vend, 2) order by m.ordem) vendas
      from meta m group by m.vendedor
  )
  select coalesce(json_agg(json_build_array(pt.vendedor, l.loja, pt.funcao, pt.equipe, pv.metas, pv.vendas)), '[]'::json)
    into vend
    from part pt join porv pv on pv.vendedor = pt.vendedor left join mr_loja l on l.vendedor = pt.vendedor;

  res := json_build_object('mes', m0, 'linha_mes', lm, 'linha_definida', lm_def, 'meses', to_json(ms), 'cats', cats, 'vend', vend);
  insert into public.bi_cache (chave, valor) values (ck, res) on conflict do nothing;
  return res;
end $function$;
revoke all on function private.bi_maratona_base(int) from public, anon, authenticated;

create or replace function public.bi_maratona(f jsonb, p_mes int default null)
 returns json language plpgsql volatile security definer set search_path to ''
as $function$
declare w text; m0 smallint; d0 date; m1 smallint; ckv text; vj json; vis int[]; base json;
begin
  f := coalesce(f, '{}'::jsonb);
  f := jsonb_strip_nulls(jsonb_build_object('loja', f->'loja', 'vendedor', f->'vendedor', 'equipe', f->'equipe', 'funcao', f->'funcao'));
  w := private.bi_where(f);   -- também barra quem não tem acesso ao painel
  m0 := coalesce(p_mes::smallint, (select max(v.mes) from public.bi_venda v));
  d0 := make_date(2000 + m0 / 100, m0 % 100, 1);
  m1 := ((extract(year from d0 - interval '5 month') - 2000) * 100 + extract(month from d0 - interval '5 month'))::smallint;
  -- vendedores que quem pergunta enxerga (com venda nos 6 meses, no seu escopo e filtros)
  ckv := md5(concat_ws('|', 'mrvis1', w, m1, m0));
  select c.valor into vj from public.bi_cache c where c.chave = ckv;
  if not found then
    perform pg_advisory_xact_lock(hashtextextended(ckv, 0));
    select c.valor into vj from public.bi_cache c where c.chave = ckv;
    if not found then
      execute format('select coalesce(json_agg(distinct vendedor), ''[]''::json) from public.bi_venda where mes between $1 and $2 and %s', w)
        into vj using m1, m0;
      insert into public.bi_cache (chave, valor) values (ckv, vj) on conflict do nothing;
    end if;
  end if;
  vis := array(select (x)::int from json_array_elements_text(vj) x);
  base := private.bi_maratona_base(m0);
  return (base::jsonb || jsonb_build_object('vend', coalesce((select jsonb_agg(e) from jsonb_array_elements(base::jsonb->'vend') e
                                                               where (e->>0)::int = any(vis)), '[]'::jsonb)))::json;
end $function$;
revoke all on function public.bi_maratona(jsonb, int) from public, anon;
grant execute on function public.bi_maratona(jsonb, int) to authenticated;

-- 2. Sugestão da Maratona -------------------------------------------------------------------------------------------
create or replace function public.bi_maratona_sugestao(f jsonb, p_mes int, p_vend int, p_cod text)
 returns json language plpgsql volatile security definer set search_path to '' set work_mem to '64MB'
as $function$
declare w text; res json; ck text; m0 smallint; ms smallint[]; d0 date; lm text; atc smallint; dref date; vloja smallint; ok boolean;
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
  -- o vendedor precisa estar visível para quem pergunta (checado antes de ler o cache)
  execute format('select exists (select 1 from public.bi_venda where mes between $1 and $2 and %s)', w) into ok using ms[1], m0;
  if not ok then raise exception 'vendedor fora do seu acesso'; end if;

  -- a resposta de um vendedor e categoria é a mesma para todos que podem vê-lo: um cache só
  ck := md5(concat_ws('|', 'mrsug3', p_vend, m0, lm, p_cod, (select categoria from public.bi_maratona_cat where cod = p_cod)));
  select c.valor into res from public.bi_cache c where c.chave = ck;
  if found then return res; end if;
  perform pg_advisory_xact_lock(hashtextextended(ck, 0));
  select c.valor into res from public.bi_cache c where c.chave = ck;
  if found then return res; end if;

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
    select r.cliente from public.bi_cliente_resumo r where r.vendedor = p_vend;
  dref := coalesce((select max(r.ref) from public.bi_cliente_resumo r), current_date);

  with pr as (   -- o que vender: os produtos da categoria com mais unidades vendidas no atacado nos 5 meses fechados
    select produto, sum(qtd) filter (where mes <> m0) q5, count(distinct vendedor) nv, count(distinct cliente) nc,
           sum(qtd) filter (where vendedor = p_vend and mes <> m0) qv5, sum(qtd) filter (where vendedor = p_vend and mes = m0) qv0,
           sum(fat) filter (where mes <> m0) f5
      from sg_cat group by produto order by sum(qtd) filter (where mes <> m0) desc nulls last limit 80
  ), pe as (   -- primeiro o que tem estoque e é comprado por vários clientes (venda recorrente), depois o resto
    select pr.*, (select coalesce(sum(e.est_fis), 0) from public.bi_estoque e where e.produto = pr.produto) et,
           (select coalesce(sum(e.est_fis), 0) from public.bi_estoque e where e.produto = pr.produto and e.loja = vloja) el
      from pr
  ), top as (
    select * from pe order by (et > 0) desc, (nc >= 3) desc, q5 desc nulls last limit 15
  ), prod as (
    select json_agg(json_build_array(top.produto, p.pn, p.nome, coalesce(top.q5, 0), top.nv, top.nc, coalesce(top.qv5, 0), coalesce(top.qv0, 0),
                    top.et, top.el, coalesce(top.f5, 0))
                    order by (top.et > 0) desc, (top.nc >= 3) desc, top.q5 desc nulls last) j
      from top left join public.bi_produto p on p.id = top.produto
  ), cc as (   -- clientes da carteira do vendedor que compram a categoria (com qualquer vendedor), em unidades
    select s.cliente, sum(s.qtd) filter (where s.mes <> m0) / 5.0 med, coalesce(sum(s.qtd) filter (where s.mes = m0), 0) cur,
           count(distinct s.mes) filter (where s.mes <> m0) nm, coalesce(sum(s.qtd) filter (where s.vendedor = p_vend), 0) comv
      from sg_cat s where s.cliente in (select cliente from sg_cli) group by s.cliente
  ), rec as (
    select cc.* from cc where cc.med > cc.cur order by cc.med - cc.cur desc limit 25
  ), recj as (
    select json_agg(json_build_array(rec.cliente, coalesce(nullif(c.razao, ''), c.codcli, 'Cliente '||rec.cliente), c.codcli,
                    round(rec.med, 1), rec.cur, rec.nm, rec.comv,
                    (select json_agg(x.nm) from (select coalesce(p.nome, p.pn) nm from sg_cat s left join public.bi_produto p on p.id = s.produto
                                                 where s.cliente = rec.cliente and s.mes <> m0 group by p.pn, p.nome order by sum(s.qtd) desc limit 2) x))
                    order by rec.med - rec.cur desc) j
      from rec left join public.bi_cliente c on c.id = rec.cliente
  ), ina as (   -- sem compra há mais de 90 dias (em nada) e que compraram esta categoria nos 6 meses; da loja do vendedor, fora da carteira dele
    select s.cliente, sum(s.qtd) qt, r.ult, r.vendedor cv, r.cidade
      from sg_cat s join public.bi_cliente_resumo r on r.cliente = s.cliente
     where r.ult < dref - 90 and (vloja is null or r.loja = vloja) and r.vendedor is distinct from p_vend
     group by s.cliente, r.ult, r.vendedor, r.cidade having sum(s.qtd) > 0
     order by sum(s.qtd) desc limit 25
  ), inaj as (
    select json_agg(json_build_array(ina.cliente, coalesce(nullif(c.razao, ''), c.codcli, 'Cliente '||ina.cliente), c.codcli, ina.qt, ina.ult,
                    (select d.valor from public.bi_dim d where d.tipo = 'cidade' and d.id = ina.cidade),
                    (select d.valor from public.bi_dim d where d.tipo = 'vendedor' and d.id = ina.cv),
                    (select json_agg(x.nm) from (select coalesce(p.nome, p.pn) nm from sg_cat s left join public.bi_produto p on p.id = s.produto
                                                 where s.cliente = ina.cliente group by p.pn, p.nome order by sum(s.qtd) desc limit 2) x))
                    order by ina.qt desc) j
      from ina left join public.bi_cliente c on c.id = ina.cliente
  )
  select json_build_object('v', 2, 'mes', m0, 'cod', p_cod, 'vend', p_vend, 'loja', vloja,
           'nclientes', (select count(*) from sg_cli),
           'ncompram', (select count(*) from cc),
           'produtos', coalesce((select j from prod), '[]'::json),
           'recompra', coalesce((select j from recj), '[]'::json),
           'inativos', coalesce((select j from inaj), '[]'::json))
    into res;
  insert into public.bi_cache (chave, valor) values (ck, res) on conflict do nothing;
  return res;
end $function$;
revoke all on function public.bi_maratona_sugestao(jsonb, int, int, text) from public, anon;
grant execute on function public.bi_maratona_sugestao(jsonb, int, int, text) to authenticated;

-- 3. Consultoria, clientes novos -----------------------------------------------------------------------------------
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
  ck := md5(concat_ws('|', 'cnov1', w, vs::text));
  select c.valor into res from public.bi_cache c where c.chave = ck;
  if found then return res; end if;
  perform pg_advisory_xact_lock(hashtextextended(ck, 0));
  select c.valor into res from public.bi_cache c where c.chave = ck;
  if found then return res; end if;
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
  insert into public.bi_cache (chave, valor) values (ck, res) on conflict do nothing;
  return res;
end $$;
revoke all on function public.bi_vend_clientes_novos(jsonb, jsonb) from public, anon;
grant execute on function public.bi_vend_clientes_novos(jsonb, jsonb) to authenticated;

-- 4. Todas as telas com cache: só a primeira pessoa calcula; as outras esperam e leem do cache ------------------------
-- Acrescenta, logo após a leitura do cache que não achou nada, uma trava por chave (pg_advisory_xact_lock, solta no fim
-- da chamada) e uma segunda leitura. Funções que já têm a trava ficam como estão.
do $patch$
declare r record; src text; novo text; n int := 0;
begin
  for r in
    select p.oid, pg_get_functiondef(p.oid) def from pg_proc p join pg_namespace s on s.oid = p.pronamespace
     where s.nspname = 'public' and p.prokind = 'f' and p.provolatile = 'v'
       and p.proname like 'bi\_%' and pg_get_functiondef(p.oid) ~ 'from public\.bi_cache'
       and pg_get_functiondef(p.oid) !~ 'pg_advisory_xact_lock'
  loop
    src := r.def;
    -- forma 1: select x.valor into res from public.bi_cache x where x.chave = ck; if found then return res; end if;
    novo := regexp_replace(src,
      '(select (\w+)\.valor into (\w+) from public\.bi_cache \2 where \2\.chave = (\w+|''\w+'');)(\s*)(if found then return \3; end if;)',
      '\1\5\6\5perform pg_advisory_xact_lock(hashtextextended((\4)::text, 0));\5\1\5\6', 'g');
    -- forma 2: select ...; if not found then (cálculo) ... end if;
    if novo = src then
      novo := regexp_replace(src,
        '(select (\w+)\.valor into (\w+) from public\.bi_cache \2 where \2\.chave = (\w+|''\w+'');)(\s*)(if not found then)',
        '\1\5if not found then perform pg_advisory_xact_lock(hashtextextended((\4)::text, 0)); \1 end if;\5\6', 'g');
    end if;
    if novo <> src then execute novo; n := n + 1; end if;
  end loop;
  raise notice 'telas com cache preparadas para muitos acessos: %', n;
end $patch$;

-- 5. Aquecimento da Maratona ----------------------------------------------------------------------------------------
create or replace function private.bi_aquecer()
 returns void language plpgsql volatile security definer set search_path to ''
as $function$
begin
  if exists (select 1 from public.bi_venda limit 1) then perform private.bi_maratona_base(null); end if;
end $function$;
revoke all on function private.bi_aquecer() from public, anon, authenticated;

do $cron$
begin
  if to_regnamespace('cron') is null then raise notice 'pg_cron ausente: aquecimento não agendado'; return; end if;
  perform cron.schedule('aquecer-telas', '*/5 * * * *', $c$set statement_timeout = '2min'; select private.bi_aquecer()$c$);
end $cron$;
