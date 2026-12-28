-- Agenda de visitas: média de vendas por CNPJ agrupado (pedido do Leandro).
-- A base e o acompanhamento somam matriz e filiais: todos os clientes do cadastro com a mesma raiz de CNPJ (8 primeiros dígitos),
-- como o "Agrupar filiais" da tela Clientes. Cliente sem CNPJ de 14 dígitos (pessoa física) continua sozinho.
-- Prospecção: se outras filiais da mesma raiz já compram, elas formam a base do grupo.
-- As bases já gravadas são refeitas no novo critério, com a mesma data e o mesmo escopo de lojas/canais em que foram gravadas.
alter table public.bi_visita add column if not exists base_raiz char(8), add column if not exists base_n int;

-- clientes do grupo: {ids, raiz, n}. Base: o cliente e as filiais da mesma raiz; prospecção: os clientes da raiz do CNPJ informado
create or replace function private.bi_visita_grupo(p_cliente int, p_cnpj text, out ids int[], out raiz char(8), out n int)
 language plpgsql stable security definer set search_path to ''
as $$
declare cn text;
begin
  cn := coalesce((select cd.cnpj from public.bi_cliente c join public.bi_cadastro cd on cd.codcli = c.codcli where c.id = p_cliente), p_cnpj);
  if cn ~ '^[0-9]{14}$' then
    raiz := left(cn, 8);
    select array_agg(distinct c.id) into ids from public.bi_cadastro cd join public.bi_cliente c on c.codcli = cd.codcli
     where cd.cnpj is not null and left(cd.cnpj, 8) = raiz;
  end if;
  if p_cliente is not null and not (p_cliente = any(coalesce(ids, '{}'))) then ids := coalesce(ids, '{}') || p_cliente; end if;
  ids := coalesce(ids, '{}'); n := cardinality(ids);
end $$;
revoke all on function private.bi_visita_grupo(int, text) from public, anon, authenticated;

-- vendas de um grupo de clientes nos 182 dias até p_fim (R$ e peças), só nas lojas/canais do escopo (nulo = todas)
create or replace function private.bi_visita_media_g(p_ids int[], p_fim date, p_lojas smallint[], p_canais smallint[], out fat numeric, out qtd int, out ini date, out fim date)
 language sql stable security definer set search_path to ''
as $$ select round(coalesce(sum(x.fat), 0) / 100.0, 2), coalesce(sum(x.qtd), 0)::int, p_fim - 181, p_fim
        from public.bi_venda x where x.cliente = any(coalesce(p_ids, '{}')) and x.dia between p_fim - 181 and p_fim
         and (p_lojas is null or x.loja = any(p_lojas)) and (p_canais is null or x.canal = any(p_canais)) $$;
revoke all on function private.bi_visita_media_g(int[], date, smallint[], smallint[]) from public, anon, authenticated;

-- tela de cadastro: média do grupo do cliente escolhido (ou do CNPJ) -> {cid, n, raiz, fat, qtd, ini, fim}
create or replace function public.bi_visita_media(p_cliente int, p_cnpj text default null)
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare a record; vref date; b record; sc record; gr record; cn text;
begin
  select * into a from private.bi_visitas_perm();
  if not a.ver then raise exception 'sem acesso à agenda de visitas'; end if;
  cn := nullif(regexp_replace(coalesce(p_cnpj, ''), '\D', '', 'g'), '');
  select * into gr from private.bi_visita_grupo(p_cliente, cn);
  if gr.n = 0 then return json_build_object('cid', null, 'n', 0); end if;
  select max(r.ref) into vref from public.bi_cliente_resumo r;
  select * into sc from private.bi_visita_escopo();
  select * into b from private.bi_visita_media_g(gr.ids, coalesce(vref, current_date - 1), sc.lojas, sc.canais);
  return json_build_object('cid', coalesce(p_cliente, private.bi_visita_cid(null, cn)), 'n', gr.n, 'raiz', gr.raiz, 'fat', b.fat, 'qtd', b.qtd, 'ini', b.ini, 'fim', b.fim);
