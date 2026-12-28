-- Agenda de visitas: permissões por usuário, marcadas no cadastro de usuários (pedido do Leandro).
-- profiles.abas: 'visitas.incluir', 'visitas.alterar', 'visitas.excluir'. O perfil BI sempre pode tudo.
-- Ver a agenda continua valendo para quem tem a guia Clientes (abas nulo = guias padrão, que incluem Clientes).
-- Cada usuário enxerga só as visitas em seu nome: o gestor do cadastro Pessoas fica ligado a um usuário de login
-- (bi_pessoa.usuario, escolhido na guia Pessoas). BI e diretoria enxergam as visitas de todos os gestores.
alter table public.bi_pessoa add column if not exists usuario uuid references public.profiles(id) on delete set null;
create unique index if not exists bi_pessoa_usuario on public.bi_pessoa (usuario) where usuario is not null;

-- (nova função com outro nome; a antiga bi_visitas_acesso deixa de ser usada)
create or replace function private.bi_visitas_perm(out ver boolean, out tudo boolean, out gestor bigint, out incluir boolean, out alterar boolean, out excluir boolean)
 language sql stable security definer set search_path to ''
as $function$
  select coalesce(bool_or(pr.role = 'bi' or pr.abas is null or 'clientes' = any(pr.abas)), false),
         coalesce(bool_or(pr.role in ('bi', 'diretoria')), false),
         (select g.id from public.bi_pessoa g where g.usuario = auth.uid() limit 1),
         coalesce(bool_or(pr.role = 'bi' or 'visitas.incluir' = any(coalesce(pr.abas, '{}'))), false),
         coalesce(bool_or(pr.role = 'bi' or 'visitas.alterar' = any(coalesce(pr.abas, '{}'))), false),
         coalesce(bool_or(pr.role = 'bi' or 'visitas.excluir' = any(coalesce(pr.abas, '{}'))), false)
    from public.profiles pr where pr.id = auth.uid() and pr.active;
$function$;
revoke all on function private.bi_visitas_perm() from public, anon, authenticated;

-- {tudo, gestor, incluir, alterar, excluir, eu, ref, gestores:[[id, nome, cargo, loja, ativo]], ferias:[[gestor, ini, fim, tipo]],
--  visitas:[[id, gestor, data, hora, status, origem, cliente, codcli, cnpj, razao, cidade, objetivo, resultado,
--            realizada_em, criado_por_nome, meu, fat_antes, fat_depois, prox_compra, cad_desde, raiz_compra, ult_compra]]}
-- fat_* em reais (60 dias antes / 60 dias a partir da visita); prox_compra = primeira compra na data da visita ou depois.
create or replace function public.bi_visitas(p_ini date, p_fim date)
 returns json language plpgsql stable security definer set search_path to '' set work_mem to '32MB'
