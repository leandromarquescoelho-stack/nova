-- Vendas com mais de 12 meses fechados passam a ter uma linha por MÊS (em vez de uma por dia),
-- mantendo produto, cliente, vendedor, loja, canal e as demais dimensões. Segura o crescimento do banco.
-- Fica por dia: o mês atual + os 12 meses fechados anteriores (comparação com o mesmo mês do ano passado continua por dia).
-- O que muda nos meses mais antigos: o total do mês fica no dia 1º (gráficos por dia e por dia da semana não valem para eles).
-- Hoje não muda nada (as vendas começam em jan/2026); o primeiro mês resumido é jan/2026, em fev/2027.
-- A carga (etl/carga_infobi.py) lê bi_config 'mensal' e não regrava datas anteriores ao limite.

create or replace function private.bi_mensalizar_vendas(p_meses int default 13)
 returns text language plpgsql security definer set search_path to ''
as $$
declare mx date; lim date; ate date; n_ant bigint := 0; n_nov bigint := 0; cols text; grp text; sel text;
begin
  select max(v.dia) into mx from public.bi_venda v;
  if mx is null then return 'sem vendas'; end if;
  -- limite: 1º dia do mês que está p_meses - 1 meses antes do mês atual (nunca menos de 13 meses por dia)
  lim := (date_trunc('month', mx) - make_interval(months => greatest(coalesce(p_meses, 13), 13) - 1))::date;
  ate := coalesce((select (c.valor->>'ate')::date from public.bi_config c where c.chave = 'mensal'), date '2000-01-01');
  if lim > ate then
    -- colunas da tabela (lidas do banco, para não quebrar se surgir dimensão nova): soma as medidas e agrupa o resto
    select string_agg(quote_ident(a.attname), ', ' order by a.attnum),
           string_agg(case when a.attname in ('qtd', 'fat', 'custo', 'lb') then 'sum('||quote_ident(a.attname)||')'
                           when a.attname = 'dia' then 'date_trunc(''month'', dia)::date'
                           else quote_ident(a.attname) end||' as '||quote_ident(a.attname), ', ' order by a.attnum),
           string_agg(case when a.attname = 'dia' then 'date_trunc(''month'', dia)::date' else quote_ident(a.attname) end, ', ' order by a.attnum)
             filter (where a.attname not in ('qtd', 'fat', 'custo', 'lb'))
      into cols, sel, grp
      from pg_attribute a where a.attrelid = 'public.bi_venda_hist'::regclass and a.attnum > 0 and not a.attisdropped;
    lock table public.bi_venda_hist in share row exclusive mode;   -- a carga espera terminar
    execute format('create temp table _vm on commit drop as select %s from public.bi_venda_hist where dia >= %L and dia < %L group by %s',
                   sel, ate, lim, grp);
    execute format('delete from public.bi_venda_hist where dia >= %L and dia < %L', ate, lim);
    get diagnostics n_ant = row_count;
    execute format('insert into public.bi_venda_hist (%s) select %s from _vm', cols, cols);
    get diagnostics n_nov = row_count;
    drop table _vm;
    if n_ant > 0 then delete from public.bi_cache; end if;
  end if;
  insert into public.bi_config (chave, valor)
  values ('mensal', jsonb_build_object('ate', greatest(lim, ate), 'meses', p_meses, 'em', now(), 'linhas_antes', n_ant, 'linhas_depois', n_nov))
  on conflict (chave) do update set valor = excluded.valor;
  return format('por mês antes de %s: %s linhas viraram %s', greatest(lim, ate), n_ant, n_nov);
end $$;
revoke all on function private.bi_mensalizar_vendas(int) from public, anon, authenticated;

-- todo dia 2, às 05:00 (08:00 UTC), depois do arquivamento (04:15) e da retenção (04:45)
select cron.unschedule(jobid) from cron.job where jobname = 'mensalizar-vendas';
select cron.schedule('mensalizar-vendas', '0 8 2 * *', $c$set statement_timeout = '15min'; select private.bi_mensalizar_vendas(13)$c$);

-- grava o limite já agora (hoje não resume nada)
select private.bi_mensalizar_vendas(13);

-- Depois de um mês resumido (a partir de fev/2027), para o banco devolver o espaço, rode à noite, numa consulta nova:
--   vacuum full public.bi_venda_hist;
