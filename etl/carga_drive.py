"""Carga OneDrive/SharePoint (ou Google Drive) -> Supabase do painel Nova Chevrolet BI.

Lê as planilhas da pasta, recalcula as tabelas bi_* e grava tudo no banco
numa única transação (quem estiver usando o painel continua vendo a carga anterior
até o fim). Só processa quando a data de modificação de alguma planilha mudou.

Nenhum dado da empresa fica neste repositório: os nomes das colunas e das planilhas
ficam no próprio banco (bi_config.mapa_colunas) e os logs só mostram contagens,
porque os logs do GitHub Actions deste repositório são públicos.

Variáveis de ambiente (segredos do GitHub):
  SUPABASE_DB_URL    string de conexão Postgres do Supabase (usuário postgres)
  OneDrive / SharePoint corporativo (Microsoft Graph, aplicativo do Entra ID):
    MS_TENANT_ID, MS_CLIENT_ID, MS_CLIENT_SECRET
    ONEDRIVE_LINK      link de compartilhamento da pasta (só pessoas da organização)
  ou links "qualquer pessoa" cadastrados na tabela bi_fonte (só precisa de SUPABASE_DB_URL)
  ou Google Drive:
    GDRIVE_FOLDER_ID, GOOGLE_SA_JSON

Uso local para teste: python carga_drive.py --pasta-local ./planilhas --simular
"""
import argparse
import io
import json
import os
import re
import sys
import unicodedata
from datetime import datetime, timezone

import pandas as pd
import psycopg

MESES = ['Jan', 'Fev', 'Mar', 'Abr', 'Mai', 'Jun', 'Jul', 'Ago', 'Set', 'Out', 'Nov', 'Dez']
EXTENSOES = ('.xlsb', '.xlsx', '.xlsm', '.xls', '.csv')
MIME_SHEETS = 'application/vnd.google-apps.spreadsheet'
MIME_XLSX = 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'

# Regras de negócio (as mesmas da carga inicial, conferidas contra os dados de 25/09/2026)
PADROES = {
    'top_skus': 2000,            # SKUs individuais; o resto vira um item "Outros" por loja
    'meses_estoque_min': 1.5,    # estoque mínimo = venda média mensal x 1,5
    'limite_critico': 0.5,       # estoque < 50% do mínimo = crítico; < 100% = atenção
    'nome_formato': '{sku} - {descricao}',
    'meta_fator': None,
    'vendedor_vazio': 'SEM VENDEDOR',          # sem planilha de metas: meta = média mensal x fator (a carga inicial usou 1,12)
}


def log(msg):
    print(f'[{datetime.now(timezone.utc):%H:%M:%S}] {msg}', flush=True)


# ---------------------------------------------------------------- origem dos arquivos
class FonteDrive:
    def __init__(self, pasta_id, sa_json):
        from google.oauth2 import service_account
        from googleapiclient.discovery import build
        cred = service_account.Credentials.from_service_account_info(
            json.loads(sa_json), scopes=['https://www.googleapis.com/auth/drive.readonly'])
        self.api = build('drive', 'v3', credentials=cred, cache_discovery=False)
        self.pasta_id = pasta_id

    def listar(self):
        arquivos, token = [], None
        while True:
            r = self.api.files().list(
                q=f"'{self.pasta_id}' in parents and trashed = false",
                fields='nextPageToken, files(id, name, mimeType, modifiedTime, md5Checksum)',
                pageSize=200, pageToken=token,
                supportsAllDrives=True, includeItemsFromAllDrives=True).execute()
            arquivos += r.get('files', [])
            token = r.get('nextPageToken')
            if not token:
                break
        return [{'id': f['id'], 'nome': f['name'], 'mime': f['mimeType'],
                 'modificado': f['modifiedTime'], 'md5': f.get('md5Checksum')}
                for f in arquivos
                if f['mimeType'] == MIME_SHEETS or f['name'].lower().endswith(EXTENSOES)]

    def baixar(self, arq):
        from googleapiclient.http import MediaIoBaseDownload
        if arq['mime'] == MIME_SHEETS:
            req = self.api.files().export_media(fileId=arq['id'], mimeType=MIME_XLSX)
            nome = arq['nome'] + '.xlsx'
        else:
            req = self.api.files().get_media(fileId=arq['id'], supportsAllDrives=True)
            nome = arq['nome']
        buf = io.BytesIO()
        dl = MediaIoBaseDownload(buf, req, chunksize=32 * 1024 * 1024)
        done = False
        while not done:
            _, done = dl.next_chunk()
        buf.seek(0)
        return nome, buf


class FonteOneDrive:
    """Pasta do OneDrive/SharePoint corporativo via Microsoft Graph, com aplicativo do Entra ID
    (permissão de aplicativo Sites.Selected liberada só para o site da pasta, ou Files.Read.All)."""
    GRAPH = 'https://graph.microsoft.com/v1.0'

    def __init__(self, tenant, client_id, secret, link):
        import base64
        import requests
        self.http = requests.Session()
        r = self.http.post(f'https://login.microsoftonline.com/{tenant}/oauth2/v2.0/token', data={
            'grant_type': 'client_credentials', 'client_id': client_id, 'client_secret': secret,
            'scope': 'https://graph.microsoft.com/.default'}, timeout=60)
        if r.status_code != 200:
            raise SystemExit(f'Microsoft: falha na autenticação do aplicativo (HTTP {r.status_code}).')
        self.http.headers['Authorization'] = 'Bearer ' + r.json()['access_token']
        # link de compartilhamento -> pasta (driveId + itemId)
        cod = 'u!' + base64.urlsafe_b64encode(link.strip().encode()).decode().rstrip('=')
        pasta = self._get(f'{self.GRAPH}/shares/{cod}/driveItem')
        if 'folder' not in pasta:
            raise SystemExit('ONEDRIVE_LINK não aponta para uma pasta.')
        self.drive_id = pasta['parentReference']['driveId']
        self.pasta_id = pasta['id']

    def _get(self, url):
        r = self.http.get(url, timeout=120)
        if r.status_code != 200:
            raise SystemExit(f'Microsoft Graph: acesso negado ou pasta não encontrada (HTTP {r.status_code}).')
        return r.json()

    def listar(self):
        url = (f'{self.GRAPH}/drives/{self.drive_id}/items/{self.pasta_id}/children'
               '?$select=id,name,file,lastModifiedDateTime&$top=200')
        out = []
        while url:
            d = self._get(url)
            for f in d.get('value', []):
                if 'file' in f and f['name'].lower().endswith(EXTENSOES):
                    out.append({'id': f['id'], 'nome': f['name'], 'mime': '',
                                'modificado': f['lastModifiedDateTime'],
                                'md5': (f['file'].get('hashes') or {}).get('quickXorHash')})
            url = d.get('@odata.nextLink')
        return out

    def baixar(self, arq):
        r = self.http.get(f"{self.GRAPH}/drives/{self.drive_id}/items/{arq['id']}/content", timeout=600)
        if r.status_code != 200:
            raise SystemExit(f'Microsoft Graph: falha ao baixar planilha (HTTP {r.status_code}).')
        return arq['nome'], io.BytesIO(r.content)


