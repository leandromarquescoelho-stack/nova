-- Configurações > Tempos de atualização: Dashboard também a cada 30 e 45 minutos (resto igual).

create or replace function public.bi_config_atualizacao_gravar(p jsonb)
 returns void language plpgsql security definer set search_path to ''
as $function$
declare g int := (p->>'geral')::int; d int := (p->>'dashboard')::int;
  si int := coalesce((p->'semana'->>'ini')::int, 7); sf int := coalesce((p->'semana'->>'fim')::int, 20);
  bi int := (p->'sabado'->>'ini')::int;             bf int := (p->'sabado'->>'fim')::int;
  sab jsonb;
begin
  if not exists (select 1 from public.profiles pr where pr.id = auth.uid() and pr.active and pr.role = 'bi') then
    raise exception 'só o perfil BI altera os tempos de atualização';
  end if;
  if g is null or g not in (5, 10, 15, 20, 30, 60, 120, 180, 240, 300) then raise exception 'tempo geral inválido'; end if;
  if d is null or d not in (1, 2, 3, 5, 10, 30, 45, 60, 120, 180, 240, 300) then raise exception 'tempo do dashboard inválido'; end if;
  if si < 0 or sf > 20 or si >= sf then raise exception 'horário de segunda a sexta inválido'; end if;
  if p ? 'sabado' and jsonb_typeof(p->'sabado') = 'null' then sab := 'null'::jsonb;
  elsif bi is null and bf is null then bi := 9; bf := 12; sab := jsonb_build_object('ini', bi, 'fim', bf);
  elsif bi is null or bf is null or bi < 0 or bf > 20 or bi >= bf then raise exception 'horário de sábado inválido';
  else sab := jsonb_build_object('ini', bi, 'fim', bf); end if;
  insert into public.bi_config (chave, valor)
    values ('atualizacao', jsonb_build_object('geral', g, 'dashboard', d, 'semana', jsonb_build_object('ini', si, 'fim', sf),
                                              'sabado', sab, 'por', auth.uid(), 'em', now()))
    on conflict (chave) do update set valor = excluded.valor;
  perform private.agendar_disparo_carga((select valor from public.bi_config where chave = 'atualizacao'));
end $function$;
revoke all on function public.bi_config_atualizacao_gravar(jsonb) from public, anon;
grant execute on function public.bi_config_atualizacao_gravar(jsonb) to authenticated;
