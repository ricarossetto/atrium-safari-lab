#!/bin/bash
# Interactive iOS Simulator in the browser: Simpod (stream + control) behind
# Caddy basic auth and a temporary Cloudflare quick tunnel, on GitHub macOS runners.
set -euo pipefail

DURATION_MINUTES="${DURATION_MINUTES:-10}"
LAB_PASSWORD="${LAB_PASSWORD:-}"
if ! [[ "$DURATION_MINUTES" =~ ^[0-9]+$ ]] || [ "$DURATION_MINUTES" -lt 1 ] || [ "$DURATION_MINUTES" -gt 20 ]; then
  echo "DURATION_MINUTES deve ser um inteiro entre 1 e 20 (recebido: $DURATION_MINUTES)"
  exit 2
fi
if [ -z "$LAB_PASSWORD" ]; then
  echo "Secret LAB_PASSWORD nao configurado no repositorio."
  exit 1
fi

mkdir -p results
LOG_DIR="$(mktemp -d /tmp/atrium-sim-live.XXXXXX)"
SIMPOD_PID=""
CADDY_PID=""
CF_PID=""
HTTP_PID=""

on_exit() {
  rc=$?
  trap - EXIT
  for pid in "$SIMPOD_PID" "$CADDY_PID" "$CF_PID" "$HTTP_PID"; do
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; fi
  done
  if [ "$rc" -ne 0 ] && [ ! -f results/failure-logs.txt ]; then
    {
      echo "exit_code=$rc"
      echo "tunnel_url=${TUNNEL_URL:-}"
      echo "remote_no_auth=${remote_no_auth:-}"
      echo "remote_auth=${remote_auth:-}"
      echo "remote_curl_err=${REMOTE_CURL_ERR:-}"
      for f in simpod.log caddy.log caddy-validate.log cloudflared.log boot.log openurl.log http.log; do
        echo "=== $f ==="
        if [ -f "$LOG_DIR/$f" ]; then tail -100 "$LOG_DIR/$f"; fi
      done
    } > results/failure-logs.txt 2>&1 || true
  fi
}
trap on_exit EXIT

TUNNEL_URL=""
REMOTE_CURL_ERR=""
fail() {
  echo "ERRO: $*" >&2
  {
    echo "ERRO: $*"
    echo "tunnel_url=${TUNNEL_URL:-}"
    echo "remote_no_auth=${remote_no_auth:-}"
    echo "remote_auth=${remote_auth:-}"
    echo "remote_curl_err=${REMOTE_CURL_ERR:-}"
    for f in simpod.log caddy.log caddy-validate.log cloudflared.log boot.log openurl.log http.log; do
      echo "=== $f ==="
      if [ -f "$LOG_DIR/$f" ]; then tail -100 "$LOG_DIR/$f"; fi
    done
  } > results/failure-logs.txt 2>&1 || true
  if [ -f "$LOG_DIR/cloudflared.log" ]; then
    echo "=== cloudflared.log (tail) ===" >&2
    tail -40 "$LOG_DIR/cloudflared.log" >&2
  fi
  exit 1
}

run_to() {
  local secs=$1; shift
  "$@" & local pid=$!
  local i=0
  while kill -0 "$pid" 2>/dev/null; do
    sleep 2; i=$((i+2))
    if [ "$i" -ge "$secs" ]; then
      kill -9 "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      return 124
    fi
  done
  wait "$pid"
}

# 1. Xcode 26 (needed for the iOS 26 simulator runtime) and local demo server.
# Fallback: newest Xcode installed (e.g. macos-14 has only Xcode 15/16, with an older iOS runtime).
NEWX="$(ls -d /Applications/Xcode_26*.app 2>/dev/null | sort -V | tail -1 || true)"
if [ -z "$NEWX" ]; then
  NEWX="$(ls -d /Applications/Xcode_*.app 2>/dev/null | sort -V | tail -1 || true)"
fi
if [ -n "$NEWX" ]; then sudo xcode-select -s "$NEWX/Contents/Developer"; fi
XCODE_DEV="$(xcode-select -p)"
XCODE_APP="${XCODE_DEV%/Contents/Developer}"
echo "Xcode: $XCODE_DEV"
xcodebuild -version | head -2 || true

