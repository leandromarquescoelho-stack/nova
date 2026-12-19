"""Carga do arquivo único (infobi): abas de vendas, vendedores, estoque, catálogo e marcas.

- Vendas: regrava só os dias que mudaram: os últimos JANELA_DIAS (7) dias do arquivo sempre e os mais antigos quando
  o total do dia no arquivo difere do banco. O resto do histórico fica como está (menos escrita em disco).
  Datas antes de CORTE vão resumidas para bi_venda_hist (dia x dimensões x produto x cliente, sem NF).
- Estoque: substituído inteiro a cada carga. Peça parada = tem saldo e a última venda e a última compra
  são mais antigas que regras.dias_parado (padrão 270 dias, o mesmo critério da planilha antiga).
- Códigos fixos: dimensões, produtos (PN) e clientes (CODCLI) mantêm o id já gravado; valores novos
  ganham o próximo número. Produtos, clientes e dimensões que nenhuma linha usa mais são apagados no fim.
- Configuração do painel (meses, lojas, dados_ate) é recalculada a partir do banco depois da carga.

Os nomes das abas e colunas ficam em bi_config.mapa_colunas.infobi (fora deste repositório público), por exemplo:
  {"arquivo": "infobi", "abas": {"vendas": {"aba": "vendas", "colunas": {"data": "DATA", ...}}, ...}}
"""
import io
import json
import re
import time
from datetime import date, datetime, timezone

import pandas as pd

from carga_drive import (DIMS, MESES, PADROES, copiar, datas, log, normaliza, numero, sku_texto, texto, centavos)


def copiar_tab(cur, tabela, df):
    """Como copiar(), para tabelas temporárias (sem o prefixo public)."""
    buf = io.StringIO()
    df.to_csv(buf, index=False, header=False)
    with cur.copy(f"copy {tabela} ({', '.join(df.columns)}) from stdin with (format csv)") as cp:
        cp.write(buf.getvalue())

CORTE = date(2026, 1, 1)  # mesmo limite das constraints de bi_venda_det / bi_venda_hist
# carga incremental: os últimos JANELA_DIAS dias do arquivo são sempre regravados; os mais antigos só quando o total
# do dia no arquivo difere do banco (devolução ou correção lançada com data antiga). Pode mudar em regras.janela_dias.
JANELA_DIAS = 7
# dimensões da venda no arquivo infobi: as da base + condição de pagamento, grupo de cliente, pessoa (F/J) e grupo de peça
DIMS_I = DIMS + ['condicao', 'grupo_cliente', 'pessoa', 'grupo_peca', 'aplicacao', 'curva_gm']
COLS_DET = ['dia', 'mes'] + DIMS_I + ['produto', 'cliente', 'nf', 'qtd', 'fat', 'custo', 'lb']
COLS_HIST = ['dia', 'mes'] + DIMS_I + ['produto', 'cliente', 'qtd', 'fat', 'custo', 'lb']
ATRIB = ('categoria', 'subcategoria', 'marca', 'montadora', 'linha', 'classificacao', 'grupo_peca', 'aplicacao', 'curva_gm')
PESSOA = {'F': 'PESSOA FÍSICA', 'J': 'PESSOA JURÍDICA'}
ABAS_OBRIG = ('vendas', 'estoque', 'catalogo', 'marcas', 'vendedores')
# abas de metas e campanha (opcionais): com erro, a carga segue sem elas
ABAS_METAS = ('lojas', 'meta_lojas', 'meta_vendas_vendedores', 'meta_lb_vendedores', 'maratona', 'maratona_config')
# colunas que podem faltar conforme a versão do arquivo (no formato com a aba transacionadores, os dados do
# cliente e o nome do vendedor saíram da aba vendas)
COLS_OPCIONAIS = {'razao', 'cidade', 'tipo_cliente', 'nome_vendedor', 'equipe', 'codigo_loja', 'subcategoria',
                  'prazo', 'grupo_cliente', 'pessoa', 'funcao', 'grupo_peca', 'aplicacao', 'curva_gm', 'cep',
                  'custo_u', 'clsf', 'origem', 'mva', 'ipi', 'preco_tab', 'cnpj', 'desde'}
# CEP do cliente (zonas da capital): entra pela aba vendas ou transacionadores mesmo sem estar no mapa do banco
# aba his (histórico mensal resumido): colunas fixas
HIS_COLS = ['comp', 'canal', 'loja', 'emitente', 'origem', 'custo', 'fat', 'lb']
CIDADE_CAPITAL = {'SP - SAO PAULO', 'SP - SÃO PAULO', 'SP - SP', 'SAO PAULO', 'SÃO PAULO'}
CEP_NOMES = ('CEP', 'CEP_CLIENTE', 'CEP CLIENTE', 'CEP_CLI', 'NUM_CEP')
# zonas da cidade de São Paulo pela faixa de CEP (Correios): só os 5 primeiros dígitos importam
ZONAS_CEP = ((1000, 1599, 'Centro'), (2000, 2999, 'Norte'), (3000, 3999, 'Leste'), (8000, 8499, 'Leste'),
             (4000, 4999, 'Sul'), (5000, 5899, 'Oeste'))


def zona_cep(cep):
    """'04571-010' -> 'Sul'; CEP fora da capital, incompleto ou vazio -> None."""
    if not isinstance(cep, str):
        return None
    d = ''.join(ch for ch in cep if ch.isdigit())
    if len(d) == 7:  # planilha que guarda o CEP como número perde o zero da frente (01310-100 -> 1310100)
        d = '0' + d
    if len(d) != 8:
        return None
    n = int(d[:5])  # 5 primeiros dígitos: 01310-100 -> 1310
    return next((z for a, b, z in ZONAS_CEP if a <= n <= b), None)


def cep_texto(serie):
    """CEP como texto: número do Excel (1310100.0) vira '1310100'; vazio vira None."""
    def um(x):
        if x is None or (isinstance(x, float) and pd.isna(x)):
            return None
        if isinstance(x, (int, float)):
            return str(int(x)) if float(x).is_integer() else None
        x = str(x).strip()
        return x or None
    return serie.map(um)


def cep8(x):
    """CEP com 8 dígitos ('1310100' -> '01310100'); fora do padrão vira None."""
    if not isinstance(x, str):
        return None
    d = re.sub(r'\D', '', x)
    return d.zfill(8) if 7 <= len(d) <= 8 and int(d) > 0 else None