class FonteLinks:
    """Links "qualquer pessoa" de cada planilha, cadastrados na tabela bi_fonte do banco
    (fora do código). O link nunca aparece no log."""

    def __init__(self, links):
        import requests
        self.http = requests.Session()
        self.links = links  # {papel: link}
        self.cache = {}

    @staticmethod
    def url_download(link):
        from urllib.parse import urlsplit, urlunsplit, parse_qsl, urlencode
        u = urlsplit(link.strip())
        if 'sharepoint.com' in u.netloc or 'onedrive' in u.netloc or '1drv.ms' in u.netloc:
            q = [(k, v) for k, v in parse_qsl(u.query) if k != 'download'] + [('download', '1')]
            return urlunsplit((u.scheme, u.netloc, u.path, urlencode(q), ''))
        return link.strip()

    def _abrir(self, papel):
        r = self.http.get(self.url_download(self.links[papel]), stream=True, timeout=600, allow_redirects=True)
        if r.status_code != 200:
            raise SystemExit(f'link de {papel}: download recusado (HTTP {r.status_code}); o link pode ter expirado.')
        if 'text/html' in r.headers.get('Content-Type', ''):
            r.close()
            raise SystemExit(f'link de {papel}: abre uma página em vez do arquivo (a empresa pode bloquear links "qualquer pessoa").')
        return r

    def listar(self):
        import hashlib
        from email.utils import parsedate_to_datetime
        out = []
        for papel in self.links:
            r = self._abrir(papel)
            cd = r.headers.get('Content-Disposition', '')
            m = re.search(r"filename\*?=(?:UTF-8'')?\"?([^\";]+)", cd)
            ext = os.path.splitext(m.group(1))[1].lower() if m else ''
            nome = papel + (ext if ext in EXTENSOES else '.xlsb')
            lm, etag = r.headers.get('Last-Modified'), r.headers.get('ETag')
            if lm or etag:
                r.close()  # só os cabeçalhos: baixa de verdade só se mudou
                modificado = parsedate_to_datetime(lm).isoformat() if lm else datetime.now(timezone.utc).isoformat()
                chave = 'etag:' + etag.strip('"') if etag else None
            else:  # sem cabeçalhos de versão: baixa e compara o conteúdo
                dados = r.content
                self.cache[papel] = dados
                modificado = datetime.now(timezone.utc).isoformat()
                chave = 'sha256:' + hashlib.sha256(dados).hexdigest()
            out.append({'id': 'link:' + papel, 'nome': nome, 'mime': '', 'modificado': modificado, 'md5': chave})
        return out

    def baixar(self, arq):
        papel = arq['id'].split(':', 1)[1]
        dados = self.cache.get(papel)
        if dados is None:
            dados = self._abrir(papel).content
        return arq['nome'], io.BytesIO(dados)


class FonteLocal:
    """Para testes: uma pasta no computador no lugar da pasta do Drive."""
    def __init__(self, pasta):
        self.pasta = pasta

    def listar(self):
        out = []
        for n in sorted(os.listdir(self.pasta)):
            p = os.path.join(self.pasta, n)
            if n.lower().endswith(EXTENSOES):
                mt = datetime.fromtimestamp(os.path.getmtime(p), timezone.utc).isoformat()
                out.append({'id': 'local:' + n, 'nome': n, 'mime': '', 'modificado': mt, 'md5': None})
        return out

    def baixar(self, arq):
        with open(os.path.join(self.pasta, arq['nome']), 'rb') as f:
            return arq['nome'], io.BytesIO(f.read())


# ---------------------------------------------------------------- leitura das planilhas

def marcar_carga():
    """Avisa o GitHub Actions que entrou carga nova (o aquecimento do painel só roda nesse caso)."""
    saida = os.environ.get('GITHUB_OUTPUT')
    if saida:
        with open(saida, 'a', encoding='utf-8') as f:
            f.write('carregou=true\n')

def ler_planilha(nome, buf, aba=None, cabecalho=0):
    n = nome.lower()
    if n.endswith('.csv'):
        raw = buf.read()
        for enc in ('utf-8-sig', 'latin-1'):
            try:
                txt = raw.decode(enc)
                break
            except UnicodeDecodeError:
                continue
        sep = ';' if txt[:2000].count(';') > txt[:2000].count(',') else ','
        return pd.read_csv(io.StringIO(txt), sep=sep, dtype=str, header=cabecalho)
    engine = 'pyxlsb' if n.endswith('.xlsb') else None
    return pd.read_excel(buf, sheet_name=aba if aba is not None else 0, header=cabecalho, engine=engine)


def normaliza(s):
    return re.sub(r'\s+', ' ', str(s)).strip().upper()


# colunas que podem faltar na planilha (viram 'N/D'); tenta também as grafias alternativas
OPCIONAIS = {'subcategoria': ['SUBGRUPO', 'SUB GRUPO', 'SUB_GRUPO', 'SUBGRUPO_PECA', 'SUBGRUPO PECA', 'SUBGRUPO_PEÇA', 'SUBCATEGORIA']}


