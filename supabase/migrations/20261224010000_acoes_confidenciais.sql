-- Planos de ações: itens confidenciais.
-- O texto de um item confidencial (ação, como será feito, responsável e acompanhamento) não fica no documento público do
-- plano (bi_conteudo), que qualquer pessoa com acesso ao Planejamento lê. Fica em bi_acoes_conf, sem acesso direto, e só sai
-- pela função bi_acoes_conf_abrir, para quem estiver liberado no cadastro (profiles.abas com 'acoes.conf'; o perfil BI sempre)
-- e confirmar a própria senha de login, conferida aqui no banco contra o hash do Supabase Auth (nenhuma senha fica no código).
-- No documento público o item confidencial guarda só id, conf, área, prioridade, datas, status e % (para os totais e o cronograma).
create extension if not exists pgcrypto with schema extensions;

create table if not exists public.bi_acoes_conf (
  chave text not null,
  id text not null,
  dados jsonb not null,
  atualizado_em timestamptz not null default now(),
  atualizado_por uuid,
  primary key (chave, id)
);
create table if not exists public.bi_acoes_conf_hist (
  hid bigserial primary key,
  chave text not null,
  id text not null,
  dados jsonb,
  gravado_em timestamptz not null default now(),
  gravado_por uuid
);
-- tentativas erradas, para travar tentativa de adivinhar a senha (5 erros em 15 minutos travam a pessoa por 15 minutos)
create table if not exists public.bi_acoes_conf_erro (
  uid uuid not null,
  em timestamptz not null default now()
);
create index if not exists bi_acoes_conf_erro_uid on public.bi_acoes_conf_erro (uid, em);
alter table public.bi_acoes_conf enable row level security;
alter table public.bi_acoes_conf_hist enable row level security;
alter table public.bi_acoes_conf_erro enable row level security;
revoke all on public.bi_acoes_conf, public.bi_acoes_conf_hist, public.bi_acoes_conf_erro from anon, authenticated;
revoke all on sequence public.bi_acoes_conf_hist_hid_seq from anon, authenticated;

-- liberado no cadastro para abrir os confidenciais: perfil BI, ou quem tem o Planejamento e a marca 'acoes.conf'
create or replace function private.bi_acoes_conf_liberado()
 returns boolean language sql stable security definer set search_path to ''
as $$
  select exists (select 1 from public.profiles p where p.id = auth.uid() and p.active
                 and (p.role = 'bi' or ('planejamento' = any(coalesce(p.abas, '{}')) and 'acoes.conf' = any(coalesce(p.abas, '{}')))))
$$;
revoke all on function private.bi_acoes_conf_liberado() from public, anon, authenticated;

-- confere a senha de login da própria pessoa; registra o erro. Devolve 'ok', 'senha' (errada) ou 'travado' (erros demais)
create or replace function private.bi_acoes_conf_conferir(p_senha text)
 returns text language plpgsql volatile security definer set search_path to ''
as $$
declare h text;
begin
  delete from public.bi_acoes_conf_erro where em < now() - interval '1 day';
  if (select count(*) from public.bi_acoes_conf_erro where uid = auth.uid() and em > now() - interval '15 minutes') >= 5 then
    return 'travado';
  end if;
  select u.encrypted_password into h from auth.users u where u.id = auth.uid();
  if h is not null and p_senha is not null and p_senha <> '' and extensions.crypt(p_senha, h) = h then return 'ok'; end if;
  insert into public.bi_acoes_conf_erro (uid) values (auth.uid());
  return 'senha';
end $$;
revoke all on function private.bi_acoes_conf_conferir(text) from public, anon, authenticated;

-- a pessoa pode abrir os confidenciais? (só mostra o botão; quem decide é bi_acoes_conf_abrir)
create or replace function public.bi_acoes_conf_info()
 returns jsonb language sql stable security definer set search_path to ''
as $$ select jsonb_build_object('liberado', private.bi_acoes_conf_liberado()) $$;
revoke all on function public.bi_acoes_conf_info() from public, anon;
grant execute on function public.bi_acoes_conf_info() to authenticated;

-- abre os confidenciais de um plano: devolve {id: {item, como, resp, acomp}} para quem está liberado e confirma a senha de login
create or replace function public.bi_acoes_conf_abrir(p_chave text, p_senha text)
 returns jsonb language plpgsql volatile security definer set search_path to ''
as $$
declare c text;
begin
  if not private.bi_acoes_conf_liberado() then
    return jsonb_build_object('ok', false, 'erro', 'Seu usuário não está liberado para os itens confidenciais. Peça a liberação no cadastro de usuários.');
  end if;
  c := private.bi_acoes_conf_conferir(p_senha);
  if c <> 'ok' then
    return jsonb_build_object('ok', false, 'erro', case c when 'travado' then 'Muitas tentativas erradas. Espere 15 minutos.' else 'Senha incorreta. Use a mesma senha do login.' end);
  end if;
  return jsonb_build_object('ok', true, 'itens',
    coalesce((select jsonb_object_agg(a.id, a.dados) from public.bi_acoes_conf a where a.chave = p_chave), '{}'::jsonb));
end $$;
revoke all on function public.bi_acoes_conf_abrir(text, text) from public, anon;
grant execute on function public.bi_acoes_conf_abrir(text, text) to authenticated;

