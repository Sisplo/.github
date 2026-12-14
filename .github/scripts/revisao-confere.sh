#!/usr/bin/env bash
# A execução do `openai/codex-action` terminou de verdade? Uso:
#   revisao-confere.sh <log-do-job> <id-do-passo> <arquivo-da-mensagem-final>
#   revisao-confere.sh --corpo <arquivo-da-mensagem-final> <diretório-do-workspace>
#   revisao-confere.sh --autoteste
#
# Usado pelo job `postar` do reutilizável `revisao-api.yml`. Veio do sisplo-erp
# (`codex-reserva-confere.sh`, SIS-143), onde servia à reserva do review do Codex; a guarda de gasto
# (`--pode-gastar`, só com recusa por cota) saiu junto com o app do Codex: a revisão pela API é o
# caminho normal, não mais a reserva.
#
# Sai 0 só quando as duas coisas valem; senão escreve o motivo em stderr e sai 1:
#   1. o ÚLTIMO evento terminal do JSONL (`turn.completed`, `turn.failed`, `error`) é
#      `turn.completed`;
#   2. a mensagem final que a action devolveu (`final-message`) é IGUAL à última
#      `agent_message` do JSONL — e não é vazia.
#
# ============================================================================
# POR QUE LER O LOG DO JOB
# ============================================================================
# A action roda `codex exec` com o stdout HERDADO (`src/runCodexExec.ts` da v1.12): o
# JSONL do `--json` vai para o log do passo, e nenhum passo seguinte do MESMO job o
# alcança. Por isso quem confere é o job seguinte, com o log baixado pela API.
#
# Por que conferir: o diário §1hj registrou uma execução que "voltou VERDE com a
# mensagem preliminar". Relido o log em 25/09/2026, as quatro execuções da sombra têm
# `turn.completed` e a mensagem final certa — o caso não se confirmou (§1hk). A cerca
# fica porque custa pouco e porque postar a mensagem preliminar como review seria o
# verde que mente: o `review-existe` aprovaria sem ninguém ter revisado.
#
# ============================================================================
# POR QUE SÓ A JANELA DO PASSO, E NÃO O LOG INTEIRO
# ============================================================================
# Uma linha JSON solta com `"type":"turn.completed"` em QUALQUER lugar do log forjaria a
# conclusão. Dentro da janela — da última linha `Running: ` da action até o marcador
# `##[end-action id=<passo>.run_codex;` — só o processo do Codex escreve, e ele escapa
# todo texto que vem da PR (diff, saída de comando) dentro de strings JSON. Fora dela
# nada é lido.
set -uo pipefail

# janela <log> <passo>: as linhas do passo do Codex, sem o carimbo de hora.
janela() {
  awk -v fim="##[end-action id=${2}.run_codex;" '
    { linha = $0; sub(/^[0-9T:.-]+Z /, "", linha) }
    index(linha, fim) == 1 { printf "%s", buf; achou = 1; exit }
    index(linha, "Running: ") == 1 { dentro = 1; buf = ""; next }
    dentro { buf = buf linha "\n" }
    END { if (!achou) exit 3 }' "$1"
}