def renomear(df, colunas, origem):
    """colunas = {nome_padrao: 'Nome da coluna na planilha'}; compara sem diferenciar maiúsculas/espaços."""
    reais = {normaliza(c): c for c in df.columns}
    colunas = dict(colunas)
    for padrao, alternativas in OPCIONAIS.items():
        if padrao not in colunas:
            continue
        achada = next((c for c in [colunas[padrao]] + alternativas if c and normaliza(c) in reais), None)
        if achada is None:
            log(f'planilha de {origem}: coluna opcional {padrao} não encontrada; fica N/D')
        colunas[padrao] = achada
    faltando = [padrao for padrao, col in colunas.items() if col and normaliza(col) not in reais]
    if faltando:
        raise ValueError(f'planilha de {origem}: colunas não encontradas para {faltando}')
    df = df[[reais[normaliza(col)] for col in colunas.values() if col]].copy()
    df.columns = [padrao for padrao, col in colunas.items() if col]
    return df


def numero(serie):
    if serie.dtype.kind in 'if':
        return serie.astype(float).fillna(0.0)
    s = serie.astype(str).str.strip().str.replace('R$', '', regex=False).str.replace(' ', '', regex=False)
    virg, ponto = s.str.rfind(','), s.str.rfind('.')
    br = virg > ponto  # 1.234,56 ou 12,5 -> vírgula decimal
    us = (virg >= 0) & ~br  # 1,234.56 -> vírgula de milhar
    s = s.where(~br, s.str.replace('.', '', regex=False).str.replace(',', '.', regex=False))
    s = s.where(~us, s.str.replace(',', '', regex=False))
    milhar = s.str.fullmatch(r'-?\d{1,3}(\.\d{3})+')  # 3.000 -> três mil
    s = s.where(~milhar, s.str.replace('.', '', regex=False))
    return pd.to_numeric(s, errors='coerce').fillna(0.0)


def datas(serie):
    if serie.dtype.kind in 'if':  # número de série do Excel (pyxlsb devolve assim)
        return pd.to_datetime(serie, unit='D', origin='1899-12-30', errors='coerce')
    return pd.to_datetime(serie, dayfirst=True, errors='coerce')


def texto(serie):
    s = serie.astype(str).str.strip()
    return s.mask(s.isin(['', 'nan', 'None', 'NaT']))


def sku_texto(serie):
    if serie.dtype.kind == 'f':
        serie = serie.map(lambda v: '' if pd.isna(v) else (str(int(v)) if float(v).is_integer() else str(v)))
    return texto(serie)


# ---------------------------------------------------------------- regras de negócio
def principal(df, chave, attr):
    """Valor de `attr` com maior faturamento para cada `chave`."""
    g = df.dropna(subset=[attr]).groupby([chave, attr], sort=False)['fat'].sum().reset_index()
    g = g.sort_values([chave, 'fat'], ascending=[True, False]).drop_duplicates(chave)
    return g.set_index(chave)[attr]


def status_estoque(est, est_min, limite):
    if est is None or est <= 0:
        return 'zerado'
    if est_min <= 0 or est >= est_min:
        return 'normal'
    return 'critico' if est / est_min < limite else 'atencao'


