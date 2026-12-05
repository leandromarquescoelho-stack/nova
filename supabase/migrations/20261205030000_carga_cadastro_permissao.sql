-- Permissão do usuário da carga na tabela de cadastro (CNPJ e DESDE). Sem ela a carga segue, mas sem gravar o cadastro.
do $g$
begin
  if exists (select 1 from pg_roles where rolname = 'carga') then
    grant select, insert, update on table public.bi_cadastro to carga;
  end if;
end $g$;
