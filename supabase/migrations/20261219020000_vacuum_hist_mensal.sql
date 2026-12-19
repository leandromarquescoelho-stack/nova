-- Compactação automática do histórico de vendas: todo dia 2, às 05:15 (08:15 UTC), depois do arquivamento (04:15),
-- da retenção (04:45) e do resumo mensal (05:00). Devolve ao banco o espaço das linhas resumidas ou apagadas.
-- Enquanto roda (alguns segundos para ~60-150 MB) a tabela fica travada: telas com meses antigos esperam esse tempo.
-- O comando vai sozinho no job: VACUUM não pode rodar junto com outros comandos nem dentro de função.
select cron.unschedule(jobid) from cron.job where jobname = 'vacuum-vendas-hist';
select cron.schedule('vacuum-vendas-hist', '15 8 2 * *', 'vacuum (full, analyze) public.bi_venda_hist');

-- conferir: select jobname, schedule, command, active from cron.job order by jobname;