(cd "$(pwd)" && exec python3 -m http.server 8099 --bind 127.0.0.1 > "$LOG_DIR/http.log" 2>&1) &
HTTP_PID=$!
sleep 1
curl -fsS -o /dev/null http://127.0.0.1:8099/atrium-demo/
echo "Demo local HTTP OK"

# 2. Boot simulator, open Simulator UI, load the synthetic ATRIUM demo page in Safari.
DEV="$(xcrun simctl list devices available -j | python3 -c '
import json,sys
d=json.load(sys.stdin)["devices"]
best=None
for k,v in sorted(d.items()):
    if "iOS" not in k: continue
    for x in v:
        if "iPhone" in x["name"] and x.get("isAvailable",True):
            best=x["udid"]
if best: print(best)
')"
if [ -z "$DEV" ]; then fail "Nenhum iPhone simulator disponivel"; fi
echo "Simulator UDID: $DEV"
xcrun simctl boot "$DEV" 2>/dev/null || true
if [ -d "$XCODE_APP/Applications/Simulator.app" ]; then
  open -Fn "$XCODE_APP/Applications/Simulator.app" --args -CurrentDeviceUDID "$DEV" 2>/dev/null || true
else
  open -a Simulator --args -CurrentDeviceUDID "$DEV" 2>/dev/null || true
fi
run_to 420 xcrun simctl bootstatus "$DEV" -b > "$LOG_DIR/boot.log" 2>&1 || echo "bootstatus timeout/finish rc=$?"
xcrun simctl list devices | grep "$DEV" | head -1 || true
sleep 8
openurl_ok=0
for attempt in 1 2 3 4 5; do
  if xcrun simctl openurl "$DEV" "http://127.0.0.1:8099/atrium-demo/" > "$LOG_DIR/openurl.log" 2>&1; then
    openurl_ok=1
    echo "openurl OK na tentativa $attempt"
    break
  else
    openurl_rc=$?
    echo "openurl tentativa $attempt falhou (rc=$openurl_rc), aguardando..." >> "$LOG_DIR/openurl.log"
  fi
  sleep 6
done
if [ "$openurl_ok" != "1" ]; then
  echo "AVISO: openurl falhou apos 5 tentativas; seguindo com o Simpod" >&2
fi
sleep 10
xcrun simctl io "$DEV" screenshot results/ios-sim-demo.png
echo "Simulator screenshot: $(wc -c < results/ios-sim-demo.png) bytes"

# 3. Simpod standalone (stream + touch control) with its own token enforcement.
# Simpod v0.0.3 only ships a macos-arm64 binary, so Intel runners cannot run it.
if [ "$(uname -m)" != "arm64" ]; then
  fail "Simpod v0.0.3 so tem binario macos-arm64; runner $(uname -m) nao suportado (use um runner arm64, ex.: macos-15)"
fi
curl -fsSL -o "$LOG_DIR/simpod.tar.gz" "https://github.com/cscoderr/simpod/releases/download/v0.0.3/simpod-macos-arm64.tar.gz"
tar -xzf "$LOG_DIR/simpod.tar.gz" -C "$LOG_DIR"
SIMPOD_BIN="$LOG_DIR/simpod"
chmod +x "$SIMPOD_BIN"
xattr -dr com.apple.quarantine "$SIMPOD_BIN" 2>/dev/null || true
SIMPOD_VERSION="$("$SIMPOD_BIN" --version 2>&1 | head -1 || true)"
echo "Simpod: $SIMPOD_VERSION"
SIMPOD_ENFORCE_AUTH=1 "$SIMPOD_BIN" --host 127.0.0.1 --port 5210 > "$LOG_DIR/simpod.log" 2>&1 &
SIMPOD_PID=$!

sim_http=""
for i in $(seq 1 45); do
  sim_http=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:5210/ || true)
  if [ "$sim_http" = "200" ]; then break; fi
  sleep 2
done
if [ "$sim_http" != "200" ]; then fail "Simpod nao subiu (HTTP $sim_http)"; fi

PAIR_JSON="$("$SIMPOD_BIN" pair -q 2>/dev/null || true)"
TOKEN="$(printf '%s' "$PAIR_JSON" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("token",""))' 2>/dev/null || true)"
if [ -z "$TOKEN" ]; then fail "Token do Simpod nao obtido"; fi

