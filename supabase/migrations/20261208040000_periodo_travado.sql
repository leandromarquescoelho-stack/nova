-- Período travado por usuário (pedido do Leandro): o administrador define no cadastro "últimos N meses" e o banco
-- aplica esse limite em toda consulta de vendas que passa pelo filtro comum (private.bi_where), junto com o vendedor.
-- O usuário não consegue mudar o próprio limite (política de atualização). O perfil BI nunca é travado.
-- O resumo de clientes não tem coluna dia: chama o filtro com 'trava' (o limite vale nas vendas do período).
-- Somente leitura nas consultas; grava só a coluna nova no cadastro.

alter table public.profiles add column if not exists meses_max smallint check (meses_max between 1 and 60);
comment on column public.profiles.meses_max is 'Período máximo de vendas visível (últimos N meses); nulo = sem trava';

alter policy profiles_update_own_limited on public.profiles
  with check (
    auth.uid() = id
    and role = (select p.role from public.profiles p where p.id = auth.uid())
    and loja is not distinct from (select p.loja from public.profiles p where p.id = auth.uid())
    and vendedor_nome is not distinct from (select p.vendedor_nome from public.profiles p where p.id = auth.uid())
    and active = (select p.active from public.profiles p where p.id = auth.uid())
    and email = (select p.email from public.profiles p where p.id = auth.uid())
    and abas is not distinct from (select p.abas from public.profiles p where p.id = auth.uid())
    and lojas is not distinct from (select p.lojas from public.profiles p where p.id = auth.uid())
    and canais is not distinct from (select p.canais from public.profiles p where p.id = auth.uid())
    and equipes is not distinct from (select p.equipes from public.profiles p where p.id = auth.uid())
    and ia = (select p.ia from public.profiles p where p.id = auth.uid())
    and pares_modo is not distinct from (select p.pares_modo from public.profiles p where p.id = auth.uid())
    and pares_equipes is not distinct from (select p.pares_equipes from public.profiles p where p.id = auth.uid())
    and meses_max is not distinct from (select p.meses_max from public.profiles p where p.id = auth.uid())
  );

create or replace function private.bi_where(f jsonb, ignorar text default null::text)
 returns text
 language plpgsql
 stable security definer
 set search_path to ''
as $function$
declare e record; w text[] := array['true']; k text; arr jsonb; ids bigint[]; sem jsonb; eq text[]; nomes text[]; fer date[]; mm smallint;
begin
  select * into e from private.bi_escopo();
  if not e.ok then raise exception 'sem acesso ao painel'; end if;
  if not e.todas then
    if e.lojas is not null then w := w || format('loja = any(%L::smallint[])', e.lojas); end if;
    if e.canais is not null then w := w || format('canal = any(%L::smallint[])', e.canais); end if;
    if e.vendedor is not null then w := w || format('vendedor = %s', e.vendedor); end if;
    select p.equipes into eq from public.profiles p where p.id = auth.uid();
    if coalesce(cardinality(eq), 0) > 0 then
      w := w || format('vendedor = any(%L::smallint[])', coalesce((select array_agg(d.id) from public.bi_dim d
             join public.bi_vendedor_equipe ve on ve.vendedor = d.valor where d.tipo = 'vendedor' and ve.equipe = any(eq)), '{}'));
    end if;
    -- período travado no perfil (ex.: últimos 6 meses); 'trava' = consulta sem coluna dia (resumo de clientes)
    if coalesce(ignorar, '') <> 'trava' then
      select p.meses_max into mm from public.profiles p where p.id = auth.uid();
      if mm is not null then w := w || format('dia >= %L::date', (current_date - make_interval(months => mm))::date); end if;
    end if;
  end if;
  foreach k in array array['loja','canal','emitente','origem','vendedor','linha','marca','categoria','subcategoria','montadora',
                           'classificacao','tipo_cliente','cidade','condicao','grupo_cliente','pessoa','grupo_peca','aplicacao','curva_gm','produto','cliente','nf'] loop
    continue when k = ignorar;
    arr := f -> k;
    if arr is not null and jsonb_typeof(arr) = 'array' and jsonb_array_length(arr) > 0 then
      select array_agg(x::bigint) into ids from jsonb_array_elements_text(arr) x;
      w := w || format('%I = any(%L::%s[])', k, ids, case when k in ('produto','cliente','nf') then 'int' else 'smallint' end);
    end if;
  end loop;
  -- equipe e função não ficam na venda: viram a lista de vendedores que pertencem a elas (cadastro atual)
  foreach k in array array['equipe','funcao'] loop
    continue when k = ignorar;
    arr := f -> k;
    if arr is not null and jsonb_typeof(arr) = 'array' and jsonb_array_length(arr) > 0 then
      select array_agg(d.valor) into nomes from public.bi_dim d
        where d.tipo = k and d.id in (select x::bigint from jsonb_array_elements_text(arr) x);
      w := w || format('vendedor = any(%L::smallint[])', coalesce((select array_agg(d.id) from public.bi_dim d
             join public.bi_vendedor_equipe ve on ve.vendedor = d.valor
             where d.tipo = 'vendedor' and (case when k = 'equipe' then ve.equipe else ve.funcao end) = any(coalesce(nomes, '{}'))), '{}'));
    end if;
  end loop;
  -- zona da capital não fica na venda: vira "cliente com CEP nas zonas escolhidas"
  arr := f -> 'zona';
  if coalesce(ignorar, '') <> 'zona' and arr is not null and jsonb_typeof(arr) = 'array' and jsonb_array_length(arr) > 0 then
    select array_agg(x::bigint) into ids from jsonb_array_elements_text(arr) x;
    w := w || format('cliente in (select c.id from public.bi_cliente c where c.zona = any(%L::smallint[]))', ids);
  end if;
  sem := f -> 'semana';
  if coalesce(ignorar, '') <> 'semana' and sem is not null and jsonb_typeof(sem) = 'array' then
    -- feriados (nacionais e do estado) vêm do site em f.feriados; datas inválidas são ignoradas
    select coalesce(array_agg(x::date), '{}') into fer from jsonb_array_elements_text(
      case when jsonb_typeof(f -> 'feriados') = 'array' then f -> 'feriados' else '[]'::jsonb end) x
     where x ~ '^\d{4}-\d{2}-\d{2}$';
    if sem @> '["feriado"]' then w := w || format('dia = any(%L::date[])', fer);
    elsif sem @> '["fds"]' and not sem @> '["util"]' then w := w || 'extract(isodow from dia) >= 6'::text;
    elsif sem @> '["util"]' and not sem @> '["fds"]' then
      w := w || ('extract(isodow from dia) < 6' || case when cardinality(fer) > 0 then format(' and not (dia = any(%L::date[]))', fer) else '' end);
    end if;
  end if;
  return array_to_string(w, ' and ');
