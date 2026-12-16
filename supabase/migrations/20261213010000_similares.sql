-- Aplicado pelo Leandro em 13/12/2026.
-- Similares: pares PN ~ SIMILAR vindos da aba "similares" do arquivo da carga (PN, SIMILAR, DESC_SIMILAR).
-- Tabela pequena (~38 mil linhas, ~4 MB), trocada inteira a cada carga.
-- Tipos de relação (calculados na carga, pela função abaixo):
--   codigo  = mesmo código com prefixo/sufixo (G8553886 ~ 98553886)   -> soma como o MESMO produto
--   gm_gm   = dois códigos GM (troca de código / alternativo)          -> soma como o MESMO produto
--   gm_par  = GM x paralelo                                            -> similar de verdade
--   par_par = paralelo x paralelo                                      -> similar de verdade
-- Relatórios usam só pares DIRETOS (A~B), nunca o grupo transitivo (A~B~C), porque 2.164 grupos não fecham.

create table if not exists public.bi_similar (
  pn text not null,
  sim text not null,
  descricao text,
  tipo text,
  primary key (pn, sim)
);
create index if not exists bi_similar_sim on public.bi_similar (sim);
alter table public.bi_similar enable row level security;
revoke all on public.bi_similar from anon, authenticated;

-- tipo do par; normaliza (sem espaços, maiúsculas) antes de comparar
create or replace function private.bi_similar_tipo(a text, b text)
 returns text language sql immutable set search_path to ''
as $$
  with n as (select upper(btrim(a)) a, upper(btrim(b)) b,
                    right(regexp_replace(a, '\D', '', 'g'), 6) da, right(regexp_replace(b, '\D', '', 'g'), 6) db)
  select case
    when position(n.a in n.b) > 0 or position(n.b in n.a) > 0 or (length(n.da) = 6 and n.da = n.db) then 'codigo'
    when n.a ~ '^\d{7,8}$' and n.b ~ '^\d{7,8}$' then 'gm_gm'
    when n.a ~ '^\d{7,8}$' or n.b ~ '^\d{7,8}$' then 'gm_par'
    else 'par_par' end
  from n
$$;

-- chamado pela carga depois de gravar a aba: deixa os pares nos dois sentidos, sem auto-referência, com o tipo
create or replace function private.bi_similar_ajustar()
 returns void language sql security definer set search_path to ''
as $$
  delete from public.bi_similar where upper(btrim(pn)) = upper(btrim(sim));
  insert into public.bi_similar (pn, sim, descricao)
    select s.sim, s.pn, null from public.bi_similar s
  on conflict do nothing;
  update public.bi_similar set tipo = private.bi_similar_tipo(pn, sim);
$$;
revoke all on function private.bi_similar_ajustar() from public, anon, authenticated;

-- mapa da aba no arquivo da carga
update public.bi_config set valor =
  jsonb_set(valor, '{infobi,abas,similar}',
    '{"aba":"similares","colunas":{"pn":"PN","sim":"SIMILAR","descricao":"DESC_SIMILAR"}}'::jsonb)
where chave = 'mapa_colunas';

-- Relatório "produto x similares": para um produto, devolve ele mesmo, os códigos que são o MESMO produto
-- (troca de código GM e prefixo) e os similares diretos, cada um com venda no período (filtros e escopo do usuário)
-- e estoque atual nas lojas do escopo.
-- {pn, linhas:[[produto_id, pn, nome, grupo('base'|'mesmo'|'similar'), tipo, qtd, fat, lb, est, custo_est, dt_ult_vend]]}
create or replace function public.bi_produto_similares(p_produto int, f jsonb, per jsonb)
 returns json language plpgsql stable security definer set search_path to ''
