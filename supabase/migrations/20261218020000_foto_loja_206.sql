-- Foto do nosso site (loja virtual): a busca da loja passou a responder HTTP 206 (resultado parcial/paginado)
-- em vez de 200, e o banco tratava isso como erro. Agora 200 e 206 valem como resposta boa.
-- Também apaga os registros marcados como erro, para a próxima consulta buscar de novo na hora.
do $$
declare d text;
begin
  d := pg_get_functiondef('public.bi_foto_loja(text)'::regprocedure);
  if position('resp.status_code in (200, 206)' in d) = 0 then
    if position('resp.status_code = 200' in d) = 0 then raise exception 'bi_foto_loja: trecho não encontrado'; end if;
    execute replace(d, 'resp.status_code = 200', 'resp.status_code in (200, 206)');
  end if;
end $$;
delete from public.bi_foto_loja where status = 'erro';