def transformar(vendas, estoque, metas, cfg, loja_info_atual):
    regras = {**PADROES, **cfg.get('regras', {})}

    v = vendas.copy()
    v['data'] = datas(v['data'])
    v = v.dropna(subset=['data'])
    v['sku'] = sku_texto(v['sku'])
    v = v.dropna(subset=['sku'])
    for c in ('fat', 'qtd', 'custo', 'lb'):
        v[c] = numero(v[c]) if c in v else 0.0
    for c in ('descricao', 'marca', 'categoria', 'montadora', 'loja', 'vendedor', 'canal', 'origem'):
        v[c] = texto(v[c]) if c in v else None
    if 'lb' not in vendas:
        v['lb'] = v['fat'] - v['custo']
    # venda sem vendedor fica visível como tal (antes a planilha trazia "NOME NAO CADASTRADO")
    v['vendedor'] = v['vendedor'].fillna(regras['vendedor_vazio'])

    # meses contínuos do primeiro ao último mês com venda
    ini, fim = v['data'].min(), v['data'].max()
    meses = pd.period_range(ini.to_period('M'), fim.to_period('M'), freq='M')
    chaves_mes = [f'{p.year}-{p.month}' for p in meses]
    rotulos = [MESES[p.month - 1] for p in meses]
    v['mi'] = (v['data'].dt.year - ini.year) * 12 + (v['data'].dt.month - ini.month)

    # totais por SKU e atributos "principais" (o de maior faturamento)
    tot = v.groupby('sku')[['fat', 'qtd', 'custo', 'lb']].sum()
    attrs = {a: principal(v, 'sku', a) for a in ('descricao', 'marca', 'categoria', 'montadora', 'loja', 'vendedor', 'canal', 'origem')}
    mf = v.pivot_table(index='sku', columns='mi', values='fat', aggfunc='sum', fill_value=0.0).reindex(columns=range(len(meses)), fill_value=0.0)
    mq = v.pivot_table(index='sku', columns='mi', values='qtd', aggfunc='sum', fill_value=0.0).reindex(columns=range(len(meses)), fill_value=0.0)

    # estoque por SKU (soma das lojas)
    est = None
    if estoque is not None:
        e = estoque.copy()
        e['sku'] = sku_texto(e['sku'])
        e = e.dropna(subset=['sku'])
        e['est_fis'] = numero(e['est_fis'])
        e['est_custo'] = numero(e['est_custo']) if 'est_custo' in e else 0.0
        agg = {'est_fis': 'sum', 'est_custo': 'sum'}
        if 'dias_sem_giro' in e:
            e['dias_sem_giro'] = pd.to_numeric(numero(e['dias_sem_giro']), errors='coerce')
            agg['dias_sem_giro'] = 'min'
        if 'parado' in e:
            sim = {normaliza(x) for x in cfg.get('estoque', {}).get('valores_parado', ['S', 'SIM', 'TRUE', '1', 'X'])}
            e['parado'] = texto(e['parado']).map(lambda x: normaliza(x) in sim if isinstance(x, str) else False)
            agg['parado'] = 'any'  # parado em qualquer loja
        est = e.groupby('sku').agg(agg)

    # meses efetivos de venda (um mês em andamento conta só os dias já vendidos)
    n_meses = max(1.0, ((fim - ini).days + 1) / (365.25 / 12))
    ordem = tot.sort_values('fat', ascending=False).index
    top = list(ordem[:regras['top_skus']])
    cauda = list(ordem[regras['top_skus']:])

    def est_de(skus):
        if est is None:
            return None, None, None, False
        sub = est.reindex(skus).dropna(how='all')
        if sub.empty:
            return 0.0, 0.0, None, False
        dias = sub['dias_sem_giro'].min() if 'dias_sem_giro' in sub and len(skus) == 1 else None
        parado = bool(sub['parado'].any()) if 'parado' in sub and len(skus) == 1 else False
        return float(sub['est_fis'].sum()), float(sub['est_custo'].sum()), (None if dias is None or pd.isna(dias) else float(dias)), parado

    def linha(id_, nome, at, skus, bucket_count=None):
        t = tot.loc[skus].sum()
        fis, custo_est, dias, parado = est_de(skus)
        # mínimo por SKU (arredondado) somado; no item "Outros" é a soma dos SKUs da cauda
        est_min = round(sum(round(float(q) / n_meses * regras['meses_estoque_min'], 1) for q in tot.loc[skus, 'qtd']), 1)
        return {
            'id': id_, 'nome': nome, **at,
            'fat': round(float(t['fat']), 2), 'qtd': round(float(t['qtd']), 3),
            'custo': round(float(t['custo']), 2), 'lb': round(float(t['lb']), 2),
            'mfat': [round(float(x), 2) for x in mf.loc[skus].sum().tolist()],
            'mqtd': [round(float(x), 3) for x in mq.loc[skus].sum().tolist()],
            'est_fis': fis, 'est_custo': None if custo_est is None else round(custo_est, 2),
            'est_min': est_min, 'dias_sem_giro': dias, 'parado': parado,
            'status': status_estoque(fis, est_min, regras['limite_critico']) if fis is not None else None,
            'is_bucket': bucket_count is not None, 'bucket_count': bucket_count,
        }

    produtos = []
    for sku in top:
        at = {a: (None if pd.isna(attrs[a].get(sku)) else attrs[a].get(sku)) for a in attrs}
        desc = at.pop('descricao') or ''
        nome = regras['nome_formato'].format(sku=sku, descricao=desc).strip(' -')
        for k in ('marca', 'categoria', 'montadora', 'origem'):
            at[k] = at[k] or 'N/D'
        produtos.append(linha(sku, nome, at, [sku]))

    # cauda longa: um item "Outros" por loja x categoria principal (mantém as barras de categoria reais)
    if cauda:
        chave = pd.DataFrame({'loja': attrs['loja'].reindex(cauda).fillna('SEM LOJA'),
                              'categoria': attrs['categoria'].reindex(cauda).fillna('N/D')})
        canal_sku = attrs['canal'].reindex(cauda)
        usados = set()
        for (loja, categoria), grp in chave.groupby(['loja', 'categoria']):
            skus = list(grp.index)
            canais = tot.loc[skus, 'fat'].groupby(canal_sku.reindex(skus).values).sum()
            at = {'marca': 'Diversas', 'categoria': categoria, 'montadora': 'Diversas', 'loja': loja,
                  'vendedor': 'Diversos', 'canal': canais.idxmax() if len(canais) else None, 'origem': 'Diversas'}
            base = 'OUTROS_' + re.sub(r'\W+', '_', normaliza(f'{loja} {categoria}')).strip('_')
            id_, n = base, 1
            while id_ in usados:
                n += 1
                id_ = f'{base}_{n}'
            usados.add(id_)
            nome = f'Outros itens de {categoria} — {loja} (cauda longa · {len(skus)} SKUs)'
            produtos.append(linha(id_, nome, at, skus, bucket_count=len(skus)))

    # totais reais (sem atribuição a um vendedor/loja "principal"): mês x loja x canal x vendedor
    r = v.groupby(['mi', 'loja', 'canal', 'vendedor'], dropna=False)[['fat', 'qtd', 'custo', 'lb']].sum().reset_index()
    sk = v.groupby(['mi', 'loja', 'canal', 'vendedor'], dropna=False)['sku'].nunique().reset_index(name='skus')
    r = r.merge(sk, on=['mi', 'loja', 'canal', 'vendedor'])
    resumo = [{'mes': chaves_mes[int(x.mi)], 'loja': None if pd.isna(x.loja) else x.loja,
               'canal': None if pd.isna(x.canal) else x.canal, 'vendedor': x.vendedor,
               'fat': round(float(x.fat), 2), 'qtd': round(float(x.qtd), 3), 'custo': round(float(x.custo), 2),
               'lb': round(float(x.lb), 2), 'skus': int(x.skus)} for x in r.itertuples()]

    # curva diária da empresa: peso de cada dia no total do seu mês
    dia = v.groupby(v['data'].dt.normalize())[['fat', 'qtd']].sum()
    dia = dia[(dia['fat'] != 0) | (dia['qtd'] != 0)]
    mes_tot = dia.groupby([dia.index.year, dia.index.month]).transform('sum')
    peso = pd.DataFrame({'w_fat': dia['fat'] / mes_tot['fat'].replace(0, pd.NA),
                         'w_qtd': dia['qtd'] / mes_tot['qtd'].replace(0, pd.NA)}).fillna(0.0)
    pesos = [{'d': d.date().isoformat(), 'w_fat': round(float(r.w_fat), 10), 'w_qtd': round(float(r.w_qtd), 10)}
             for d, r in peso.iterrows()]

    # lojas: mantém o que já está no banco (física ou marketplace); loja nova = física se o canal não for e-commerce
    lojas = sorted({p['loja'] for p in produtos if p['loja']} | {str(x) for x in v['loja'].dropna().unique()})
    loja_info = {}
    canal_loja = principal(v, 'loja', 'canal')
    for l in lojas:
        if l in loja_info_atual:
            loja_info[l] = loja_info_atual[l]
        else:
            loja_info[l] = {'fisica': 'COMMERCE' not in normaliza(canal_loja.get(l, ''))}

    metas_out = None
    if metas is None and regras.get('meta_fator'):
        # sem planilha de metas: meta mensal = venda média mensal real do vendedor x fator
        soma = {}
        for x in resumo:
            if x['vendedor'] and x['vendedor'] != regras['vendedor_vazio']:
                soma[x['vendedor']] = soma.get(x['vendedor'], 0.0) + x['fat']
        metas_out = [{'vendedor': k, 'meta': round(x / n_meses * regras['meta_fator'], 2)} for k, x in sorted(soma.items())]
    if metas is not None:
        m = metas.copy()
        m['vendedor'] = texto(m['vendedor'])
        m['meta'] = numero(m['meta'])
        m = m.dropna(subset=['vendedor']).groupby('vendedor')['meta'].sum()
        metas_out = [{'vendedor': k, 'meta': round(float(x), 2)} for k, x in m.items()]

    return {
        'produtos': produtos, 'pesos': pesos, 'metas': metas_out,
        'config': {'months': chaves_mes, 'monthLabels': rotulos, 'lojas': lojas, 'lojaInfo': loja_info,
                   'mesesEfetivos': round(n_meses, 4)},
        'resumo': resumo,
        'dados_ate': fim.date().isoformat(),
        'linhas_vendas': int(len(v)), 'linhas_estoque': 0 if estoque is None else int(len(estoque)),
    }