as $function$
declare a record; e record; ref date;
begin
  select * into a from private.bi_visitas_perm();
  if not a.ver then raise exception 'sem acesso à agenda de visitas'; end if;
  select * into e from private.bi_escopo();
  if not coalesce(e.ok, false) then raise exception 'sem acesso ao painel'; end if;
  if p_ini is null or p_fim is null or p_fim < p_ini or p_fim - p_ini > 400 then raise exception 'período inválido (até 13 meses)'; end if;
  select max(r.ref) into ref from public.bi_cliente_resumo r;
  return json_build_object('tudo', a.tudo, 'gestor', a.gestor, 'incluir', a.incluir, 'alterar', a.alterar, 'excluir', a.excluir, 'eu', auth.uid(), 'ref', ref,
    'gestores', coalesce((select json_agg(json_build_array(p.id, p.nome, p.cargo, p.loja, p.ativo) order by p.ativo desc, p.nome) from public.bi_pessoa p where a.tudo or p.id = a.gestor), '[]'::json),
    'ferias', coalesce((select json_agg(json_build_array(f.pessoa, f.ini, f.fim, f.tipo)) from public.bi_ferias f where f.fim >= p_ini - 30 and f.ini <= p_fim + 60 and (a.tudo or f.pessoa = a.gestor)), '[]'::json),
    'visitas', coalesce((
      select json_agg(json_build_array(v.id, v.gestor, v.data, to_char(v.hora, 'HH24:MI'), v.status, v.origem, v.cliente,
               coalesce(cl.codcli, cad.codcli), coalesce(v.cnpj, cdb.cnpj), coalesce(nullif(cl.razao, ''), v.razao), v.cidade, v.objetivo, v.resultado,
               v.realizada_em, (select coalesce(pr.full_name, pr.email) from public.profiles pr where pr.id = v.criado_por),
               v.criado_por = auth.uid(), m.antes, m.depois, m.prox, cad.desde, rz.ult, coalesce(rb.ult, rc.ult))
             order by v.data, v.hora nulls last, v.id)
        from public.bi_visita v
        left join public.bi_cliente cl on cl.id = v.cliente
        left join public.bi_cadastro cdb on cdb.codcli = cl.codcli
        left join public.bi_cliente_resumo rb on rb.cliente = v.cliente
        -- prospecção: CNPJ já cadastrado?
        left join lateral (select cd.codcli, cd.desde, c2.id cid from public.bi_cadastro cd left join public.bi_cliente c2 on c2.codcli = cd.codcli
                            where v.origem = 'prospeccao' and cd.cnpj = v.cnpj limit 1) cad on true
        left join public.bi_cliente_resumo rc on rc.cliente = cad.cid
        -- outra filial (mesma raiz) já compra?
        left join lateral (select max(r.ult) ult from public.bi_cadastro cd join public.bi_cliente c3 on c3.codcli = cd.codcli
                             join public.bi_cliente_resumo r on r.cliente = c3.id
                            where v.origem = 'prospeccao' and cd.cnpj is not null and left(cd.cnpj, 8) = left(v.cnpj, 8) and cd.cnpj <> v.cnpj) rz on true
        -- vendas em volta da visita (escopo de lojas/canais do usuário)
        left join lateral (select round(sum(x.fat) filter (where x.dia <  v.data) / 100.0, 2) antes,
                                  round(sum(x.fat) filter (where x.dia >= v.data) / 100.0, 2) depois,
                                  min(x.dia) filter (where x.dia >= v.data and x.fat > 0) prox
                             from public.bi_venda x
                            where x.cliente = coalesce(v.cliente, cad.cid) and x.dia between v.data - 60 and v.data + 59
                              and (e.todas or e.lojas is null or x.loja = any(e.lojas))
                              and (e.todas or e.canais is null or x.canal = any(e.canais))) m on true
       where v.data between p_ini and p_fim and (a.tudo or v.gestor = a.gestor)), '[]'::json));
end $function$;
revoke all on function public.bi_visitas(date, date) from public, anon;
grant execute on function public.bi_visitas(date, date) to authenticated;

-- p = {acao:'salvar', id?, gestor, data, hora, status, origem, cliente?, cnpj?, razao, cidade, objetivo, resultado}
--   | {acao:'excluir', id}
create or replace function public.bi_visita_gravar(p jsonb)
 returns bigint language plpgsql volatile security definer set search_path to ''
as $function$
declare a record; ac text := p->>'acao'; nid bigint; cn text; org text := p->>'origem'; st text := coalesce(p->>'status', 'agendada');
  cid int; rz text;
