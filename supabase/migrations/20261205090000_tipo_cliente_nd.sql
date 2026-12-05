-- Tipo de cliente "N/D" vira "CLIENTES" (regra do Leandro: só existem seguradora e cliente; quem não é seguradora é cliente).
-- A carga já grava assim a partir de agora; este SQL corrige o que já está no banco. Mexe só na coluna tipo_cliente.
do $$
declare nd smallint; cl smallint; n bigint;
begin
  select id into nd from public.bi_dim where tipo = 'tipo_cliente' and valor = 'N/D';
  select id into cl from public.bi_dim where tipo = 'tipo_cliente' and valor = 'CLIENTES';
  if nd is null or cl is null then raise notice 'nada a corrigir (N/D ou CLIENTES não existe)'; return; end if;
  update public.bi_venda_det set tipo_cliente = cl where tipo_cliente = nd;  get diagnostics n = row_count; raise notice 'vendas (detalhe): %', n;
  update public.bi_venda_hist set tipo_cliente = cl where tipo_cliente = nd; get diagnostics n = row_count; raise notice 'vendas (histórico): %', n;
  update public.bi_cliente set tipo_cliente = cl where tipo_cliente = nd;    get diagnostics n = row_count; raise notice 'clientes: %', n;
  update public.bi_cliente_resumo set tipo_cliente = cl where tipo_cliente = nd; get diagnostics n = row_count; raise notice 'resumo de clientes: %', n;
  delete from public.bi_cache;   -- telas recalculam com o tipo certo
end $$;
