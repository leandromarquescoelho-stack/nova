-- Pontos facultativos que descontam dia útil (Configurações > Dias úteis > Feriados do ano).
-- bi_config 'feriados' = {"descontar": ["v24","v31",...]}: v24 véspera de Natal, v31 véspera de Ano Novo,
-- carn2/carn3 Carnaval segunda/terça, cinzas Quarta-feira de Cinzas. Sem a chave, o app desconta v24 e v31.
create or replace function public.bi_config_feriados_gravar(p jsonb)
 returns void language plpgsql security definer set search_path to ''
as $function$
declare d jsonb := coalesce(p->'descontar', '[]'::jsonb);
begin
  if not exists (select 1 from public.profiles pr where pr.id = auth.uid() and pr.active and pr.role = 'bi') then
    raise exception 'só o perfil BI altera os feriados';
  end if;
  if jsonb_typeof(d) <> 'array' or exists (
       select 1 from jsonb_array_elements_text(d) x where x not in ('v24','v31','carn2','carn3','cinzas')) then
    raise exception 'lista de feriados inválida';
  end if;
  insert into public.bi_config (chave, valor)
    values ('feriados', jsonb_build_object('descontar', d, 'por', auth.uid(), 'em', now()))
    on conflict (chave) do update set valor = excluded.valor;
end $function$;
revoke all on function public.bi_config_feriados_gravar(jsonb) from public, anon;
grant execute on function public.bi_config_feriados_gravar(jsonb) to authenticated;