# ---------------------------------------------------------------- base linha a linha (filtros exatos no painel)
DIMS = ['loja', 'canal', 'emitente', 'origem', 'vendedor', 'linha', 'marca', 'categoria', 'subcategoria', 'montadora',
        'classificacao', 'tipo_cliente', 'cidade']
ATRIB_PROD = ('categoria', 'subcategoria', 'marca', 'montadora', 'linha', 'classificacao')
COLS_VENDA = ['dia', 'mes'] + DIMS + ['produto', 'cliente', 'nf', 'qtd', 'fat', 'custo', 'lb']


def sem_acento(x):
    x = unicodedata.normalize('NFKD', str(x))
    return normaliza(''.join(c for c in x if not unicodedata.combining(c)))


def centavos(serie):
    return (serie * 100).round().astype('int64')


def transformar_base(vendas, estoque, regras):
    """Vendas linha a linha com dimensões numeradas, produtos, clientes e estoque por loja x produto."""
    v = vendas.copy()
    v['data'] = datas(v['data'])
    v = v.dropna(subset=['data'])
    v['sku'] = sku_texto(v['sku'])
    v = v.dropna(subset=['sku'])
    for c in ('fat', 'qtd', 'custo', 'lb'):
        v[c] = numero(v[c]) if c in v else 0.0
    if 'lb' not in vendas:
        v['lb'] = v['fat'] - v['custo']
    for c in DIMS + ['descricao', 'razao']:
        v[c] = texto(v[c]) if c in v else None
    v['vendedor'] = v['vendedor'].fillna(regras['vendedor_vazio'])
    for c in DIMS:
        v[c] = v[c].fillna('N/D')
    v['codcli'] = sku_texto(v['codcli']).fillna('0') if 'codcli' in v else '0'
    v['nf'] = numero(v['nf']).astype('int64') if 'nf' in v else 0

    # estoque: loja e grupo com a grafia usada nas vendas (a planilha de estoque tem acentos)
    e = None
    if estoque is not None and 'loja' in estoque:
        e = estoque.copy()
        e['sku'] = sku_texto(e['sku'])
        e = e.dropna(subset=['sku'])
        lojas_v = {sem_acento(x): x for x in v['loja'].unique()}
        # nomes diferentes entre as planilhas (ex.: por extenso no estoque, sigla nas vendas): bi_config.mapa_colunas.estoque.apelidos_loja
        for de, para in (regras.get('apelidos_loja') or {}).items():
            lojas_v[sem_acento(de)] = para
        e['loja'] = texto(e['loja']).fillna('N/D').map(lambda x: lojas_v.get(sem_acento(x), x))
        cats_v = {sem_acento(x): x for x in v['categoria'].unique()}
        g = texto(e['grupo']) if 'grupo' in e else pd.Series(None, index=e.index)
        e['categoria'] = g.map(lambda x: 'N/D' if not isinstance(x, str) or x == '0' else cats_v.get(sem_acento(x), x))
        e['linha'] = texto(e['linha']).fillna('N/D') if 'linha' in e else 'N/D'
        e['descricao'] = texto(e['descricao']) if 'descricao' in e else None
        e['est_fis'] = numero(e['est_fis'])
        e['est_custo'] = numero(e['est_custo']) if 'est_custo' in e else 0.0
        for c in ('dt_ult_vend', 'dt_ult_comp'):
            d = datas(e[c]) if c in e else pd.Series(pd.NaT, index=e.index)
            e[c] = d.where(d >= pd.Timestamp('2000-01-01'))
        sim = {normaliza(x) for x in regras.get('valores_parado', ['P', 'S', 'SIM', 'X'])}
        e['parado'] = texto(e['parado']).map(lambda x: normaliza(x) in sim if isinstance(x, str) else False) if 'parado' in e else False

    # produtos: atributos de maior faturamento; itens só do estoque usam a descrição/linha/grupo do estoque
    attrs = {a: principal(v, 'sku', a) for a in ('descricao',) + ATRIB_PROD}
    prod = pd.DataFrame(attrs)
    if e is not None:
        so_est = e[~e['sku'].isin(prod.index)].drop_duplicates('sku').set_index('sku')
        extra = pd.DataFrame({
            'descricao': [f'{k} - {d}' if isinstance(d, str) else k for k, d in so_est['descricao'].items()],
            'categoria': so_est['categoria'], 'subcategoria': 'N/D', 'marca': 'N/D', 'montadora': 'N/D', 'linha': so_est['linha'],
            'classificacao': 'N/D'}, index=so_est.index)
        prod = pd.concat([prod, extra])
    prod = prod.sort_index()
    prod['id'] = range(1, len(prod) + 1)
    for c in ATRIB_PROD:
        prod[c] = prod[c].fillna('N/D')

    # dimensões numeradas (ordem alfabética)
    dims = {}
    for t in DIMS:
        vals = set(v[t].unique())
        if t in ATRIB_PROD:
            vals |= set(prod[t].unique())
        if t == 'loja' and e is not None:
            vals |= set(e['loja'].unique())
        dims[t] = {x: i for i, x in enumerate(sorted(vals), start=1)}
    if max(len(m) for m in dims.values()) > 32000:
        raise ValueError('dimensão com valores demais para o painel')

    cli = v.groupby('codcli').agg(razao=('razao', 'first'), tipo_cliente=('tipo_cliente', 'first'), cidade=('cidade', 'first'))
    cli['id'] = range(1, len(cli) + 1)

    out = pd.DataFrame({'dia': v['data'].dt.strftime('%Y-%m-%d'),
                        'mes': (v['data'].dt.year - 2000) * 100 + v['data'].dt.month})
    for t in DIMS:
        out[t] = v[t].map(dims[t]).astype('int64')
    out['produto'] = v['sku'].map(prod['id']).astype('int64')
    out['cliente'] = v['codcli'].map(cli['id']).astype('int64')
    out['nf'] = v['nf']
    out['qtd'] = v['qtd'].round().astype('int64')
    for c in ('fat', 'custo', 'lb'):
        out[c] = centavos(v[c])
    if out[['fat', 'custo', 'lb', 'nf']].abs().max().max() >= 2**31:
        raise ValueError('valor acima do limite da base linha a linha')

    produtos = pd.DataFrame({'id': prod['id'], 'pn': prod.index, 'nome': prod['descricao'].fillna(pd.Series(prod.index, index=prod.index))})
    for c in ATRIB_PROD:
        produtos[c] = prod[c].map(dims[c]).astype('int64')
    clientes = pd.DataFrame({'id': cli['id'], 'codcli': cli.index, 'razao': cli['razao'],
                             'tipo_cliente': cli['tipo_cliente'].map(dims['tipo_cliente']).astype('int64'),
                             'cidade': cli['cidade'].map(dims['cidade']).astype('int64')})
    est = None
    if e is not None:
        est = pd.DataFrame({'loja': e['loja'].map(dims['loja']).astype('int64'),
                            'produto': e['sku'].map(prod['id']).astype('int64'),
                            'est_fis': e['est_fis'].round(3), 'custo': e['est_custo'].round(2),
                            'dt_ult_vend': e['dt_ult_vend'].dt.strftime('%Y-%m-%d'),
                            'dt_ult_comp': e['dt_ult_comp'].dt.strftime('%Y-%m-%d'),
                            'parado': e['parado'].astype(bool)})
    dim_rows = [(t, i, x) for t, m in dims.items() for x, i in m.items()]
    return {'dims': dim_rows, 'produtos': produtos, 'clientes': clientes, 'vendas': out[COLS_VENDA], 'estoque': est}


