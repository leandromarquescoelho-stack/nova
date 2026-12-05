-- Cadastro dos clientes com CNPJ e data de cadastro (colunas CNPJ e DESDE da aba transacionadores), pedido do Leandro.
--  1. Tabela bi_cadastro: todos os transacionadores (com ou sem compra), código, CNPJ (só os de 14 dígitos; CPF não é guardado),
--     data de cadastro e razão social. Fechada (só as funções do BI leem). A carga só acrescenta e atualiza, não apaga:
--     a carga histórica com mais clientes fica guardada mesmo quando o arquivo do dia traz menos.
--  2. Prospecção da Receita: bi_cadastro_cnpj cruza os CNPJs da Receita com o cadastro (CNPJ igual = já é cliente;
--     mesma raiz de CNPJ = filial de um cliente).
--  3. Relatórios: opção de agrupar filiais (mesma raiz de CNPJ) quando o eixo X ou a legenda é Cliente.
--  4. Cliente "novo" passa a usar a data de cadastro (DESDE); sem ela, segue a regra antiga (primeira compra):
--     Consultoria (clientes novos trazidos pelo vendedor), aba Clientes (situação "novo") e destaques do dia.
-- Espaço no Supabase Free: cerca de 100 mil cadastros ≈ 15 a 20 MB com os índices.

-- 1. Cadastro -----------------------------------------------------------------------------------------------------
create table if not exists public.bi_cadastro (
  codcli text primary key,
  cnpj char(14),
  desde date,
  razao text
);
create index if not exists bi_cadastro_cnpj on public.bi_cadastro (cnpj) where cnpj is not null;
create index if not exists bi_cadastro_raiz on public.bi_cadastro (left(cnpj, 8)) where cnpj is not null;
alter table public.bi_cadastro enable row level security;
revoke all on public.bi_cadastro from anon, authenticated;

-- 2. Prospecção: CNPJs da Receita x cadastro ------------------------------------------------------------------------
-- {cnpj: [[cnpj, código, razão, cadastro, última compra, faturamento 12m]], raiz: [[raiz, clientes, razão, última compra]]}
create or replace function public.bi_cadastro_cnpj(p_cnpjs text[])
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare e record;
begin
  select * into e from private.bi_escopo();
  if not coalesce(e.ok, false) then raise exception 'sem acesso ao painel'; end if;
  if coalesce(cardinality(p_cnpjs), 0) > 20000 then raise exception 'lista de CNPJ grande demais'; end if;
  return json_build_object(
    'cnpj', (select coalesce(json_agg(json_build_array(cd.cnpj, cd.codcli, coalesce(nullif(c.razao, ''), cd.razao), cd.desde, r.ult, r.f12)), '[]')
               from public.bi_cadastro cd left join public.bi_cliente c on c.codcli = cd.codcli
               left join public.bi_cliente_resumo r on r.cliente = c.id
              where cd.cnpj = any(p_cnpjs)),
    'raiz', (select coalesce(json_agg(json_build_array(g.raiz, g.n, g.razao, g.ult)), '[]') from (
               select left(cd.cnpj, 8) raiz, count(*) n, max(coalesce(nullif(c.razao, ''), cd.razao)) razao, max(r.ult) ult
                 from public.bi_cadastro cd left join public.bi_cliente c on c.codcli = cd.codcli
                 left join public.bi_cliente_resumo r on r.cliente = c.id
                where cd.cnpj is not null and left(cd.cnpj, 8) = any(array(select distinct left(x, 8) from unnest(p_cnpjs) x))
                group by 1) g));
end $function$;
revoke all on function public.bi_cadastro_cnpj(text[]) from public, anon;
grant execute on function public.bi_cadastro_cnpj(text[]) to authenticated;

-- 3. Relatórios com filiais agrupadas (mantém Equipe e a trava de cálculo único) -------------------------------------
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
                       'tipo_cliente','cidade','condicao','grupo_cliente','pessoa','grupo_peca','aplicacao','curva_gm','cliente','produto','equipe'];
  fil boolean := coalesce((cfg->>'filiais')::boolean, false) and 'cliente' in (x, coalesce(s, ''));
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
  ck := md5(concat_ws('|', 'rel1', w, x, s, cont, n, ns, case when fil then 'fil' end));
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