end $function$;
revoke all on function public.bi_visita_media(int, text) from public, anon;
grant execute on function public.bi_visita_media(int, text) to authenticated;

-- refaz as bases já gravadas pelo grupo (mesma data final e mesmo escopo); grava também as prospecções cuja raiz já compra
update public.bi_visita v set base_fat = (x.m).fat, base_qtd = (x.m).qtd, base_ini = (x.m).ini, base_fim = (x.m).fim, base_raiz = x.raiz, base_n = x.n
  from (select v2.id, g.raiz, g.n, private.bi_visita_media_g(g.ids, v2.base_fim, v2.base_lojas, v2.base_canais) m
          from public.bi_visita v2 cross join lateral private.bi_visita_grupo(v2.cliente, v2.cnpj) g
         where v2.base_ini is not null and g.n > 0) x
 where v.id = x.id;
update public.bi_visita v set base_fat = (x.m).fat, base_qtd = (x.m).qtd, base_ini = (x.m).ini, base_fim = (x.m).fim, base_raiz = x.raiz, base_n = x.n,
       base_lojas = x.lj, base_canais = x.cn
  from (select v2.id, g.raiz, g.n, s.lj, s.cn,
               private.bi_visita_media_g(g.ids, least(v2.criado_em::date - 1, coalesce((select max(r.ref) from public.bi_cliente_resumo r), current_date - 1)), s.lj, s.cn) m
          from public.bi_visita v2
          cross join lateral private.bi_visita_grupo(v2.cliente, v2.cnpj) g
          left join public.profiles pf on pf.id = v2.criado_por
          cross join lateral (select
              case when pf.role = 'bi' then null
                   when coalesce(cardinality(pf.lojas), 0) > 0 then coalesce((select array_agg(d.id) from public.bi_dim d where d.tipo = 'loja' and d.valor = any(pf.lojas)), '{}')
                   when pf.role = 'gerencia' then coalesce((select array_agg(d.id) from public.bi_dim d where d.tipo = 'loja' and d.valor = pf.loja), '{}') end lj,
              case when pf.role = 'bi' then null
                   when coalesce(cardinality(pf.canais), 0) > 0 then coalesce((select array_agg(d.id) from public.bi_dim d where d.tipo = 'canal' and d.valor = any(pf.canais)), '{}') end cn) s
         where v2.base_ini is null and g.n > 0) x
 where v.id = x.id;

create or replace function public.bi_visitas(p_ini date, p_fim date)
 returns json language plpgsql stable security definer set search_path to '' set work_mem to '32MB'
