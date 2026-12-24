# Sisplo/.github

Defaults de comunidade herdados automaticamente por todo repositório da organização Sisplo
que não tiver a própria versão de um destes arquivos: template de PR, formulários de issue.
Também hospeda os *reusable workflows* de CI mínimo que os repos chamam por tag.

**Este repo é público de propósito** — é a única visibilidade em que o GitHub propaga PR
template e issue forms para o resto da org (repo interno/privado serve reusable workflow
normalmente, mas os templates falham em silêncio). O conteúdo aqui é só scaffolding genérico:
nenhum segredo, nenhuma lógica de negócio, nenhum dado de cliente. Todo repositório de produto
da Sisplo continua privado, sem exceção — ver o handbook.

**O que NÃO herda daqui, mesmo público:** `CODEOWNERS`, `dependabot.yml` e `release.yml`
(notas de release automáticas) são per-repo por desenho do GitHub — não existe herança de
organização para eles. Ficam no [`Sisplo/template-repo`](https://github.com/Sisplo/template-repo),
copiados uma vez quando o repo nasce.

Processo completo, porquês e decisões datadas: [Sisplo/handbook](https://github.com/Sisplo/handbook).

## Revisão automática de PR pela API da OpenAI

Desde 10/12/2026 a revisão automática de toda PR da organização é o Codex CLI pelo
`openai/codex-action`, pago pela chave da API (o app do Codex saiu; decisão e custo no ADR 1776 do
`sisplo-erp`). Dois workflows daqui:

- **`revisao-api.yml`** (reutilizável): revisa o diff e posta a revisão na PR. O repositório o chama
  por um arquivo só, **`.github/workflows/revisao.yml`**, com este conteúdo (nome do arquivo e
  `run-name` exatos: são a prova que o gate procura):

  ```yaml
  name: "Revisão · pela API da OpenAI"
  run-name: "Revisão pela API · PR #${{ github.event.pull_request.number }}"
  on:
    pull_request_target:
      types: [opened, ready_for_review, labeled]
  permissions: {}
  jobs:
    revisao:
      if: >-
        github.event.pull_request.draft == false &&
        github.event.pull_request.user.login != 'dependabot[bot]' &&
        (github.event.action != 'labeled' || github.event.label.name == 'revisar')
      uses: Sisplo/.github/.github/workflows/revisao-api.yml@main
      permissions:
        contents: read
        actions: read
        pull-requests: write
      secrets:
        openai-api-key: ${{ secrets.OPENAI_KEY_REVISAO }}
  ```

  Revisa na abertura, na saída do rascunho e quando alguém põe o label **`revisar`** (sob demanda),
  nunca a cada push. Precisa do segredo de organização `OPENAI_KEY_REVISAO` visível ao repositório e
  do label `revisar` criado nele. Repositório público não serve: o GitHub bloqueia
  `pull_request_target` neles por padrão.
- **`review-existe.yml`**: o gate "esta PR tem revisão?". Passa quando há um run bem-sucedido do
  `revisao.yml` acima para a PR (evento `pull_request_target`, `run-name` com o número dela). Feito
  para ser exigido pelo ruleset da organização ("Require workflows to pass before merging"), como o
  `secret-scan.yml`; também aceita `workflow_call`, com o chamador em `pull_request_target`. Roda, como
  a revisão, numa VM nova por job das máquinas metal (`sisplo-descartavel`), nunca em runner fixo e
  sem queda para o hospedado: com as metal fora do ar, a PR espera. O Dependabot é isento, e na fila
  de merge só registra e passa. Exigido pelo ruleset, ele só dispara na abertura, no push e na reabertura da PR:
  no rascunho reprova, e depois da revisão da saída do rascunho ou do label `revisar` ele roda no
  próximo push, ou ao fechar e reabrir a PR.

Os scripts dos dois (`.github/scripts/revisao-existe.sh` e `revisao-confere.sh`) vêm sempre da
`main` daqui, e o `interpolacao-autoteste.yml` exercita a versão da PR.
