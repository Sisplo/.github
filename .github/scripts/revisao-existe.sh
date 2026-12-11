#!/usr/bin/env bash
# A PR já foi revisada pela API da OpenAI? Uso:
#   revisao-existe.sh <owner/repo> <pr>
#   revisao-existe.sh --autoteste
#
# Escreve UMA palavra em stdout e sai 0, exceto quando a API não responde:
#   revisado — há um run bem-sucedido da revisão (o chamador `.github/workflows/revisao.yml` do
#              repositório, que chama o reutilizável `revisao-api.yml` deste repositório) para esta PR
#   ausente  — não há
#   (exit 2) — a API não respondeu, ou o repositório não tem o chamador; ninguém pode afirmar nada
#
# A pergunta é da PR, não do commit: a revisão roda na abertura, na saída do rascunho e sob
# demanda (label `revisar`), nunca a cada push. Commit empurrado depois do primeiro passe não é
# revisado sozinho; quem muda algo relevante põe o label.
#
# ============================================================================
# POR QUE O RUN, E NÃO O COMENTÁRIO
# ============================================================================
# A revisão posta como `github-actions[bot]`, e esse autor não prova nada: qualquer workflow com
# `GITHUB_TOKEN` de escrita comenta com ele, inclusive um `pull_request` que a própria PR
# acrescente. O que a PR não forja é um run do chamador com evento `pull_request_target` que
# terminou `success`:
#   - nesse evento o GitHub executa o arquivo do branch PADRÃO, qualquer que seja a base da PR
#     (changelog do GitHub de 07/11/2025, em vigor desde 08/12/2025: "The workflow file and
#     checkout commit will always be taken from the repository's default branch"). A PR não muda
#     o `run-name`, e uma PR contra outro branch também não, porque o arquivo vem do padrão;
#   - o run só termina `success` depois de o reutilizável conferir que o modelo concluiu o turno
#     e de postar a revisão.
#
# A associação com a PR é pelo `run-name` (campo `display_title`), com o número exato: em
# `pull_request_target` o `pull_requests` do run vem VAZIO (medido no sisplo-erp em 25/09/2026).
#
# NÃO se confere o `head_sha` do run. Igual ao topo atual, a revisão viraria por commit e todo
# push pediria outra (o laço que a regra da casa proíbe); "pertence aos commits da PR" só pegaria
# o force-push, e todo rebase pediria revisão paga de novo. O `head_repository` não acrescenta:
# o número da PR no título, escrito pelo arquivo do branch padrão, já amarra o run a ela.
set -uo pipefail

CHAMADOR='.github/workflows/revisao.yml'

# classificar <runs-do-chamador> <pr>
# A lista é a saída de `gh api --paginate --slurp`: um array de páginas `{workflow_runs: [...]}`.
# Entra pela entrada padrão, nunca por `--argjson`: o Linux recusa argumento acima de 128 KiB, e a
# lista de runs só cresce (o sisplo-erp caiu nisso em 10/12/2026). Leitura vazia deixa a lista
# nula, o jq falha e a saída é 2.
classificar() {
  printf '%s\n' "$1" | jq -er --arg chamador "$CHAMADOR" --arg titulo "Revisão pela API · PR #$2" '
    if type != "array" then error("lista ilegível") else . end
    | [ .[] | objects | .workflow_runs[]
        | select(.path == $chamador and .event == "pull_request_target"
                 and .conclusion == "success" and .display_title == $titulo) ]
    | if length > 0 then "revisado" else "ausente" end' || return 2
}

# consultar <owner/repo> <pr>
# A leitura é obrigatória: falha aqui é falha de verdade, e degradar em silêncio devolveria
# `ausente` (vermelho que mente sobre a causa) ou pior. O 404 do chamador inexistente também é
# exit 2, com a causa em stderr.
consultar() {
  local repo="$1" pr="$2" runs
  runs="$(gh api --paginate --slurp \
      "repos/$repo/actions/workflows/revisao.yml/runs?event=pull_request_target&status=success&per_page=100" 2>&1)" \
    || { echo "erro ao ler os runs de $CHAMADOR em $repo (o repositório tem o chamador?): $runs" >&2; return 2; }
  classificar "$runs" "$pr"
}

