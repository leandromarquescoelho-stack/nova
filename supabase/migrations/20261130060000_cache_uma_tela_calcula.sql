-- Efeito manada nas TVs: várias telas pediam ao mesmo tempo a mesma resposta ainda fora do cache (bi_cache),
-- todas calculavam juntas, estouravam o tempo (25 s) e nenhuma gravava. Agora só a primeira calcula;
-- as outras esperam (trava por chave, solta no fim da transação) e leem a resposta já gravada.
-- Vale para letreiro, estoque do dia, destaques e vendas de hoje.
do $$
declare fn text; d text;
  velho text := 'if found then return res; end if;';
  novo text := 'if found then return res; end if;' || chr(10) ||
    '  perform pg_advisory_xact_lock(hashtextextended(ck, 0));   -- só uma tela calcula a mesma resposta' || chr(10) ||
    '  select c.valor into res from public.bi_cache c where c.chave = ck;' || chr(10) ||
    '  if found then return res; end if;';
begin
  foreach fn in array array['bi_ticker(jsonb, date)', 'bi_vendas_hoje_estoque(jsonb, date)',
                            'bi_vendas_destaques(jsonb, date)', 'bi_vendas_hoje(jsonb, date)'] loop
    d := pg_get_functiondef(('public.' || fn)::regprocedure);
    if position('pg_advisory_xact_lock' in d) > 0 then continue; end if;
    if position(velho in d) = 0 then raise exception 'trecho do cache não encontrado em %', fn; end if;
    d := overlay(d placing novo from position(velho in d) for length(velho));
    execute d;
  end loop;
end $$;