def ler_abas(nome, buf, spec):
    """Lê todas as abas de uma vez (o arquivo é aberto uma só vez) e renomeia para os nomes padrão."""
    from carga_drive import renomear
    abas = spec['abas']
    faltam = [a for a in ABAS_OBRIG if a not in abas]
    if faltam:
        raise ValueError(f'mapa_colunas.infobi sem as abas {faltam}')
    engine = 'pyxlsb' if nome.lower().endswith('.xlsb') else None
    nomes = {papel: s.get('aba', papel) for papel, s in abas.items()}
    existentes = {normaliza(x): x for x in pd.ExcelFile(buf, engine=engine).sheet_names}
    buf.seek(0)
    faltam = [papel for papel in ABAS_OBRIG if normaliza(nomes[papel]) not in existentes]
    if faltam:
        raise ValueError(f'arquivo sem as abas {faltam}')
    # abas opcionais (ex.: transacionadores) que o arquivo não tiver são ignoradas
    nomes = {papel: existentes[normaliza(a)] for papel, a in nomes.items() if normaliza(a) in existentes}
    # histórico mensal resumido (aba "his", últimos 60 meses): entra mesmo sem estar no mapa do banco
    if 'his' not in nomes and normaliza('his') in existentes:
        nomes['his'] = existentes[normaliza('his')]
    # eventos que afetam a venda (aba "eventos": DATE_EVENT e EVENT): entra mesmo sem estar no mapa do banco
    if 'eventos' not in nomes:
        ev = next((existentes[k] for k in existentes if k in ('EVENTOS', 'EVENTO', 'EVENTS', 'EVENT')), None)
        if ev:
            nomes['eventos'] = ev
    lidas = pd.read_excel(buf, sheet_name=list(nomes.values()), engine=engine)
    out = {}
    for papel, a in nomes.items():
        df = lidas[a]
        reais = {normaliza(c) for c in df.columns}
        if papel == 'his' and papel not in abas:
            falta = [c for c in HIS_COLS if c.upper() not in reais]
            if falta:
                log(f'AVISO his: sem as colunas {falta}; aba ignorada nesta carga')
                continue
            out['his'] = df.rename(columns={c: normaliza(c).lower() for c in df.columns})[HIS_COLS]
            log(f'his: {len(out["his"])} linhas lidas')
            continue
        if papel == 'eventos' and papel not in abas:
            cols = {normaliza(c): c for c in df.columns}
            cd = next((cols[k] for k in ('DATE_EVENT', 'DATA', 'DATA_EVENTO', 'DATE') if k in cols), None)
            ce = next((cols[k] for k in ('EVENT', 'EVENTO', 'DESCRICAO', 'DESCRIÇÃO') if k in cols), None)
            if not cd or not ce:
                log('AVISO eventos: sem as colunas DATE_EVENT e EVENT; aba ignorada nesta carga')
                continue
            out['eventos'] = df[[cd, ce]].set_axis(['dia', 'evento'], axis=1)
            log(f'eventos: {len(out["eventos"])} linhas lidas')
            continue
        # colunas opcionais que mudam entre versões do arquivo: entram só se existirem
        colunas = {k: c for k, c in abas[papel]['colunas'].items()
                   if k not in COLS_OPCIONAIS or (c and normaliza(c) in reais)}
        # aba lojas: a divisão das lojas (R1, R5, R9...) vem da coluna DIVISIONGM quando o arquivo tem
        # aba estoque: pedido pendente (coluna PEND) mesmo sem estar no mapa do banco
        if papel == 'estoque' and 'pend' not in colunas and 'PEND' in reais:
            colunas['pend'] = 'PEND'
        if papel == 'lojas' and 'DIVISIONGM' in reais:
            colunas['divisao'] = 'DIVISIONGM'
        # aba lojas: código GM da loja (CSV de compra da reposição), quando o arquivo tem
        if papel == 'lojas' and 'code_gm' not in colunas and 'CODE_GM' in reais:
            colunas['code_gm'] = 'CODE_GM'
        # aba transacionadores: CNPJ e data de cadastro (DESDE), mesmo sem estar no mapa do banco
        if papel == 'transacionadores':
            for k, col in (('cnpj', 'CNPJ'), ('desde', 'DESDE')):
                if k not in colunas and col in reais:
                    colunas[k] = col
        if papel in ('vendas', 'transacionadores') and 'cep' not in colunas:
            achada = next((c for c in CEP_NOMES if c in reais), None)
            if achada:
                colunas['cep'] = achada
                log(f'{papel}: coluna de CEP encontrada')
        try:
            out[papel] = renomear(df, colunas, papel)
        except ValueError as ex:
            if papel not in ABAS_METAS + ('similar',):
                raise
            log(f'AVISO {papel}: {ex}; aba ignorada nesta carga')
            continue
        log(f'{papel}: {len(out[papel])} linhas lidas')
    return out


def _chave(serie):
    return sku_texto(serie).map(lambda x: normaliza(x) if isinstance(x, str) else x)


