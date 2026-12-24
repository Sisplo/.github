#!/usr/bin/env python3
"""O job que pode cair num runner próprio persistente só lê, e o do Dependabot vai para a VM descartável.

POR QUE EXISTE. O runner próprio é compartilhado pelos repositórios privados da organização, e o rótulo `sisplo-ci` também
está em runner persistente. Token de escrita e versão de terceiro ainda sem revisão ficam onde a VM nasce e morre com o
job: o rótulo `sisplo-descartavel` das máquinas metal. O motivo completo está nos ADRs 1762 e 2300 do sisplo-erp.

A REGRA, para todo job que PODE cair no runner próprio:
  1. as permissões do token estão declaradas (no job ou no workflow) e nenhuma é de escrita;
  2. o `runs-on` começa pelo desvio do Dependabot, pelo ator E pelo autor da PR (a PR reaberta por um mantenedor tem
     outro `github.actor`), para a VM descartável: o par `self-hosted` e
     `sisplo-descartavel`, ou o par mais `sisplo-ci`, nesta ordem, para o job pesado (os três só existem juntos no slot
     grande das metal, e o GitHub exige todos). O desvio antigo, para o hospedado, ainda passa: os repositórios
     migram um a um.

QUEM PODE CAIR: todo `runs-on` que não seja, por escrito, uma imagem hospedada do GitHub ou o par exato
`[self-hosted, sisplo-descartavel]` (com a saída do `review-existe.yml` para este repositório público). Rótulo direto,
variável, matriz e grupo contam: o que a cerca não resolve ela trata como runner próprio. A exceção é o job que só lê
`vars.CI_RUNNER_RELEASE`, na forma exata da casa: ele é do sisplo-erp, e quem confere os gatilhos dele é a cerca de lá.

LIMITE DECLARADO: isto barra o MERGE, não a execução. O job da própria PR já rodou quando a cerca reprova.

Uso:
  python3 checa-runner-proprio.py <pasta de workflows>
  python3 checa-runner-proprio.py --autoteste
"""
import glob
import os
import re
import sys

import yaml

HOSPEDADO = re.compile(r"(ubuntu|windows|macos)-[A-Za-z0-9.\-]+")
DESVIO = re.compile(
    r"\$\{\{ \(github\.actor == 'dependabot\[bot\]' \|\| "
    r"github\.event\.pull_request\.user\.login == 'dependabot\[bot\]'\) && "
    r"(?:'ubuntu-[a-z0-9.]+'|fromJSON\('\[\"self-hosted\",\"sisplo-descartavel\"(?:,\"sisplo-ci\")?\]'\)) \|\| ")
DESCARTAVEL = ["self-hosted", "sisplo-descartavel"]
DESCARTAVEL_OU_PUBLICO = ("${{ github.repository == 'Sisplo/.github' && 'ubuntu-24.04' ||"
                          " fromJSON('[\"self-hosted\",\"sisplo-descartavel\"]') }}")
SO_RELEASE = re.compile(DESVIO.pattern + r"""fromJSON\(vars\.CI_RUNNER_RELEASE \|\| '"ubuntu-[a-z0-9.]+"'\) \}\}""")
EXEMPLO = ("${{ (github.actor == 'dependabot[bot]' || github.event.pull_request.user.login == 'dependabot[bot]')"
           " && fromJSON('[\"self-hosted\",\"sisplo-descartavel\"]') || fromJSON(vars.CI_RUNNER || '\"ubuntu-24.04\"') }}")


def pode_cair_no_proprio(runs_on):
    if runs_on == DESCARTAVEL or runs_on == DESCARTAVEL_OU_PUBLICO:
        return False
    rotulos = runs_on if isinstance(runs_on, list) else [runs_on]
    if rotulos and all(isinstance(r, str) and HOSPEDADO.fullmatch(r) for r in rotulos):
        return False
    return not (isinstance(runs_on, str) and SO_RELEASE.fullmatch(runs_on))


