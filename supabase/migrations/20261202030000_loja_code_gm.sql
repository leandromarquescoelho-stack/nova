-- Código GM de cada loja (coluna CODE_GM da aba lojas): sai no CSV de compra da reposição no lugar do código interno
alter table public.bi_loja add column if not exists code_gm text;

create or replace function public.bi_loja_codigos()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_array(l.nome, coalesce(nullif(btrim(l.code_gm), ''), l.codigo)) order by l.nome), '[]'::jsonb)
  from public.bi_loja l
  where auth.uid() is not null;
$$;
revoke all on function public.bi_loja_codigos() from public, anon;
grant execute on function public.bi_loja_codigos() to authenticated;
