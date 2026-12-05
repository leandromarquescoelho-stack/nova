-- Links das planilhas: novo link opcional "cadastro" (arquivo com a aba transacionadores, CNPJ e DESDE).
-- A carga lê desse arquivo só o cadastro dos clientes; vendas, estoque e metas continuam vindo do arquivo infobi/data-bi.
alter table public.bi_fonte drop constraint if exists bi_fonte_papel_check;
alter table public.bi_fonte add constraint bi_fonte_papel_check check (papel in ('infobi','cadastro','vendas','estoque','metas'));