autoteste() {
  local falhas=0
  run() {  # run <caminho> <evento> <conclusão> <título>
    printf '{"workflow_runs":[{"path":"%s","event":"%s","conclusion":"%s","display_title":"%s","run_started_at":"2026-12-10T12:00:00Z"}]}' "$@"
  }
  local ARQ='.github/workflows/revisao.yml' T='Revisão pela API · PR #7'
  local BOM OUTRA_PR PULL_REQUEST DISPATCH FALHOU OUTRO_ARQUIVO RESERVA_ANTIGA SUFIXO
  BOM="$(run "$ARQ" pull_request_target success "$T")"
  OUTRA_PR="$(run "$ARQ" pull_request_target success 'Revisão pela API · PR #70')"
  PULL_REQUEST="$(run "$ARQ" pull_request success "$T")"
  DISPATCH="$(run "$ARQ" workflow_dispatch success "$T")"
  FALHOU="$(run "$ARQ" pull_request_target failure "$T")"
  OUTRO_ARQUIVO="$(run .github/workflows/outro.yml pull_request_target success "$T")"
  RESERVA_ANTIGA="$(run .github/workflows/codex-reserva.yml pull_request_target success 'Codex reserva · PR #7')"
  SUFIXO="$(run "$ARQ" pull_request_target success "$T (forjado)")"

  confere() {
    local nome="$1" esperado="$2" obtido
    obtido="$(classificar "$3" 7)"
    if [ "$obtido" = "$esperado" ]; then
      echo "ok    $nome → $obtido"
    else
      echo "FALHA $nome → $obtido (esperado $esperado)"
      falhas=$((falhas + 1))
    fi
  }

  confere "nenhum run"                                 ausente  '[]'
  confere "página sem runs"                            ausente  '[{"workflow_runs":[]}]'
  confere "revisão bem-sucedida desta PR"              revisado "[$BOM]"
  confere "revisão de OUTRA PR (#70 ≠ #7)"             ausente  "[$OUTRA_PR]"
  confere "run forjado por pull_request"               ausente  "[$PULL_REQUEST]"
  confere "run forjado por workflow_dispatch"          ausente  "[$DISPATCH]"
  confere "revisão que falhou"                         ausente  "[$FALHOU]"
  confere "outro arquivo com o mesmo título"           ausente  "[$OUTRO_ARQUIVO]"
  confere "título com sufixo"                          ausente  "[$SUFIXO]"
  confere "a reserva antiga do app não conta mais"     ausente  "[$RESERVA_ANTIGA]"
  confere "falhou e depois revisou"                    revisado "[$FALHOU,$BOM]"
  confere "a boa na segunda página"                    revisado "[$OUTRA_PR,$BOM]"

  # Lista maior que os 128 KiB que o Linux aceita num argumento.
  local ENCHE
  ENCHE="$(printf '%0140000d' 0)"
  confere "lista longa"                                revisado "[{\"workflow_runs\":[{\"path\":\"$ENCHE\"}]},$BOM]"

  # A API falhando tem de virar exit 2, nunca uma palavra.
  local saida codigo
  gh() { echo "HTTP 404: Not Found" >&2; return 1; }
  saida="$(consultar "Sisplo/x" 7 2>/dev/null)"; codigo=$?
  unset -f gh
  if [ "$codigo" -eq 2 ] && [ -z "$saida" ]; then
    echo "ok    API sem resposta (ou sem o chamador) → exit 2"
  else
    echo "FALHA API sem resposta → exit $codigo, saída '$saida' (esperado exit 2, sem saída)"
    falhas=$((falhas + 1))
  fi

  # Leitura que volta VAZIA ou ilegível com exit 0 também não pode virar palavra.
  local lista
  for lista in '' 'null' '{"workflow_runs":[]}' 'HTTP 500'; do
    saida="$(classificar "$lista" 7 2>/dev/null)"; codigo=$?
    if [ "$codigo" -eq 2 ] && [ -z "$saida" ]; then
      echo "ok    lista '$lista' → exit 2"
    else
      echo "FALHA lista '$lista' → exit $codigo, saída '$saida' (esperado exit 2, sem saída)"
      falhas=$((falhas + 1))
    fi
  done

  if [ "$falhas" -gt 0 ]; then
    echo "autoteste do revisao-existe: $falhas falha(s)"
    return 1
  fi
  echo "autoteste do revisao-existe: aprovado"
}

if [ "${1:-}" = "--autoteste" ]; then
  autoteste
  exit $?
fi

[ $# -eq 2 ] || { echo "uso: $0 <owner/repo> <pr> | --autoteste" >&2; exit 2; }
consultar "$1" "$2"
