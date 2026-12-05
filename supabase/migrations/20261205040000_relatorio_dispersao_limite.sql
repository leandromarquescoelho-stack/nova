-- Relatórios / dispersão: permite até 300 itens no eixo X (antes 50). Os outros tipos de gráfico continuam pedindo no máximo 50.
-- Só troca o teto no bi_relatorio já instalado (mantém filiais, equipe, cache e trava).
do $$
declare def text;
begin
  select pg_get_functiondef('public.bi_relatorio(jsonb,jsonb,jsonb)'::regprocedure) into def;
  if position('20), 3), 50)' in def) = 0 then raise notice 'bi_relatorio: teto já alterado'; return; end if;
  execute replace(def, '20), 3), 50)', '20), 3), 300)');
end $$;
