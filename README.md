# BIN · Business Intelligence Nova (Nova Chevrolet)

Painel de vendas e estoque da Nova Chevrolet (peças), com login e acesso por perfil.

- **Site:** https://leandromarquescoelho-stack.github.io/nova/
- **Banco e login:** Supabase, projeto `nova-chevrolet-bi` (região São Paulo)

## Como funciona

O painel é uma página única (`index.html`). Ela não contém dados da empresa: depois do login, busca os dados no Supabase, e o próprio banco só devolve as linhas que o perfil do usuário pode ver (Row Level Security).

| Perfil | O que vê |
|---|---|
| BI | Tudo, mais a tela de administração de usuários |
| Diretoria | Tudo |
| Gerência | Só a própria loja (`profiles.loja`) |
| Vendedor | Só os próprios números (`profiles.vendedor_nome`, igual ao nome nos dados) |

Usuário inativo não recebe nenhum dado. Ninguém grava nas tabelas de dados pela página; a carga é feita só pelo administrador do banco.

## Estrutura

```
index.html                         painel (HTML + JS, sem dados)
supabase/migrations/               estrutura do banco, regras de acesso
supabase/functions/admin-invite-user/   função que o perfil BI usa para convidar usuários
.github/workflows/pages.yml        publica o index.html no GitHub Pages a cada push na main
```

### Tabelas

- `profiles`: usuários, papel, loja, vendedor, ativo.
- `bi_produtos`: vendas mensais e estoque dos SKUs mais vendidos, com uma loja e um vendedor principal por linha; os demais SKUs ficam em itens "cauda longa" por loja e categoria.
- `bi_resumo_mes`: totais reais por mês, loja, canal e vendedor (usados em lojas, canais, vendedores e no mês em andamento).
- `bi_peso_diario`: peso de cada dia dentro do mês (só a proporção, não o faturamento absoluto).
- `bi_meta_vendedor`: meta mensal por vendedor (sem planilha de metas, é estimada pela média mensal real do vendedor).
- `bi_config`: meses e lojas.

## Usuários

1. Entre com o perfil BI e abra **Usuários** para convidar alguém (e-mail, papel, loja ou vendedor).
2. A pessoa recebe um e-mail do Supabase, clica no link e define a senha no próprio painel.
3. "Esqueci minha senha" na tela de login envia um link para criar uma nova senha.

Para os links dos e-mails abrirem o painel, o Supabase precisa ter este site configurado em **Authentication > URL Configuration** (Site URL e Redirect URLs).

## Atualizar os dados

Todos os números do painel vêm do Supabase. O banco é atualizado pelas planilhas de uma pasta do OneDrive corporativo (Microsoft 365). O Google Drive continua suportado como alternativa.

1. Salve ou substitua as planilhas (nome contendo "vendas", "estoque" e, se houver, "metas") na pasta.
2. A cada 30 minutos o workflow **Carga planilhas -> Supabase** (`.github/workflows/carga-drive.yml`) confere a pasta. Se alguma planilha tiver data de modificação nova, ele roda `etl/carga_drive.py`, recalcula as tabelas `bi_*` e grava tudo numa única transação. Se nada mudou, não faz nada.
3. No painel, o topo mostra "Dados até … · carga de …" e o botão **Atualizar** busca a carga nova.

Para rodar na hora: Actions > Carga planilhas -> Supabase > Run workflow (marque "Recarregar" para forçar).

Onde fica cada coisa:

- Os nomes das planilhas e das colunas ficam no banco, em `bi_config` chave `mapa_colunas`, e não no código.
- O histórico de cada carga (arquivo, data de modificação, status, erro) fica em `bi_carga_controle`, visível só para o administrador do banco.
- Se uma carga falhar, o painel continua com a carga anterior.

### Opção simples: links das planilhas cadastrados no banco

Em vez do aplicativo do TI, a carga pode baixar cada planilha por um link "Qualquer pessoa" do OneDrive, guardado na tabela `bi_fonte` do Supabase (nunca no código nem no GitHub).

