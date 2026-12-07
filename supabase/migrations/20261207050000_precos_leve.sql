-- Guia Preços mais leve para o banco (muitos usuários de orçamento).
-- 1) Foto da loja virtual: quando a loja falha, guarda o "erro" por 1 hora (antes pedia de novo a cada abertura).
-- 2) Busca: 3 e 4 caracteres procuram só o início do código; o nome entra a partir de 5.
-- 3) Vendas do simulador completo: resumo pronto dos últimos 6 meses por produto x loja x canal x emitente
--    (bi_preco_vresumo, ~3 a 5 MB), refeito pelo aquecimento automático (a cada 5 min) só depois de cada carga.
--    Sem filtro do painel ou só com loja/canal/emitente, a tela lê o resumo (milissegundos); com outros filtros,
--    ou enquanto o resumo não foi refeito depois da carga, usa a consulta completa como antes.
-- Rode tudo de uma vez no SQL Editor.

-- 1) foto ------------------------------------------------------------------------------------------------------------
create or replace function public.bi_foto_loja(p_pn text)
 returns json language plpgsql security definer set search_path to ''
as $function$
declare c text := upper(btrim(coalesce(p_pn, ''))); n text; r record; resp record; prod jsonb; rid bigint;
begin
  if not private.bi_aba_liberada('precos') then raise exception 'sem acesso aos preços'; end if;
  if c = '' or length(c) > 40 or c !~ '^[A-Z0-9][A-Z0-9 ./_-]*$' then return json_build_object('status', 'sem'); end if;
  n := regexp_replace(c, '[^A-Z0-9]', '', 'g');
  select * into r from public.bi_foto_loja where pn = c;
  -- resultado guardado e recente
  if found and r.status in ('ok', 'sem') and r.atualizado_em > now() - interval '7 days' then
    return json_build_object('status', r.status, 'foto', r.foto, 'link', r.link, 'titulo', r.titulo);
  end if;
  -- a loja virtual falhou há pouco: não pergunta de novo por 1 hora
  if found and r.status = 'erro' and r.atualizado_em > now() - interval '1 hour' then
    return json_build_object('status', 'erro');
  end if;
  -- pedido em andamento: vê se a resposta chegou
  if found and r.status = 'pendente' and r.req is not null and r.atualizado_em > now() - interval '1 minute' then
    select h.status_code, h.content, h.timed_out, h.error_msg into resp from net._http_response h where h.id = r.req;
    if not found then return json_build_object('status', 'pendente'); end if;
    if resp.status_code = 200 and resp.content is not null then
      begin
        select p into prod from jsonb_array_elements(resp.content::jsonb) p
         where n = any (select regexp_replace(upper(x), '[^A-Z0-9]', '', 'g') from unnest(string_to_array(coalesce(p->>'productReference', ''), '|')) x)
            or position(n in regexp_replace(upper(coalesce(p->>'productName', '')), '[^A-Z0-9]', '', 'g')) > 0
         limit 1;
      exception when others then prod := null;
      end;
      update public.bi_foto_loja set
        status = case when prod is null then 'sem' else 'ok' end,
        foto = prod #>> '{items,0,images,0,imageUrl}', link = prod->>'link', titulo = prod->>'productName', atualizado_em = now()
       where pn = c;
    else
      update public.bi_foto_loja set status = 'erro', atualizado_em = now() where pn = c;
    end if;
    select * into r from public.bi_foto_loja where pn = c;
    return json_build_object('status', r.status, 'foto', r.foto, 'link', r.link, 'titulo', r.titulo);
  end if;
  -- novo pedido à busca pública da loja
  rid := net.http_get(
    url := 'https://loja.chevroletnova.com.br/api/catalog_system/pub/products/search?ft=' || replace(c, ' ', '%20'),
    headers := jsonb_build_object('User-Agent', 'nova-bi-foto', 'Accept', 'application/json'),
    timeout_milliseconds := 10000);
  insert into public.bi_foto_loja (pn, status, req, atualizado_em) values (c, 'pendente', rid, now())
  on conflict (pn) do update set status = 'pendente', req = rid, atualizado_em = now();
  return json_build_object('status', 'pendente');
