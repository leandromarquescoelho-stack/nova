-- Aba Relatórios: uma consulta genérica que agrupa as vendas pelo eixo X (e, opcionalmente, por uma legenda) para o
-- gráfico montado na tela. Somente leitura das tabelas do BI; nada é gravado além do bi_cache (limpo a cada carga).
-- Devolve as somas básicas (fat, qtd, lb em centavos) para a tela calcular margem, custo e ticket sem nova consulta;
-- as contagens distintas (notas, clientes, produtos) só entram quando pedidas (cfg.cont = true), porque pesam mais.
-- Eixo de categoria (loja, marca, cliente...) traz só os N maiores por faturamento e junta o resto em "Outros" (chave nula).
create or replace function public.bi_relatorio(f jsonb, per jsonb, cfg jsonb)
 returns json language plpgsql volatile security definer set search_path to '' set work_mem to '64MB'
as $$
declare
  de date := (per->>'ini')::date; ate date := (per->>'fim')::date;
  x text := cfg->>'x'; s text := nullif(cfg->>'s', '');
  cont boolean := coalesce((cfg->>'cont')::boolean, false);
  n int := least(greatest(coalesce((cfg->>'lim')::int, 20), 3), 50);
  ns int := least(greatest(coalesce((cfg->>'slim')::int, 6), 2), 10);
  tempo text[] := array['dia','semana','mes','ano','dow'];
  cats text[] := array['loja','canal','emitente','origem','vendedor','linha','marca','categoria','subcategoria','montadora','classificacao',
                       'tipo_cliente','cidade','condicao','grupo_cliente','pessoa','grupo_peca','aplicacao','curva_gm','cliente','produto'];
  w text; ex text; es text; bx text; bs text; ck text; res json; topx text; tops text;
begin
  if de is null or ate is null or ate < de then raise exception 'período inválido'; end if;
  if x is null or not (x = any(tempo) or x = any(cats)) then raise exception 'eixo X inválido'; end if;
  if s is not null and (not (s = any(tempo) or s = any(cats)) or s = x) then raise exception 'legenda inválida'; end if;
  if 'dia' in (x, coalesce(s, '')) and ate - de > 400 then raise exception 'por dia, o período pode ter no máximo 13 meses'; end if;
  w := private.bi_where(coalesce(f, '{}'::jsonb)) || format(' and dia between %L and %L', de, ate);
  ck := md5(concat_ws('|', 'rel1', w, x, s, cont, n, ns));
  select c.valor into res from public.bi_cache c where c.chave = ck;
  if found then return res; end if;

  -- expressão de cada eixo; o tempo vira texto/número ordenável, a categoria fica com o id
  ex := case x when 'dia' then 'dia::text' when 'semana' then 'date_trunc(''week'', dia)::date::text' when 'mes' then 'mes::int'
               when 'ano' then '(2000 + mes / 100)::int' when 'dow' then 'extract(isodow from dia)::int' else format('%I', x) end;
  es := case s when 'dia' then 'dia::text' when 'semana' then 'date_trunc(''week'', dia)::date::text' when 'mes' then 'mes::int'
               when 'ano' then '(2000 + mes / 100)::int' when 'dow' then 'extract(isodow from dia)::int'
               else case when s is not null then format('%I', s) end end;
  -- categoria: só os maiores por faturamento; o resto vira chave nula ("Outros")
  bx := ex; bs := coalesce(es, 'null');
  if x = any(cats) then
    execute format('select coalesce(array_agg(k)::text, ''{}'') from (select %1$s k from public.bi_venda where %2$s group by 1 order by sum(fat) desc limit %3$s) t', ex, w, n) into topx;
    bx := format('case when %1$s = any(%2$L::bigint[]) then %1$s end', ex, topx);
  end if;
  if s is not null and s = any(cats) then
    execute format('select coalesce(array_agg(k)::text, ''{}'') from (select %1$s k from public.bi_venda where %2$s group by 1 order by sum(fat) desc limit %3$s) t', es, w, ns) into tops;
    bs := format('case when %1$s = any(%2$L::bigint[]) then %1$s end', es, tops);
  elsif s is not null then
    bs := es;
  end if;

  execute format($q$
    with g as (
      select %1$s xk, %2$s sk, sum(fat)::bigint ft, sum(qtd)::bigint qt, sum(lb)::bigint lt, %3$s
      from public.bi_venda where %4$s group by 1, 2)
    select json_build_object('x', %5$L, 's', %6$L, 'cont', %7$L::boolean,
      'dados', coalesce((select json_agg(json_build_array(xk, sk, ft, qt, lt, nn, nc, np) order by xk nulls last, sk nulls last) from g), '[]'::json),
      'nx', (select count(distinct xk) from g))$q$,
    bx, bs,
    case when cont then 'count(distinct (emitente, nf)) nn, count(distinct cliente) nc, count(distinct produto) np'
         else 'null::int nn, null::int nc, null::int np' end,
    w, x, s, cont)
  into res;

  -- nomes das categorias usadas (eixo X e legenda)
  res := (res::jsonb || jsonb_build_object('nomes', jsonb_build_object(
    'x', private.bi_relatorio_nomes(x, (select array_agg(distinct (e->>0)) from jsonb_array_elements(res::jsonb->'dados') e where e->>0 is not null)),
    's', private.bi_relatorio_nomes(s, (select array_agg(distinct (e->>1)) from jsonb_array_elements(res::jsonb->'dados') e where e->>1 is not null)))))::json;
  insert into public.bi_cache (chave, valor) values (ck, res) on conflict do nothing;
  return res;
end $$;

-- nomes de uma dimensão para as chaves pedidas: {id: nome}; tempo e dimensão vazia devolvem {}
create or replace function private.bi_relatorio_nomes(d text, ks text[])
 returns jsonb language sql stable security definer set search_path to ''
as $$
  select coalesce(case
    when d is null or ks is null or d in ('dia','semana','mes','ano','dow') then '{}'::jsonb
    when d = 'cliente' then (select jsonb_object_agg(c.id, coalesce(nullif(c.razao, ''), c.codcli, 'Cliente '||c.id)) from public.bi_cliente c where c.id::text = any(ks))
    when d = 'produto' then (select jsonb_object_agg(p.id, coalesce(nullif(p.nome, ''), p.pn, 'Produto '||p.id)) from public.bi_produto p where p.id::text = any(ks))
    else (select jsonb_object_agg(x.id, x.valor) from public.bi_dim x where x.tipo = d and x.id::text = any(ks)) end, '{}'::jsonb)
$$;
revoke all on function private.bi_relatorio_nomes(text, text[]) from public, anon, authenticated;
revoke all on function public.bi_relatorio(jsonb, jsonb, jsonb) from public, anon;
grant execute on function public.bi_relatorio(jsonb, jsonb, jsonb) to authenticated;