end $function$;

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
  if coalesce((o->>'disp')::boolean, false) then ow := ow || $t$termo = 'disponivel'$t$::text; end if;
  ord := case o->>'ordem' when 'dias' then 'dias desc, f12 desc nulls last' when 'dias_asc' then 'dias asc, fp desc nulls last'
                          when 'media' then 'med desc nulls last' when 'margem' then 'mg desc nulls last'
                          when 'f12' then 'f12 desc nulls last' else 'fp desc nulls last, f12 desc nulls last' end;
  lim := least(greatest(coalesce((o->>'limite')::int, 300), 1), 50000);
  execute format($q$
    with p as (select cliente, sum(fat) fp, sum(lb) lp from public.bi_venda where %1$s and dia between $1 and $2 group by cliente),
    c as (select r.cliente, r.ult, r.pri, r.pri12, r.ncomp, r.f12, r.l12, r.f90, r.f180, $3 ref, r.ecom,
                 r.tipo_cliente tc, r.grupo_cliente gc, r.pessoa pe, r.cidade ci, r.vendedor
          from public.bi_cliente_resumo r where %2$s),
    x as (select c.cliente, c.ult, c.pri, c.pri12, c.ncomp, c.f12, c.l12, c.f90, c.f180, c.ref, c.tc, c.gc, c.pe, c.ci,
                 p.fp, p.lp, (c.ref - c.ult) dias, coalesce(c.vendedor, -1) resp, ve.equipe, cl.razao, cl.codcli,
                 c.f12 / greatest(1, least(12, ceil((c.ref - coalesce(c.pri12, c.ult) + 1) / 30.4375))) med,
                 case when c.f12 > 0 then c.l12::numeric / c.f12 end mg,
                 case when c.ncomp > 1 then (c.ult - c.pri12)::numeric / (c.ncomp - 1) end intv,
                 case when c.ref - c.ult > 60 and c.ecom and c.ncomp <= 3 then 'ocasional'
                      when c.ref - c.ult > 60 then 'disponivel'
                      when c.ref - c.pri <= 60 then 'novo'
                      when coalesce(c.f180, 0) > 0 and coalesce(c.f90, 0) < 0.6 * c.f180 then 'esfriando'
                      when c.ncomp > 2 and (c.ref - c.ult) > 2 * (c.ult - c.pri12)::numeric / (c.ncomp - 1) and (c.ref - c.ult) > 15 then 'esfriando'
                      when coalesce(c.f180, 0) > 0 and coalesce(c.f90, 0) > 1.3 * c.f180 then 'esquentando'
                      else 'estavel' end termo
          from c left join p on p.cliente = c.cliente
          left join public.bi_dim dv on dv.tipo = 'vendedor' and dv.id = c.vendedor
          left join public.bi_vendedor_equipe ve on ve.vendedor = dv.valor
          left join public.bi_cliente cl on cl.id = c.cliente),
    y as (select * from x where %3$s),
    t as (select * from y where %4$s)
    select json_build_object(
      'ref', $3,
      'total', (select count(*) from t),
      'resumo', (select json_object_agg(termo, json_build_array(n, fp, f12)) from (
                   select termo, count(*) n, coalesce(sum(fp), 0) fp, coalesce(sum(f12), 0) f12 from y group by termo) z),
      'disp', (select json_build_array(count(*), coalesce(sum(f12), 0)) from y where termo = 'disponivel'),
      'linhas', (select coalesce(json_agg(json_build_array(cliente, codcli, razao, resp, equipe, tc, gc, pe, ci,
                         fp, lp, f12, med, round(mg * 1000) / 10, ult, dias, ncomp, round(intv), termo, f90, f180)), '[]')
                 from (select * from t order by %5$s limit %6$s) z)
    )$q$, wv, w, array_to_string(ow, ' and '),
         case when jsonb_typeof(o->'termo') = 'array' and jsonb_array_length(o->'termo') > 0
              then format('termo = any(%L::text[])', (select array_agg(x) from jsonb_array_elements_text(o->'termo') x)) else 'true' end,
         ord, lim)
  into res using i1, i2, rf;
  if lim <= 300 then
    insert into public.bi_cache (chave, valor) values (ck, res) on conflict do nothing;
  end if;
  return res;
end $function$;

