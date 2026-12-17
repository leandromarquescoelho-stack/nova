-- Guia Pessoas: escala de férias dos gestores (lista curta, até 20 pessoas).
-- Quem vê: perfil BI ou quem tem a guia "pessoas" marcada no cadastro. Quem altera: BI e diretoria.
create table if not exists public.bi_pessoa (
  id bigint generated always as identity primary key,
  nome text not null,
  cargo text,
  loja text,
  ativo boolean not null default true,
  criado_em timestamptz not null default now()
);
create table if not exists public.bi_ferias (
  id bigint generated always as identity primary key,
  pessoa bigint not null references public.bi_pessoa(id) on delete cascade,
  ini date not null,
  fim date not null,
  tipo text not null default 'ferias' check (tipo in ('ferias', 'folga', 'licenca')),
  obs text,
  criado_por uuid default auth.uid(),
  criado_em timestamptz not null default now(),
  check (fim >= ini)
);
create index if not exists bi_ferias_pessoa on public.bi_ferias (pessoa, ini);
alter table public.bi_pessoa enable row level security;
alter table public.bi_ferias enable row level security;
revoke all on public.bi_pessoa, public.bi_ferias from anon, authenticated;

create or replace function private.bi_pessoas_acesso(out ver boolean, out editar boolean)
 language sql stable security definer set search_path to ''
as $function$
  select coalesce(bool_or(pr.role = 'bi' or 'pessoas' = any(coalesce(pr.abas, '{}'))), false),
         coalesce(bool_or(pr.role in ('bi', 'diretoria')), false)
    from public.profiles pr where pr.id = auth.uid() and pr.active;
$function$;
revoke all on function private.bi_pessoas_acesso() from public;

-- {editar, pessoas:[[id, nome, cargo, loja, ativo]], ferias:[[id, pessoa, ini, fim, tipo, obs]]}
create or replace function public.bi_pessoas_ferias()
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare a record;
begin
  select * into a from private.bi_pessoas_acesso();
  if not a.ver then raise exception 'sem acesso'; end if;
  return json_build_object('editar', a.editar,
    'pessoas', coalesce((select json_agg(json_build_array(p.id, p.nome, p.cargo, p.loja, p.ativo) order by p.ativo desc, p.nome) from public.bi_pessoa p), '[]'::json),
    'ferias', coalesce((select json_agg(json_build_array(f.id, f.pessoa, f.ini, f.fim, f.tipo, f.obs) order by f.ini) from public.bi_ferias f), '[]'::json));
end $function$;
revoke all on function public.bi_pessoas_ferias() from public, anon;
grant execute on function public.bi_pessoas_ferias() to authenticated;

-- p = {acao:'pessoa', id?, nome, cargo, loja, ativo} | {acao:'pessoa_excluir', id}
--   | {acao:'ferias', id?, pessoa, ini, fim, tipo, obs} | {acao:'ferias_excluir', id}
create or replace function public.bi_pessoas_ferias_gravar(p jsonb)
 returns bigint language plpgsql security definer set search_path to ''
as $function$
declare a record; ac text := p->>'acao'; nid bigint;
begin
  select * into a from private.bi_pessoas_acesso();
  if not a.editar then raise exception 'só BI e diretoria alteram a escala'; end if;
  if ac = 'pessoa' then
    if coalesce(trim(p->>'nome'), '') = '' then raise exception 'informe o nome'; end if;
    if p->>'id' is null then
      if (select count(*) from public.bi_pessoa where ativo) >= 20 then raise exception 'limite de 20 pessoas'; end if;
      insert into public.bi_pessoa (nome, cargo, loja) values (trim(p->>'nome'), nullif(trim(p->>'cargo'), ''), nullif(trim(p->>'loja'), '')) returning id into nid;
    else
      update public.bi_pessoa set nome = trim(p->>'nome'), cargo = nullif(trim(p->>'cargo'), ''), loja = nullif(trim(p->>'loja'), ''),
             ativo = coalesce((p->>'ativo')::boolean, ativo) where id = (p->>'id')::bigint returning id into nid;
    end if;
  elsif ac = 'pessoa_excluir' then
    delete from public.bi_pessoa where id = (p->>'id')::bigint returning id into nid;
  elsif ac = 'ferias' then
    if (p->>'fim')::date < (p->>'ini')::date then raise exception 'fim antes do início'; end if;
    if p->>'id' is null then
      insert into public.bi_ferias (pessoa, ini, fim, tipo, obs)
        values ((p->>'pessoa')::bigint, (p->>'ini')::date, (p->>'fim')::date, coalesce(p->>'tipo', 'ferias'), nullif(trim(p->>'obs'), '')) returning id into nid;
    else
      update public.bi_ferias set pessoa = (p->>'pessoa')::bigint, ini = (p->>'ini')::date, fim = (p->>'fim')::date,
             tipo = coalesce(p->>'tipo', 'ferias'), obs = nullif(trim(p->>'obs'), '') where id = (p->>'id')::bigint returning id into nid;
    end if;
  elsif ac = 'ferias_excluir' then
    delete from public.bi_ferias where id = (p->>'id')::bigint returning id into nid;
  else
    raise exception 'ação inválida';
  end if;
  return nid;
end $function$;
revoke all on function public.bi_pessoas_ferias_gravar(jsonb) from public, anon;
grant execute on function public.bi_pessoas_ferias_gravar(jsonb) to authenticated;