def analisa(texto, nome):
    """(achados, quantos jobs podem cair nele) de um workflow."""
    try:
        wf = yaml.safe_load(texto)
        jobs = wf["jobs"].items()
        topo = wf.get("permissions", "ausente")
    except (yaml.YAMLError, AttributeError, KeyError, TypeError) as e:
        return [f"{nome}: não consegui ler os jobs ({type(e).__name__})"], 0
    achados, vistos = [], 0
    for job, corpo in jobs:
        # Job com `uses:` não tem `runs-on`: quem escolhe o runner é o reusável, conferido no repositório dele.
        if not isinstance(corpo, dict) or "runs-on" not in corpo or not pode_cair_no_proprio(corpo["runs-on"]):
            continue
        vistos += 1
        perm = corpo.get("permissions", topo)
        if perm == "ausente" or perm is None:
            achados.append(f"{nome}: job `{job}` pode cair no runner próprio e não declara `permissions:` (nem ele nem o workflow)")
        elif not (perm == "read-all" or isinstance(perm, dict) and set(perm.values()) <= {"read", "none"}):
            achados.append(f"{nome}: job `{job}` pode cair no runner próprio com token de escrita ({perm}); quem escreve roda"
                           " na VM descartável (`runs-on: [self-hosted, sisplo-descartavel]`)")
        if not (isinstance(corpo["runs-on"], str) and DESVIO.match(corpo["runs-on"])):
            achados.append(f"{nome}: job `{job}` pode cair no runner próprio sem desviar o Dependabot; use `runs-on: {EXEMPLO}`")
    return achados, vistos


def cerca(pasta):
    achados, vistos = [], 0
    arquivos = sorted(glob.glob(os.path.join(pasta, "*.yml")) + glob.glob(os.path.join(pasta, "*.yaml")))
    for arq in arquivos:
        with open(arq, encoding="utf-8") as f:
            a, n = analisa(f.read(), os.path.basename(arq))
        achados += a
        vistos += n
    for a in achados:
        print(f"::error::{a}")
    print(f"{len(arquivos)} workflows, {vistos} jobs que podem cair no runner próprio, {len(achados)} achados")
    return 1 if achados else 0