def preparar(dfs, regras):
    """Junta catálogo, marcas e vendedores às vendas e prepara o estoque (ainda com textos, sem ids)."""
    vazio = regras['vendedor_vazio']
    v = dfs['vendas'].copy()
    v['data'] = datas(v['data'])
    v = v.dropna(subset=['data'])
    v['sku'] = sku_texto(v['sku'])
    v = v.dropna(subset=['sku'])
    for c in ('fat', 'qtd', 'custo', 'lb'):
        v[c] = numero(v[c]) if c in v else 0.0
    if 'lb' not in dfs['vendas']:
        v['lb'] = v['fat'] - v['custo']
    for c in ('loja', 'canal', 'emitente', 'origem', 'linha', 'tipo_cliente', 'cidade', 'razao', 'grupo_cliente', 'pessoa'):
        v[c] = texto(v[c]) if c in v else None
    v['codcli'] = sku_texto(v['codcli']).fillna('0') if 'codcli' in v else '0'
    v['nf'] = numero(v['nf']).astype('int64') if 'nf' in v else 0

    # aba transacionadores (clientes e também funcionários, pelo código): razão social, município e tipo do cliente
    tra = None
    if 'transacionadores' in dfs:
        tra = dfs['transacionadores'].copy()
        tra['cod'] = _chave(tra['cod'])
        tra = tra.dropna(subset=['cod']).drop_duplicates('cod').set_index('cod')
        cod_v = _chave(v['codcli'])
        for c in ('razao', 'cidade', 'tipo_cliente', 'grupo_cliente', 'pessoa'):
            if c in tra:
                v[c] = v[c].fillna(cod_v.map(texto(tra[c])))
    # tipo do cliente: só existem seguradora e cliente; sem tipo na venda e no cadastro, é cliente (regra do Leandro)
    v['tipo_cliente'] = v['tipo_cliente'].fillna('CLIENTES')
    # CEP do cliente: o da venda; sem ele, o do cadastro (aba transacionadores)
    v['cep'] = cep_texto(v['cep']) if 'cep' in v else None
    if tra is not None and 'cep' in tra:
        v['cep'] = v['cep'].fillna(_chave(v['codcli']).map(cep_texto(tra['cep'])))
    v['pessoa'] = v['pessoa'].map(lambda x: PESSOA.get(normaliza(x), x) if isinstance(x, str) else x)

    # condição de pagamento: código PRAZO da venda -> aba condicao_pagto (no formato antigo o PRAZO já vinha em texto)
    prazo = sku_texto(v['prazo']) if 'prazo' in v else pd.Series(None, index=v.index, dtype=object)
    if 'condicao_pagto' in dfs:
        cp = dfs['condicao_pagto'].copy()
        cp['prazo'] = sku_texto(cp['prazo'])
        cp = cp.dropna(subset=['prazo']).drop_duplicates('prazo').set_index('prazo')
        prazo = prazo.map(texto(cp['condicao'])).fillna(prazo)
    v['condicao'] = prazo

    # vendedor: nome da aba vendedores pelo RE; sem cadastro, o nome da venda sem o número do RE no fim
    ven = dfs['vendedores'].copy()
    ven['re'] = _chave(ven['re'])
    ven = ven.dropna(subset=['re']).drop_duplicates('re').set_index('re')['nome']
    ven = texto(ven)
    re_v = _chave(v['re']) if 're' in v else pd.Series(None, index=v.index)
    nome_v = texto(v['nome_vendedor']) if 'nome_vendedor' in v else pd.Series(None, index=v.index, dtype=object)
    if tra is not None and 'razao' in tra:  # formato novo: o nome do funcionário vem da aba transacionadores pelo RE
        nome_v = nome_v.fillna(re_v.map(texto(tra['razao'])))
    # a venda traz "NOME RE" (ex.: "VENDEDOR ECOMMERCE V-ECOM"): tira o RE do fim
    sufixo = ' ' + re_v.fillna('')
    tem = pd.Series([isinstance(n, str) and r != ' ' and normaliza(n).endswith(r) for n, r in zip(nome_v, sufixo)], index=v.index)
    nome_v = nome_v.where(~tem, [n[:len(n) - len(r)] if t else n for n, r, t in zip(nome_v, sufixo, tem)])
    nome_v = nome_v.str.strip().str.upper()
    v['vendedor'] = re_v.map(ven).fillna(nome_v).fillna(vazio)
    v.attrs['re_vendedor'] = pd.DataFrame({'vendedor': v['vendedor'], 're': re_v})  # RE de cada vendedor (seletor "RE - Nome")

    # catálogo por PN e marcas pela LINHA de cada venda
    cat = dfs['catalogo'].copy()
    cat['sku'] = sku_texto(cat['sku'])
    cat = cat.dropna(subset=['sku']).drop_duplicates('sku').set_index('sku')
    for c in ('categoria', 'subcategoria', 'montadora', 'aplicacao'):
        col = texto(cat[c]) if c in cat else pd.Series(None, index=cat.index)
        v[c] = v['sku'].map(col)
    mar = dfs['marcas'].copy()
    mar['linha'] = texto(mar['linha'])
    mar = mar.dropna(subset=['linha']).drop_duplicates('linha').set_index('linha')
    for c in ('marca', 'classificacao', 'grupo_peca'):
        col = texto(mar[c]) if c in mar else pd.Series(None, index=mar.index)
        v[c] = v['linha'].map(col)
    # curva GM (letra do estoque, igual em todas as lojas): atributo do produto, entra na venda pelo PN
    est0 = dfs['estoque']
    if 'curva_gm' in est0:
        curva = pd.DataFrame({'sku': sku_texto(est0['sku']), 'c': texto(est0['curva_gm'])}).dropna().drop_duplicates('sku').set_index('sku')['c']
    else:
        curva = pd.Series(dtype=object)
    v['curva_gm'] = v['sku'].map(curva)
    for c in DIMS_I:
        v[c] = v[c].fillna('N/D')

    # estoque
    e = dfs['estoque'].copy()
    e['sku'] = sku_texto(e['sku'])
    e = e.dropna(subset=['sku'])
    lojas_v = {normaliza(x): x for x in v['loja'].unique()}
    for de, para in (regras.get('apelidos_loja') or {}).items():
        lojas_v[normaliza(de)] = para
    e['loja'] = texto(e['loja']).fillna('N/D').map(lambda x: lojas_v.get(normaliza(x), x))
    e['linha'] = texto(e['linha']) if 'linha' in e else None
    e['descricao'] = texto(e['descricao']).str.replace(r'\s+', ' ', regex=True) if 'descricao' in e else None
    e['est_fis'] = numero(e['est_fis'])
    e['est_custo'] = numero(e['est_custo']) if 'est_custo' in e else 0.0
    # custo unitário (vale mesmo sem saldo) e classificação fiscal (liga o item às alíquotas da aba clsf)
    e['custo_u'] = numero(e['custo_u']).where(lambda x: x > 0) if 'custo_u' in e else None
    e['clsf'] = texto(e['clsf']).str.strip() if 'clsf' in e else None
    # preço de tabela (coluna TABELA da aba estoque), quando o arquivo traz
    e['preco_tab'] = numero(e['preco_tab']).where(lambda x: x > 0) if 'preco_tab' in e else None
    # pedido pendente: quantidade comprada que não chegou (1000 ou mais = reposição bloqueada no sistema)
    e['pend'] = numero(e['pend']).clip(lower=0) if 'pend' in e else None
    for c in ('dt_ult_vend', 'dt_ult_comp'):
        d = datas(e[c]) if c in e else pd.Series(pd.NaT, index=e.index)
        e[c] = d.where(d >= pd.Timestamp('2000-01-01'))
    # data de referência: a mais recente entre vendas e estoque (o estoque é uma foto do dia da exportação)
    ref = max(v['data'].max(), e[['dt_ult_vend', 'dt_ult_comp']].max().max()).normalize()
    ultimo = e[['dt_ult_vend', 'dt_ult_comp']].max(axis=1)
    dias = (ref - ultimo).dt.days
    e['parado'] = (e['est_fis'] > 0) & (dias.isna() | (dias > int(regras.get('dias_parado', 270))))
    e = e.groupby(['loja', 'sku'], as_index=False).agg(
        est_fis=('est_fis', 'sum'), est_custo=('est_custo', 'sum'), dt_ult_vend=('dt_ult_vend', 'max'),
        dt_ult_comp=('dt_ult_comp', 'max'), parado=('parado', 'any'), linha=('linha', 'first'), descricao=('descricao', 'first'),
        custo_u=('custo_u', 'max'), clsf=('clsf', 'first'), preco_tab=('preco_tab', 'max'), pend=('pend', 'max'))

    # produtos (vendas + estoque): catálogo; linha da venda de maior faturamento, senão a do estoque
    skus = pd.Index(sorted(set(v['sku']) | set(e['sku'])))
    g = v.groupby(['sku', 'linha'])['fat'].sum().reset_index().sort_values(['sku', 'fat'], ascending=[True, False])
    linha_p = g.drop_duplicates('sku').set_index('sku')['linha']
    linha_p = linha_p.reindex(skus).fillna(e.dropna(subset=['linha']).drop_duplicates('sku').set_index('sku')['linha'])
    prod = pd.DataFrame(index=skus)
    prod['linha'] = linha_p
    for c in ('categoria', 'subcategoria', 'montadora', 'aplicacao'):
        prod[c] = texto(cat[c]).reindex(skus) if c in cat else None
    prod['curva_gm'] = curva.reindex(skus)
    for c in ('marca', 'classificacao', 'grupo_peca'):
        prod[c] = prod['linha'].map(texto(mar[c])) if c in mar else None
    for c in ATRIB:
        prod[c] = prod[c].fillna('N/D')
    prod['nome'] = e.dropna(subset=['descricao']).drop_duplicates('sku').set_index('sku')['descricao'].reindex(skus)

    # clientes: dados da venda mais recente de cada código
    cli = v.sort_values('data').groupby('codcli').agg(razao=('razao', 'last'), tipo_cliente=('tipo_cliente', 'last'),
                                                      cidade=('cidade', 'last'), cep=('cep', 'last'))
    # zona só para cliente da capital: CEP na faixa da capital e município São Paulo (cadastro com CEP e cidade
    # divergentes fica sem zona, para não misturar cliente de outra cidade nas zonas)
    capital = cli['cidade'].map(lambda x: isinstance(x, str) and normaliza(x) in CIDADE_CAPITAL)
    cli['zona'] = cli['cep'].map(zona_cep).where(capital)
    cli.attrs['tem_cep'] = bool(v['cep'].notna().any())
    # CEP do cadastro de todos os transacionadores: completa o CEP de clientes sem venda neste arquivo
    if 'transacionadores' in dfs and 'cep' in dfs['transacionadores']:
        t = dfs['transacionadores']
        cc = pd.DataFrame({'codcli': sku_texto(t['cod']), 'cep': cep_texto(t['cep']).map(cep8)}).dropna()
        cli.attrs['cep_cadastro'] = cc.drop_duplicates('codcli')
    return v, e, prod, cli


def cadastro_clientes(dfs):
    """Aba transacionadores -> codcli, cnpj (só 14 dígitos; CPF não é guardado), desde (data de cadastro), razão.
    None quando o arquivo não traz CNPJ nem DESDE."""
    t = dfs.get('transacionadores')
    if t is None or not ({'cnpj', 'desde'} & set(t.columns)):
        return None
    out = pd.DataFrame({'codcli': sku_texto(t['cod'])})
    if 'cnpj' in t:
        c = sku_texto(t['cnpj']).fillna('').str.replace(r'\D', '', regex=True)
        if t['cnpj'].dtype.kind in 'if':   # número: o Excel come os zeros à esquerda
            c = c.where(~c.str.len().between(12, 13), c.str.zfill(14))
        out['cnpj'] = c.where((c.str.len() == 14) & (c != '0' * 14))
    else:
        out['cnpj'] = None
    if 'desde' in t:
        d = datas(t['desde'])
        ok = (d >= pd.Timestamp('1950-01-01')) & (d <= pd.Timestamp(date.today()) + pd.Timedelta(days=1))
        out['desde'] = d.where(ok).dt.date
    else:
        out['desde'] = None
    out['razao'] = texto(t['razao']) if 'razao' in t else None
    return out.dropna(subset=['codcli']).drop_duplicates('codcli', keep='last')


def gravar_cadastro(cur, cad):
    """Acrescenta e atualiza o cadastro (bi_cadastro); nunca apaga, para guardar a carga histórica com mais clientes."""
    cur.execute('create temp table _cad (codcli text, cnpj text, desde date, razao text) on commit drop')
    copiar_tab(cur, '_cad', cad[['codcli', 'cnpj', 'desde', 'razao']])
    cur.execute("""insert into public.bi_cadastro as b (codcli, cnpj, desde, razao)
                   select codcli, cnpj, desde, razao from _cad
                   on conflict (codcli) do update set cnpj = coalesce(excluded.cnpj, b.cnpj), desde = coalesce(excluded.desde, b.desde),
                                                      razao = coalesce(excluded.razao, b.razao)
                   where (b.cnpj, b.desde, b.razao) is distinct from
                         (coalesce(excluded.cnpj, b.cnpj), coalesce(excluded.desde, b.desde), coalesce(excluded.razao, b.razao))""")
    log(f"cadastro: {len(cad)} transacionadores no arquivo ({int(cad['cnpj'].notna().sum())} com CNPJ, "
        f"{int(cad['desde'].notna().sum())} com data de cadastro); {cur.rowcount} novos ou alterados")


