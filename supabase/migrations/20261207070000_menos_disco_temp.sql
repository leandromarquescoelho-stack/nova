-- Alerta "Disk IO Budget" (plano Free/Nano): as telas abaixo ordenam mais dados do que cabe na memória padrão
-- de cada consulta (work_mem = 2 MB) e gravam o excedente em arquivo temporário no disco.
-- Medido em pg_stat_statements desde 24/11: ~68 GB de disco temporário só em bi_vendas_destaques (~5 GB por dia),
-- mais que todas as cargas juntas. Com memória suficiente a ordenação fica em memória e o disco não é usado.
-- Só muda a memória de cada função (não muda resultado nem dados). Rode tudo de uma vez.
alter function public.bi_vendas_destaques(jsonb, date)     set work_mem = '32MB';   -- 15 MB em disco por chamada
alter function public.bi_vendas_destaques_mes(jsonb, date) set work_mem = '64MB';   -- 55 MB por chamada
alter function public.bi_maratona(jsonb, integer)          set work_mem = '32MB';   -- 16 MB por chamada
alter function public.bi_vendas_hoje_estoque(jsonb, date)  set work_mem = '16MB';
alter function public.bi_se_mudou(text, text)              set work_mem = '32MB';   -- chama as telas acima
alter function public.bi_saude_banco()                     set work_mem = '16MB';
-- zera as estatísticas para medir o efeito a partir de agora
select extensions.pg_stat_statements_reset();