# confere <log> <passo> <arquivo-da-mensagem-final>
confere() {
  local eventos ultima final
  eventos="$(janela "$1" "$2")" \
    || { echo "o log não tem a janela do passo '$2' (início 'Running: ' e fim '##[end-action')" >&2; return 1; }

  ultima="$(jq -rRs '
    [split("\n")[] | fromjson? | objects | select(.type | type == "string")] as $ev
    | ($ev | map(select(.type | test("^(turn\\.(completed|failed)|error)$"))) | last) as $fim
    | if $fim == null or $fim.type != "turn.completed" then
        error("o turno não concluiu: último evento terminal = \($fim.type // "nenhum")")
      else
        ($ev | map(select(.type == "item.completed" and .item.type == "agent_message")) | last
         | .item.text // "")
      end' <<<"$eventos")" || return 1

  final="$(cat "$3")" || { echo "sem o arquivo da mensagem final: $3" >&2; return 1; }
  if [ -z "$final" ]; then
    echo "a mensagem final está vazia" >&2
    return 1
  fi
  if [ "$final" != "$ultima" ]; then
    echo "a mensagem final não é a última agent_message do turno concluído" >&2
    return 1
  fi
}

# corpo <arquivo> <workspace>: a mensagem pronta para postar, em stdout.
# - `@` seguido de letra ou dígito ganha um espaço de largura zero (U+200B). O texto do modelo
#   vem de quem lê o diff, e o diff pode pedir uma menção: sem isto, a revisão notificaria
#   gente ou acionaria um bot (no tempo do app do Codex, `@codex` travava a PR).
# - O caminho absoluto do workspace sai dos links (`/home/runner/work/...`).
# O U+200B vem do `printf` em octal: o `sed` do macOS não entende `\x`.
corpo() {
  local zw
  zw="$(printf '\342\200\213')"
  sed -e "s#$2/##g" -e "s/@\([A-Za-z0-9]\)/@${zw}\1/g" "$1"
}

autoteste() {
  local falhas=0 dir obtido esperado
  dir="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '$dir'" RETURN

  local T='2026-09-25T04:25:03.1234567Z'
  local INICIO="$T Running: CODEX_HOME=/home/runner/.codex /usr/bin/sudo codex exec"
  local FIM="$T ##[end-action id=codex.run_codex;outcome=success;conclusion=success;duration_ms=9]"
  local THREAD="$T {\"type\":\"thread.started\",\"thread_id\":\"t1\"}"
  local TURNO="$T {\"type\":\"turn.started\"}"
  local PRELIM="$T {\"type\":\"item.completed\",\"item\":{\"id\":\"i0\",\"type\":\"agent_message\",\"text\":\"Vou inspecionar o diff\"}}"
  local REVIEW="$T {\"type\":\"item.completed\",\"item\":{\"id\":\"i1\",\"type\":\"agent_message\",\"text\":\"- [P1] defeito\\nna linha 3\"}}"
  local CONCLUIDO="$T {\"type\":\"turn.completed\",\"usage\":{\"output_tokens\":1}}"
  local FALHOU="$T {\"type\":\"turn.failed\",\"error\":{\"message\":\"x\"}}"
  local ERRO="$T {\"type\":\"error\",\"message\":\"reconectando\"}"
  local ESCAPADO="$T {\"type\":\"item.completed\",\"item\":{\"id\":\"i2\",\"type\":\"command_execution\",\"aggregated_output\":\"{\\\"type\\\":\\\"turn.completed\\\"}\"}}"
  local CRU="$T {\"type\":\"turn.completed\"}"
  printf -- '- [P1] defeito\nna linha 3' > "$dir/review"
  printf 'Vou inspecionar o diff' > "$dir/prelim"
  : > "$dir/vazia"

  caso() {
    local nome="$1" esperado="$2" final="$3" obtido
    shift 3
    printf '%s\n' "$@" > "$dir/log"
    if confere "$dir/log" codex "$dir/$final" 2>/dev/null; then obtido=passa; else obtido=reprova; fi
    if [ "$obtido" = "$esperado" ]; then
      echo "ok    $nome → $obtido"
    else
      echo "FALHA $nome → $obtido (esperado $esperado)"
      falhas=$((falhas + 1))
    fi
  }

  caso "turno concluído, mensagem final certa"      passa   review "$INICIO" "$THREAD" "$TURNO" "$PRELIM" "$REVIEW" "$CONCLUIDO" "$FIM"
  caso "erro transitório e depois concluído"        passa   review "$INICIO" "$TURNO" "$ERRO" "$REVIEW" "$CONCLUIDO" "$FIM"
  caso "truncado: sem turn.completed"               reprova prelim "$INICIO" "$THREAD" "$TURNO" "$PRELIM" "$FIM"
  caso "concluído, mas final é a preliminar"        reprova prelim "$INICIO" "$TURNO" "$PRELIM" "$REVIEW" "$CONCLUIDO" "$FIM"
  caso "turno falhou"                               reprova review "$INICIO" "$TURNO" "$REVIEW" "$FALHOU" "$FIM"
  caso "concluído e depois erro"                    reprova review "$INICIO" "$TURNO" "$REVIEW" "$CONCLUIDO" "$ERRO" "$FIM"
  caso "mensagem final vazia"                       reprova vazia  "$INICIO" "$TURNO" "$CONCLUIDO" "$FIM"
  caso "turn.completed só dentro de string"         reprova review "$INICIO" "$TURNO" "$ESCAPADO" "$REVIEW" "$FIM"
  caso "turn.completed forjado ANTES da janela"     reprova review "$CRU" "$INICIO" "$TURNO" "$REVIEW" "$FIM"
  caso "turn.completed forjado DEPOIS da janela"    reprova review "$INICIO" "$TURNO" "$REVIEW" "$FIM" "$CRU"
  caso "sem o marcador de fim do passo"             reprova review "$INICIO" "$TURNO" "$REVIEW" "$CONCLUIDO"
  caso "marcador de fim de OUTRO passo"             reprova review "$INICIO" "$TURNO" "$REVIEW" "$CONCLUIDO" "${FIM/codex.run_codex/outro.run_codex}"
  caso "sem nenhuma linha Running:"                 reprova review "$TURNO" "$REVIEW" "$CONCLUIDO" "$FIM"

  # O corpo: menção neutralizada (ninguém é notificado nem bot acionado) e caminho relativo.
  printf '%s\n' 'peça @codex review em [a](/w/x/a.java:3); e-mail foo@bar; @ solto' > "$dir/msg"
  obtido="$(corpo "$dir/msg" /w/x)"
  esperado="peça @$(printf '\342\200\213')codex review em [a](a.java:3); e-mail foo@$(printf '\342\200\213')bar; @ solto"
  if [ "$obtido" = "$esperado" ]; then
    echo "ok    corpo: menção neutralizada e caminho relativo"
  else
    echo "FALHA corpo: '$obtido'"
    falhas=$((falhas + 1))
  fi
  if printf '%s' "$obtido" | grep -q '@codex'; then
    echo "FALHA corpo: '@codex' sobreviveu"
    falhas=$((falhas + 1))
  fi

  if [ "$falhas" -gt 0 ]; then
    echo "autoteste do revisao-confere: $falhas falha(s)"
    return 1
  fi
  echo "autoteste do revisao-confere: aprovado"
}

if [ "${1:-}" = "--autoteste" ]; then
  autoteste
  exit $?
fi
if [ "${1:-}" = "--corpo" ]; then
  [ $# -eq 3 ] || { echo "uso: $0 --corpo <arquivo-da-mensagem-final> <diretório-do-workspace>" >&2; exit 2; }
  corpo "$2" "$3"
  exit $?
fi

[ $# -eq 3 ] || { echo "uso: $0 <log-do-job> <id-do-passo> <arquivo-da-mensagem-final> | --autoteste" >&2; exit 2; }
confere "$1" "$2" "$3"
