-- Relatórios: medidas com "média por dia com venda" precisam contar os dias com venda de cada item.
-- Só acrescenta essa contagem (nd) na parte das contagens distintas do bi_relatorio já instalado; o resto fica igual.
do $$
declare def text; novo text;
begin
  select pg_get_functiondef('public.bi_relatorio(jsonb,jsonb,jsonb)'::regprocedure) into def;
  if position('count(distinct dia) nd' in def) > 0 then raise notice 'bi_relatorio: já conta dias'; return; end if;
  novo := replace(def, 'count(distinct produto) np''', 'count(distinct produto) np, count(distinct dia) nd''');
  novo := replace(novo, 'null::int np''', 'null::int np, null::int nd''');
  novo := replace(novo, 'nn, nc, np)', 'nn, nc, np, nd)');
  novo := replace(novo, '''rel1''', '''rel2''');   -- chave nova do cache
  if novo = def or position('nn, nc, np, nd)' in novo) = 0 then raise exception 'bi_relatorio: trecho não encontrado, nada alterado'; end if;
  execute novo;
end $$;
