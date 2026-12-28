-- Clientes › Agenda de visitas: os gestores agendam e registram visitas a clientes da base e a prospecções (por CNPJ).
-- Gestores = cadastro de gestores da guia Pessoas (bi_pessoa), o mesmo da escala de férias.
-- Quem usa: perfil BI ou quem tem a guia Clientes no cadastro. Todos que usam veem todas as visitas.
-- Quem altera: BI e diretoria alteram e excluem qualquer visita; os demais, só as que eles mesmos criaram.
-- Monitoramento (calculado na leitura, nada é gravado nas tabelas de dados):
--   base: faturamento nos 60 dias antes e depois da visita e a primeira compra depois dela (dentro das lojas/canais do usuário);
--   prospecção: se o CNPJ entrou no cadastro, desde quando, e a primeira compra depois da visita (virou cliente);
--               e se a raiz do CNPJ (8 primeiros dígitos) já compra por outra filial.
create table if not exists public.bi_visita (
  id bigint generated always as identity primary key,
  gestor bigint not null references public.bi_pessoa(id),
  data date not null,
  hora time,
  status text not null default 'agendada' check (status in ('agendada', 'realizada', 'cancelada')),
  origem text not null check (origem in ('base', 'prospeccao')),
  cliente int,                      -- bi_cliente.id (clientes da base)
  cnpj char(14),                    -- obrigatório na prospecção; na base vem do cadastro quando houver
  razao text not null,
  cidade text,
  objetivo text,
  resultado text,
  realizada_em timestamptz,
  criado_por uuid default auth.uid(),
  criado_em timestamptz not null default now(),
  atualizado_por uuid,
  atualizado_em timestamptz not null default now(),
  check ((origem = 'base' and cliente is not null) or (origem = 'prospeccao' and cnpj ~ '^[0-9]{14}$'))
);
create index if not exists bi_visita_data on public.bi_visita (data);
create index if not exists bi_visita_gestor on public.bi_visita (gestor, data);
create index if not exists bi_visita_cnpj on public.bi_visita (cnpj) where cnpj is not null;
create index if not exists bi_visita_cliente on public.bi_visita (cliente) where cliente is not null;
alter table public.bi_visita enable row level security;
revoke all on public.bi_visita from anon, authenticated;   -- sem acesso direto: só pelas funções abaixo

create or replace function private.bi_visitas_acesso(out ver boolean, out tudo boolean)
 language sql stable security definer set search_path to ''
as $function$
  select coalesce(bool_or(pr.role = 'bi' or 'clientes' = any(coalesce(pr.abas, '{}'))), false),
         coalesce(bool_or(pr.role in ('bi', 'diretoria')), false)
    from public.profiles pr where pr.id = auth.uid() and pr.active;
$function$;
revoke all on function private.bi_visitas_acesso() from public, anon, authenticated;

-- {tudo, eu, hoje, gestores:[[id, nome, cargo, loja, ativo]], ferias:[[gestor, ini, fim, tipo]],
--  visitas:[[id, gestor, data, hora, status, origem, cliente, codcli, cnpj, razao, cidade, objetivo, resultado,
--            realizada_em, criado_por_nome, meu, fat_antes, fat_depois, prox_compra, cad_desde, raiz_compra, ult_compra]]}
-- fat_* em reais (60 dias antes / 60 dias a partir da visita); prox_compra = primeira compra na data da visita ou depois.
create or replace function public.bi_visitas(p_ini date, p_fim date)
 returns json language plpgsql stable security definer set search_path to '' set work_mem to '32MB'
as $function$
declare a record; e record; ref date;
begin
  select * into a from private.bi_visitas_acesso();
  if not a.ver then raise exception 'sem acesso à agenda de visitas'; end if;
  select * into e from private.bi_escopo();
  if not coalesce(e.ok, false) then raise exception 'sem acesso ao painel'; end if;
  if p_ini is null or p_fim is null or p_fim < p_ini or p_fim - p_ini > 400 then raise exception 'período inválido (até 13 meses)'; end if;
  select max(r.ref) into ref from public.bi_cliente_resumo r;
  return json_build_object('tudo', a.tudo, 'eu', auth.uid(), 'ref', ref,
    'gestores', coalesce((select json_agg(json_build_array(p.id, p.nome, p.cargo, p.loja, p.ativo) order by p.ativo desc, p.nome) from public.bi_pessoa p), '[]'::json),
    'ferias', coalesce((select json_agg(json_build_array(f.pessoa, f.ini, f.fim, f.tipo)) from public.bi_ferias f where f.fim >= p_ini - 30 and f.ini <= p_fim + 60), '[]'::json),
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
       where v.data between p_ini and p_fim), '[]'::json));
end $function$;
revoke all on function public.bi_visitas(date, date) from public, anon;
grant execute on function public.bi_visitas(date, date) to authenticated;

-- p = {acao:'salvar', id?, gestor, data, hora, status, origem, cliente?, cnpj?, razao, cidade, objetivo, resultado}
--   | {acao:'excluir', id}
create or replace function public.bi_visita_gravar(p jsonb)
 returns bigint language plpgsql volatile security definer set search_path to ''
as $function$
declare a record; ac text := p->>'acao'; nid bigint; dono uuid; cn text; org text := p->>'origem'; st text := coalesce(p->>'status', 'agendada');
  cid int; rz text;
begin
  select * into a from private.bi_visitas_acesso();
  if not a.ver then raise exception 'sem acesso à agenda de visitas'; end if;
  if p->>'id' is not null then
    select v.criado_por into dono from public.bi_visita v where v.id = (p->>'id')::bigint;
    if not found then raise exception 'visita não encontrada'; end if;
    if not a.tudo and dono is distinct from auth.uid() then raise exception 'só quem criou a visita, BI ou diretoria podem alterá-la'; end if;
  end if;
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
