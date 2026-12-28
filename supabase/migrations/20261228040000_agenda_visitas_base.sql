-- Agenda de visitas: ao cadastrar a visita, grava a média do próprio cliente (pedido do Leandro).
-- Base = vendas do cliente nos 6 meses (182 dias) até a última carga, no momento do cadastro, em R$ e peças,
-- dentro das lojas/canais que quem cadastrou pode ver (o escopo fica gravado junto: base_lojas / base_canais; nulo = todas).
-- Na leitura, a base gravada só é usada por quem vê o mesmo escopo (ou o BI, que vê tudo); o "depois" usa o mesmo escopo da base.
-- Para quem tem outro escopo, a tela volta a usar os 6 meses antes da visita, dentro do escopo dele (ninguém vê vendas fora do seu escopo).
-- Fica gravada na visita (base_*) e é a base fixa do crescimento. Prospecção: base pelo CNPJ se ele já estiver no cadastro; senão, sem base.
-- O cadastro só refaz a base se o cliente/CNPJ da visita mudar. Visitas antigas recebem a base calculada até o dia anterior ao cadastro delas.
alter table public.bi_visita add column if not exists base_cliente int, add column if not exists base_fat numeric(14,2),
  add column if not exists base_qtd int, add column if not exists base_ini date, add column if not exists base_fim date,
  add column if not exists base_lojas smallint[], add column if not exists base_canais smallint[];

-- cliente (bi_cliente.id) da visita: o da base, ou o do cadastro com o CNPJ da prospecção
create or replace function private.bi_visita_cid(p_cliente int, p_cnpj text)
 returns int language sql stable security definer set search_path to ''
as $$ select coalesce(p_cliente, (select c.id from public.bi_cadastro cd join public.bi_cliente c on c.codcli = cd.codcli where cd.cnpj = p_cnpj limit 1)) $$;
revoke all on function private.bi_visita_cid(int, text) from public, anon, authenticated;

-- vendas do cliente nos 182 dias até p_fim (R$ e peças), só nas lojas/canais do escopo (nulo = todas)
create or replace function private.bi_visita_media(p_cid int, p_fim date, p_lojas smallint[], p_canais smallint[], out fat numeric, out qtd int, out ini date, out fim date)
 language sql stable security definer set search_path to ''
as $$ select round(coalesce(sum(x.fat), 0) / 100.0, 2), coalesce(sum(x.qtd), 0)::int, p_fim - 181, p_fim
        from public.bi_venda x where p_cid is not null and x.cliente = p_cid and x.dia between p_fim - 181 and p_fim
         and (p_lojas is null or x.loja = any(p_lojas)) and (p_canais is null or x.canal = any(p_canais)) $$;
revoke all on function private.bi_visita_media(int, date, smallint[], smallint[]) from public, anon, authenticated;

-- escopo de vendas de quem está logado: nulo = todas (BI sempre todas)
create or replace function private.bi_visita_escopo(out lojas smallint[], out canais smallint[])
 language plpgsql stable security definer set search_path to ''
as $$
declare e record;
begin
  select * into e from private.bi_escopo();
  if not coalesce(e.ok, false) then raise exception 'sem acesso ao painel'; end if;
  if e.todas then return; end if;
  lojas := e.lojas; canais := e.canais;
end $$;
revoke all on function private.bi_visita_escopo() from public, anon, authenticated;

-- para a tela de cadastro: média do cliente escolhido na busca (ou do CNPJ) -> {cid, fat, qtd, ini, fim}
create or replace function public.bi_visita_media(p_cliente int, p_cnpj text default null)
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare a record; cid int; vref date; b record; sc record;
begin
  select * into a from private.bi_visitas_perm();
  if not a.ver then raise exception 'sem acesso à agenda de visitas'; end if;
  cid := private.bi_visita_cid(p_cliente, nullif(regexp_replace(coalesce(p_cnpj, ''), '\D', '', 'g'), ''));
  if cid is null then return json_build_object('cid', null); end if;
  select max(r.ref) into vref from public.bi_cliente_resumo r;
  select * into sc from private.bi_visita_escopo();
  select * into b from private.bi_visita_media(cid, coalesce(vref, current_date - 1), sc.lojas, sc.canais);
  return json_build_object('cid', cid, 'fat', b.fat, 'qtd', b.qtd, 'ini', b.ini, 'fim', b.fim);
end $function$;
revoke all on function public.bi_visita_media(int, text) from public, anon;
grant execute on function public.bi_visita_media(int, text) to authenticated;