as $$
declare e record; de date := (per->>'ini')::date; ate date := (per->>'fim')::date; w text; pn0 text; res json;
begin
  select * into e from private.bi_escopo();
  if not e.ok then raise exception 'sem acesso ao painel'; end if;
  if de is null or ate is null or ate < de then raise exception 'período inválido'; end if;
  select p.pn into pn0 from public.bi_produto p where p.id = p_produto;
  if pn0 is null then raise exception 'produto não encontrado'; end if;
  w := private.bi_where(coalesce(f, '{}'::jsonb) - 'produto', 'produto') || format(' and dia between %L and %L', de, ate);

  execute format($q$
    with cods as (
      select %1$L::text pn, 'base'::text grupo, null::text tipo
      union all
      select s.sim, case when s.tipo in ('codigo','gm_gm') then 'mesmo' else 'similar' end, s.tipo
        from public.bi_similar s where s.pn = %1$L),
    prods as (
      select c.*, p.id, p.nome from cods c left join public.bi_produto p on p.pn = c.pn),
    v as (
      select produto, sum(qtd)::bigint qt, sum(fat)::bigint ft, sum(lb)::bigint lt
        from public.bi_venda where %2$s and produto = any(array(select id from prods where id is not null)) group by 1),
    est as (
      select s.produto, sum(s.est_fis) est, sum(s.custo) custo, max(s.dt_ult_vend) dtuv
        from public.bi_estoque s
       where s.produto = any(array(select id from prods where id is not null))
         and (%3$L::boolean or %4$L::smallint[] is null or s.loja = any(%4$L::smallint[]))
       group by 1)
    select json_build_object('pn', %1$L, 'linhas', coalesce(json_agg(json_build_array(
             p.id, p.pn, p.nome, p.grupo, p.tipo, coalesce(v.qt, 0), coalesce(v.ft, 0), coalesce(v.lt, 0),
             coalesce(est.est, 0), coalesce(est.custo, 0), est.dtuv)
           order by case p.grupo when 'base' then 0 when 'mesmo' then 1 else 2 end, v.ft desc nulls last), '[]'::json))
      from prods p left join v on v.produto = p.id left join est on est.produto = p.id$q$,
    pn0, w, e.todas, e.lojas)
  into res;
  return res;
end $$;
revoke all on function public.bi_produto_similares(int, jsonb, jsonb) from public, anon;
grant execute on function public.bi_produto_similares(int, jsonb, jsonb) to authenticated;

-- Alertas de estoque com similares (lojas do escopo do usuário; só similares de verdade, gm_par e par_par):
--   parado: PN com estoque e sem venda nos últimos N dias, enquanto um similar vendeu no mesmo período
--   ruptura: PN que vendeu nos últimos N dias, sem estoque nele e em nenhum similar nem código "mesmo"
-- {parado:[[produto_id, pn, nome, est, custo, qtd_similares, similares_pns]], ruptura:[[produto_id, pn, nome, qtd_periodo, similares_pns]]}
create or replace function public.bi_similares_alertas(p_dias int default 90)
 returns json language plpgsql stable security definer set search_path to ''
as $$
declare e record; d0 date; res json;
begin
  select * into e from private.bi_escopo();
  if not e.ok then raise exception 'sem acesso ao painel'; end if;
  select max(dia) - least(greatest(coalesce(p_dias, 90), 30), 365) into d0 from public.bi_venda;
  with vend as (
    select produto, sum(qtd) qt from public.bi_venda
     where dia > d0 and (e.todas or e.lojas is null or loja = any(e.lojas)) group by 1),
  est as (
    select produto, sum(est_fis) est, sum(custo) custo from public.bi_estoque
     where (e.todas or e.lojas is null or loja = any(e.lojas)) group by 1),
  par as (
    select a.id pa, b.id pb, s.tipo, b.pn pnb from public.bi_similar s
      join public.bi_produto a on a.pn = s.pn join public.bi_produto b on b.pn = s.sim),
  parado as (
    select p.id, p.pn, p.nome, es.est, es.custo, sum(vb.qt) qsim, string_agg(par.pnb, ', ' order by par.pnb) sims
      from est es join public.bi_produto p on p.id = es.produto
      join par on par.pa = p.id and par.tipo in ('gm_par','par_par')
      join vend vb on vb.produto = par.pb and vb.qt > 0
     where es.est > 0 and coalesce((select qt from vend where produto = p.id), 0) <= 0
     group by 1, 2, 3, 4, 5),
  rupt as (
    select p.id, p.pn, p.nome, va.qt, string_agg(par.pnb, ', ' order by par.pnb) sims
      from vend va join public.bi_produto p on p.id = va.produto
      join par on par.pa = p.id
      left join est eb on eb.produto = par.pb
     where va.qt > 0 and coalesce((select est from est where produto = p.id), 0) <= 0
     group by 1, 2, 3, 4
    having coalesce(sum(greatest(eb.est, 0)), 0) <= 0)
  select json_build_object(
    'parado', coalesce((select json_agg(json_build_array(id, pn, nome, est, custo, qsim, sims) order by custo desc) from parado), '[]'::json),
    'ruptura', coalesce((select json_agg(json_build_array(id, pn, nome, qt, sims) order by qt desc) from rupt), '[]'::json))
  into res;
  return res;
end $$;
revoke all on function public.bi_similares_alertas(int) from public, anon;
grant execute on function public.bi_similares_alertas(int) to authenticated;
