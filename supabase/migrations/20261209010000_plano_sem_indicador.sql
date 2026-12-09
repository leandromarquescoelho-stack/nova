-- Planos de ação: pode salvar sem indicador quando há ações combinadas escritas (pedido do Leandro).
-- Igual a 20261203040000_plano_datas.sql, com uma linha 'acao' (sem meta) para o plano só de texto.

create or replace function public.bi_vend_plano_gravar(p jsonb)
 returns bigint language plpgsql security definer set search_path to ''
as $function$
declare a text := p->>'acao'; v text; it jsonb; d int; pid bigint; nid bigint; ate date; ini0 date; pz date; di date; df date;
begin
  if not exists (select 1 from public.profiles pr where pr.id = auth.uid() and pr.active and pr.role in ('bi', 'diretoria', 'gerencia')) then
    raise exception 'só BI, diretoria e gerência criam ou alteram planos';
  end if;
  if a = 'criar' then
    v := p->>'vendedor';
    if not private.bi_vend_visivel(v) then raise exception 'vendedor fora do seu acesso'; end if;
    if jsonb_array_length(coalesce(p->'itens', '[]'::jsonb)) = 0 and coalesce(btrim(p->>'obs'), '') = '' then
      raise exception 'marque um indicador ou escreva as ações combinadas';
    end if;
    di := coalesce((p->>'ini')::date, current_date);
    df := (p->>'fim')::date;
    if di < current_date - 31 then raise exception 'o início do plano não pode ser mais de 31 dias antes de hoje'; end if;
    if df is not null and (df < di + 7 or df > di + 365) then raise exception 'o fim do plano deve ficar entre 7 e 365 dias depois do início'; end if;
    perform pg_advisory_xact_lock(hashtext('bi_vend_plano:' || v));
    -- 1 plano em andamento por vendedor por período: o novo começa hoje, então não pode haver outro ativo com prazo a partir de hoje
    select max(pl.prazo) into ate from public.bi_vend_plano pl
     where pl.vendedor = v and pl.status = 'ativo' and pl.prazo >= current_date;
    if ate is not null then
      raise exception 'já existe um plano em andamento para % até %; finalize-o antes de criar outro', v, to_char(ate, 'DD/MM/YYYY');
    end if;
    for it in select * from jsonb_array_elements(p->'itens') loop
      d := (it->>'dias')::int;
      if it->>'metrica' not in ('fat_mes', 'margem', 'cli_mes', 'fat_nota', 'sku_mes', 'dias_venda') then raise exception 'indicador inválido'; end if;
      if df is null and (d is null or d < 7 or d > 365) then raise exception 'prazo deve ficar entre 7 e 365 dias'; end if;
      insert into public.bi_vend_plano (vendedor, metrica, base, pares, alvo, ini, prazo, base_ini, base_fim, f, obs, plano)
      values (v, it->>'metrica', (it->>'base')::numeric, (it->>'pares')::numeric, (it->>'alvo')::numeric, di, coalesce(df, di + d),
              (p->>'base_ini')::date, (p->>'base_fim')::date, coalesce(p->'f', '{}'::jsonb), nullif(left(p->>'obs', 1000), ''), pid)
      returning id into nid;
      if pid is null then pid := nid; update public.bi_vend_plano set plano = pid where id = nid; end if;
    end loop;
    -- plano só com ações combinadas (sem indicador): uma linha 'acao' guarda período e texto
    if pid is null then
      if df is null then raise exception 'informe o fim do plano'; end if;
      insert into public.bi_vend_plano (vendedor, metrica, base, pares, alvo, ini, prazo, base_ini, base_fim, f, obs)
      values (v, 'acao', null, null, 0, di, df, (p->>'base_ini')::date, (p->>'base_fim')::date, coalesce(p->'f', '{}'::jsonb), nullif(left(p->>'obs', 1000), ''))
      returning id into pid;
      update public.bi_vend_plano set plano = pid where id = pid;
    end if;
    return pid;
  elsif a in ('encerrar', 'excluir', 'reabrir') then
    pid := coalesce((p->>'plano')::bigint, (select coalesce(pl.plano, pl.id) from public.bi_vend_plano pl where pl.id = (p->>'id')::bigint));
    select pl.vendedor, max(pl.prazo) into v, ate from public.bi_vend_plano pl
     where coalesce(pl.plano, pl.id) = pid and pl.status <> 'excluido' group by pl.vendedor;
    if v is null or not private.bi_vend_visivel(v) then raise exception 'plano não encontrado'; end if;
    if a = 'reabrir' then
      if ate < current_date then raise exception 'o prazo deste plano já passou; crie um plano novo'; end if;
      perform pg_advisory_xact_lock(hashtext('bi_vend_plano:' || v));
      if exists (select 1 from public.bi_vend_plano pl where pl.vendedor = v and coalesce(pl.plano, pl.id) <> pid
                   and pl.status = 'ativo' and pl.prazo >= current_date) then
        raise exception 'já existe outro plano em andamento para %', v;
      end if;
    end if;
    update public.bi_vend_plano set
      status = case a when 'encerrar' then 'encerrado' when 'excluir' then 'excluido' else 'ativo' end,
      encerrado_em = case when a = 'reabrir' then null else now() end
    where coalesce(plano, id) = pid and status <> 'excluido';
    return pid;
  elsif a = 'editar' then
    -- {acao:'editar', plano, obs, itens:[{id, alvo, prazo:'aaaa-mm-dd'}]}: muda meta, prazo e ações combinadas
    pid := (p->>'plano')::bigint;
    select pl.vendedor into v from public.bi_vend_plano pl where coalesce(pl.plano, pl.id) = pid and pl.status <> 'excluido' limit 1;
    if v is null or not private.bi_vend_visivel(v) then raise exception 'plano não encontrado'; end if;
    if p ? 'ini' or p ? 'fim' then
      di := (p->>'ini')::date; df := (p->>'fim')::date;
      if di is null or df is null then raise exception 'informe o início e o fim do plano'; end if;
      if df < di + 7 or df > di + 365 then raise exception 'o fim do plano deve ficar entre 7 e 365 dias depois do início'; end if;
      update public.bi_vend_plano set ini = di, prazo = df where coalesce(plano, id) = pid and status <> 'excluido';
    end if;
    for it in select * from jsonb_array_elements(coalesce(p->'itens', '[]'::jsonb)) loop
      select pl.ini into ini0 from public.bi_vend_plano pl
       where pl.id = (it->>'id')::bigint and coalesce(pl.plano, pl.id) = pid and pl.status <> 'excluido';
      if ini0 is null then raise exception 'indicador não pertence ao plano'; end if;
      if (it->>'alvo') is null then raise exception 'meta inválida'; end if;
      pz := coalesce((it->>'prazo')::date, (select pl.prazo from public.bi_vend_plano pl where pl.id = (it->>'id')::bigint));
      if pz < ini0 + 7 or pz > ini0 + 365 then raise exception 'prazo deve ficar entre 7 e 365 dias depois do início (%)', to_char(ini0, 'DD/MM/YYYY'); end if;
      update public.bi_vend_plano set alvo = (it->>'alvo')::numeric, prazo = pz where id = (it->>'id')::bigint;
    end loop;
    if p ? 'obs' then
      update public.bi_vend_plano set obs = nullif(left(p->>'obs', 1000), '') where coalesce(plano, id) = pid and status <> 'excluido';
    end if;
    return pid;
  else
    raise exception 'ação inválida';
  end if;
end $function$;
revoke all on function public.bi_vend_plano_gravar(jsonb) from public, anon;
grant execute on function public.bi_vend_plano_gravar(jsonb) to authenticated;