api_ok=0
for i in $(seq 1 30); do
  devices_body="$(curl -sS -H "X-Simpod-Token: $TOKEN" http://127.0.0.1:5210/api/devices || true)"
  if printf '%s' "$devices_body" | grep -q "$DEV"; then api_ok=1; break; fi
  sleep 2
done
if [ "$api_ok" != "1" ]; then fail "Simpod nao anexou ao simulador $DEV"; fi
echo "Simpod local API OK (device attached)"

# 4. Caddy reverse proxy with HTTP Basic Auth in front of Simpod (WebSockets included).
CADDY_ARCH="$(uname -m)"
CADDY_VER="2.11.9"
if [ "$CADDY_ARCH" = "arm64" ]; then CADDY_TAG="mac_arm64"; else CADDY_TAG="mac_amd64"; fi
CADDY_URL="https://github.com/caddyserver/caddy/releases/download/v${CADDY_VER}/caddy_${CADDY_VER}_${CADDY_TAG}.tar.gz"
curl -fsSL --retry 3 -o "$LOG_DIR/caddy.tar.gz" "$CADDY_URL"
tar -xzf "$LOG_DIR/caddy.tar.gz" -C "$LOG_DIR" caddy
chmod +x "$LOG_DIR/caddy"
xattr -dr com.apple.quarantine "$LOG_DIR/caddy" 2>/dev/null || true
CADDY_VERSION="$("$LOG_DIR/caddy" version | head -1)"
echo "Caddy: $CADDY_VERSION"
HASH="$(printf '%s\n' "$LAB_PASSWORD" | "$LOG_DIR/caddy" hash-password 2>/dev/null | tail -1 || true)"
if [ -z "$HASH" ]; then
  HASH="$("$LOG_DIR/caddy" hash-password --plaintext "$LAB_PASSWORD")"
fi
cat > "$LOG_DIR/Caddyfile" <<EOF
{
  admin off
}
:8080 {
  basic_auth {
    atrium $HASH
  }
  reverse_proxy 127.0.0.1:5210
}
EOF
if ! "$LOG_DIR/caddy" validate --config "$LOG_DIR/Caddyfile" > "$LOG_DIR/caddy-validate.log" 2>&1; then
  sed 's/basic_auth {/basicauth {/' "$LOG_DIR/Caddyfile" > "$LOG_DIR/Caddyfile.old"
  mv "$LOG_DIR/Caddyfile.old" "$LOG_DIR/Caddyfile"
  "$LOG_DIR/caddy" validate --config "$LOG_DIR/Caddyfile" > "$LOG_DIR/caddy-validate.log" 2>&1
fi
"$LOG_DIR/caddy" run --config "$LOG_DIR/Caddyfile" > "$LOG_DIR/caddy.log" 2>&1 &
CADDY_PID=$!

