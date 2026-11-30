-- Regiões do Acompanhamento: divisão de cada loja (coluna DIVISIONGM da aba lojas da planilha, gravada em bi_loja.divisao).
-- bi_loja continua fechada para o navegador; esta função devolve só nome, região e divisão.
create or replace function public.bi_lojas_divisao()
 returns jsonb language sql stable security definer set search_path to ''
as $$
  select coalesce(jsonb_agg(jsonb_build_array(l.nome, l.regiao, l.divisao) order by l.nome), '[]'::jsonb)
    from public.bi_loja l
   where exists (select 1 from public.profiles p where p.id = auth.uid() and p.active);
$$;
revoke all on function public.bi_lojas_divisao() from public, anon;
grant execute on function public.bi_lojas_divisao() to authenticated;