def copiar(cur, tabela, df):
    buf = io.StringIO()
    df.to_csv(buf, index=False, header=False)
    with cur.copy(f"copy public.{tabela} ({', '.join(df.columns)}) from stdin with (format csv)") as cp:
        cp.write(buf.getvalue())


# ---------------------------------------------------------------- banco
def ler_config(cur):
    cur.execute("select chave, valor from public.bi_config where chave in ('mapa_colunas','lojaInfo')")
    cfg = dict(cur.fetchall())
    if 'mapa_colunas' not in cfg:
        raise SystemExit('bi_config.mapa_colunas não está configurado no banco.')
    return cfg['mapa_colunas'], cfg.get('lojaInfo') or {}


def ja_carregado(cur, arq):
    if arq['id'].startswith('link:') and arq.get('md5'):  # link: compara a versão (ETag/conteúdo)
        cur.execute("""select 1 from public.bi_carga_controle
                       where arquivo_id = %s and md5 = %s and status = 'ok' limit 1""", (arq['id'], arq['md5']))
        return cur.fetchone() is not None
    cur.execute("""select 1 from public.bi_carga_controle
                   where arquivo_id = %s and modificado_em >= %s and status = 'ok' limit 1""",
                (arq['id'], arq['modificado']))
    return cur.fetchone() is not None


def gravar(conn, res, usados):
    agora = datetime.now(timezone.utc).isoformat()
    with conn.transaction():
        cur = conn.cursor()
        ids = []
        for papel, arq in usados.items():
            cur.execute("""insert into public.bi_carga_controle (arquivo_id, arquivo_nome, modificado_em, md5, status)
                           values (%s, %s, %s, %s, 'processando') returning id""",
                        (arq['id'], arq['nome'], arq['modificado'], arq['md5']))
            ids.append((cur.fetchone()[0], papel))

        base = res.get('base')
        if base is not None:
            for t in ('bi_cache', 'bi_venda', 'bi_estoque', 'bi_cliente', 'bi_produto', 'bi_dim'):
                cur.execute(f'delete from public.{t}')
            cur.executemany('insert into public.bi_dim (tipo, id, valor) values (%s, %s, %s)', base['dims'])
            copiar(cur, 'bi_produto', base['produtos'])
            copiar(cur, 'bi_cliente', base['clientes'])
            copiar(cur, 'bi_venda', base['vendas'])
            if base['estoque'] is not None:
                copiar(cur, 'bi_estoque', base['estoque'])
            # vendedores x lojas onde venderam (a gerência vê as metas dos vendedores das suas lojas)
            cur.execute('delete from public.bi_vendedor_loja')
            cur.execute("""insert into public.bi_vendedor_loja (vendedor, loja)
                           select distinct dv.valor, dl.valor from public.bi_venda v
                           join public.bi_dim dv on dv.tipo = 'vendedor' and dv.id = v.vendedor
                           join public.bi_dim dl on dl.tipo = 'loja' and dl.id = v.loja""")

        if res['metas'] is not None:
            cur.execute('delete from public.bi_meta_vendedor')
            cur.executemany('insert into public.bi_meta_vendedor (vendedor, meta) values (%s, %s)',
                            [(m['vendedor'], m['meta']) for m in res['metas']])

        carga = {'carregado_em': agora, 'dados_ate': res['dados_ate'],
                 'origem': ' + '.join(a['nome'] for a in usados.values()),
                 # horário em que a planilha foi salva (o mais recente entre as usadas)
                 'arquivo_salvo_em': max((a['modificado'] for a in usados.values() if a.get('modificado')), default=None)}
        for chave, valor in {**res['config'], 'carga': carga}.items():
            cur.execute("""insert into public.bi_config (chave, valor) values (%s, %s::jsonb)
                           on conflict (chave) do update set valor = excluded.valor""",
                        (chave, json.dumps(valor, ensure_ascii=False)))

        linhas = {'vendas': res['linhas_vendas'], 'estoque': res['linhas_estoque'],
                  'metas': len(res['metas'] or [])}
        for id_, papel in ids:
            cur.execute("""update public.bi_carga_controle set status = 'ok', linhas = %s, concluido_em = now()
                           where id = %s""", (linhas.get(papel), id_))


