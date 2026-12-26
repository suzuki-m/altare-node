#!/bin/bash
# Altare node guardian: Xray VLESS+WS + Cloudflare quick tunnel + Tailscale Funnel
# NODE_UUID must be provided via environment (set in Altare startup command)
BASE="${HOME:-/tmp}/.altare-node"
mkdir -p "$BASE/bin" "$BASE/ts-state" 2>/dev/null || BASE=/tmp/altare-node
mkdir -p "$BASE/bin" "$BASE/ts-state"
cd "$BASE"
echo "base dir: $BASE"
df -h "$BASE" /tmp 2>/dev/null | tail -n +2

# --- download binaries if missing (clean archives after) ---
if [ ! -x "$BASE/bin/xray" ]; then
  echo "downloading xray..."
  curl -sL -o "$BASE/xray.zip" https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-64.zip
  python3 -c "import zipfile,sys; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])" "$BASE/xray.zip" "$BASE/bin" 2>/dev/null || unzip -o "$BASE/xray.zip" -d "$BASE/bin"
  rm -f "$BASE/xray.zip"
  chmod +x "$BASE/bin/xray"
fi
if [ ! -x "$BASE/bin/cloudflared" ]; then
  echo "downloading cloudflared..."
  curl -sL -o "$BASE/bin/cloudflared" https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64
  chmod +x "$BASE/bin/cloudflared"
fi
if [ ! -x "$BASE/bin/tailscaled" ]; then
  echo "downloading tailscale..."
  curl -sL -o "$BASE/ts.tgz" https://pkgs.tailscale.com/stable/tailscale_latest_amd64.tgz
  tar -xzf "$BASE/ts.tgz" -C "$BASE/bin" --strip-components=1
  rm -f "$BASE/ts.tgz"
  chmod +x "$BASE/bin/tailscale" "$BASE/bin/tailscaled"
fi
ls -la "$BASE/bin"

# --- xray config ---
cat > "$BASE/config.json" <<EOF
{"inbounds":[{"port":8080,"listen":"127.0.0.1","protocol":"vless","settings":{"clients":[{"id":"$NODE_UUID"}],"decryption":"none"},"streamSettings":{"network":"ws","wsSettings":{"path":"/xray-ws"}}}],"outbounds":[{"protocol":"freedom"}]}
EOF

TS_SOCK="$BASE/ts-state/tailscaled.sock"
alive() { [ -f "$1" ] && kill -0 "$(cat "$1")" 2>/dev/null; }

while true; do
  # xray
  if ! alive "$BASE/xray.pid"; then
    echo "starting xray..."
    nohup "$BASE/bin/xray" run -c "$BASE/config.json" > "$BASE/xray.log" 2>&1 &
    echo $! > "$BASE/xray.pid"
    sleep 2
  fi

  # tailscaled daemon
  if ! alive "$BASE/tsd.pid"; then
    echo "starting tailscaled..."
    nohup "$BASE/bin/tailscaled" --tun=userspace-networking --socket="$TS_SOCK" --statedir="$BASE/ts-state" > "$BASE/tsd.log" 2>&1 &
    echo $! > "$BASE/tsd.pid"
    sleep 3
  fi

  # tailscale login + funnel (retry until logged in)
  if ! "$BASE/bin/tailscale" --socket="$TS_SOCK" status >/dev/null 2>&1; then
    echo "===== TAILSCALE LOGIN (open this URL once if shown) ====="
    timeout 180 "$BASE/bin/tailscale" --socket="$TS_SOCK" up --hostname=altare-node --accept-dns=false 2>&1
    echo "===== TAILSCALE STATUS ====="
    "$BASE/bin/tailscale" --socket="$TS_SOCK" status 2>&1 | head -5
  fi

  # ensure funnel is on (fixed address)
  if "$BASE/bin/tailscale" --socket="$TS_SOCK" status >/dev/null 2>&1; then
    if ! "$BASE/bin/tailscale" --socket="$TS_SOCK" funnel status 2>/dev/null | grep -q "https://"; then
      echo "===== STARTING FUNNEL ====="
      "$BASE/bin/tailscale" --socket="$TS_SOCK" funnel --bg --https=443 http://127.0.0.1:8080 2>&1
    fi
    echo "===== FUNNEL STATUS ====="
    "$BASE/bin/tailscale" --socket="$TS_SOCK" funnel status 2>&1
  fi

  # cloudflare quick tunnel (fallback)
  if ! alive "$BASE/cf.pid"; then
    echo "starting cloudflared tunnel..."
    nohup "$BASE/bin/cloudflared" tunnel --url http://127.0.0.1:8080 > "$BASE/cf.log" 2>&1 &
    echo $! > "$BASE/cf.pid"
    ADDR=""
    for i in $(seq 1 12); do
      sleep 5
      ADDR=$(grep -o 'https://[a-z0-9-]*\.trycloudflare\.com' "$BASE/cf.log" | head -1)
      [ -n "$ADDR" ] && break
    done
    echo "===== TUNNEL ADDRESS ====="
    echo "$ADDR"
    if [ -z "$ADDR" ]; then
      echo "===== CF LOG TAIL ====="
      tail -20 "$BASE/cf.log"
      echo "===== XRAY LOG TAIL ====="
      tail -5 "$BASE/xray.log"
      kill "$(cat "$BASE/cf.pid")" 2>/dev/null
      rm -f "$BASE/cf.pid"
      echo "===== RETRY IN 600s ====="
      sleep 600
    fi
    echo "===== READY ====="
  fi

  CFADDR=$(grep -o 'https://[a-z0-9-]*\.trycloudflare\.com' "$BASE/cf.log" 2>/dev/null | head -1)
  echo "===== CURRENT CF ADDRESS ====="
  echo "$CFADDR"

  sleep 30
done
