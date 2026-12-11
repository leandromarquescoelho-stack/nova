-- Relatórios salvos no banco (pedido do Leandro): o relatório salvo pela ☆ vale em qualquer computador e, se marcado
-- "compartilhar", aparece para todos os usuários. A tabela só é lida e gravada pelas funções abaixo (RLS sem políticas).
create table if not exists public.bi_relatorio_salvo (
  id bigint generated always as identity primary key,
  dono uuid not null,
  nome text not null check (length(nome) between 1 and 60),
  cfg jsonb not null,
  publico boolean not null default false,
  atualizado_em timestamptz not null default now(),
  unique (dono, nome)
);
alter table public.bi_relatorio_salvo enable row level security;

-- lista: os meus e os compartilhados. [id, nome, cfg, é meu, compartilhado, nome de quem salvou]
create or replace function public.bi_relatorios_salvos()
 returns json language sql stable security definer set search_path to ''
as $$
  select coalesce(json_agg(json_build_array(r.id, r.nome, r.cfg, r.dono = auth.uid(), r.publico, coalesce(nullif(p.full_name, ''), p.email))
                           order by (r.dono = auth.uid()) desc, r.nome), '[]'::json)
    from public.bi_relatorio_salvo r left join public.profiles p on p.id = r.dono
   where exists (select 1 from public.profiles me where me.id = auth.uid() and me.active)
     and (r.dono = auth.uid() or r.publico)
$$;

-- grava (mesmo nome do mesmo dono = substitui). Compartilhar com todos: só BI e diretoria. Até 50 por usuário.
create or replace function public.bi_relatorio_salvar(p_nome text, p_cfg jsonb, p_publico boolean default false)
 returns bigint language plpgsql volatile security definer set search_path to ''
as $$
declare r text; id_ bigint;
begin
  select p.role into r from public.profiles p where p.id = auth.uid() and p.active;
  if r is null then raise exception 'sem acesso'; end if;
  if coalesce(p_publico, false) and r not in ('bi', 'diretoria') then raise exception 'só BI e diretoria compartilham relatórios'; end if;
  if p_cfg is null or jsonb_typeof(p_cfg) <> 'object' or length(p_cfg::text) > 20000 then raise exception 'relatório inválido'; end if;
  if (select count(*) from public.bi_relatorio_salvo s where s.dono = auth.uid() and s.nome <> trim(p_nome)) >= 50 then raise exception 'limite de 50 relatórios salvos'; end if;
  insert into public.bi_relatorio_salvo (dono, nome, cfg, publico) values (auth.uid(), left(trim(p_nome), 60), p_cfg, coalesce(p_publico, false))
  on conflict (dono, nome) do update set cfg = excluded.cfg, publico = excluded.publico, atualizado_em = now()
  returning id into id_;
  return id_;
end $$;

-- apaga: o dono, ou o BI (para tirar um compartilhado)
create or replace function public.bi_relatorio_apagar(p_id bigint)
 returns void language plpgsql volatile security definer set search_path to ''
as $$
begin
  delete from public.bi_relatorio_salvo s
   where s.id = p_id and (s.dono = auth.uid() or exists (select 1 from public.profiles p where p.id = auth.uid() and p.active and p.role = 'bi'));
end $$;

revoke all on function public.bi_relatorios_salvos() from public, anon;
revoke all on function public.bi_relatorio_salvar(text, jsonb, boolean) from public, anon;
revoke all on function public.bi_relatorio_apagar(bigint) from public, anon;
grant execute on function public.bi_relatorios_salvos() to authenticated;
grant execute on function public.bi_relatorio_salvar(text, jsonb, boolean) to authenticated;
grant execute on function public.bi_relatorio_apagar(bigint) to authenticated;