begin
  select * into a from private.bi_visitas_perm();
  if not a.ver then raise exception 'sem acesso à agenda de visitas'; end if;
  if not a.tudo and a.gestor is null then raise exception 'seu usuário não está ligado a um gestor (guia Pessoas)'; end if;
  if p->>'id' is not null and not exists (select 1 from public.bi_visita v where v.id = (p->>'id')::bigint and (a.tudo or v.gestor = a.gestor)) then raise exception 'visita não encontrada'; end if;
  if ac = 'salvar' and not a.tudo and (p->>'gestor')::bigint is distinct from a.gestor then raise exception 'você só pode agendar visitas em seu nome'; end if;
  if ac = 'excluir' and not a.excluir then raise exception 'seu usuário não tem permissão para excluir visitas'; end if;
  if ac = 'salvar' and p->>'id' is null and not a.incluir then raise exception 'seu usuário não tem permissão para incluir visitas'; end if;
  if ac = 'salvar' and p->>'id' is not null and not a.alterar then raise exception 'seu usuário não tem permissão para alterar visitas'; end if;
  if ac = 'excluir' then
    delete from public.bi_visita where id = (p->>'id')::bigint returning id into nid;
    return nid;
  end if;
  if ac is distinct from 'salvar' then raise exception 'ação inválida'; end if;
  if not exists (select 1 from public.bi_pessoa g where g.id = (p->>'gestor')::bigint) then raise exception 'escolha o gestor'; end if;
  if (p->>'data') is null then raise exception 'informe a data'; end if;
  if org not in ('base', 'prospeccao') then raise exception 'origem inválida'; end if;
  if st not in ('agendada', 'realizada', 'cancelada') then raise exception 'situação inválida'; end if;
  if st = 'realizada' and (p->>'data')::date > current_date then raise exception 'visita futura não pode estar realizada'; end if;
  cn := nullif(regexp_replace(coalesce(p->>'cnpj', ''), '\D', '', 'g'), '');
  rz := nullif(btrim(coalesce(p->>'razao', '')), '');
  if org = 'base' then
    cid := (p->>'cliente')::int;
    select coalesce(nullif(c.razao, ''), rz) into rz from public.bi_cliente c where c.id = cid;
    if not found then raise exception 'escolha um cliente da base'; end if;
    cn := null;
  else
    cid := null;
    if cn is null or length(cn) <> 14 then raise exception 'informe o CNPJ com 14 dígitos'; end if;
    if rz is null then raise exception 'informe a razão social'; end if;
  end if;
  if length(coalesce(p->>'objetivo', '')) > 500 or length(coalesce(p->>'resultado', '')) > 1000 then raise exception 'texto grande demais'; end if;
  if p->>'id' is null then
    insert into public.bi_visita (gestor, data, hora, status, origem, cliente, cnpj, razao, cidade, objetivo, resultado, realizada_em)
    values ((p->>'gestor')::bigint, (p->>'data')::date, nullif(p->>'hora', '')::time, st, org, cid, cn, left(rz, 150),
            left(nullif(btrim(p->>'cidade'), ''), 80), nullif(btrim(p->>'objetivo'), ''), nullif(btrim(p->>'resultado'), ''),
            case when st = 'realizada' then now() end)
    returning id into nid;
  else
    update public.bi_visita set gestor = (p->>'gestor')::bigint, data = (p->>'data')::date, hora = nullif(p->>'hora', '')::time,
           status = st, origem = org, cliente = cid, cnpj = cn, razao = left(rz, 150), cidade = left(nullif(btrim(p->>'cidade'), ''), 80),
           objetivo = nullif(btrim(p->>'objetivo'), ''), resultado = nullif(btrim(p->>'resultado'), ''),
           realizada_em = case when st = 'realizada' then coalesce(realizada_em, now()) end,
           atualizado_por = auth.uid(), atualizado_em = now()
     where id = (p->>'id')::bigint returning id into nid;
  end if;
  return nid;
end $function$;
revoke all on function public.bi_visita_gravar(jsonb) from public, anon;
grant execute on function public.bi_visita_gravar(jsonb) to authenticated;

-- Pessoas: devolve o usuário ligado a cada gestor e, para quem edita, a lista de usuários ativos para escolher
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
    'usuarios', case when a.editar then coalesce((select json_agg(json_build_array(u.id, coalesce(nullif(u.full_name, ''), u.email)) order by coalesce(nullif(u.full_name, ''), u.email))
                                                    from public.profiles u where u.active), '[]'::json) else '[]'::json end);
end $function$;
revoke all on function public.bi_pessoas_ferias() from public, anon;
grant execute on function public.bi_pessoas_ferias() to authenticated;

create or replace function public.bi_pessoas_ferias_gravar(p jsonb)
 returns bigint language plpgsql security definer set search_path to ''
as $function$
declare a record; ac text := p->>'acao'; nid bigint; u uuid := nullif(p->>'usuario', '')::uuid;
begin
  select * into a from private.bi_pessoas_acesso();
  if not a.editar then raise exception 'só BI e diretoria alteram a escala'; end if;
  if ac = 'pessoa' then
    if coalesce(trim(p->>'nome'), '') = '' then raise exception 'informe o nome'; end if;
    if u is not null and exists (select 1 from public.bi_pessoa g where g.usuario = u and g.id is distinct from (p->>'id')::bigint) then
      raise exception 'este usuário já está ligado a outro gestor';
    end if;
    if p->>'id' is null then
      if (select count(*) from public.bi_pessoa where ativo) >= 20 then raise exception 'limite de 20 pessoas'; end if;
      insert into public.bi_pessoa (nome, cargo, loja, usuario) values (trim(p->>'nome'), nullif(trim(p->>'cargo'), ''), nullif(trim(p->>'loja'), ''), u) returning id into nid;
    else
      update public.bi_pessoa set nome = trim(p->>'nome'), cargo = nullif(trim(p->>'cargo'), ''), loja = nullif(trim(p->>'loja'), ''),
             ativo = coalesce((p->>'ativo')::boolean, ativo), usuario = case when p ? 'usuario' then u else usuario end
       where id = (p->>'id')::bigint returning id into nid;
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