def registrar_erro(db_url, usados, erro):
    try:
        with psycopg.connect(db_url, autocommit=True) as conn, conn.cursor() as cur:
            for arq in usados.values():
                cur.execute("""insert into public.bi_carga_controle
                               (arquivo_id, arquivo_nome, modificado_em, md5, status, mensagem, concluido_em)
                               values (%s, %s, %s, %s, 'erro', %s, now())""",
                            (arq['id'], arq['nome'], arq['modificado'], arq['md5'], erro[:1000]))
    except Exception as ex:  # noqa: BLE001
        log(f'não foi possível registrar o erro no banco ({type(ex).__name__})')


# ---------------------------------------------------------------- principal
def escolher(arquivos, padrao):
    """Arquivo mais recente cujo nome contém `padrao` (sem diferenciar maiúsculas)."""
    cand = [a for a in arquivos if normaliza(padrao) in normaliza(a['nome'])]
    return max(cand, key=lambda a: a['modificado']) if cand else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--forcar', action='store_true', help='recarrega mesmo sem planilha nova')
    ap.add_argument('--pasta-local', help='usa uma pasta local no lugar do Drive (teste)')
    ap.add_argument('--simular', action='store_true', help='processa mas não grava no banco')
    ap.add_argument('--saida-json', help='com --simular, salva o resultado neste arquivo (teste local)')
    ap.add_argument('--reserva', action='store_true',
                    help='disparo de reserva do GitHub: não roda se a última carga foi há menos de 2 horas (evita carga dupla com o disparo do banco)')
    a = ap.parse_args()

    db_url = os.environ.get('SUPABASE_DB_URL')
    mapa_arquivo = os.environ.get('MAPA_COLUNAS_ARQUIVO')  # teste local sem banco
    if mapa_arquivo:
        with open(mapa_arquivo, encoding='utf-8') as f:
            mapa, loja_info = json.load(f), {}
        conn = None
    else:
        if not db_url:
            raise SystemExit('SUPABASE_DB_URL não definido.')
        conn = psycopg.connect(db_url, autocommit=True)  # gravar() abre a própria transação
        mapa, loja_info = ler_config(conn.cursor())
        if a.reserva and not a.forcar:
            cur = conn.cursor()
            cur.execute("""select (valor->>'carregado_em')::timestamptz > now() - interval '2 hours'
                           from public.bi_config where chave = 'carga'""")
            r = cur.fetchone()
            if r and r[0]:
                log('reserva: houve carga nas últimas 2 horas; o disparo do banco está funcionando, nada a fazer')
                return

    links = {}
    if conn is not None:
        cur = conn.cursor()
        cur.execute("select papel, link from public.bi_fonte where ativo and coalesce(link, '') <> ''")
        links = dict(cur.fetchall())
        if 'infobi' in mapa:  # arquivo único: os links antigos (vendas/estoque) não são mais baixados
            links = {k: x for k, x in links.items() if k in ('infobi', 'cadastro')}
    if a.pasta_local:
        fonte = FonteLocal(a.pasta_local)
    elif links:
        fonte = FonteLinks(links)
    elif os.environ.get('ONEDRIVE_LINK'):
        fonte = FonteOneDrive(os.environ['MS_TENANT_ID'], os.environ['MS_CLIENT_ID'],
                              os.environ['MS_CLIENT_SECRET'], os.environ['ONEDRIVE_LINK'])
    elif os.environ.get('GDRIVE_FOLDER_ID'):
        fonte = FonteDrive(os.environ['GDRIVE_FOLDER_ID'], os.environ['GOOGLE_SA_JSON'])
    else:
        log('nenhuma fonte cadastrada (tabela bi_fonte vazia); nada a fazer')
        return
    try:
        arquivos = fonte.listar()
    except SystemExit as ex:
        # link quebrado/bloqueado: registra no banco para aparecer na tela "Links das planilhas"
        if conn is not None and isinstance(fonte, FonteLinks):
            registrar_erro(db_url, {'fonte': {'id': 'links', 'nome': ', '.join(sorted(links)), 'modificado': datetime.now(timezone.utc).isoformat(),
                                              'md5': None}}, str(ex))
        raise
    log(f'{len(arquivos)} planilha(s) na pasta')

    if 'infobi' in mapa:  # arquivo único com todas as abas (carga por período)
        return main_infobi(a, conn, db_url, fonte, arquivos, mapa, loja_info)

    usados = {}
    for papel in ('vendas', 'estoque', 'metas'):
        spec = mapa.get(papel)
        if not spec:
            continue
        arq = escolher(arquivos, spec['arquivo'])
        if arq is None and papel == 'vendas':
            raise SystemExit('planilha de vendas não encontrada na pasta.')
        if arq is not None:
            usados[papel] = arq

    if conn is not None and not a.forcar and all(ja_carregado(conn.cursor(), arq) for arq in usados.values()):
        log('nenhuma planilha nova desde a última carga; nada a fazer')
        return

    try:
        dfs = {}
        for papel, arq in usados.items():
            spec = mapa[papel]
            if papel == 'vendas':  # subcategoria = coluna SUBGRUPO, opcional enquanto não estiver no mapa do banco
                spec = {**spec, 'colunas': {'subcategoria': 'SUBGRUPO', **spec['colunas']}}
            nome, buf = fonte.baixar(arq)
            df = ler_planilha(nome, buf, spec.get('aba'), spec.get('linha_cabecalho', 0))
            dfs[papel] = renomear(df, spec['colunas'], papel)
            log(f'{papel}: {len(df)} linhas lidas')
        res = transformar(dfs['vendas'], dfs.get('estoque'), dfs.get('metas'), mapa, loja_info)
        res['base'] = transformar_base(dfs['vendas'], dfs.get('estoque'),
                                       {**PADROES, **mapa.get('regras', {}),
                                        'valores_parado': mapa.get('estoque', {}).get('valores_parado', ['P']),
                                        'apelidos_loja': mapa.get('estoque', {}).get('apelidos_loja', {})})
        b = res['base']
        log(f"base linha a linha: {len(b['vendas'])} vendas, {len(b['produtos'])} produtos, {len(b['clientes'])} clientes, "
            f"{0 if b['estoque'] is None else len(b['estoque'])} itens de estoque")
        log(f"resultado: {len(res['produtos'])} produtos, {len(res['pesos'])} dias, "
            f"{len(res['metas']) if res['metas'] is not None else 'sem'} metas, {len(res['config']['months'])} meses, "
            f"{len(res['resumo'])} linhas de resumo")
        if a.simular:
            res.pop('base', None)
            if a.saida_json:
                with open(a.saida_json, 'w', encoding='utf-8') as f:
                    json.dump(res, f, ensure_ascii=False)
            log('simulação: nada gravado')
            return
        gravar(conn, res, usados)
        log('carga concluída')
        marcar_carga()
    except Exception as ex:  # noqa: BLE001
        msg = f'{type(ex).__name__}: {ex}'
        if conn is not None and not a.simular:
            registrar_erro(db_url, usados, msg)
        # o detalhe fica só no banco; o log público mostra apenas o tipo do erro
        log(f'falha na carga ({type(ex).__name__}); detalhe registrado em bi_carga_controle')
        sys.exit(1)


