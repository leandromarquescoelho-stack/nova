-- Vendas do simulador (guia Preços) ainda lentas logo depois de cada carga (média de 6 a 13 s às 15h e 16h de 07/12):
-- a tela só usava o resumo pronto quando ele já tinha sido refeito depois da carga; nos minutos entre a carga e o
-- aquecimento voltava para a consulta completa, justo quando o banco está mais carregado.
-- 1) a tela passa a usar sempre o resumo (no pior caso, alguns minutos atrás da última carga);
-- 2) o aquecimento refaz o resumo ANTES da Maratona (se a Maratona estourar o tempo, o resumo já foi refeito).
-- Rode tudo de uma vez.

create or replace function private.bi_aquecer()
 returns void language plpgsql volatile security definer set search_path to ''
as $function$
begin
  if exists (select 1 from public.bi_venda limit 1) then
    perform private.bi_preco_vresumo_atualizar();
    perform private.bi_maratona_base(null);
  end if;
end $function$;
revoke all on function private.bi_aquecer() from public, anon, authenticated;

create or replace function public.bi_preco_vendas(f jsonb, p_produto integer)
 returns json language plpgsql stable security definer set search_path to ''
as $function$
declare w text; ate date; res json; cfg jsonb; ff jsonb := coalesce(f, '{}'::jsonb) - 'produto';
begin
  if not private.bi_aba_liberada('precos') then raise exception 'sem acesso aos preços'; end if;
  if not private.bi_preco_custo_ok() then raise exception 'sem acesso ao simulador de preços'; end if;   -- modo Orçamento: sem custo, margem e vendas
  w := private.bi_where(ff);
  -- caminho rápido: resumo pronto, atualizado depois da última carga, e filtros só de loja, canal e emitente
  select c.valor into cfg from public.bi_config c where c.chave = 'preco_vresumo';
  -- usa o resumo mesmo logo depois de uma carga (fica no máximo alguns minutos atrás, até o aquecimento refazer):
  -- é justamente quando o banco está mais ocupado que a consulta completa estourava o tempo
  if cfg is not null
     and not exists (select 1 from jsonb_object_keys(ff) k where k not in ('loja', 'canal', 'emitente'))
     and w !~ '(vendedor|cliente|dia)' then
    -- [emitente, quantidade, faturamento, custo, lucro bruto, meses com venda]
    execute format('select coalesce(json_agg(json_build_array(e, q, fa, cu, lb, m) order by fa desc), ''[]'') from (
        select coalesce(d.valor, ''(sem emitente)'') e, sum(v.qtd) q, sum(v.fat) fa, sum(v.custo) cu, sum(v.lb) lb,
               length(replace(bit_or(v.meses)::int::bit(16)::text, ''0'', '''')) m
          from public.bi_preco_vresumo v left join public.bi_dim d on d.tipo = ''emitente'' and d.id = v.emitente
         where v.produto = $1 and %s
         group by 1) x', w) into res using p_produto;
    return json_build_object('ate', cfg->>'ate', 'de', cfg->>'de', 'linhas', res);
  end if;
  select max(dia) into ate from public.bi_venda;
  execute format('select coalesce(json_agg(json_build_array(e, q, fa, cu, lb, m) order by fa desc), ''[]'') from (
      select coalesce(d.valor, ''(sem emitente)'') e, sum(v.qtd) q, sum(v.fat) fa, sum(v.custo) cu, sum(v.lb) lb,
             count(distinct date_trunc(''month'', v.dia)) m
        from public.bi_venda v left join public.bi_dim d on d.tipo = ''emitente'' and d.id = v.emitente
       where v.produto = $1 and v.dia > $2 - interval ''6 months'' and %s
       group by 1) x', w) into res using p_produto, ate;
  return json_build_object('ate', ate, 'de', (ate - interval '6 months' + interval '1 day')::date, 'linhas', res);
end $function$;
revoke all on function public.bi_preco_vendas(jsonb, integer) from public, anon;
grant execute on function public.bi_preco_vendas(jsonb, integer) to authenticated;

