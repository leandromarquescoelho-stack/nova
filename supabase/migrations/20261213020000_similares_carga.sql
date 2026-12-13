-- Permissões do usuário da carga para gravar a aba similares (complementa 20261213010000_similares.sql).
grant select, insert, update, delete on table public.bi_similar to carga;
grant execute on function private.bi_similar_ajustar() to carga;