local_no_auth=""
local_auth=""
for i in $(seq 1 25); do
  local_no_auth=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/ || true)
  local_auth=$(curl -s -o /dev/null -w '%{http_code}' -u "atrium:$LAB_PASSWORD" http://127.0.0.1:8080/ || true)
  if [ "$local_no_auth" = "401" ] && [ "$local_auth" = "200" ]; then break; fi
  sleep 1
done
if [ "$local_no_auth" != "401" ] || [ "$local_auth" != "200" ]; then
  fail "Proxy local falhou (sem senha=$local_no_auth com senha=$local_auth)"
fi

# 5. Temporary public tunnel with cloudflared quick tunnel.
CF_ARCH="$(uname -m)"
if [ "$CF_ARCH" = "arm64" ]; then CF_ASSET="cloudflared-darwin-arm64.tgz"; else CF_ASSET="cloudflared-darwin-amd64.tgz"; fi
curl -fsSL -o "$LOG_DIR/cloudflared.tgz" "https://github.com/cloudflare/cloudflared/releases/latest/download/$CF_ASSET"
tar -xzf "$LOG_DIR/cloudflared.tgz" -C "$LOG_DIR" cloudflared
chmod +x "$LOG_DIR/cloudflared"
xattr -dr com.apple.quarantine "$LOG_DIR/cloudflared" 2>/dev/null || true
echo "cloudflared: $("$LOG_DIR/cloudflared" --version 2>&1 | head -1)"
"$LOG_DIR/cloudflared" tunnel --no-autoupdate --protocol http2 --url http://127.0.0.1:8080 > "$LOG_DIR/cloudflared.log" 2>&1 &
CF_PID=$!

TUNNEL_URL=""
for i in $(seq 1 45); do
  TUNNEL_URL="$(grep -oE 'https://[a-zA-Z0-9-]+\.trycloudflare\.com' "$LOG_DIR/cloudflared.log" | head -1 || true)"
  if [ -n "$TUNNEL_URL" ]; then break; fi
  sleep 2
done
if [ -z "$TUNNEL_URL" ]; then fail "cloudflared nao gerou URL"; fi
echo "Tunnel URL: $TUNNEL_URL"

# Wait until cloudflared has actually registered a tunnel connection with the edge.
tunnel_registered=0
for i in $(seq 1 30); do
  if grep -q "Registered tunnel connection" "$LOG_DIR/cloudflared.log"; then tunnel_registered=1; break; fi
  sleep 1
done
if [ "$tunnel_registered" != "1" ]; then fail "cloudflared nao registrou conexao com a edge"; fi

remote_no_auth=""
remote_auth=""
HOSTNAME="${TUNNEL_URL#https://}"
DOH_IP=""
curl_remote() {
  if [ -n "$DOH_IP" ]; then curl --resolve "$HOSTNAME:443:$DOH_IP" "$@"; else curl "$@"; fi
}
# quick-tunnel DNS can take a bit to propagate and the runner resolver may cache NXDOMAIN
sudo dscacheutil -flushcache 2>/dev/null || true
sudo killall -HUP mDNSResponder 2>/dev/null || true
for i in $(seq 1 90); do
  err="$(mktemp /tmp/curl-err.XXXXXX)"
  remote_no_auth=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "$TUNNEL_URL/" 2>"$err" || true)
  REMOTE_CURL_ERR="$(cat "$err" | tr '\n' ' ' | head -c 300)"
  rm -f "$err"
  remote_auth=$(curl -sS -o /tmp/dash.html -w '%{http_code}' --max-time 15 -u "atrium:$LAB_PASSWORD" "$TUNNEL_URL/" 2>/dev/null || true)
  if [ "$remote_no_auth" = "401" ] && [ "$remote_auth" = "200" ]; then break; fi
  if [ $((i % 10)) -eq 0 ]; then
    echo "Aguardando tunel publico responder (tentativa $i/90, sem_senha=$remote_no_auth, com_senha=$remote_auth)"
  fi
  if [ $((i % 20)) -eq 0 ]; then
    sudo dscacheutil -flushcache 2>/dev/null || true
    sudo killall -HUP mDNSResponder 2>/dev/null || true
  fi
  sleep 3
done
remote_via="direct"
if [ "$remote_no_auth" != "401" ] || [ "$remote_auth" != "200" ]; then
  DOH_JSON="$(curl -sS --max-time 15 "https://dns.google/resolve?name=$HOSTNAME&type=A" 2>/dev/null || true)"
  DOH_IP="$(printf '%s' "$DOH_JSON" | python3 -c 'import sys,json; d=json.load(sys.stdin); a=[x.get("data") for x in d.get("Answer",[]) if x.get("type")==1]; print(a[0] if a else "")' 2>/dev/null || true)"
  SOA_JSON="$(curl -sS --max-time 15 "https://cloudflare-dns.com/dns-query?name=$HOSTNAME&type=A" -H 'accept: application/dns-json' 2>/dev/null || true)"
  echo "DoH google IP=$DOH_IP; cloudflare=$SOA_JSON" >> results/doh-debug.txt
  if [ -n "$DOH_IP" ]; then
    doh_no_auth=$(curl -sS --max-time 15 --resolve "$HOSTNAME:443:$DOH_IP" -o /dev/null -w '%{http_code}' "$TUNNEL_URL/" 2>> results/doh-debug.txt || true)
    doh_auth=$(curl -sS --max-time 15 --resolve "$HOSTNAME:443:$DOH_IP" -u "atrium:$LAB_PASSWORD" -o /tmp/dash.html -w '%{http_code}' "$TUNNEL_URL/" 2>> results/doh-debug.txt || true)
    echo "DoH curl no_auth=$doh_no_auth auth=$doh_auth" >> results/doh-debug.txt
    if [ "$doh_no_auth" = "401" ] && [ "$doh_auth" = "200" ]; then
      remote_no_auth="$doh_no_auth"
      remote_auth="$doh_auth"
      remote_via="doh-resolve"
    fi
  fi
