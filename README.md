# atrium-safari-lab

Laboratório público para testar o harness do [`tahodev/safari-verify`](https://github.com/tahodev/safari-verify) em Safari desktop e iOS Simulator via GitHub Actions (macos-15), usando uma página de demonstração 100% sintética do ATRIUM.

- `atrium-demo/index.html`: tela fictícia de painel/listas/cards (sem código privado, sem dados reais de clientes).
- `safari-check.mjs`: harness original + entry `atrium-demo` (check `checkAtriumDemo`) apontando para `http://127.0.0.1:8099/atrium-demo/`.
- `ios-check.sh`, `ios-interact.py`, demais `*.mjs`/`*.sh`: scripts do harness original.
- `.github/workflows/atrium-demo.yml`: workflow manual (`workflow_dispatch`) que sobe `python3 -m http.server 8099` e roda o leg desktop e/ou iOS Simulator.

Os workflows originais do upstream (que testam apps de terceiros no Render) não foram incluídos para evitar execuções não relacionadas.

## Rodar

GitHub → Actions → **atrium-demo** → Run workflow (`job=all`, `desktop` ou `ios`). Os artefatos saem como `safari-demo-desktop` e `safari-demo-ios`.

## iOS Simulator interativo no navegador

GitHub → Actions → **atrium-sim-live** → Run workflow, escolhendo `duration_minutes` (1 a 20, padrão 10). O job sobe o iOS Simulator oficial, abre o Safari na demo sintética e expõe a tela e o controle de toque via [Simpod](https://github.com/cscoderr/simpod) atrás de proxy com senha (Caddy basic auth) e túnel temporário cloudflared.

- URL pública temporária, usuário `atrium` e resultado dos checks HTTP 401/200/API aparecem no resumo do job e em `results/tunnel-evidence.txt` (artefato `ios-sim-live-evidence`).
- A senha fica no secret `LAB_PASSWORD` do repositório; nunca é gravada no código nem nos logs.
- O job encerra sozinho após o tempo escolhido (use `duration_minutes` curto para teste).
- Requer `LAB_PASSWORD` configurado em Settings → Secrets and variables → Actions.
