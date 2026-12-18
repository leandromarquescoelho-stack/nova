-- Retenção das vendas no banco: mês atual + 23 meses anteriores (24 meses), por dia x produto x cliente.
-- Antes disso ficam só os totais mensais da aba his (bi_venda_mes, 60 meses), que a OnePage já usa.
-- Hoje não apaga nada (as vendas começam em jan/2026); o primeiro mês sai em jan/2028.
-- A carga (etl/carga_infobi.py) lê bi_config 'retencao' e não regrava datas anteriores ao limite.

create or replace function private.bi_reter_vendas(p_meses int default 24)
 returns text language plpgsql security definer set search_path to ''
as $$
declare mx date; lim date; n_h bigint := 0; n_d bigint := 0;
begin
  select max(v.dia) into mx from public.bi_venda v;
  if mx is null then return 'sem vendas'; end if;
  lim := (date_trunc('month', mx) - make_interval(months => greatest(coalesce(p_meses, 24), 13) - 1))::date;
  delete from public.bi_venda_hist h where h.dia < lim;
  get diagnostics n_h = row_count;
  delete from public.bi_venda_det d where d.dia < lim;
  get diagnostics n_d = row_count;
  insert into public.bi_config (chave, valor)
  values ('retencao', jsonb_build_object('inicio', lim, 'meses', p_meses, 'em', now(), 'apagadas', n_h + n_d))
  on conflict (chave) do update set valor = excluded.valor;
  if n_h + n_d > 0 then delete from public.bi_cache; end if;
  return format('vendas a partir de %s; %s linhas antigas apagadas', lim, n_h + n_d);
end $$;
revoke all on function private.bi_reter_vendas(int) from public, anon, authenticated;

-- todo dia 2, às 04:45 (07:45 UTC), depois do arquivamento das 04:15
select cron.unschedule(jobid) from cron.job where jobname = 'reter-vendas';
select cron.schedule('reter-vendas', '45 7 2 * *', $c$set statement_timeout = '15min'; select private.bi_reter_vendas(24)$c$);

-- grava o limite já agora (não apaga nada hoje)
select private.bi_reter_vendas(24);