-- visitas já cadastradas: base até o dia anterior ao cadastro de cada uma
-- (escopo de quem criou cada visita: BI = todas; demais = lojas/canais do perfil, como em bi_escopo)
update public.bi_visita v set base_cliente = x.cid, base_fat = (x.m).fat, base_qtd = (x.m).qtd, base_ini = (x.m).ini, base_fim = (x.m).fim,
       base_lojas = x.lj, base_canais = x.cn
  from (select v2.id, c.cid, s.lj, s.cn,
               private.bi_visita_media(c.cid, least(v2.criado_em::date - 1, coalesce((select max(r.ref) from public.bi_cliente_resumo r), current_date - 1)), s.lj, s.cn) m
          from public.bi_visita v2
          cross join lateral (select private.bi_visita_cid(v2.cliente, v2.cnpj) cid) c
          left join public.profiles pf on pf.id = v2.criado_por
          cross join lateral (select
              case when pf.role = 'bi' then null
                   when coalesce(cardinality(pf.lojas), 0) > 0 then coalesce((select array_agg(d.id) from public.bi_dim d where d.tipo = 'loja' and d.valor = any(pf.lojas)), '{}')
                   when pf.role = 'gerencia' then coalesce((select array_agg(d.id) from public.bi_dim d where d.tipo = 'loja' and d.valor = pf.loja), '{}') end lj,
              case when pf.role = 'bi' then null
                   when coalesce(cardinality(pf.canais), 0) > 0 then coalesce((select array_agg(d.id) from public.bi_dim d where d.tipo = 'canal' and d.valor = any(pf.canais)), '{}') end cn) s
         where v2.base_ini is null and c.cid is not null) x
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
               case when g.usa then v.base_fat end, case when g.usa then v.base_qtd end, case when g.usa then v.base_ini end, case when g.usa then v.base_fim end)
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
        -- outra filial (mesma raiz) já compra?
        left join lateral (select max(r.ult) ult from public.bi_cadastro cd join public.bi_cliente c3 on c3.codcli = cd.codcli
                             join public.bi_cliente_resumo r on r.cliente = c3.id
                            where v.origem = 'prospeccao' and cd.cnpj is not null and left(cd.cnpj, 8) = left(v.cnpj, 8) and cd.cnpj <> v.cnpj) rz on true
        -- vendas em volta da visita (escopo da base gravada, ou o de quem vê)
        left join lateral (select round(sum(x.fat) filter (where x.dia <  v.data) / 100.0, 2) antes,
                                  round(sum(x.fat) filter (where x.dia >= v.data) / 100.0, 2) depois,
                                  min(x.dia) filter (where x.dia >= v.data and x.fat > 0) prox,
                                  sum(x.qtd) filter (where x.dia <  v.data) qantes,
                                  sum(x.qtd) filter (where x.dia >= v.data) qdepois
                             from public.bi_venda x
                            where x.cliente = coalesce(v.cliente, cad.cid) and x.dia between v.data - 182 and v.data + 181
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
  cid int; rz text; vref date; bcid int; b record; sc record;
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
  select * into sc from private.bi_visita_escopo();
  select * into b from private.bi_visita_media(bcid, coalesce(vref, current_date - 1), sc.lojas, sc.canais);
  if length(coalesce(p->>'objetivo', '')) > 500 or length(coalesce(p->>'resultado', '')) > 1000 then raise exception 'texto grande demais'; end if;
  if p->>'id' is null then
    insert into public.bi_visita (gestor, data, hora, status, origem, cliente, cnpj, razao, cidade, objetivo, resultado, realizada_em,
                                  base_cliente, base_fat, base_qtd, base_ini, base_fim, base_lojas, base_canais)
    values ((p->>'gestor')::bigint, (p->>'data')::date, nullif(p->>'hora', '')::time, st, org, cid, cn, left(rz, 150),
            left(nullif(btrim(p->>'cidade'), ''), 80), nullif(btrim(p->>'objetivo'), ''), nullif(btrim(p->>'resultado'), ''),
            case when st = 'realizada' then now() end,
            bcid, case when bcid is not null then b.fat end, case when bcid is not null then b.qtd end,
            case when bcid is not null then b.ini end, case when bcid is not null then b.fim end, sc.lojas, sc.canais)
    returning id into nid;
  else
    update public.bi_visita set gestor = (p->>'gestor')::bigint, data = (p->>'data')::date, hora = nullif(p->>'hora', '')::time,
           status = st, origem = org, cliente = cid, cnpj = cn, razao = left(rz, 150), cidade = left(nullif(btrim(p->>'cidade'), ''), 80),
           objetivo = nullif(btrim(p->>'objetivo'), ''), resultado = nullif(btrim(p->>'resultado'), ''),
           realizada_em = case when st = 'realizada' then coalesce(realizada_em, now()) end,
           atualizado_por = auth.uid(), atualizado_em = now(),
           -- a base só é refeita se o cliente/CNPJ mudar ou se ainda não houver base gravada
           base_cliente = case when base_ini is null or base_cliente is distinct from bcid then bcid else base_cliente end,
           base_fat = case when base_ini is null or base_cliente is distinct from bcid then case when bcid is not null then b.fat end else base_fat end,
           base_qtd = case when base_ini is null or base_cliente is distinct from bcid then case when bcid is not null then b.qtd end else base_qtd end,
           base_fim = case when base_ini is null or base_cliente is distinct from bcid then case when bcid is not null then b.fim end else base_fim end,
           base_lojas = case when base_ini is null or base_cliente is distinct from bcid then sc.lojas else base_lojas end,
           base_canais = case when base_ini is null or base_cliente is distinct from bcid then sc.canais else base_canais end,
           base_ini = case when base_ini is null or base_cliente is distinct from bcid then case when bcid is not null then b.ini end else base_ini end
     where id = (p->>'id')::bigint returning id into nid;
  end if;
  return nid;
end $function$;
revoke all on function public.bi_visita_gravar(jsonb) from public, anon;
grant execute on function public.bi_visita_gravar(jsonb) to authenticated;

-- Pessoas: devolve o usuário ligado a cada gestor e, para quem edita, a lista de usuários ativos para escolher