def equipes_vendedores(dfs):
    """Vendedor -> equipe e função (aba vendedores). Equipe com código de loja (U000xx) vira o nome da loja."""
    ven = dfs['vendedores']
    if 'equipe' not in ven:
        return pd.DataFrame(columns=['vendedor', 'equipe', 'funcao'])
    eq = pd.DataFrame({'vendedor': texto(ven['nome']), 'equipe': texto(ven['equipe']),
                       'funcao': texto(ven['funcao']) if 'funcao' in ven else None}).dropna(subset=['vendedor'])
    eq = eq[eq['equipe'].notna() | eq['funcao'].notna()]
    eq = eq.drop_duplicates('vendedor')
    est = dfs['estoque']
    if 'codigo_loja' in est:
        cod = pd.DataFrame({'c': texto(est['codigo_loja']), 'n': texto(est['loja'])}).dropna().drop_duplicates('c')
        nomes = dict(zip(cod['c'], cod['n']))
        eq['equipe'] = eq['equipe'].map(lambda x: nomes.get(x, x))
    return eq


# ---------------------------------------------------------------- códigos fixos
def ids_dims(cur, valores):
    """valores = {tipo: set(textos)} -> {tipo: {texto: id}}, mantendo os ids já gravados e acrescentando os novos."""
    cur.execute('select tipo, id, valor from public.bi_dim')
    atual = {}
    for tipo, id_, valor in cur.fetchall():
        atual.setdefault(tipo, {})[valor] = id_
    novos = []
    for tipo, vals in valores.items():
        m = atual.setdefault(tipo, {})
        prox = max(m.values(), default=0) + 1
        for x in sorted(vals - set(m)):
            m[x] = prox
            novos.append((tipo, prox, x))
            prox += 1
        if prox > 32000:
            raise ValueError(f'dimensão {tipo} com valores demais para o painel')
    if novos:
        cur.executemany('insert into public.bi_dim (tipo, id, valor) values (%s, %s, %s)', novos)
    return atual, len(novos)


def ids_chave(cur, tabela, coluna, chaves):
    cur.execute(f'select {coluna}, id from public.{tabela}')
    atual = dict(cur.fetchall())
    prox = max(atual.values(), default=0) + 1
    for k in sorted(set(chaves) - set(atual)):
        atual[k] = prox
        prox += 1
    return atual


# ---------------------------------------------------------------- gravação
def _mes(serie):
    return datas(serie).dt.to_period('M').dt.to_timestamp().dt.date


def _tem(cur, tabela):
    cur.execute('select to_regclass(%s) is not null', (tabela,))
    return cur.fetchone()[0]


def gravar_metas(cur, dfs):
    """Abas lojas, meta_lojas, meta_vendas_vendedores, meta_lb_vendedores, maratona e maratona_config."""
    lojas = {}
    if 'lojas' in dfs and _tem(cur, 'public.bi_loja'):
        t = dfs['lojas'].copy()
        t['codigo'] = texto(t['codigo']).str.upper()
        t['nome'] = texto(t['nome']).map(lambda x: normaliza(x) if isinstance(x, str) else x)
        t = t.dropna(subset=['codigo', 'nome']).drop_duplicates('codigo')
        for c in ('regiao', 'divisao'):
            t[c] = texto(t[c]) if c in t else None
        cols = ['codigo', 'nome', 'regiao', 'divisao']
        cur.execute("select exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'bi_loja' and column_name = 'code_gm')")
        if 'code_gm' in t and cur.fetchone()[0]:
            # número do Excel (12345.0) vira texto sem o ".0"
            t['code_gm'] = t['code_gm'].map(lambda x: str(int(x)) if isinstance(x, float) and x == x and x.is_integer() else x)
            t['code_gm'] = texto(t['code_gm'])
            cols.append('code_gm')
            log(f'lojas: código GM em {int(t["code_gm"].notna().sum())} de {len(t)}')
        cur.execute('delete from public.bi_loja')
        copiar(cur, 'bi_loja', t[cols])
        lojas = dict(zip(t['codigo'], t['nome']))
        log(f'lojas: {len(t)}')
    # metas mensais das lojas -> bi_objetivo (chave = nome da loja no atacado, ECOMMERCE no e-commerce)
    cur.execute("select exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'bi_objetivo' and column_name = 'origem')")
    if 'meta_lojas' in dfs and cur.fetchone()[0]:
        t = dfs['meta_lojas'].copy()
        canal = texto(t['canal_loja']).fillna('').str.upper()
        cod = texto(t['loja']).fillna('').str.upper()
        t['chave'] = [('ECOMMERCE' if c.startswith('ECOMMERCE') or k == 'ECOMMERCE' else lojas.get(k)) for c, k in zip(canal, cod)]
        sem = sorted(set(cod[t['chave'].isna()]))
        if sem:
            log(f'AVISO meta_lojas: código de loja sem nome na aba lojas: {sem}')
        t['mes'] = _mes(t['mes'])
        t['meta'] = numero(t['meta'])
        t = t.dropna(subset=['chave', 'mes'])
        t = t[t['meta'] >= 0].drop_duplicates(['mes', 'chave'], keep='last')
        cur.execute("delete from public.bi_objetivo where origem = 'planilha'")
        cur.executemany("""insert into public.bi_objetivo (mes, chave, valor, origem, atualizado_por) values (%s, %s, %s, 'planilha', null)
                           on conflict (mes, chave) do update set valor = excluded.valor, origem = 'planilha',
                           atualizado_por = null, atualizado_em = now()""",
                        [(m, c, float(v)) for m, c, v in t[['mes', 'chave', 'meta']].itertuples(index=False)])
        log(f'metas das lojas: {len(t)} (mês x loja)')
    # metas dos vendedores: venda por dia e % de LB, por RE e mês
    if ('meta_vendas_vendedores' in dfs or 'meta_lb_vendedores' in dfs) and _tem(cur, 'public.bi_meta_vend'):
        partes = []
        for papel, col in (('meta_vendas_vendedores', 'venda_dia'), ('meta_lb_vendedores', 'lb')):
            if papel not in dfs:
                continue
            t = dfs[papel].copy()
            t['re'] = sku_texto(t['re']).astype(str).str.strip()
            t['mes'] = _mes(t['mes'])
            t[col] = numero(t['meta'])
            t = t[(t['re'] != '') & (t['re'] != 'nan')].dropna(subset=['mes']).drop_duplicates(['re', 'mes'], keep='last')
            partes.append(t[['re', 'mes', col]].set_index(['re', 'mes']))
        m = pd.concat(partes, axis=1).reset_index()
        for col in ('venda_dia', 'lb'):
            if col not in m:
                m[col] = None
        # loja do vendedor (coluna da loja na aba vendedores -> nome na aba lojas)
        ven = dfs.get('vendedores')
        if ven is not None and 'codigo_loja' in ven and lojas:
            rl = dict(zip(sku_texto(ven['re']).astype(str).str.strip(), texto(ven['codigo_loja']).str.upper()))
            m['loja'] = m['re'].map(lambda r: lojas.get(rl.get(r)))
        else:
            m['loja'] = None
        cur.execute('delete from public.bi_meta_vend')
        copiar(cur, 'bi_meta_vend', m[['re', 'mes', 'venda_dia', 'lb', 'loja']])
        log(f'metas dos vendedores: {len(m)} (RE x mês)')
    # maratona: pontos e crescimento por mês (bi_maratona_peso) e linha do mês (bi_maratona_cfg); mes = (ano-2000)*100 + mês
    if 'maratona_config' in dfs and _tem(cur, 'public.bi_maratona_peso'):
        t = dfs['maratona_config'].copy()
        t['cod'] = texto(t['loc']).str.upper()
        d = pd.to_datetime(_mes(t['mes']))
        t['mes'] = ((d.dt.year - 2000) * 100 + d.dt.month).astype('Int64')
        t = t.dropna(subset=['cod', 'mes']).drop_duplicates(['cod', 'mes'], keep='last')
        cur.execute('select cod from public.bi_maratona_cat')
        cats = {r[0] for r in cur.fetchall()}
        fora = sorted(set(t['cod']) - cats)
        if fora:
            log(f'AVISO maratona_config: categorias que o site ainda não conhece (ficam de fora): {fora}')
        t = t[t['cod'].isin(cats)]
        t['pontos'] = numero(t['pontos']).round().astype(int)
        t['cresc'] = numero(t['crescimento']).round(4)
        cur.execute('delete from public.bi_maratona_peso')
        copiar(cur, 'bi_maratona_peso', t[['cod', 'mes', 'pontos', 'cresc']])
        lin = t.assign(linha=texto(t['cod_lin']).str.upper() if 'cod_lin' in t else None).dropna(subset=['linha'])
        lin = lin.drop_duplicates('mes', keep='last')
        cur.execute('delete from public.bi_maratona_cfg')
        cur.executemany('insert into public.bi_maratona_cfg (mes, linha_mes) values (%s, %s)',
                        [(int(m), l) for m, l in lin[['mes', 'linha']].itertuples(index=False)])
        log(f'maratona: pesos de {t["mes"].nunique()} meses, linha do mês em {len(lin)}')


