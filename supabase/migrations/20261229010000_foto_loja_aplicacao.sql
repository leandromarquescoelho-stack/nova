-- Promoções: a foto do produto que vem do nosso site (loja virtual) traz junto a aplicação da peça.
-- A busca pública da loja já devolve as especificações do produto; agora o banco guarda também a aplicação
-- (o trecho "Aplicação do produto:" da descrição; sem ele, modelos e anos das especificações).
-- Só dado público de catálogo. Rode tudo de uma vez no SQL Editor.

alter table public.bi_foto_loja add column if not exists aplicacao text;
alter table public.bi_foto_loja add column if not exists apl_v smallint not null default 0;

create or replace function public.bi_foto_loja(p_pn text)
 returns json language plpgsql security definer set search_path to ''
as $function$
declare c text := upper(btrim(coalesce(p_pn, ''))); n text; r record; resp record; prod jsonb; rid bigint; apl text; t text; i int; j int;
begin
  if not private.bi_aba_liberada('precos') then raise exception 'sem acesso aos preços'; end if;
  if c = '' or length(c) > 40 or c !~ '^[A-Z0-9][A-Z0-9 ./_-]*$' then return json_build_object('status', 'sem'); end if;
  n := regexp_replace(c, '[^A-Z0-9]', '', 'g');
  select * into r from public.bi_foto_loja where pn = c;
  -- resultado guardado e recente
  -- (linhas 'ok' guardadas antes da aplicação existir são buscadas de novo uma vez)
  if found and r.status in ('ok', 'sem') and r.atualizado_em > now() - interval '7 days' and (r.status = 'sem' or r.apl_v >= 2) then
    return json_build_object('status', r.status, 'foto', r.foto, 'link', r.link, 'titulo', r.titulo, 'aplicacao', r.aplicacao);
  end if;
  -- a loja virtual falhou há pouco: não pergunta de novo por 1 hora
  if found and r.status = 'erro' and r.atualizado_em > now() - interval '1 hour' then
    return json_build_object('status', 'erro');
  end if;
  -- pedido em andamento: vê se a resposta chegou
  if found and r.status = 'pendente' and r.req is not null and r.atualizado_em > now() - interval '1 minute' then
    select h.status_code, h.content, h.timed_out, h.error_msg into resp from net._http_response h where h.id = r.req;
    if not found then return json_build_object('status', 'pendente'); end if;
    if resp.status_code in (200, 206) and resp.content is not null then
      begin
        select p into prod from jsonb_array_elements(resp.content::jsonb) p
         where n = any (select regexp_replace(upper(x), '[^A-Z0-9]', '', 'g') from unnest(string_to_array(coalesce(p->>'productReference', ''), '|')) x)
            or position(n in regexp_replace(upper(coalesce(p->>'productName', '')), '[^A-Z0-9]', '', 'g')) > 0
         limit 1;
      exception when others then prod := null;
      end;
      -- aplicação: o trecho "Aplicação ...:" da descrição do produto no site (até o próximo título: códigos, marca,
      -- conteúdo, garantia...), sem "Chevrolet" e com " · " entre os veículos. Sem esse trecho: modelos e anos das
      -- especificações (a especificação "Aplicação do Produto" da loja vem errada em vários produtos, por isso não é usada).
      apl := null;
      if prod is not null then
        begin
          t := regexp_replace(regexp_replace(coalesce(prod->>'description', ''), '<[^>]*>', ' ', 'g'), '\s+', ' ', 'g');
          i := regexp_instr(t, 'Aplica[çc][ãa]o[^:.]{0,25}:', 1, 1, 1, 'i');
          if i > 0 then
            t := substr(t, i);
            j := regexp_instr(t, '(C[óo]digos? Similares|C[óo]digos? (de )?refer[êe]ncia|\mMarca\M|Composi[çc][ãa]o|Conte[úu]do|Importante|Observa[çc][õo]es|Garantia|Especifica[çc][ãa]o|Caracter[íi]sticas)', 1, 1, 0, 'i');
            if j > 0 then t := left(t, j - 1); end if;
            t := regexp_replace(btrim(t), '^[^:]{0,100}:\s*', '');
            t := regexp_replace(t, '\mChevrolet\s+', '', 'gi');
            t := regexp_replace(t, '\s*•\s*', ' · ', 'g');
            t := regexp_replace(t, '(\d{4}(/\d{2,4})?|\))\s+(?=[A-Z])', '\1 · ', 'g');
            apl := nullif(btrim(regexp_replace(t, '^[\s·,;-]+|[\s·,;-]+$', '', 'g')), '');
          end if;
          if apl is null then
            select string_agg(x, ', ' order by x) into apl
              from jsonb_array_elements_text(case when jsonb_typeof(prod->'Modelo do Veículo') = 'array' then prod->'Modelo do Veículo' else '[]'::jsonb end) x;
            if apl is not null then
              select apl || coalesce(' (' || min(x) || case when max(x) <> min(x) then ' a ' || max(x) else '' end || ')', '') into apl
                from jsonb_array_elements_text(case when jsonb_typeof(prod->'Ano do Veículo') = 'array' then prod->'Ano do Veículo' else '[]'::jsonb end) x;
            end if;
          end if;
          apl := left(apl, 400);
        exception when others then apl := null;
        end;
      end if;
      update public.bi_foto_loja set
        status = case when prod is null then 'sem' else 'ok' end,
        foto = prod #>> '{items,0,images,0,imageUrl}', link = prod->>'link', titulo = prod->>'productName',
        aplicacao = apl, apl_v = 2, atualizado_em = now()
       where pn = c;
    else
      update public.bi_foto_loja set status = 'erro', atualizado_em = now() where pn = c;
    end if;
    select * into r from public.bi_foto_loja where pn = c;
    return json_build_object('status', r.status, 'foto', r.foto, 'link', r.link, 'titulo', r.titulo, 'aplicacao', r.aplicacao);
  end if;
  -- novo pedido à busca pública da loja
  rid := net.http_get(
    url := 'https://loja.chevroletnova.com.br/api/catalog_system/pub/products/search?ft=' || replace(c, ' ', '%20'),
    headers := jsonb_build_object('User-Agent', 'nova-bi-foto', 'Accept', 'application/json'),
    timeout_milliseconds := 10000);
  insert into public.bi_foto_loja (pn, status, req, atualizado_em) values (c, 'pendente', rid, now())
  on conflict (pn) do update set status = 'pendente', req = rid, atualizado_em = now();
  return json_build_object('status', 'pendente');
end $function$;

revoke all on function public.bi_foto_loja(text) from public, anon;
grant execute on function public.bi_foto_loja(text) to authenticated;
