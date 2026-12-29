# atrium-safari-lab

Laboratório público para testar o harness do [`tahodev/safari-verify`](https://github.com/tahodev/safari-verify) em Safari desktop e iOS Simulator via GitHub Actions (macos-15), usando uma página de demonstração 100% sintética do ATRIUM.

- `atrium-demo/index.html`: tela fictícia de painel/listas/cards (sem código privado, sem dados reais de clientes).
- `safari-check.mjs`: harness original + entry `atrium-demo` (check `checkAtriumDemo`) apontando para `http://127.0.0.1:8099/atrium-demo/`.
- `ios-check.sh`, `ios-interact.py`, demais `*.mjs`/`*.sh`: scripts do harness original.
- `.github/workflows/atrium-demo.yml`: workflow manual (`workflow_dispatch`) que sobe `python3 -m http.server 8099` e roda o leg desktop e/ou iOS Simulator.

Os workflows originais do upstream (que testam apps de terceiros no Render) não foram incluídos para evitar execuções não relacionadas.

## Rodar

GitHub → Actions → **atrium-demo** → Run workflow (`job=all`, `desktop` ou `ios`). Os artefatos saem como `safari-demo-desktop` e `safari-demo-ios`.
