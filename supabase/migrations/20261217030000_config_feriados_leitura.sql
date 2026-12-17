-- Pontos facultativos (bi_config 'feriados'): todos os usuários ativos passam a ler a configuração.
-- Antes só o perfil BI lia; os demais usavam o padrão do site e não viam o que o BI marcou em Dias úteis.
drop policy if exists bi_config_select on public.bi_config;
create policy bi_config_select on public.bi_config for select to authenticated
  using (private.bi_usuario_ativo() and (chave in ('projecao_pesos', 'atualizacao', 'ticker', 'carga', 'bf2_fotos', 'feriados') or private.bi_eh_bi()));