end $function$;

revoke all on function public.bi_foto_loja(text) from public, anon;
grant execute on function public.bi_foto_loja(text) to authenticated;

-- 2) busca -----------------------------------------------------------------------------------------------------------
create or replace function public.bi_preco_busca(termo text)
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare t text := upper(btrim(coalesce(termo, ''))); res json;
begin
  if not private.bi_aba_liberada('precos') then raise exception 'sem acesso aos preços'; end if;
  if length(t) < 3 then return '[]'::json; end if;
  if length(t) < 5 then   -- 3 e 4 caracteres: só início do código
    select coalesce(json_agg(json_build_array(id, pn, nome) order by ordem, pn), '[]'::json) into res from (
      select p.id, p.pn, p.nome, case when upper(p.pn) = t then 0 else 1 end ordem
        from public.bi_produto p where upper(p.pn) like t || '%'
       order by 4, p.pn limit 30) x;
    return res;
  end if;
  select coalesce(json_agg(json_build_array(id, pn, nome) order by ordem, pn), '[]'::json) into res from (
    select p.id, p.pn, p.nome, case when upper(p.pn) = t then 0 when upper(p.pn) like t || '%' then 1 else 2 end ordem
      from public.bi_produto p
     where upper(p.pn) like t || '%' or upper(p.nome) like '%' || t || '%'
     order by 4, p.pn limit 30) x;
  return res;
end $function$;
revoke all on function public.bi_preco_busca(text) from public, anon;
grant execute on function public.bi_preco_busca(text) to authenticated;

-- 3) resumo de vendas do simulador -----------------------------------------------------------------------------------
create table if not exists public.bi_preco_vresumo (
  produto int not null, loja smallint not null, canal smallint not null, emitente smallint not null,
  qtd int not null, fat int not null, custo int not null, lb int not null,
  meses smallint not null,   -- bit de cada mês com venda dentro da janela (para contar meses distintos)
  primary key (produto, loja, canal, emitente)
);
alter table public.bi_preco_vresumo enable row level security;
revoke all on public.bi_preco_vresumo from anon, authenticated;

-- refaz o resumo se houve carga depois da última montagem; devolve true quando refez
create or replace function private.bi_preco_vresumo_atualizar(p_forcar boolean default false)
 returns boolean language plpgsql volatile security definer set search_path to ''
as $function$
declare ult timestamptz; feito timestamptz; ate date; de date;
begin
  select max(c.concluido_em) into ult from public.bi_carga_controle c where c.status = 'ok';
  feito := (select (c.valor->>'carga')::timestamptz from public.bi_config c where c.chave = 'preco_vresumo');
  if not p_forcar and feito is not null and ult is not null and feito >= ult then return false; end if;
  if not pg_try_advisory_xact_lock(hashtext('bi_preco_vresumo')) then return false; end if;
  select max(v.dia) into ate from public.bi_venda v;
  if ate is null then return false; end if;
  de := (ate - interval '6 months' + interval '1 day')::date;   -- mesma janela da tela: dia > ate - 6 meses
  truncate public.bi_preco_vresumo;
  insert into public.bi_preco_vresumo (produto, loja, canal, emitente, qtd, fat, custo, lb, meses)
  select v.produto, v.loja, v.canal, v.emitente, sum(v.qtd), sum(v.fat), sum(v.custo), sum(v.lb),
         bit_or((1 << ((extract(year from v.dia)::int*12 + extract(month from v.dia)::int)
                      - (extract(year from de)::int*12 + extract(month from de)::int)))::int)::smallint
    from public.bi_venda v where v.dia > ate - interval '6 months'
   group by 1, 2, 3, 4;
  insert into public.bi_config (chave, valor)
  values ('preco_vresumo', jsonb_build_object('carga', coalesce(ult, now()), 'ate', ate, 'de', de, 'em', now()))
  on conflict (chave) do update set valor = excluded.valor;
  analyze public.bi_preco_vresumo;
  return true;
