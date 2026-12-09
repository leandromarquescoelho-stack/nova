-- Bloqueios de compra da GM (pedido do Leandro): lista vinda do retorno do pedido (arquivo enviado na guia Estoque >
-- Simulações bloqueados). Itens da lista ficam sem sugestão de reposição, para todos os usuários.
-- Gravação: BI, diretoria e gerência (substitui a lista inteira). Leitura: qualquer usuário ativo.
create table if not exists public.bi_bloqueio_gm (
  pn text primary key,            -- código da peça sem zeros à esquerda
  motivo text not null,
  gravado_em timestamptz not null default now(),
  gravado_por uuid default auth.uid()
);
alter table public.bi_bloqueio_gm enable row level security;
revoke all on public.bi_bloqueio_gm from anon, authenticated;

create or replace function public.bi_bloqueios_gm()
 returns json language sql stable security definer set search_path to ''
as $$
  select case when exists (select 1 from public.profiles p where p.id = auth.uid() and p.active)
    then coalesce((select json_build_object('em', max(b.gravado_em), 'itens', json_agg(json_build_array(b.pn, b.motivo) order by b.pn)) from public.bi_bloqueio_gm b), '{}'::json)
    else '{}'::json end
$$;
revoke all on function public.bi_bloqueios_gm() from public, anon;
grant execute on function public.bi_bloqueios_gm() to authenticated;

-- p_itens: [[pn, motivo], ...] ; lista vazia = limpa
create or replace function public.bi_bloqueios_gm_gravar(p_itens jsonb)
 returns int language plpgsql volatile security definer set search_path to ''
as $$
declare n int;
begin
  if not exists (select 1 from public.profiles p where p.id = auth.uid() and p.active and p.role in ('bi', 'diretoria', 'gerencia')) then
    raise exception 'só BI, diretoria e gerência gravam a lista de bloqueados';
  end if;
  if jsonb_typeof(p_itens) <> 'array' or jsonb_array_length(p_itens) > 50000 then raise exception 'lista inválida'; end if;
  delete from public.bi_bloqueio_gm where true;
  insert into public.bi_bloqueio_gm (pn, motivo)
    select distinct on (left(btrim(x->>0), 40)) left(btrim(x->>0), 40), left(coalesce(x->>1, ''), 120)
      from jsonb_array_elements(p_itens) x where coalesce(btrim(x->>0), '') <> '';
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.bi_bloqueios_gm_gravar(jsonb) from public, anon;
grant execute on function public.bi_bloqueios_gm_gravar(jsonb) to authenticated;