-- grava o plano de ações (só perfil BI). Itens confidenciais: o texto vai para bi_acoes_conf e o documento público fica só
-- com os campos de data e andamento. Mexer no texto de um confidencial, tirar a marca ou excluir um confidencial pede a senha de login.
create or replace function public.bi_acoes_gravar(p_chave text, p_valor jsonb, p_senha text default null)
 returns jsonb language plpgsql volatile security definer set search_path to ''
as $$
declare
  publicos text[] := array['id','conf','area','prior','ini','prazo','status','pct'];
  it jsonb; novos jsonb := '[]'::jsonb; ids text[] := '{}'; precisa boolean := false; c text; existe boolean; doc jsonb;
begin
  if not private.bi_eh_bi() then raise exception 'Apenas o perfil BI pode editar o planejamento' using errcode = '42501'; end if;
  if p_chave !~ '^planejamento_acoes[0-9]+$' then raise exception 'chave inválida'; end if;
  if jsonb_typeof(p_valor) <> 'object' or jsonb_typeof(p_valor->'slides') <> 'array' or jsonb_array_length(p_valor->'slides') = 0
     or jsonb_typeof(coalesce(p_valor#>'{slides,0,itens}', '[]'::jsonb)) <> 'array' then
    raise exception 'plano inválido';
  end if;
  if length(p_valor::text) > 500000 then raise exception 'plano grande demais'; end if;

  -- 1) a gravação mexe em texto confidencial? (texto novo/alterado, marca retirada ou confidencial excluído)
  for it in select * from jsonb_array_elements(coalesce(p_valor#>'{slides,0,itens}', '[]'::jsonb)) loop
    if coalesce(it->>'id', '') = '' then raise exception 'ação sem id'; end if;
    ids := ids || (it->>'id');
    existe := exists (select 1 from public.bi_acoes_conf a where a.chave = p_chave and a.id = it->>'id');
    if coalesce((it->>'conf')::boolean, false) then
      if it ? 'item' then precisa := true; elsif not existe then raise exception 'item confidencial sem texto'; end if;
    elsif existe then precisa := true;
    end if;
  end loop;
  if exists (select 1 from public.bi_acoes_conf a where a.chave = p_chave and not (a.id = any(ids))) then precisa := true; end if;
  if precisa then
    c := private.bi_acoes_conf_conferir(p_senha);
    if c <> 'ok' then
      return jsonb_build_object('ok', false, 'erro', case c when 'travado' then 'Muitas tentativas erradas. Espere 15 minutos.'
        else 'Abra os confidenciais com a sua senha de login para gravar essa alteração.' end);
    end if;
  end if;

  -- 2) separa o texto confidencial e monta o documento público
  for it in select * from jsonb_array_elements(coalesce(p_valor#>'{slides,0,itens}', '[]'::jsonb)) loop
    if coalesce((it->>'conf')::boolean, false) then
      if it ? 'item' then
        insert into public.bi_acoes_conf_hist (chave, id, dados, gravado_por)
          select a.chave, a.id, a.dados, auth.uid() from public.bi_acoes_conf a where a.chave = p_chave and a.id = it->>'id';
        insert into public.bi_acoes_conf (chave, id, dados, atualizado_em, atualizado_por)
          values (p_chave, it->>'id', jsonb_build_object('item', it->'item', 'como', it->'como', 'resp', it->'resp', 'acomp', coalesce(it->'acomp', '[]'::jsonb)), now(), auth.uid())
        on conflict (chave, id) do update set dados = excluded.dados, atualizado_em = now(), atualizado_por = auth.uid();
      end if;
      novos := novos || jsonb_build_array((select coalesce(jsonb_object_agg(k, v), '{}'::jsonb) from jsonb_each(it) e(k, v) where k = any(publicos)) || '{"conf":true}'::jsonb);
    else
      insert into public.bi_acoes_conf_hist (chave, id, dados, gravado_por)
        select a.chave, a.id, a.dados, auth.uid() from public.bi_acoes_conf a where a.chave = p_chave and a.id = it->>'id';
      delete from public.bi_acoes_conf a where a.chave = p_chave and a.id = it->>'id';
      novos := novos || jsonb_build_array(it - 'conf');
    end if;
  end loop;
  insert into public.bi_acoes_conf_hist (chave, id, dados, gravado_por)
    select a.chave, a.id, a.dados, auth.uid() from public.bi_acoes_conf a where a.chave = p_chave and not (a.id = any(ids));
  delete from public.bi_acoes_conf a where a.chave = p_chave and not (a.id = any(ids));

  doc := jsonb_set(p_valor, '{slides,0,itens}', novos);
  insert into public.bi_conteudo_hist (chave, valor, gravado_por)
    select c2.chave, c2.valor, auth.uid() from public.bi_conteudo c2 where c2.chave = p_chave;
  insert into public.bi_conteudo (chave, valor, atualizado_em) values (p_chave, doc, now())
    on conflict (chave) do update set valor = excluded.valor, atualizado_em = now();
  return jsonb_build_object('ok', true, 'em', now());
end $$;
revoke all on function public.bi_acoes_gravar(text, jsonb, text) from public, anon;
grant execute on function public.bi_acoes_gravar(text, jsonb, text) to authenticated;
