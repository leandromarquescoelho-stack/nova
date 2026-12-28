-- Agenda de visitas: grava o top 10 de marcas, categorias e produtos do cliente no cadastro da visita (pedido do Leandro),
-- com a mesma regra da média: 6 meses fechados, CNPJ agrupado (matriz + filiais), lojas/canais de quem cadastrou.
-- base_top = {"marca":[[id, nome, R$, peças], ...], "categoria":[...], "produto":[...]} (até 10 de cada, por R$).
-- bi_visita_top_comp(id) compara esse top 10 com as compras depois da visita (média por mês) e lista o que entrou.
alter table public.bi_visita add column if not exists base_top jsonb;

-- top 10 por R$ de marca, categoria e produto de um grupo de clientes num período (escopo de lojas/canais; nulo = todas)
create or replace function private.bi_visita_top(p_ids int[], p_ini date, p_fim date, p_lojas smallint[], p_canais smallint[])
 returns jsonb language sql stable security definer set search_path to ''
as $$
  with v as (
    select x.marca, x.categoria, x.produto, sum(x.fat) fat, sum(x.qtd) qtd
      from public.bi_venda x
     where x.cliente = any(coalesce(p_ids, '{}')) and x.dia between p_ini and p_fim
       and (p_lojas is null or x.loja = any(p_lojas)) and (p_canais is null or x.canal = any(p_canais))
     group by 1, 2, 3)
  select jsonb_build_object(
    'marca', coalesce((select jsonb_agg(jsonb_build_array(t.k, coalesce(d.valor, '?'), round(t.fat / 100.0, 2), t.qtd) order by t.fat desc)
                         from (select marca k, sum(fat) fat, sum(qtd) qtd from v group by 1 having sum(fat) > 0 order by 2 desc limit 10) t
                         left join public.bi_dim d on d.tipo = 'marca' and d.id = t.k), '[]'::jsonb),
    'categoria', coalesce((select jsonb_agg(jsonb_build_array(t.k, coalesce(d.valor, '?'), round(t.fat / 100.0, 2), t.qtd) order by t.fat desc)
                         from (select categoria k, sum(fat) fat, sum(qtd) qtd from v group by 1 having sum(fat) > 0 order by 2 desc limit 10) t
                         left join public.bi_dim d on d.tipo = 'categoria' and d.id = t.k), '[]'::jsonb),
    'produto', coalesce((select jsonb_agg(jsonb_build_array(t.k, coalesce(p.pn || coalesce(' - ' || nullif(p.nome, ''), ''), '?'), round(t.fat / 100.0, 2), t.qtd) order by t.fat desc)
                         from (select produto k, sum(fat) fat, sum(qtd) qtd from v group by 1 having sum(fat) > 0 order by 2 desc limit 10) t
                         left join public.bi_produto p on p.id = t.k), '[]'::jsonb))
$$;
revoke all on function private.bi_visita_top(int[], date, date, smallint[], smallint[]) from public, anon, authenticated;

-- comparação do top 10 gravado com as compras depois da visita (até 6 meses ou até a última carga), em média por mês.
-- Quem vê com outro escopo de lojas/canais que o da base gravada: o top 10 é recalculado no escopo dele, nos mesmos meses.
-- {ok, gravada, ini, fim, dias, marca|categoria|produto: [[nome, R$/mês antes, peças/mês antes, R$/mês depois, peças/mês depois]],
--  novos: {marca|categoria|produto: [[nome, R$/mês depois, peças/mês depois]]} (até 5 que não estavam no top 10)}
create or replace function public.bi_visita_top_comp(p_id bigint)
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare a record; e record; sc record; v public.bi_visita; gr record; vref date; usa boolean; lj smallint[]; cn smallint[];
  tb jsonb; dfim date; dias int; md numeric; res jsonb := '{}'::jsonb; nov jsonb := '{}'::jsonb; k text; nm text; jn text; lst jsonb; nv jsonb;