def autoteste():
    def wf(runs_on=EXEMPLO, topo="permissions: {contents: read}", job=""):
        return f"on: push\n{topo}\njobs:\n  a:\n    runs-on: {runs_on}\n    {job}\n    steps: []\n"

    release = EXEMPLO.replace("vars.CI_RUNNER ", "vars.CI_RUNNER_RELEASE ")
    pesado = EXEMPLO.replace("\"sisplo-descartavel\"]", "\"sisplo-descartavel\",\"sisplo-ci\"]")
    antigo = EXEMPLO.replace("fromJSON('[\"self-hosted\",\"sisplo-descartavel\"]')", "'ubuntu-24.04'")
    cru = "${{ fromJSON(vars.CI_RUNNER || '\"ubuntu-24.04\"') }}"
    casos = [  # (nome, texto, trechos esperados nos achados, na ordem)
        ("só leitura com o desvio", wf(), []),
        ("permissões vazias", wf(topo="permissions: {}"), []),
        ("read-all", wf(topo="permissions: read-all"), []),
        ("o job declara, o workflow não", wf(topo="", job="permissions: {contents: read}"), []),
        ("o job estreita a escrita do workflow", wf(topo="permissions: write-all", job="permissions: {contents: read}"), []),
        ("hospedado com escrita", wf("ubuntu-24.04", "permissions: write-all"), []),
        ("hospedado em lista", wf("[ubuntu-latest]", ""), []),
        ("descartável com escrita", wf("[self-hosted, sisplo-descartavel]", "permissions: write-all"), []),
        ("o gate, hospedado só no repositório público", wf(DESCARTAVEL_OU_PUBLICO, "permissions: write-all"), []),
        ("o desvio antigo, para o hospedado", wf(antigo), []),
        ("confiável com escrita e o desvio antigo", wf(antigo.replace("vars.CI_RUNNER ", "vars.CI_RUNNER_RELEASE "), "permissions: {packages: write}"), []),
        ("confiável com escrita", wf(release, "permissions: {packages: write}"), []),
        ("reusável chamado", "jobs:\n  a:\n    uses: x/y/.github/workflows/z.yml@v1\n", []),
        ("sem permissões", wf(topo=""), ["não declara"]),
        ("permissões nulas", wf(topo="permissions:"), ["não declara"]),
        ("escrita no workflow", wf(topo="permissions: {contents: write}"), ["escrita"]),
        ("escrita no job", wf(job="permissions: {id-token: write}"), ["escrita"]),
        ("write-all", wf(topo="permissions: write-all"), ["escrita"]),
        ("sem o desvio", wf(cru), ["Dependabot"]),
        ("desvio só pelo ator", wf(EXEMPLO.replace(" || github.event.pull_request.user.login == 'dependabot[bot]'", "")), ["Dependabot"]),
        ("desvio para o próprio runner", wf(EXEMPLO.replace(",\"sisplo-descartavel\"", "")), ["Dependabot"]),
        ("desvio para o rótulo que também é de runner fixo", wf(EXEMPLO.replace("sisplo-descartavel", "sisplo-ci")), ["Dependabot"]),
        ("desvio pesado, com os três rótulos", wf(pesado), []),
        ("confiável com escrita e o desvio pesado", wf(pesado.replace("vars.CI_RUNNER ", "vars.CI_RUNNER_RELEASE "), "permissions: {packages: write}"), []),
        ("desvio pesado com um rótulo a mais", wf(pesado.replace("\"sisplo-ci\"]", "\"sisplo-ci\",\"x\"]")), ["Dependabot"]),
        ("desvio pesado com a ordem trocada", wf(pesado.replace("\"sisplo-descartavel\",\"sisplo-ci\"", "\"sisplo-ci\",\"sisplo-descartavel\"")), ["Dependabot"]),
        ("os três rótulos fora do desvio, com escrita", wf("[self-hosted, sisplo-descartavel, sisplo-ci]", "permissions: write-all"), ["escrita", "Dependabot"]),
        ("descartável com outro rótulo com escrita", wf("[self-hosted, sisplo-descartavel2]", "permissions: write-all"), ["escrita", "Dependabot"]),
        ("só o rótulo descartável numa expressão", wf("${{ fromJSON(vars.X || '[\"self-hosted\",\"sisplo-descartavel\"]') }}", "permissions: write-all"), ["escrita", "Dependabot"]),
        ("rótulo direto com escrita", wf("[self-hosted, x]", "permissions: write-all"), ["escrita", "Dependabot"]),
        ("rótulo solto", wf("meu-rotulo"), ["Dependabot"]),
        ("grupo", wf("{group: Default}"), ["Dependabot"]),
        ("matriz", wf("${{ matrix.so }}"), ["Dependabot"]),
        ("outra variável com escrita", wf("${{ vars.MEU }}", "permissions: write-all"), ["escrita", "Dependabot"]),
        ("confiável misturado com o de PR", wf(release.replace("'\"ubuntu-24.04\"'", "vars.CI_RUNNER"), "permissions: write-all"), ["escrita"]),
        ("nome parecido com o do confiável", wf(release.replace("_RELEASE", "_RELEASE2"), "permissions: write-all"), ["escrita"]),
        ("YAML quebrado", "jobs: [", ["não consegui ler"]),
        ("sem jobs", "on: push\n", ["não consegui ler"]),
    ]
    falhas = 0
    for nome, texto, esperado in casos:
        achados, _ = analisa(texto, "x.yml")
        if len(achados) != len(esperado) or any(e not in a for e, a in zip(esperado, achados)):
            falhas += 1
            print(f"FALHOU {nome}: esperava {esperado}, veio {achados}")
    print(f"autoteste: {len(casos) - falhas} de {len(casos)} casos")
    return 1 if falhas else 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("uso: checa-runner-proprio.py <pasta de workflows> | --autoteste")
    sys.exit(autoteste() if sys.argv[1] == "--autoteste" else cerca(sys.argv[1]))