-- 4a. Consultoria: clientes novos pela data de cadastro ---------------------------------------------------------------
-- Cliente novo = cadastro (DESDE) dentro do período; sem data de cadastro, primeira compra no período (sem compras nos 2 anos
-- anteriores). Quem trouxe = vendedor com maior faturamento no dia da primeira compra do cliente dentro do período.
-- itens: [vendedor, cliente, razão, código, primeira compra, fat. do vendedor, fat. total, LB do vendedor, dias, notas, cidade, tipo, cadastro]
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
  ck := md5(concat_ws('|', 'cnov2', w, vs::text));
  select c.valor into res from public.bi_cache c where c.chave = ck;
  if found then return res; end if;
  perform pg_advisory_xact_lock(hashtextextended(ck, 0));
  select c.valor into res from public.bi_cache c where c.chave = ck;
  if found then return res; end if;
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
                where $3 is null or t.vendedor = any($3)), '[]'::json),
      'regra', 'cadastro')$q$, w)
    into res using de, ate, vs;
  insert into public.bi_cache (chave, valor) values (ck, res) on conflict do nothing;
  return res;
end $$;
revoke all on function public.bi_vend_clientes_novos(jsonb, jsonb) from public, anon;
grant execute on function public.bi_vend_clientes_novos(jsonb, jsonb) to authenticated;

-- 4b e 4c. Aba Clientes (situação "novo") e destaques do dia (clientes novos) -----------------------------------------
-- Ajuste pontual no texto das funções atuais (mantém tudo o mais, inclusive a trava de cálculo único).
do $novo$
declare src text; novo text;
begin
  -- aba Clientes: "novo" = cadastro há até 60 dias da data de referência; sem cadastro, primeira compra há até 60 dias
  src := pg_get_functiondef('public.bi_clientes'::regproc);
  novo := replace(replace(src,
    $a$when c.ref - c.pri <= 60 then 'novo'$a$,
    $a$when c.ref - coalesce(c.desde, c.pri) <= 60 then 'novo'$a$),
    $a$c as (select r.cliente, r.ult, r.pri, r.pri12,$a$,
    $a$c as (select r.cliente, r.ult, (select cd.desde from public.bi_cliente cc join public.bi_cadastro cd on cd.codcli = cc.codcli where cc.id = r.cliente) desde, r.pri, r.pri12,$a$);
  if novo = src or novo !~ 'coalesce\(c\.desde' or novo !~ 'cd\.desde from public\.bi_cliente cc' then
    raise notice 'bi_clientes: trecho não encontrado; situação "novo" segue pela primeira compra';
  else execute novo; end if;

  -- destaques do dia: novo = cadastro nos 60 dias anteriores e primeira compra hoje; sem cadastro, sem compra em 365 dias
  src := pg_get_functiondef('public.bi_ticker'::regproc);
  novo := replace(src,
    $a$nv as (select n.* from n where not exists (select 1 from public.bi_venda v where v.cliente = n.cliente
                                                    and v.dia between $1 - 365 and $1 - 1 and %s))$a$,
    $a$nv as (select n.* from n left join public.bi_cliente c0 on c0.id = n.cliente left join public.bi_cadastro cd on cd.codcli = c0.codcli
                 where case when cd.desde is not null
                            then cd.desde >= $1 - 60 and not exists (select 1 from public.bi_venda v where v.cliente = n.cliente
                                                                       and v.dia >= cd.desde and v.dia < $1)
                            else not exists (select 1 from public.bi_venda v where v.cliente = n.cliente
                                                    and v.dia between $1 - 365 and $1 - 1 and %s) end)$a$);
  if novo = src then raise notice 'bi_ticker: trecho não encontrado; clientes novos do dia seguem pela regra antiga';
  else execute novo; end if;
end $novo$;

delete from public.bi_cache;