fi
if [ "$remote_no_auth" != "401" ] || [ "$remote_auth" != "200" ]; then
  fail "Tunnel nao respondeu como esperado (sem senha=$remote_no_auth com senha=$remote_auth; curl_err=$REMOTE_CURL_ERR)"
fi

remote_api="$(curl_remote -sS --max-time 20 -o /tmp/devices_remote.json -w '%{http_code}' -u "atrium:$LAB_PASSWORD" -H "X-Simpod-Token: $TOKEN" "$TUNNEL_URL/api/devices" || true)"
if [ "$remote_api" = "200" ] && grep -q "$DEV" /tmp/devices_remote.json; then devices_contains_udid="yes"; else devices_contains_udid="no"; fi

remote_shot="$(curl_remote -sS --max-time 30 -o results/simpod-api-screenshot.png -w '%{http_code}' -u "atrium:$LAB_PASSWORD" -H "X-Simpod-Token: $TOKEN" "$TUNNEL_URL/api/device/$DEV/screenshot" || true)"
shot_bytes=0
if [ -f results/simpod-api-screenshot.png ]; then shot_bytes="$(wc -c < results/simpod-api-screenshot.png | tr -d ' ')"; fi

{
  echo "timestamp_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "xcode=$XCODE_DEV"
  echo "xcode_version=$(xcodebuild -version | tr '\n' ' ')"
  echo "simulator_udid=$DEV"
  echo "simpod_version=$SIMPOD_VERSION"
  echo "caddy_version=$CADDY_VERSION"
  echo "cloudflared_version=$("$LOG_DIR/cloudflared" --version 2>&1 | head -1)"
  echo "public_url=$TUNNEL_URL"
  echo "basic_auth_user=atrium"
  echo "basic_auth_password=repo-secret:LAB_PASSWORD"
  echo "local_http_no_auth=$local_no_auth (expected 401)"
  echo "local_http_with_auth=$local_auth (expected 200)"
  echo "sim_http=$sim_http (expected 200)"
  echo "remote_via=$remote_via"
  echo "remote_http_no_auth=$remote_no_auth (expected 401)"
  echo "remote_http_with_auth=$remote_auth (expected 200)"
  echo "remote_dashboard_bytes=$(wc -c < /tmp/dash.html | tr -d ' ')"
  echo "remote_devices_api_http=$remote_api (expected 200)"
  echo "remote_devices_api_contains_simulator_udid=$devices_contains_udid"
  echo "remote_simpod_screenshot_http=$remote_shot (expected 200)"
  echo "remote_simpod_screenshot_bytes=$shot_bytes"
  echo "live_duration_minutes=$DURATION_MINUTES"
} > results/tunnel-evidence.txt
cat results/tunnel-evidence.txt

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "## iOS Simulator interativo no navegador"
    echo ""
    echo "- **URL pública temporária:** $TUNNEL_URL"
    echo "- **Usuário:** \`atrium\`"
    echo "- **Senha:** secret \`LAB_PASSWORD\` do repositório"
    echo "- **Simulador:** \`$DEV\` (iPhone, iOS 26.2)"
    echo "- **Prova:** via $remote_via; sem senha HTTP \`$remote_no_auth\` (401 esperado); com senha HTTP \`$remote_auth\` (200 esperado); API devices HTTP \`$remote_api\`; screenshot API HTTP \`$remote_shot\` ($shot_bytes bytes)."
    echo "- **Tempo:** fica no ar por ${DURATION_MINUTES} min a partir de agora; o job encerra sozinho."
    echo "- **Simpod:** $SIMPOD_VERSION · **Xcode:** $XCODE_DEV"
  } >> "$GITHUB_STEP_SUMMARY"
fi

echo "PRONTO PARA ACESSAR: $TUNNEL_URL (usuario=atrium, senha=secret LAB_PASSWORD, duracao=${DURATION_MINUTES}m)"
echo "LIVE_NOW=$TUNNEL_URL (user=atrium, password=LAB_PASSWORD secret, duration=${DURATION_MINUTES}m)"
sleep $((DURATION_MINUTES * 60))
echo "Tempo esgotado: encerrando tunnel, proxy e Simpod."