begin
  select * into a from private.bi_visitas_perm();
  if not a.ver then raise exception 'sem acesso à agenda de visitas'; end if;
  select * into v from public.bi_visita x where x.id = p_id and (a.tudo or x.gestor = a.gestor);
  if not found then raise exception 'visita não encontrada'; end if;
  if v.base_ini is null then return json_build_object('ok', false); end if;
  select * into e from private.bi_escopo();
  select * into sc from private.bi_visita_escopo();
  usa := e.todas or (v.base_lojas is not distinct from sc.lojas and v.base_canais is not distinct from sc.canais);
  lj := case when usa then v.base_lojas else sc.lojas end; cn := case when usa then v.base_canais else sc.canais end;
  select * into gr from private.bi_visita_grupo(v.cliente, v.cnpj);
  tb := case when usa and v.base_top is not null then v.base_top else private.bi_visita_top(gr.ids, v.base_ini, v.base_fim, lj, cn) end;
  select max(r.ref) into vref from public.bi_cliente_resumo r;
  dfim := least(coalesce(vref, current_date), v.data + 181); dias := greatest(0, dfim - v.data + 1); md := nullif(dias / 30.4375, 0);
  foreach k in array array['marca', 'categoria', 'produto'] loop
    if k = 'produto' then nm := 'coalesce(p.pn || coalesce('' - '' || nullif(p.nome, ''''), ''''), ''?'')'; jn := 'left join public.bi_produto p on p.id = d.k';
    else nm := 'coalesce(dm.valor, ''?'')'; jn := format('left join public.bi_dim dm on dm.tipo = %L and dm.id = d.k', k); end if;
    -- top 10 da base x depois
    execute format($q$
      with d as (select x.%1$I k, sum(x.fat) fat, sum(x.qtd) qtd from public.bi_venda x
                  where $3 is not null and x.cliente = any($4) and x.dia between $5 and $6
                    and ($7::smallint[] is null or x.loja = any($7)) and ($8::smallint[] is null or x.canal = any($8)) group by 1)
      select coalesce(jsonb_agg(jsonb_build_array(t->>1, round((t->>2)::numeric / 6, 2), round((t->>3)::numeric / 6, 1),
                      round(coalesce(d.fat, 0) / 100.0 / $3, 2), round(coalesce(d.qtd, 0) / $3, 1)) order by o), '[]'::jsonb)
        from jsonb_array_elements($1 -> %1$L) with ordinality s(t, o) left join d on d.k = (t->>0)::int $q$, k)
      into lst using tb, null, md, gr.ids, v.data, dfim, lj, cn;
    -- o que entrou: maiores compras depois da visita que não estavam no top 10
    execute format($q$
      with d as (select x.%1$I k, sum(x.fat) fat, sum(x.qtd) qtd from public.bi_venda x
                  where $3 is not null and x.cliente = any($4) and x.dia between $5 and $6
                    and ($7::smallint[] is null or x.loja = any($7)) and ($8::smallint[] is null or x.canal = any($8))
                    and not (x.%1$I = any(array(select (t->>0)::int from jsonb_array_elements($1 -> %1$L) t)))
                  group by 1 having sum(x.fat) > 0 order by 2 desc limit 5)
      select coalesce(jsonb_agg(jsonb_build_array(%2$s, round(d.fat / 100.0 / $3, 2), round(d.qtd / $3, 1)) order by d.fat desc), '[]'::jsonb)
        from d %3$s $q$, k, nm, jn)
      into nv using tb, null, md, gr.ids, v.data, dfim, lj, cn;
    res := res || jsonb_build_object(k, lst); nov := nov || jsonb_build_object(k, nv);
  end loop;
  return json_build_object('ok', true, 'gravada', usa and v.base_top is not null, 'ini', v.base_ini, 'fim', v.base_fim, 'dias', dias,
    'marca', res->'marca', 'categoria', res->'categoria', 'produto', res->'produto', 'novos', nov);
end $function$;
revoke all on function public.bi_visita_top_comp(bigint) from public, anon;
grant execute on function public.bi_visita_top_comp(bigint) to authenticated;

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
  select * into b from private.bi_visita_media_m(gr.ids, coalesce(vref, current_date - 1), sc.lojas, sc.canais);
  return json_build_object('cid', coalesce(p_cliente, private.bi_visita_cid(null, cn)), 'n', gr.n, 'raiz', gr.raiz, 'fat', b.fat, 'qtd', b.qtd, 'ini', b.ini, 'fim', b.fim,
    'top', private.bi_visita_top(gr.ids, b.ini, b.fim, sc.lojas, sc.canais));
end $function$;
revoke all on function public.bi_visita_media(int, text) from public, anon;
grant execute on function public.bi_visita_media(int, text) to authenticated;

