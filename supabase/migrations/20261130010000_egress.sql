-- Egress (tráfego que sai do Supabase), sem mudar nada na tela:
-- 1) bi_painel parte 'c' (listas por loja, canal, vendedor, cidade...): deixa de mandar as linhas sem venda no período
--    e no período anterior (eram ~40% das cidades) e as três colunas de total do histórico, que o site não usa.
--    A chave do cache muda (painel4). Sem período (per vazio) continua mandando todas as linhas.
-- 2) bi_se_mudou: o site manda a "impressão digital" (hash) do cadastro de produtos e das listas do login que já tem
--    guardados no navegador; se nada mudou, o banco responde só o hash (alguns bytes) em vez de 0,3 a 1,8 MB.
--    Só aceita as três funções da lista, e cada uma continua aplicando o acesso de quem chama.

create or replace function public.bi_painel(f jsonb, per jsonb, parte text)
 returns json
 language plpgsql
 security definer
 set search_path to ''
 set work_mem to '48MB'
as $function$
declare w text; res json; ck text; m30 date := (select max(v.dia) from public.bi_venda v) - 29;
  i1 date := (per->>'ini')::date; i2 date := (per->>'fim')::date; q1 date := (per->>'pini')::date; q2 date := (per->>'pfim')::date;
  s1 date := (per->>'s7i')::date; s2 date := (per->>'s7f')::date; t1 date := (per->>'p7i')::date; t2 date := (per->>'p7f')::date;
begin
  w := private.bi_where(coalesce(f, '{}'::jsonb));
  ck := md5(concat_ws('|', 'painel4', parte, w, i1, i2, q1, q2, s1, s2, t1, t2));
  select c.valor into res from public.bi_cache c where c.chave = ck;
  if found then return res; end if;
  if parte = 'a' then
    execute format($q$
      with g as materialized (
        select dia, mes, loja, canal, vendedor, grouping(dia) gd, sum(fat) ft, sum(qtd) qt, sum(lb) lt, sum(custo) ct
        from public.bi_venda where %s
        group by grouping sets ((dia),(mes,loja,canal,vendedor)))
      select json_build_object(
        'd', (select coalesce(json_agg(json_build_array(dia, ft, qt, lt, ct) order by dia), '[]') from g where gd = 0),
        'r', (select coalesce(json_agg(json_build_array(mes, loja, canal, vendedor, ft, qt, ct, lt)), '[]') from g where gd = 1))$q$, w)
    into res;
  elsif parte = 'c' then
    execute format($q$
      with g as materialized (
        select case when grouping(loja)=0 then 'loja' when grouping(canal)=0 then 'canal' when grouping(vendedor)=0 then 'vendedor'
                    when grouping(categoria)=0 then 'categoria' when grouping(subcategoria)=0 then 'subcategoria'
                    when grouping(marca)=0 then 'marca' when grouping(montadora)=0 then 'montadora'
                    when grouping(linha)=0 then 'linha' when grouping(emitente)=0 then 'emitente' when grouping(origem)=0 then 'origem'
                    when grouping(tipo_cliente)=0 then 'tipo_cliente' when grouping(classificacao)=0 then 'classificacao' else 'cidade' end s,
               coalesce(loja, canal, vendedor, categoria, subcategoria, marca, montadora, linha, emitente, origem, tipo_cliente, classificacao, cidade) k,
               sum(fat) ft, sum(qtd) qt, sum(lb) lt,
               sum(fat) filter (where dia between $1 and $2) fp, sum(qtd) filter (where dia between $1 and $2) qp, sum(lb) filter (where dia between $1 and $2) lp,
               sum(fat) filter (where dia between $3 and $4) fq, sum(qtd) filter (where dia between $3 and $4) qq, sum(lb) filter (where dia between $3 and $4) lq
        from public.bi_venda where %s
        group by grouping sets ((loja),(canal),(vendedor),(categoria),(subcategoria),(marca),(montadora),(linha),
                                (emitente),(origem),(tipo_cliente),(classificacao),(cidade)))
      select json_object_agg(s, x) from (select s, json_agg(json_build_array(k, fp, qp, lp, fq, qq, lq)) x from g
                                         where $1 is null or fp is not null or fq is not null group by s) z$q$, w)
    into res using i1, i2, q1, q2;
  else
    execute format($q$
      with g as materialized (
        select produto, mes, grouping(mes) gm,
               sum(fat) ft, sum(qtd) qt, sum(lb) lt,
               sum(fat) filter (where dia between $1 and $2) fp, sum(qtd) filter (where dia between $1 and $2) qp, sum(lb) filter (where dia between $1 and $2) lp,
               sum(fat) filter (where dia between $3 and $4) fq, sum(qtd) filter (where dia between $3 and $4) qq, sum(lb) filter (where dia between $3 and $4) lq,
               sum(fat) filter (where dia between $5 and $6) f7, sum(fat) filter (where dia between $7 and $8) g7,
               sum(custo) filter (where dia >= $9) c30
        from public.bi_venda where %s
        group by grouping sets ((produto), (produto, mes))),
      top as (select produto from g where gm = 1 order by ft desc limit 2000)
      select json_build_object(
        'p', (select coalesce(json_agg(json_build_array(produto, fp, qp, lp, fq, qq, lq, f7, g7, ft, qt, lt, c30)), '[]') from g where gm = 1),
        'pm', (select coalesce(json_agg(json_build_array(g.produto, mes, ft, qt, lt)), '[]') from g join top t on t.produto = g.produto where gm = 0))$q$, w)
    into res using i1, i2, q1, q2, s1, s2, t1, t2, m30;
  end if;
  -- sem filtro sempre; com filtro enquanto o cache estiver pequeno (zerado a cada carga)
  if coalesce(f, '{}'::jsonb) = '{}'::jsonb or (select count(*) from public.bi_cache) < 1500 then
    insert into public.bi_cache (chave, valor) values (ck, res) on conflict do nothing;
  end if;
  return res;
end $function$;

-- texto canônico de um json: chaves em ordem e listas ordenadas (a ordem das linhas não muda o hash)
create or replace function private.bi_canon(j jsonb)
 returns text language plpgsql immutable set search_path to ''
as $function$
begin
  case jsonb_typeof(j)
    when 'object' then
      return '{' || coalesce((select string_agg(to_jsonb(k)::text || ':' || private.bi_canon(v), ',' order by k) from jsonb_each(j) x(k, v)), '') || '}';
    when 'array' then
      return '[' || coalesce((select string_agg(e::text, ',' order by e::text) from jsonb_array_elements(j) e), '') || ']';
    else
      return j::text;
  end case;
end $function$;
revoke all on function private.bi_canon(jsonb) from public, anon, authenticated;

create or replace function public.bi_se_mudou(p_fn text, p_h text)
 returns json language plpgsql volatile security definer set search_path to ''
as $function$
declare r json; h text;
begin
  if p_fn is null or p_fn not in ('bi_meta_leve', 'bi_metas_vend', 'bi_produtos') then raise exception 'função não permitida'; end if;
  execute format('select public.%I()', p_fn) into r;
  h := md5(private.bi_canon(r::jsonb));
  if h = coalesce(p_h, '') then return json_build_object('h', h); end if;
  return json_build_object('h', h, 'r', r);
end $function$;
revoke all on function public.bi_se_mudou(text, text) from public, anon;
grant execute on function public.bi_se_mudou(text, text) to authenticated;
