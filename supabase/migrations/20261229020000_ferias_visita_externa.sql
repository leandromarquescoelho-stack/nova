-- Guia Pessoas: novo tipo de ausência "visita externa" na escala dos gestores.
-- Só troca a regra de tipos aceitos em bi_ferias; nenhum dado existente muda.
do $$
declare c text;
begin
  for c in select conname from pg_constraint
            where conrelid = 'public.bi_ferias'::regclass and contype = 'c' and pg_get_constraintdef(oid) ilike '%tipo%'
  loop
    execute format('alter table public.bi_ferias drop constraint %I', c);
  end loop;
end $$;
alter table public.bi_ferias add constraint bi_ferias_tipo_check
  check (tipo in ('ferias', 'folga', 'licenca', 'visita'));
