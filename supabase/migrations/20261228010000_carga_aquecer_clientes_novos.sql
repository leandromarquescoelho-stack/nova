-- Aquecimento pós-carga (etl/aquecer_cache.py, fase 3) roda com o usuário carga:
-- sem esta permissão, Clientes novos da aba Vendedores não ficava guardado e o 1º acesso calculava tudo (~20 s).
grant execute on function public.bi_vend_clientes_novos(jsonb, jsonb) to carga;
