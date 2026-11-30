-- Acompanhamento: itens "exceto" (ex.: todas as vendas exceto o grupo de cliente CONCESSIONARIA).
-- Mesma consulta de antes, aceitando p.fx = {tipo: [ids]} para tirar esses valores.

-- ult = último dia na carga; fim/pfim = fim usado (cortado no último dia da carga, e a comparação com os mesmos dias)
-- devolve t/tp [fat, qtd, lb, custo, notas, clientes] (período e comparação), d/dp por dia [dia, fat, qtd, lb],
-- g por "acompanhar por" [k, fat, qtd, lb, fat_c, qtd_c, lb_c], v vendedores [k, fat, qtd, lb, fat_c, clientes],
-- c clientes [id, nome, fat, qtd, lb, fat_c, notas, vendedor principal], p produtos [id, fat, qtd, lb, fat_c]
create or replace function public.bi_acomp_dados(p jsonb)
 returns json
 language plpgsql
 security definer
 set search_path to ''
 set work_mem to '48MB'
as $function$
declare w text; res json; ck text; fx jsonb := p->'fx'; xk text; xids bigint[]; f jsonb := coalesce(p->'f', '{}'::jsonb); dim text := coalesce(nullif(p->>'dim', ''), 'loja');
  i1 date := (p->>'ini')::date; i2 date := (p->>'fim')::date; q1 date := (p->>'pini')::date; q2 date := (p->>'pfim')::date; ult date;