-- visitas já cadastradas: top 10 nos mesmos meses e escopo da base gravada
update public.bi_visita v set base_top = private.bi_visita_top(g.ids, v.base_ini, v.base_fim, v.base_lojas, v.base_canais)
  from public.bi_visita v2 cross join lateral private.bi_visita_grupo(v2.cliente, v2.cnpj) g
 where v.id = v2.id and v.base_ini is not null and g.n > 0;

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
  -- média e top 10 do grupo nos 6 meses fechados até a última carga, gravados como base do acompanhamento
  select max(r.ref) into vref from public.bi_cliente_resumo r;
  bcid := private.bi_visita_cid(cid, cn);
  select * into gr from private.bi_visita_grupo(cid, cn);
  select * into sc from private.bi_visita_escopo();
  select * into b from private.bi_visita_media_m(gr.ids, coalesce(vref, current_date - 1), sc.lojas, sc.canais);
  if length(coalesce(p->>'objetivo', '')) > 500 or length(coalesce(p->>'resultado', '')) > 1000 then raise exception 'texto grande demais'; end if;
  if p->>'id' is null then
    insert into public.bi_visita (gestor, data, hora, status, origem, cliente, cnpj, razao, cidade, objetivo, resultado, realizada_em,
                                  base_cliente, base_fat, base_qtd, base_ini, base_fim, base_lojas, base_canais, base_raiz, base_n, base_top)
    values ((p->>'gestor')::bigint, (p->>'data')::date, nullif(p->>'hora', '')::time, st, org, cid, cn, left(rz, 150),
            left(nullif(btrim(p->>'cidade'), ''), 80), nullif(btrim(p->>'objetivo'), ''), nullif(btrim(p->>'resultado'), ''),
            case when st = 'realizada' then now() end,
            bcid, case when gr.n > 0 then b.fat end, case when gr.n > 0 then b.qtd end,
            case when gr.n > 0 then b.ini end, case when gr.n > 0 then b.fim end, sc.lojas, sc.canais, gr.raiz, gr.n,
            case when gr.n > 0 then private.bi_visita_top(gr.ids, b.ini, b.fim, sc.lojas, sc.canais) end)
    returning id into nid;
  else
    update public.bi_visita set gestor = (p->>'gestor')::bigint, data = (p->>'data')::date, hora = nullif(p->>'hora', '')::time,
           status = st, origem = org, cliente = cid, cnpj = cn, razao = left(rz, 150), cidade = left(nullif(btrim(p->>'cidade'), ''), 80),
           objetivo = nullif(btrim(p->>'objetivo'), ''), resultado = nullif(btrim(p->>'resultado'), ''),
           realizada_em = case when st = 'realizada' then coalesce(realizada_em, now()) end,
           atualizado_por = auth.uid(), atualizado_em = now(),
           -- a base só é refeita se o cliente/CNPJ da visita mudar ou se ainda não houver base gravada
           base_cliente = case when rf.refaz then bcid else base_cliente end,
           base_fat = case when rf.refaz then case when gr.n > 0 then b.fat end else base_fat end,
           base_qtd = case when rf.refaz then case when gr.n > 0 then b.qtd end else base_qtd end,
           base_fim = case when rf.refaz then case when gr.n > 0 then b.fim end else base_fim end,
           base_lojas = case when rf.refaz then sc.lojas else base_lojas end,
           base_canais = case when rf.refaz then sc.canais else base_canais end,
           base_raiz = case when rf.refaz then gr.raiz else base_raiz end,
           base_n = case when rf.refaz then gr.n else base_n end,
           base_top = case when rf.refaz then case when gr.n > 0 then private.bi_visita_top(gr.ids, b.ini, b.fim, sc.lojas, sc.canais) end else base_top end,
           base_ini = case when rf.refaz then case when gr.n > 0 then b.ini end else base_ini end
      from (select v0.base_ini is null or v0.cliente is distinct from cid or v0.cnpj is distinct from cn refaz from public.bi_visita v0 where v0.id = (p->>'id')::bigint) rf
     where public.bi_visita.id = (p->>'id')::bigint returning public.bi_visita.id into nid;
  end if;
  return nid;
end $function$;
revoke all on function public.bi_visita_gravar(jsonb) from public, anon;
grant execute on function public.bi_visita_gravar(jsonb) to authenticated;