end $function$;
revoke all on function private.bi_preco_vresumo_atualizar(boolean) from public, anon, authenticated;

-- o aquecimento automático (a cada 5 min) também refaz o resumo depois de cada carga
create or replace function private.bi_aquecer()
 returns void language plpgsql volatile security definer set search_path to ''
as $function$
begin
  if exists (select 1 from public.bi_venda limit 1) then
    perform private.bi_maratona_base(null);
    perform private.bi_preco_vresumo_atualizar();
  end if;
end $function$;
revoke all on function private.bi_aquecer() from public, anon, authenticated;

create or replace function public.bi_preco_vendas(f jsonb, p_produto integer)
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare w text; ate date; res json; cfg jsonb; ult timestamptz; ff jsonb := coalesce(f, '{}'::jsonb) - 'produto';
begin
  if not private.bi_aba_liberada('precos') then raise exception 'sem acesso aos preços'; end if;
  if not private.bi_preco_custo_ok() then raise exception 'sem acesso ao simulador de preços'; end if;   -- modo Orçamento: sem custo, margem e vendas
  w := private.bi_where(ff);
  -- caminho rápido: resumo pronto, atualizado depois da última carga, e filtros só de loja, canal e emitente
  select c.valor into cfg from public.bi_config c where c.chave = 'preco_vresumo';
  select max(c.concluido_em) into ult from public.bi_carga_controle c where c.status = 'ok';
  if cfg is not null and (ult is null or (cfg->>'carga')::timestamptz >= ult)
     and not exists (select 1 from jsonb_object_keys(ff) k where k not in ('loja', 'canal', 'emitente'))
     and w !~ '(vendedor|cliente|dia)' then
    -- [emitente, quantidade, faturamento, custo, lucro bruto, meses com venda]
    execute format('select coalesce(json_agg(json_build_array(e, q, fa, cu, lb, m) order by fa desc), ''[]'') from (
        select coalesce(d.valor, ''(sem emitente)'') e, sum(v.qtd) q, sum(v.fat) fa, sum(v.custo) cu, sum(v.lb) lb,
               length(replace(bit_or(v.meses)::int::bit(16)::text, ''0'', '''')) m
          from public.bi_preco_vresumo v left join public.bi_dim d on d.tipo = ''emitente'' and d.id = v.emitente
         where v.produto = $1 and %s
         group by 1) x', w) into res using p_produto;
    return json_build_object('ate', cfg->>'ate', 'de', cfg->>'de', 'linhas', res);
  end if;
  select max(dia) into ate from public.bi_venda;
  execute format('select coalesce(json_agg(json_build_array(e, q, fa, cu, lb, m) order by fa desc), ''[]'') from (
      select coalesce(d.valor, ''(sem emitente)'') e, sum(v.qtd) q, sum(v.fat) fa, sum(v.custo) cu, sum(v.lb) lb,
             count(distinct date_trunc(''month'', v.dia)) m
        from public.bi_venda v left join public.bi_dim d on d.tipo = ''emitente'' and d.id = v.emitente
       where v.produto = $1 and v.dia > $2 - interval ''6 months'' and %s
       group by 1) x', w) into res using p_produto, ate;
  return json_build_object('ate', ate, 'de', (ate - interval '6 months' + interval '1 day')::date, 'linhas', res);
end $function$;
revoke all on function public.bi_preco_vendas(jsonb, integer) from public, anon;
grant execute on function public.bi_preco_vendas(jsonb, integer) to authenticated;

-- monta o resumo agora (leva alguns segundos)
select private.bi_preco_vresumo_atualizar(true);