def gravar_his(cur, h):
    """Aba his: faturamento, custo e LB por mês x canal x loja x emitente x origem (últimos 60 meses). Troca a tabela inteira."""
    t = pd.DataFrame({'comp': datas(h['comp'])})
    t = t.assign(comp=t['comp'].dt.to_period('M').dt.to_timestamp())
    for c in ('canal', 'loja', 'emitente', 'origem'):
        t[c] = texto(h[c]).str.strip().fillna('N/D')
    for c in ('custo', 'fat', 'lb'):
        t[c] = numero(h[c]).fillna(0)
    t = t.dropna(subset=['comp']).groupby(['comp', 'canal', 'loja', 'emitente', 'origem'], as_index=False)[['custo', 'fat', 'lb']].sum()
    for c in ('custo', 'fat', 'lb'):
        t[c] = t[c].round(2)
    t['comp'] = t['comp'].dt.strftime('%Y-%m-%d')
    cur.execute('delete from public.bi_venda_mes')
    copiar(cur, 'bi_venda_mes', t)
    log(f'histórico mensal: {len(t)} linhas, {t["comp"].min()} a {t["comp"].max()}')


def gravar_eventos(cur, ev):
    """Aba eventos: data e descrição do evento que afetou a venda. Troca a tabela inteira."""
    t = pd.DataFrame({'dia': datas(ev['dia']), 'evento': texto(ev['evento'])}).dropna()
    t['evento'] = t['evento'].str.slice(0, 200)
    t = t.drop_duplicates(['dia', 'evento']).sort_values('dia')
    t['dia'] = t['dia'].dt.strftime('%Y-%m-%d')
    cur.execute('delete from public.bi_evento')
    copiar(cur, 'bi_evento', t)
    log(f'eventos: {len(t)} gravados')


def gravar_similares(cur, sim):
    """Aba similares: pares PN ~ SIMILAR (troca inteira). O banco completa o sentido contrário e calcula o tipo do par."""
    # mesma normalização do PN do produto (bi_produto.pn), para o par ligar com vendas e estoque
    t = pd.DataFrame({'pn': _chave(sim['pn']), 'sim': _chave(sim['sim']),
                      'descricao': texto(sim['descricao']) if 'descricao' in sim else None})
    t = t.dropna(subset=['pn', 'sim'])
    t = t[t['pn'] != t['sim']].drop_duplicates(['pn', 'sim'])
    if 'descricao' in t:
        t['descricao'] = t['descricao'].str.slice(0, 200)
    cur.execute('delete from public.bi_similar')
    copiar(cur, 'bi_similar', t)
    cur.execute('select private.bi_similar_ajustar()')
    log(f'similares: {len(t)} pares lidos')


def gravar_estoque(cur, est):
    """Troca o estoque gravando só o que mudou (loja x produto): apaga o que saiu, atualiza o que mudou e insere o novo.
    Com loja x produto repetido no arquivo, volta para a troca inteira."""
    if est.duplicated(['loja', 'produto']).any():
        cur.execute('delete from public.bi_estoque')
        copiar(cur, 'bi_estoque', est)
        log('estoque: trocado inteiro (loja x produto repetido no arquivo)')
        return
    cols = list(est.columns)
    val = [c for c in cols if c not in ('loja', 'produto')]
    cur.execute('create temp table _e (like public.bi_estoque) on commit drop')
    copiar_tab(cur, '_e', est)
    cur.execute('create index on _e (loja, produto)')
    cur.execute('analyze _e')
    cur.execute("""delete from public.bi_estoque b
                   where not exists (select 1 from _e t where t.loja = b.loja and t.produto = b.produto)""")
    apagados = cur.rowcount
    cur.execute(f"""update public.bi_estoque b set {', '.join(f'{c} = t.{c}' for c in val)}
                    from _e t where t.loja = b.loja and t.produto = b.produto
                     and ({', '.join(f'b.{c}' for c in val)}) is distinct from ({', '.join(f't.{c}' for c in val)})""")
    mudados = cur.rowcount
    cur.execute(f"""insert into public.bi_estoque ({', '.join(cols)}) select {', '.join(cols)} from _e t
                    where not exists (select 1 from public.bi_estoque b where b.loja = t.loja and b.produto = t.produto)""")
    log(f'estoque: {mudados} itens mudaram, {cur.rowcount} novos, {apagados} saíram (de {len(est)})')


def assinatura_dias(df):
    """Assinatura de cada dia: somas de qtd, fat, custo e lb e uma soma ponderada pelos códigos (produto, cliente,
    vendedor, loja), que muda se uma venda trocar de produto, cliente, vendedor ou loja mesmo com o total igual.
    Não depende de como as linhas estão agrupadas (bi_venda_hist guarda o dia resumido). Inteiros exatos do Python."""
    if not len(df):
        return {}
    o = lambda c: df[c].astype(object)
    peso = o('fat') * o('produto') + o('qtd') * o('cliente') + o('lb') * o('vendedor') + o('custo') * o('loja')
    t = pd.DataFrame({'dia': df['dia'], 'q': o('qtd'), 'f': o('fat'), 'c': o('custo'), 'l': o('lb'), 'p': peso})
    return {d: tuple(int(x) for x in r) for d, *r in t.groupby('dia', sort=False)[['q', 'f', 'c', 'l', 'p']].sum().itertuples()}


def assinatura_banco(cur, ini, fim):
    """A mesma assinatura de assinatura_dias(), calculada no banco para os dias de ini a fim (uma leitura só)."""
    cur.execute("""select dia, sum(qtd), sum(fat), sum(custo), sum(lb),
                          sum(fat::numeric * produto + qtd::numeric * cliente + lb::numeric * vendedor + custo::numeric * loja)
                   from public.bi_venda where dia between %s and %s group by dia""", (ini, fim))
    return {d: tuple(int(x) for x in r) for d, *r in cur.fetchall()}


def dias_para_regravar(cur, out, ini, fim, janela):
    """Dias do período do arquivo que precisam ser regravados: os últimos `janela` dias, os que só existem de um lado
    e os que têm total diferente entre o arquivo e o banco."""
    corte = fim - pd.Timedelta(days=janela - 1).to_pytimedelta()
    arq = assinatura_dias(out)
    ban = assinatura_banco(cur, ini, corte - pd.Timedelta(days=1).to_pytimedelta()) if corte > ini else {}
    dias = {d for d in arq if d >= corte}
    for d in set(arq) | set(ban):
        if d < corte and arq.get(d) != ban.get(d):
            dias.add(d)
    # dias recentes que estão no banco mas sumiram do arquivo também saem
    cur.execute('select distinct dia from public.bi_venda_det where dia between %s and %s', (max(corte, ini), fim))
    dias |= {d for (d,) in cur.fetchall()}
    return sorted(dias), sum(1 for d in dias if d < corte)