begin
  if jsonb_typeof(f) <> 'object' then raise exception 'filtros inválidos'; end if;
  if i1 is null or i2 is null or i2 < i1 then raise exception 'período inválido'; end if;
  if i2 - i1 > 1100 or (q1 is not null and (q2 is null or q2 < q1 or q2 - q1 > 1100)) then raise exception 'período longo demais (até 3 anos)'; end if;
  -- carga ainda sem os últimos dias do período: a comparação perde os mesmos dias (compara igual com igual)
  ult := (select max(v.dia) from public.bi_venda v);
  if ult is not null and i2 > ult and ult >= i1 then
    if q2 is not null then q2 := greatest(q1, q2 - (i2 - ult)); end if;
    i2 := ult;
  end if;
  if q1 is null then q1 := date '1900-01-01'; q2 := date '1900-01-01'; end if;
  if dim not in ('loja','canal','vendedor','categoria','subcategoria','marca','montadora','linha','grupo_peca','aplicacao','curva_gm',
                 'classificacao','tipo_cliente','grupo_cliente','cidade','emitente','origem','produto','cliente') then
    raise exception 'forma de acompanhamento inválida';
  end if;
  w := private.bi_where(f);
  -- itens "exceto": tira as vendas desses valores (ex.: grupo de cliente CONCESSIONARIA)
  if jsonb_typeof(fx) = 'object' then
    for xk in select jsonb_object_keys(fx) loop
      continue when xk not in ('loja','canal','emitente','origem','vendedor','linha','marca','categoria','subcategoria','montadora','classificacao',
                               'tipo_cliente','cidade','condicao','grupo_cliente','pessoa','grupo_peca','aplicacao','curva_gm','produto')
                 or jsonb_typeof(fx->xk) <> 'array' or jsonb_array_length(fx->xk) = 0;
      select array_agg(x::bigint) into xids from jsonb_array_elements_text(fx->xk) x;
      w := w || format(' and not (%I = any(%L::%s[]))', xk, xids, case when xk = 'produto' then 'int' else 'smallint' end);
    end loop;
  end if;
  ck := md5(concat_ws('|', 'acomp1', w, dim, i1, i2, q1, q2));
  select c.valor into res from public.bi_cache c where c.chave = ck;
  if found then return res; end if;
  execute format($q$
    with b as materialized (
      select dia, %1$I::int k, vendedor, cliente, produto, nf, fat, qtd, lb, custo, (dia between $1 and $2) a
        from public.bi_venda where %2$s and ((dia between $1 and $2) or (dia between $3 and $4))),
    vc as materialized (select distinct on (cliente) cliente, vendedor from
             (select cliente, vendedor, sum(fat) sf from b where a group by cliente, vendedor) z order by cliente, sf desc)
    select json_build_object(
      'ult', $5, 'fim', $2, 'pfim', case when $3 > date '1900-01-01' then $4 end,
      't', (select json_build_array(coalesce(sum(fat), 0), coalesce(sum(qtd), 0), coalesce(sum(lb), 0), coalesce(sum(custo), 0),
                                    count(distinct nf) filter (where nf <> 0), count(distinct cliente)) from b where a),
      'tp', (select json_build_array(coalesce(sum(fat), 0), coalesce(sum(qtd), 0), coalesce(sum(lb), 0), coalesce(sum(custo), 0),
                                     count(distinct nf) filter (where nf <> 0), count(distinct cliente)) from b where not a),
      'd', (select coalesce(json_agg(json_build_array(dia, f, q, l) order by dia), '[]') from
             (select dia, sum(fat) f, sum(qtd) q, sum(lb) l from b where a group by dia) x),
      'dp', (select coalesce(json_agg(json_build_array(dia, f, q, l) order by dia), '[]') from
             (select dia, sum(fat) f, sum(qtd) q, sum(lb) l from b where not a group by dia) x),
      'g', (select coalesce(json_agg(json_build_array(k, f, q, l, pf, pq, pl) order by f desc nulls last, pf desc nulls last), '[]') from
             (select k, sum(fat) filter (where a) f, sum(qtd) filter (where a) q, sum(lb) filter (where a) l,
                     sum(fat) filter (where not a) pf, sum(qtd) filter (where not a) pq, sum(lb) filter (where not a) pl
                from b group by k order by 2 desc nulls last, 5 desc nulls last limit 300) x),
      'v', (select coalesce(json_agg(json_build_array(vendedor, f, q, l, pf, nc) order by f desc nulls last, pf desc nulls last), '[]') from
             (select vendedor, sum(fat) filter (where a) f, sum(qtd) filter (where a) q, sum(lb) filter (where a) l,
                     sum(fat) filter (where not a) pf, count(distinct cliente) filter (where a) nc
                from b group by vendedor order by 2 desc nulls last, 5 desc nulls last limit 150) x),
      'c', (select coalesce(json_agg(json_build_array(x.cliente, coalesce(nullif(cl.razao, ''), cl.codcli, '#' || x.cliente), x.f, x.q, x.l, x.pf, x.nn, vc.vendedor)
                                     order by x.f desc nulls last, x.pf desc nulls last), '[]') from
             (select cliente, sum(fat) filter (where a) f, sum(qtd) filter (where a) q, sum(lb) filter (where a) l,
                     sum(fat) filter (where not a) pf, count(distinct nf) filter (where a and nf <> 0) nn
                from b group by cliente order by 2 desc nulls last, 5 desc nulls last limit 150) x
             left join public.bi_cliente cl on cl.id = x.cliente left join vc on vc.cliente = x.cliente),
      'p', (select coalesce(json_agg(json_build_array(produto, f, q, l, pf) order by f desc nulls last, pf desc nulls last), '[]') from
             (select produto, sum(fat) filter (where a) f, sum(qtd) filter (where a) q, sum(lb) filter (where a) l,
                     sum(fat) filter (where not a) pf
                from b group by produto order by 2 desc nulls last, 5 desc nulls last limit 150) x))$q$, dim, w)
  into res using i1, i2, q1, q2, ult;
  if (select count(*) from public.bi_cache) < 1500 then
    insert into public.bi_cache (chave, valor) values (ck, res) on conflict do nothing;
  end if;
  return res;
end $function$;

revoke all on function public.bi_acomp_dados(jsonb) from public, anon;
grant execute on function public.bi_acomp_dados(jsonb) to authenticated;
