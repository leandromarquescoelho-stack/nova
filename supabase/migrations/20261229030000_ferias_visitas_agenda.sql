-- Guia Pessoas: a escala passa a trazer as visitas da agenda (agendadas e realizadas, sem as canceladas),
-- que a tela mostra como Visita externa do gestor. Nada é copiado para bi_ferias: remarcar, cancelar ou
-- excluir a visita na agenda já muda o calendário. visitas:[[gestor, data, status, razao, hora]]
create or replace function public.bi_pessoas_ferias()
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare a record;
begin
  select * into a from private.bi_pessoas_acesso();
  if not a.ver then raise exception 'sem acesso'; end if;
  return json_build_object('editar', a.editar,
    'pessoas', coalesce((select json_agg(json_build_array(p.id, p.nome, p.cargo, p.loja, p.ativo, p.usuario) order by p.ativo desc, p.nome) from public.bi_pessoa p), '[]'::json),
    'ferias', coalesce((select json_agg(json_build_array(f.id, f.pessoa, f.ini, f.fim, f.tipo, f.obs) order by f.ini) from public.bi_ferias f), '[]'::json),
    'visitas', coalesce((select json_agg(json_build_array(v.gestor, v.data, v.status, v.razao, v.hora) order by v.data, v.hora)
                           from public.bi_visita v where v.status in ('agendada', 'realizada')), '[]'::json),
    'usuarios', case when a.editar then coalesce((select json_agg(json_build_array(u.id, coalesce(nullif(u.full_name, ''), u.email)) order by coalesce(nullif(u.full_name, ''), u.email))
                                                    from public.profiles u where u.active), '[]'::json) else '[]'::json end);
end $function$;
revoke all on function public.bi_pessoas_ferias() from public, anon;
grant execute on function public.bi_pessoas_ferias() to authenticated;