def usos_venda(cur):
    """Uma leitura só de bi_venda com tudo o que a limpeza precisa: códigos usados de cada dimensão, produtos,
    clientes e os pares vendedor x loja. Fica na tabela temporária _uso (tipo, id, id2)."""
    sets = ', '.join(f'({c})' for c in DIMS_I + ['produto', 'cliente']) + ', (vendedor, loja)'
    cols = DIMS_I + ['produto', 'cliente']
    tipo = ' '.join(f"when grouping({c}) = 0 then '{c}'" for c in cols)
    idc = ' '.join(f'when grouping({c}) = 0 then {c}' for c in cols)
    cur.execute("set local work_mem = '64MB'")
    cur.execute('create temp table _uso (tipo text, id int, id2 int) on commit drop')
    cur.execute(f"""insert into _uso
                    select case when grouping(vendedor) = 0 and grouping(loja) = 0 then 'vendedor_loja' {tipo} end,
                           case when grouping(vendedor) = 0 and grouping(loja) = 0 then vendedor {idc} end,
                           case when grouping(vendedor) = 0 and grouping(loja) = 0 then loja end
                    from public.bi_venda group by grouping sets ({sets})""")
    cur.execute('create index on _uso (tipo, id)')
    cur.execute('analyze _uso')


def gravar_infobi(conn, dfs, regras, loja_info_atual, arq):
    agora = datetime.now(timezone.utc).isoformat()
    v, e, prod, cli = preparar(dfs, regras)
    ini, fim = v['data'].min().date(), v['data'].max().date()
    log(f'vendas do arquivo: {len(v)} linhas, {(fim - ini).days + 1} dias')

    with conn.transaction():
        cur = conn.cursor()
        cur.execute("""insert into public.bi_carga_controle (arquivo_id, arquivo_nome, modificado_em, md5, status)
                       values (%s, %s, %s, %s, 'processando') returning id""",
                    (arq['id'], arq['nome'], arq['modificado'], arq['md5']))
        id_carga = cur.fetchone()[0]

        valores = {t: set(v[t].unique()) for t in DIMS_I}
        ven_eq = equipes_vendedores(dfs)
        valores['equipe'] = set(ven_eq['equipe'].dropna())
        valores['funcao'] = set(ven_eq['funcao'].dropna())
        for t in ATRIB:
            valores[t] |= set(prod[t].unique())
        valores['loja'] |= set(e['loja'].unique())
        # zona da capital (pelo CEP): só quando o banco já tem a coluna e o arquivo trouxe CEP
        cur.execute("""select exists (select 1 from information_schema.columns
                       where table_schema = 'public' and table_name = 'bi_cliente' and column_name = 'zona')""")
        com_zona = cur.fetchone()[0]
        usar_zona = com_zona and cli.attrs.get('tem_cep', False)
        if usar_zona:
            valores['zona'] = set(cli['zona'].dropna())
            log(f"CEP: {int(cli['cep'].notna().sum())} de {len(cli)} clientes com CEP; {int(cli['zona'].notna().sum())} com zona da capital")
        elif cli.attrs.get('tem_cep', False):
            log('CEP: o banco ainda não tem a coluna de zona; zonas ignoradas nesta carga')
        dims, n_novos = ids_dims(cur, valores)

        # produtos: insere os novos e atualiza os atributos dos que vieram no arquivo (nome só se o estoque trouxe)
        pid = ids_chave(cur, 'bi_produto', 'pn', prod.index)
        p = pd.DataFrame({'id': prod.index.map(pid), 'pn': prod.index, 'nome': prod['nome']})
        for c in ATRIB:
            p[c] = prod[c].map(dims[c]).astype('int64')
        cur.execute('create temp table _p (like public.bi_produto) on commit drop')
        copiar_tab(cur, '_p', p)
        # só os produtos que mudaram (regravar todos a cada carga gerava escrita em disco à toa)
        cur.execute(f"""update public.bi_produto b set nome = coalesce(t.nome, b.nome), {', '.join(f'{c} = t.{c}' for c in ATRIB)}
                        from _p t where b.id = t.id
                         and (b.nome, {', '.join(f'b.{c}' for c in ATRIB)}) is distinct from
                             (coalesce(t.nome, b.nome), {', '.join(f't.{c}' for c in ATRIB)})""")
        cur.execute(f"""insert into public.bi_produto (id, pn, nome, {', '.join(ATRIB)})
                        select id, pn, coalesce(nome, pn), {', '.join(ATRIB)} from _p t
                        where not exists (select 1 from public.bi_produto b where b.id = t.id)""")

        # clientes
        cid = ids_chave(cur, 'bi_cliente', 'codcli', cli.index)
        c = pd.DataFrame({'id': cli.index.map(cid), 'codcli': cli.index, 'razao': cli['razao'],
                          'tipo_cliente': cli['tipo_cliente'].fillna('CLIENTES').map(dims['tipo_cliente']).astype('int64'),
                          'cidade': cli['cidade'].fillna('N/D').map(dims['cidade']).astype('int64')})
        if usar_zona:
            c['zona'] = cli['zona'].map(dims['zona']).astype('Int64')
        # CEP do cliente (mapa por bairro): só quando o banco já tem a coluna
        cur.execute("""select exists (select 1 from information_schema.columns
                       where table_schema = 'public' and table_name = 'bi_cliente' and column_name = 'cep')""")
        usar_cep = cur.fetchone()[0] and cli.attrs.get('tem_cep', False)
        if usar_cep:
            c['cep'] = cli['cep'].map(cep8)
        cur.execute('create temp table _c (like public.bi_cliente) on commit drop')
        copiar_tab(cur, '_c', c)
        z = (', zona = t.zona' if usar_zona else '') + (', cep = coalesce(t.cep, b.cep)' if usar_cep else '')
        za = (', b.zona' if usar_zona else '') + (', b.cep' if usar_cep else '')
        zn = (', t.zona' if usar_zona else '') + (', coalesce(t.cep, b.cep)' if usar_cep else '')
        # só os clientes que mudaram
        cur.execute(f"""update public.bi_cliente b set razao = coalesce(t.razao, b.razao), tipo_cliente = t.tipo_cliente,
                        cidade = t.cidade{z} from _c t where b.id = t.id
                         and (b.razao, b.tipo_cliente, b.cidade{za}) is distinct from
                             (coalesce(t.razao, b.razao), t.tipo_cliente, t.cidade{zn})""")
        zc = (', zona' if usar_zona else '') + (', cep' if usar_cep else '')
        cur.execute(f"""insert into public.bi_cliente (id, codcli, razao, tipo_cliente, cidade{zc})
                        select id, codcli, razao, tipo_cliente, cidade{zc} from _c t
                        where not exists (select 1 from public.bi_cliente b where b.id = t.id)""")
        cc = cli.attrs.get('cep_cadastro')
        if usar_cep and cc is not None and len(cc):
            cur.execute('create temp table _cc (codcli text, cep text) on commit drop')
            copiar_tab(cur, '_cc', cc)
            cur.execute("""update public.bi_cliente b set cep = t.cep from _cc t
                           where b.codcli = t.codcli and b.cep is distinct from t.cep and b.cep is null""")
            log(f'CEP do cadastro: {cur.rowcount} clientes sem venda no arquivo receberam CEP')

        # cadastro dos clientes (CNPJ e data de cadastro), quando o banco já tem a tabela e o arquivo trouxe as colunas
        cad = cadastro_clientes(dfs)
        if cad is not None:
            # sem a tabela ou sem permissão do usuário da carga: segue sem o cadastro (a carga do dia não pode parar)
            cur.execute("""select to_regclass('public.bi_cadastro') is not null
                             and has_table_privilege('public.bi_cadastro', 'SELECT, INSERT, UPDATE')""")
            if cur.fetchone()[0]:
                gravar_cadastro(cur, cad)
            else:
                log('cadastro: o banco ainda não tem a tabela bi_cadastro ou a permissão da carga; CNPJ e DESDE ficam para a próxima carga')

        # vendas do período do arquivo
        out = pd.DataFrame({'dia': v['data'].dt.date, 'mes': (v['data'].dt.year - 2000) * 100 + v['data'].dt.month})
        for t in DIMS_I:
            out[t] = v[t].map(dims[t]).astype('int64')
        out['produto'] = v['sku'].map(pid).astype('int64')
        out['cliente'] = v['codcli'].map(cid).astype('int64')
        out['nf'] = v['nf']
        out['qtd'] = v['qtd'].round().astype('int64')
        for col in ('fat', 'custo', 'lb'):
            out[col] = centavos(v[col])
        # retenção (private.bi_reter_vendas): datas antes do limite não voltam para o banco
        cur.execute("select (valor->>'inicio')::date from public.bi_config where chave = 'retencao'")
        rt = cur.fetchone()
        if rt and rt[0] and (out['dia'] < rt[0]).any():
            log(f'retenção: {int((out["dia"] < rt[0]).sum())} linhas antes de {rt[0]} ficam fora do banco')
            out = out[out['dia'] >= rt[0]]
        # meses resumidos por mês (private.bi_mensalizar_vendas): datas antes do limite também não são regravadas
        cur.execute("select (valor->>'ate')::date from public.bi_config where chave = 'mensal'")
        mz = cur.fetchone()
        if mz and mz[0] and (out['dia'] < mz[0]).any():
            log(f'resumo mensal: {int((out["dia"] < mz[0]).sum())} linhas antes de {mz[0]} já estão resumidas por mês no banco')
            out = out[out['dia'] >= mz[0]]
        if mz and mz[0] and ini < mz[0]:
            ini = mz[0]   # a comparação com o banco também começa no limite (o dia 1º dos meses resumidos não é apagado)
        # incremental: só os dias que mudaram (os últimos JANELA_DIAS sempre); o resto do banco fica como está
        janela = int(regras.get('janela_dias') or JANELA_DIAS)
        dias, antigos = dias_para_regravar(cur, out, ini, fim, janela)
        log(f'dias regravados: {len(dias)} de {(fim - ini).days + 1} (últimos {janela} dias + {antigos} dias antigos com diferença)')
        if dias:
            cur.execute('delete from public.bi_venda_det where dia = any(%s)', (dias,))
            cur.execute('delete from public.bi_venda_hist where dia = any(%s)', (dias,))
        out = out[out['dia'].isin(set(dias))]
        # meses arquivados (private.bi_arquivar_vendas) ficam só no histórico: o limite anda com o arquivamento
        cur.execute("select (valor->>'corte')::date from public.bi_config where chave = 'arquivo'")
        ca = cur.fetchone()
        corte = max(CORTE, ca[0]) if ca and ca[0] else CORTE
        det = out[out['dia'] >= corte]
        hist = out[out['dia'] < corte].groupby(COLS_HIST[:-4], as_index=False)[['qtd', 'fat', 'custo', 'lb']].sum()
        for df, nome in ((det, 'det'), (hist, 'hist')):
            if len(df) and df[['fat', 'custo', 'lb', 'qtd']].abs().max().max() >= 2**31:
                raise ValueError(f'valor acima do limite da base ({nome})')
        if len(det):
            copiar(cur, 'bi_venda_det', det[COLS_DET])
        if len(hist):
            copiar(cur, 'bi_venda_hist', hist[COLS_HIST])
        log(f'vendas gravadas: {len(det)} detalhadas, {len(hist)} resumidas (de {int((out["dia"] < corte).sum())} linhas)')

        # estoque inteiro, só quando o arquivo é o mais recente (um arquivo de anos anteriores não mexe no estoque atual)
        cur.execute('select max(dia) from public.bi_venda')
        ultimo = cur.fetchone()[0]
        trocar_estoque = ultimo is None or fim >= ultimo
        if not trocar_estoque:
            log('arquivo de período anterior: estoque atual mantido')
            e = e.iloc[0:0]
        est = pd.DataFrame({'loja': e['loja'].map(dims['loja']).astype('int64'), 'produto': e['sku'].map(pid).astype('int64'),
                            'est_fis': e['est_fis'].round(3), 'custo': e['est_custo'].round(2),
                            'dt_ult_vend': e['dt_ult_vend'].dt.strftime('%Y-%m-%d'),
                            'dt_ult_comp': e['dt_ult_comp'].dt.strftime('%Y-%m-%d'), 'parado': e['parado'].astype(bool)})
        # colunas novas (custo unitário e classificação fiscal): só quando o banco já tem
        cur.execute("""select array_agg(column_name::text) from information_schema.columns
                       where table_schema = 'public' and table_name = 'bi_estoque' and column_name in ('custo_u', 'clsf', 'preco_tab', 'pend')""")
        novas = cur.fetchone()[0] or []
        if 'custo_u' in novas:
            est['custo_u'] = pd.to_numeric(e['custo_u'], errors='coerce').round(4)
        if 'clsf' in novas:
            est['clsf'] = e['clsf']
        if 'preco_tab' in novas:
            est['preco_tab'] = pd.to_numeric(e['preco_tab'], errors='coerce').round(4)
        if 'pend' in novas:
            est['pend'] = pd.to_numeric(e['pend'], errors='coerce').round(3)
        if trocar_estoque:
            gravar_estoque(cur, est)
            # foto do estoque do dia (comparação com o dia anterior em Vendas Hoje); banco sem a função: segue sem ela
            cur.execute("select to_regprocedure('private.bi_estoque_foto()') is not null")
            if cur.fetchone()[0]:
                cur.execute('select private.bi_estoque_foto()')
                log(f'foto do estoque: {cur.fetchone()[0]} itens')
            if novas:
                log(f'estoque: custo unitário em {int(est["custo_u"].notna().sum()) if "custo_u" in est else 0} itens, '
                    f'classificação fiscal em {int(est["clsf"].notna().sum()) if "clsf" in est else 0}, '
                    f'preço de tabela em {int(est["preco_tab"].notna().sum()) if "preco_tab" in est else 0}')
        # alíquotas por classificação fiscal (aba clsf), quando o arquivo e o banco têm
        cur.execute("select to_regclass('public.bi_clsf') is not null")
        if trocar_estoque and 'clsf' in dfs and cur.fetchone()[0]:
            t = dfs['clsf'].copy()
            t['codigo'] = texto(t['codigo']).str.strip()
            t = t.dropna(subset=['codigo']).drop_duplicates('codigo')
            tab = pd.DataFrame({'codigo': t['codigo']})
            for c in ('pis', 'cofins', 'icms', 'ipi', 'mva'):
                tab[c] = numero(t[c]).round(6) if c in t else 0.0
            tab['origem'] = texto(t['origem']) if 'origem' in t else None
            cur.execute('delete from public.bi_clsf')
            copiar(cur, 'bi_clsf', tab)
            log(f'classificações fiscais: {len(tab)}')

        # similares (aba similares: PN ~ SIMILAR): troca inteira, quando o arquivo e o banco têm
        if trocar_estoque and 'similar' in dfs:
            cur.execute("""select to_regclass('public.bi_similar') is not null
                              and has_table_privilege('public.bi_similar', 'insert, delete')""")
            if cur.fetchone()[0]:
                gravar_similares(cur, dfs['similar'])
            else:
                log('AVISO similares: banco sem a tabela bi_similar ou sem permissão; similares ficam para a próxima carga')

        # histórico mensal resumido (aba his): troca inteira, quando o arquivo e o banco têm
        # (banco sem a tabela ou sem permissão para a carga: segue sem o histórico, em vez de derrubar a carga)
        cur.execute("""select to_regclass('public.bi_venda_mes') is not null
                          and has_table_privilege('public.bi_venda_mes', 'insert, delete')""")
        if trocar_estoque and 'his' in dfs:
            if cur.fetchone()[0]:
                gravar_his(cur, dfs['his'])
            else:
                log('AVISO his: banco sem a tabela bi_venda_mes ou sem permissão; histórico mensal fica para a próxima carga')

        # eventos (aba opcional): troca inteira, quando o arquivo e o banco têm
        if 'eventos' in dfs:
            cur.execute("""select to_regclass('public.bi_evento') is not null
                              and has_table_privilege('public.bi_evento', 'insert, delete')""")
            if cur.fetchone()[0]:
                gravar_eventos(cur, dfs['eventos'])
            else:
                log('AVISO eventos: banco sem a tabela bi_evento ou sem permissão; eventos ficam para a próxima carga')

        # metas (lojas e vendedores) e maratona, quando o arquivo e o banco têm
        if trocar_estoque:
            gravar_metas(cur, dfs)

        # limpeza: o que nenhuma linha usa mais
        # (uma leitura só de bi_venda para todas as limpezas, em vez de uma por dimensão)
        usos_venda(cur)
        cur.execute("""delete from public.bi_produto p where not exists (select 1 from _uso u where u.tipo = 'produto' and u.id = p.id)
                       and not exists (select 1 from public.bi_estoque e where e.produto = p.id)""")
        cur.execute("delete from public.bi_cliente c where not exists (select 1 from _uso u where u.tipo = 'cliente' and u.id = c.id)")
        usos = {t: [f"select id from _uso where tipo = '{t}'"] for t in DIMS_I}
        for t in ATRIB:
            usos[t].append(f'select distinct {t} from public.bi_produto')
        usos['loja'].append('select distinct loja from public.bi_estoque')
        usos['tipo_cliente'].append('select distinct tipo_cliente from public.bi_cliente')
        usos['cidade'].append('select distinct cidade from public.bi_cliente')
        if com_zona:
            usos['zona'] = ['select distinct zona from public.bi_cliente where zona is not null']
        for t, qs in usos.items():
            cur.execute(f"delete from public.bi_dim d where d.tipo = %s and d.id not in ({' union '.join(qs)})", (t,))

        # equipe e função de cada vendedor (aba vendedores): liberação de usuários e filtros por equipe/função
        if len(ven_eq):
            cur.execute('delete from public.bi_vendedor_equipe')
            cur.executemany('insert into public.bi_vendedor_equipe (vendedor, equipe, funcao) values (%s, %s, %s)',
                            [(a, None if pd.isna(b) else b, None if pd.isna(c) else c)
                             for a, b, c in ven_eq[['vendedor', 'equipe', 'funcao']].itertuples(index=False)])
        for t, col in (('equipe', 'equipe'), ('funcao', 'funcao')):
            cur.execute(f"delete from public.bi_dim where tipo = %s and valor not in (select {col} from public.bi_vendedor_equipe where {col} is not null)", (t,))

        # RE de cada vendedor (o mais usado nas vendas): o site mostra "RE - Nome" no seletor de vendedor
        cur.execute("select to_regclass('public.bi_vendedor_re') is not null")
        rv = v.attrs.get('re_vendedor')
        if cur.fetchone()[0] and rv is not None:
            rv = rv.dropna()
            rv = rv[(rv['re'].astype(str).str.strip() != '') & (rv['vendedor'] != regras['vendedor_vazio'])]
            pares = rv.groupby('vendedor')['re'].agg(lambda s: s.value_counts().index[0]).reset_index()
            cur.execute('delete from public.bi_vendedor_re')
            cur.executemany('insert into public.bi_vendedor_re (vendedor, re) values (%s, %s)',
                            [(a, str(b)) for a, b in pares.itertuples(index=False)])
            log(f'RE de {len(pares)} vendedores')

        cur.execute('delete from public.bi_vendedor_loja')
        cur.execute("""insert into public.bi_vendedor_loja (vendedor, loja)
                       select distinct dv.valor, dl.valor from (select id vendedor, id2 loja from _uso where tipo = 'vendedor_loja') v
                       join public.bi_dim dv on dv.tipo = 'vendedor' and dv.id = v.vendedor
                       join public.bi_dim dl on dl.tipo = 'loja' and dl.id = v.loja""")

        config, metas = config_do_banco(cur, regras, loja_info_atual)
        if metas is not None:
            cur.execute('delete from public.bi_meta_vendedor')
            cur.executemany('insert into public.bi_meta_vendedor (vendedor, meta) values (%s, %s)', metas)
        config['carga'] = {'carregado_em': agora, 'dados_ate': config.pop('_dados_ate'), 'origem': arq['nome'],
                           'arquivo_salvo_em': arq.get('modificado')}   # última alteração da planilha
        for chave, valor in config.items():
            cur.execute("""insert into public.bi_config (chave, valor) values (%s, %s::jsonb)
                           on conflict (chave) do update set valor = excluded.valor""",
                        (chave, json.dumps(valor, ensure_ascii=False)))
        # resumo por cliente da aba Clientes (pesado demais para calcular na hora); banco sem a função: segue sem ele
        # com a lista de dias regravados, só os clientes desses dias são recalculados (banco antigo: recalcula todos)
        cur.execute("select to_regprocedure('private.bi_clientes_atualizar(date[])') is not null, to_regprocedure('private.bi_clientes_atualizar()') is not null")
        com_dias, sem_dias = cur.fetchone()
        t_cli = time.time()
        if com_dias:
            cur.execute('select private.bi_clientes_atualizar(%s::date[])', ([d.isoformat() for d in dias],))
        elif sem_dias:
            cur.execute('select private.bi_clientes_atualizar()')
        log(f'resumo de clientes: {time.time() - t_cli:.0f} s')
        cur.execute('delete from public.bi_cache')
        cur.execute("update public.bi_carga_controle set status = 'ok', linhas = %s, concluido_em = now() where id = %s",
                    (int(len(v)), id_carga))
    log(f'{n_novos} valores novos de dimensão; {len(e)} itens de estoque, {int(e["parado"].sum())} parados')
    return config