as $function$
declare a record; e record; vref date; sc record;
begin
  select * into a from private.bi_visitas_perm();
  if not a.ver then raise exception 'sem acesso à agenda de visitas'; end if;
  select * into sc from private.bi_visita_escopo();
  select * into e from private.bi_escopo();
  if not coalesce(e.ok, false) then raise exception 'sem acesso ao painel'; end if;
  if p_ini is null or p_fim is null or p_fim < p_ini or p_fim - p_ini > 400 then raise exception 'período inválido (até 13 meses)'; end if;
  select max(r.ref) into vref from public.bi_cliente_resumo r;
  return json_build_object('tudo', a.tudo, 'gestor', a.gestor, 'incluir', a.incluir, 'alterar', a.alterar, 'excluir', a.excluir, 'eu', auth.uid(), 'ref', vref,
    'gestores', coalesce((select json_agg(json_build_array(p.id, p.nome, p.cargo, p.loja, p.ativo) order by p.ativo desc, p.nome) from public.bi_pessoa p where a.tudo or p.id = a.gestor), '[]'::json),
    'ferias', coalesce((select json_agg(json_build_array(f.pessoa, f.ini, f.fim, f.tipo)) from public.bi_ferias f where f.fim >= p_ini - 30 and f.ini <= p_fim + 60 and (a.tudo or f.pessoa = a.gestor)), '[]'::json),
    'visitas', coalesce((
      select json_agg(json_build_array(v.id, v.gestor, v.data, to_char(v.hora, 'HH24:MI'), v.status, v.origem, v.cliente,
               coalesce(cl.codcli, cad.codcli), coalesce(v.cnpj, cdb.cnpj), coalesce(nullif(cl.razao, ''), v.razao), v.cidade, v.objetivo, v.resultado,
               v.realizada_em, (select coalesce(pr.full_name, pr.email) from public.profiles pr where pr.id = v.criado_por),
               v.criado_por = auth.uid(), m.antes, m.depois, m.prox, cad.desde, rz.ult, coalesce(rb.ult, rc.ult),
               m.qantes, m.qdepois, greatest(0, least(coalesce(vref, current_date), v.data + 181) - v.data + 1),
               case when g.usa then v.base_fat end, case when g.usa then v.base_qtd end, case when g.usa then v.base_ini end, case when g.usa then v.base_fim end,
               cardinality(gi.ids), gi.raiz)
             order by v.data, v.hora nulls last, v.id)
        from public.bi_visita v
        -- usa a base gravada? só se quem vê enxerga o mesmo escopo dela (ou é BI); aí o "depois" também usa esse escopo
        cross join lateral (select v.base_ini is not null and (e.todas or (v.base_lojas is not distinct from sc.lojas and v.base_canais is not distinct from sc.canais)) usa) g
        left join public.bi_cliente cl on cl.id = v.cliente
        left join public.bi_cadastro cdb on cdb.codcli = cl.codcli
        left join public.bi_cliente_resumo rb on rb.cliente = v.cliente
        -- prospecção: CNPJ já cadastrado?
        left join lateral (select cd.codcli, cd.desde, c2.id cid from public.bi_cadastro cd left join public.bi_cliente c2 on c2.codcli = cd.codcli
                            where v.origem = 'prospeccao' and cd.cnpj = v.cnpj limit 1) cad on true
        left join public.bi_cliente_resumo rc on rc.cliente = cad.cid
        -- grupo do CNPJ (matriz + filiais pela raiz): clientes somados no acompanhamento
        cross join lateral (select gg.ids, gg.raiz from private.bi_visita_grupo(v.cliente, v.cnpj) gg) gi
        -- outra filial (mesma raiz) já compra?
        left join lateral (select max(r.ult) ult from public.bi_cadastro cd join public.bi_cliente c3 on c3.codcli = cd.codcli
                             join public.bi_cliente_resumo r on r.cliente = c3.id
                            where v.origem = 'prospeccao' and cd.cnpj is not null and left(cd.cnpj, 8) = left(v.cnpj, 8) and cd.cnpj <> v.cnpj) rz on true
        -- vendas em volta da visita, do grupo inteiro (escopo da base gravada, ou o de quem vê)
        left join lateral (select round(sum(x.fat) filter (where x.dia <  v.data) / 100.0, 2) antes,
                                  round(sum(x.fat) filter (where x.dia >= v.data) / 100.0, 2) depois,
                                  min(x.dia) filter (where x.dia >= v.data and x.fat > 0) prox,
                                  sum(x.qtd) filter (where x.dia <  v.data) qantes,
                                  sum(x.qtd) filter (where x.dia >= v.data) qdepois
                             from public.bi_venda x
                            where x.cliente = any(gi.ids) and x.dia between v.data - 182 and v.data + 181
                              and (case when g.usa then v.base_lojas is null or x.loja = any(v.base_lojas) else sc.lojas is null or x.loja = any(sc.lojas) end)
                              and (case when g.usa then v.base_canais is null or x.canal = any(v.base_canais) else sc.canais is null or x.canal = any(sc.canais) end)) m on true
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
  cid int; rz text; vref date; bcid int; b record; sc record; gr record;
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
  -- média do cliente nos 6 meses até a última carga, gravada como base do acompanhamento
  select max(r.ref) into vref from public.bi_cliente_resumo r;
  bcid := private.bi_visita_cid(cid, cn);
  select * into gr from private.bi_visita_grupo(cid, cn);
  select * into sc from private.bi_visita_escopo();
  select * into b from private.bi_visita_media_g(gr.ids, coalesce(vref, current_date - 1), sc.lojas, sc.canais);
  if length(coalesce(p->>'objetivo', '')) > 500 or length(coalesce(p->>'resultado', '')) > 1000 then raise exception 'texto grande demais'; end if;
  if p->>'id' is null then
    insert into public.bi_visita (gestor, data, hora, status, origem, cliente, cnpj, razao, cidade, objetivo, resultado, realizada_em,
                                  base_cliente, base_fat, base_qtd, base_ini, base_fim, base_lojas, base_canais, base_raiz, base_n)
    values ((p->>'gestor')::bigint, (p->>'data')::date, nullif(p->>'hora', '')::time, st, org, cid, cn, left(rz, 150),
            left(nullif(btrim(p->>'cidade'), ''), 80), nullif(btrim(p->>'objetivo'), ''), nullif(btrim(p->>'resultado'), ''),
            case when st = 'realizada' then now() end,
            bcid, case when gr.n > 0 then b.fat end, case when gr.n > 0 then b.qtd end,
            case when gr.n > 0 then b.ini end, case when gr.n > 0 then b.fim end, sc.lojas, sc.canais, gr.raiz, gr.n)
    returning id into nid;
  else
    update public.bi_visita set gestor = (p->>'gestor')::bigint, data = (p->>'data')::date, hora = nullif(p->>'hora', '')::time,
           status = st, origem = org, cliente = cid, cnpj = cn, razao = left(rz, 150), cidade = left(nullif(btrim(p->>'cidade'), ''), 80),
           objetivo = nullif(btrim(p->>'objetivo'), ''), resultado = nullif(btrim(p->>'resultado'), ''),
           realizada_em = case when st = 'realizada' then coalesce(realizada_em, now()) end,
           atualizado_por = auth.uid(), atualizado_em = now(),
           -- a base só é refeita se o cliente/CNPJ mudar ou se ainda não houver base gravada
           -- a base só é refeita se o cliente/CNPJ da visita mudar ou se ainda não houver base gravada
           base_cliente = case when rf.refaz then bcid else base_cliente end,
           base_fat = case when rf.refaz then case when gr.n > 0 then b.fat end else base_fat end,
           base_qtd = case when rf.refaz then case when gr.n > 0 then b.qtd end else base_qtd end,
           base_fim = case when rf.refaz then case when gr.n > 0 then b.fim end else base_fim end,
           base_lojas = case when rf.refaz then sc.lojas else base_lojas end,
           base_canais = case when rf.refaz then sc.canais else base_canais end,
           base_raiz = case when rf.refaz then gr.raiz else base_raiz end,
           base_n = case when rf.refaz then gr.n else base_n end,
           base_ini = case when rf.refaz then case when gr.n > 0 then b.ini end else base_ini end
      from (select v0.base_ini is null or v0.cliente is distinct from cid or v0.cnpj is distinct from cn refaz from public.bi_visita v0 where v0.id = (p->>'id')::bigint) rf
     where public.bi_visita.id = (p->>'id')::bigint returning public.bi_visita.id into nid;
  end if;
  return nid;
end $function$;
revoke all on function public.bi_visita_gravar(jsonb) from public, anon;
grant execute on function public.bi_visita_gravar(jsonb) to authenticated;

-- Pessoas: devolve o usuário ligado a cada gestor e, para quem edita, a lista de usuários ativos para escolher