def carga_cadastro(conn, db_url, fonte, arq, spec, forcar):
    """Grava só o cadastro (aba transacionadores: código, razão, CNPJ, DESDE) de um arquivo à parte, por exemplo um
    histórico com mais clientes. Não mexe em vendas, estoque nem metas. Falha aqui não impede a carga do dia."""
    from carga_infobi import cadastro_clientes, gravar_cadastro
    if not forcar and ja_carregado(conn.cursor(), arq):
        log('cadastro: arquivo sem alteração desde a última leitura')
        return
    try:
        nome, buf = fonte.baixar(arq)
        engine = 'pyxlsb' if nome.lower().endswith('.xlsb') else None
        if nome.lower().endswith('.csv'):
            df = pd.read_csv(buf, dtype=str, sep=None, engine='python')
        else:
            abas = {normaliza(x): x for x in pd.ExcelFile(buf, engine=engine).sheet_names}
            buf.seek(0)
            aba = abas.get('TRANSACIONADORES')
            if aba is None:
                raise ValueError('arquivo de cadastro sem a aba transacionadores')
            df = pd.read_excel(buf, sheet_name=aba, engine=engine)
        cols = (spec.get('abas', {}).get('transacionadores', {}) or {}).get('colunas', {})
        reais = {normaliza(c): c for c in df.columns}
        mapa = {}
        for k, alternativas in (('cod', [cols.get('cod'), 'TRACOD', 'CODCLI', 'CODIGO']), ('razao', [cols.get('razao'), 'RAZAO']),
                                ('cnpj', [cols.get('cnpj'), 'CNPJ']), ('desde', [cols.get('desde'), 'DESDE'])):
            achada = next((reais[normaliza(c)] for c in alternativas if c and normaliza(c) in reais), None)
            if achada is not None:
                mapa[achada] = k
        if 'cod' not in mapa.values():
            raise ValueError('arquivo de cadastro sem a coluna do código do cliente')
        df = df[list(mapa)].rename(columns=mapa)
        cad = cadastro_clientes({'transacionadores': df})
        if cad is None:
            raise ValueError('arquivo de cadastro sem as colunas CNPJ e DESDE')
        with conn.transaction():
            cur = conn.cursor()
            cur.execute("""select to_regclass('public.bi_cadastro') is not null
                             and has_table_privilege('public.bi_cadastro', 'SELECT, INSERT, UPDATE')""")
            if not cur.fetchone()[0]:
                log('cadastro: o banco ainda não tem a tabela bi_cadastro ou a permissão da carga')
                return
            gravar_cadastro(cur, cad)
            cur.execute('delete from public.bi_cache')
            cur.execute("""insert into public.bi_carga_controle (arquivo_id, arquivo_nome, modificado_em, md5, status, linhas, concluido_em)
                           values (%s, %s, %s, %s, 'ok', %s, now())""", (arq['id'], arq['nome'], arq['modificado'], arq['md5'], len(cad)))
        log('cadastro: concluído')
    except Exception as ex:  # noqa: BLE001
        registrar_erro(db_url, {'cadastro': arq}, f'cadastro: {type(ex).__name__}: {ex}')
        log(f'cadastro: falha ({type(ex).__name__}); a carga do dia segue')


def main_infobi(a, conn, db_url, fonte, arquivos, mapa, loja_info):
    from carga_infobi import gravar_infobi, ler_abas, preparar, regras_infobi
    spec = mapa['infobi']
    # o arquivo foi renomeado de infobi para data-bi: aceita os dois nomes (e o do mapa) e fica com o mais recente
    # arquivo de cadastro (só a aba transacionadores, com CNPJ e DESDE): link "cadastro" ou arquivo com "cadastro" no nome
    cad_arq = next((x for x in arquivos if x['id'] == 'link:cadastro'), None) or escolher(arquivos, 'cadastro')
    if cad_arq is not None and conn is not None and not a.simular:
        carga_cadastro(conn, db_url, fonte, cad_arq, spec, a.forcar)
    arquivos = [x for x in arquivos if x is not cad_arq]
    cand = [x for x in (escolher(arquivos, n) for n in dict.fromkeys([spec.get('arquivo', 'infobi'), 'data-bi', 'infobi'])) if x]
    arq = max(cand, key=lambda x: x['modificado']) if cand else None
    if arq is None:
        raise SystemExit('arquivo data-bi (ou infobi) não encontrado.')
    if conn is not None and not a.forcar and ja_carregado(conn.cursor(), arq):
        log('arquivo sem alteração desde a última carga; nada a fazer')
        return
    try:
        nome, buf = fonte.baixar(arq)
        dfs = ler_abas(nome, buf, spec)
        regras = regras_infobi(mapa)
        if a.simular:
            v, e, prod, cli = preparar(dfs, regras)
            log(f'simulação: {len(v)} vendas, {len(prod)} produtos, {len(cli)} clientes, {len(e)} itens de estoque '
                f'({int(e["parado"].sum())} parados); nada gravado')
            return
        gravar_infobi(conn, dfs, regras, loja_info, arq)
        log('carga concluída')
        marcar_carga()
    except Exception as ex:  # noqa: BLE001
        if conn is not None and not a.simular:
            registrar_erro(db_url, {'infobi': arq}, f'{type(ex).__name__}: {ex}')
        log(f'falha na carga ({type(ex).__name__}); detalhe registrado em bi_carga_controle')
        sys.exit(1)


if __name__ == '__main__':
    try:
        main()
    except SystemExit:
        raise
    except Exception as ex:  # noqa: BLE001
        # o log do GitHub Actions é público: nunca imprimir traceback, que pode citar valores das planilhas
        log(f'falha inesperada ({type(ex).__name__}); nada foi gravado')
        sys.exit(1)