1. No OneDrive, no arquivo **infobi** (abas vendas, vendedores, estoque, catálogo e marcas): Compartilhar > "Qualquer pessoa com o link" > **Pode exibir** > Copiar link. Para atualizar, substitua o arquivo mantendo o mesmo nome; assim o link continua o mesmo.
2. No painel, entre com um usuário de perfil **BI** e abra **Links das planilhas** no menu. Cole o link do arquivo e salve. A mesma tela mostra o histórico das últimas cargas.

Carga por período (arquivo infobi): cada carga substitui no banco só as vendas entre a primeira e a última data do arquivo; o restante do histórico fica guardado. Assim, depois da carga histórica, basta um arquivo com os últimos 30 dias. Vendas de anos anteriores a 2026 ficam resumidas por dia (sem número de NF). O estoque é trocado inteiro, a não ser que o arquivo seja de um período anterior ao que já está no banco. Peça parada = tem saldo e está sem venda e sem compra há mais de 270 dias.
3. No GitHub, só o segredo `SUPABASE_DB_URL` é necessário.

Os links ficam na tabela `bi_fonte`, que só o perfil BI lê e altera (regra no banco); na tela o link salvo aparece abreviado. Cuidado: quem tiver o link baixa a planilha, então não envie o link por e-mail ou chat. Para cortar o acesso, desative o link no OneDrive (Gerenciar acesso) e cadastre um novo.

### Acesso à pasta do OneDrive (feito uma vez pelo TI)

A carga entra com um aplicativo do Entra ID (sem usuário e senha de ninguém) e só lê.

1. Entra ID > Registros de aplicativo > Novo registro: nome "Nova BI - carga", conta só desta organização.
2. Permissões de API > Microsoft Graph > **Permissões de aplicativo** > `Sites.Selected` > Conceder consentimento do administrador.
3. Liberar leitura só no site onde a pasta está (o OneDrive do dono da pasta também é um site). Pelo Graph: `POST /sites/{site-id}/permissions` com `{"roles":["read"],"grantedToIdentities":[{"application":{"id":"<client id>","displayName":"Nova BI - carga"}}]}`.
   Se a política da empresa não usar `Sites.Selected`, a alternativa é `Files.Read.All` (lê todos os arquivos do tenant, menos restrito).
4. Certificados e segredos > Novo segredo do cliente. Copiar o valor na hora.
5. Na pasta do OneDrive: Compartilhar > "Pessoas da sua organização" > Copiar link.

Segredos do repositório (Settings > Secrets and variables > Actions):

| Segredo | O que é |
|---|---|
| `MS_TENANT_ID` | ID do diretório (tenant) do Entra ID |
| `MS_CLIENT_ID` | ID do aplicativo (cliente) |
| `MS_CLIENT_SECRET` | valor do segredo do cliente (vence; renovar antes da data) |
| `ONEDRIVE_LINK` | link da pasta, do passo 5 |
| `SUPABASE_DB_URL` | Supabase > Connect > Session pooler (URI com a senha do banco) |

Alternativa Google Drive: `GDRIVE_FOLDER_ID` e `GOOGLE_SA_JSON` (conta de serviço com leitura na pasta) no lugar dos quatro segredos da Microsoft.

## Segurança

- Regra do projeto: planilhas e qualquer dado da empresa ficam só na pasta do OneDrive corporativo (e na pasta do projeto no Claude). Aqui fica apenas código. A carga lê as planilhas na memória de uma máquina temporária do GitHub Actions, grava no Supabase e não salva nem imprime nenhum dado; os logs mostram só contagens.
- Este repositório é público. Não suba planilhas, exportações nem a chave de serviço (`service_role`). O `.gitignore` já bloqueia os formatos mais comuns.
- A chave que aparece no `index.html` é a chave pública (publishable) do Supabase, feita para ficar no navegador. Quem protege os dados são as regras de acesso do banco.