def config_do_banco(cur, regras, loja_info_atual):
    cur.execute('select min(dia), max(dia) from public.bi_venda')
    ini, fim = cur.fetchone()
    meses = pd.period_range(pd.Timestamp(ini).to_period('M'), pd.Timestamp(fim).to_period('M'), freq='M')
    cur.execute("""select distinct on (dl.valor) dl.valor, dc.valor
                   from (select loja, canal, sum(fat) f from public.bi_venda where dia > %s - 365 group by 1, 2) v
                   join public.bi_dim dl on dl.tipo = 'loja' and dl.id = v.loja
                   join public.bi_dim dc on dc.tipo = 'canal' and dc.id = v.canal
                   order by dl.valor, v.f desc""", (fim,))
    canal = dict(cur.fetchall())
    cur.execute("select valor from public.bi_dim where tipo = 'loja' order by valor")
    lojas = [(l, canal.get(l)) for (l,) in cur.fetchall()]
    atual = loja_info_atual or {}
    loja_info = {l: atual.get(l) or {'fisica': 'COMMERCE' not in normaliza(canal or '')} for l, canal in lojas}
    n_meses = max(1.0, ((fim - ini).days + 1) / (365.25 / 12))
    metas = None
    fator = regras.get('meta_fator')
    if fator:
        # sem planilha de metas: média mensal dos últimos 12 meses x fator
        de = max(ini, (pd.Timestamp(fim) - pd.DateOffset(years=1) + pd.Timedelta(days=1)).date())
        n12 = max(1.0, ((fim - de).days + 1) / (365.25 / 12))
        cur.execute("""select dv.valor, sum(v.fat) / 100.0 from public.bi_venda v
                       join public.bi_dim dv on dv.tipo = 'vendedor' and dv.id = v.vendedor
                       where v.dia >= %s and dv.valor <> %s group by dv.valor order by 1""", (de, regras['vendedor_vazio']))
        metas = [(n, round(float(f) / n12 * fator, 2)) for n, f in cur.fetchall()]
    return {'months': [f'{p.year}-{p.month}' for p in meses], 'monthLabels': [MESES[p.month - 1] for p in meses],
            'lojas': [l for l, _ in lojas], 'lojaInfo': loja_info, 'mesesEfetivos': round(n_meses, 4),
            '_dados_ate': fim.isoformat()}, metas


def regras_infobi(mapa):
    spec = mapa['infobi']
    return {**PADROES, 'dias_parado': 270, **mapa.get('regras', {}), **spec.get('regras', {}),
            'apelidos_loja': spec.get('apelidos_loja', {})}
