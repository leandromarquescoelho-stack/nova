-- Agenda de visitas: crescimento de vendas do cliente (pedido do Leandro).
-- Troca a janela de 60 dias por 6 meses: média mensal dos 6 meses antes da visita x média mensal depois dela, em R$ e em peças.
-- {tudo, gestor, incluir, alterar, excluir, eu, ref, gestores:[[id, nome, cargo, loja, ativo]], ferias:[[gestor, ini, fim, tipo]],
--  visitas:[[id, gestor, data, hora, status, origem, cliente, codcli, cnpj, razao, cidade, objetivo, resultado,
--            realizada_em, criado_por_nome, meu, fat_antes, fat_depois, prox_compra, cad_desde, raiz_compra, ult_compra,
--            qtd_antes, qtd_depois, dias_depois]]}
-- Crescimento: fat/qtd dos 6 meses (182 dias) antes da visita x da data da visita até 6 meses depois (ou até a última carga);
-- dias_depois = dias de vendas já apurados depois da visita (a tela divide pelos meses de cada lado). fat_* em reais.
-- prox_compra = primeira compra na data da visita ou depois (até 6 meses).
create or replace function public.bi_visitas(p_ini date, p_fim date)
 returns json language plpgsql stable security definer set search_path to '' set work_mem to '32MB'
as $function$
declare a record; e record; vref date;
begin
  select * into a from private.bi_visitas_perm();
  if not a.ver then raise exception 'sem acesso à agenda de visitas'; end if;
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
               m.qantes, m.qdepois, greatest(0, least(coalesce(vref, current_date), v.data + 181) - v.data + 1))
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
                                  min(x.dia) filter (where x.dia >= v.data and x.fat > 0) prox,
                                  sum(x.qtd) filter (where x.dia <  v.data) qantes,
                                  sum(x.qtd) filter (where x.dia >= v.data) qdepois
                             from public.bi_venda x
                            where x.cliente = coalesce(v.cliente, cad.cid) and x.dia between v.data - 182 and v.data + 181
                              and (e.todas or e.lojas is null or x.loja = any(e.lojas))
                              and (e.todas or e.canais is null or x.canal = any(e.canais))) m on true
       where v.data between p_ini and p_fim and (a.tudo or v.gestor = a.gestor)), '[]'::json));
end $function$;
revoke all on function public.bi_visitas(date, date) from public, anon;
grant execute on function public.bi_visitas(date, date) to authenticated;

