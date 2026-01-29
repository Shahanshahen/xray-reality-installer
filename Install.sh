#!/usr/bin/env bash
# Xray-core (REALITY/VLESS) one-shot installer + client-adder
# Works on Debian/Ubuntu.  Run as root.

set -euo pipefail

XRAY_DIR=/usr/local/etc/xray
CONFIG_FILE=$XRAY_DIR/config.json
CLIENTS_FILE=$XRAY_DIR/clients.json
PORT=443
FLOW="xtls-rprx-vision"               # FairVPN supports this
SNI_POOL=( "www.bing.com" )

[[ "$(id -u)" -eq 0 ]] || { echo "Run as root." ; exit 1; }

########################################
pick_sni() {          # first host that answers ping
  for host in "${SNI_POOL[@]}"; do
    if timeout 2 ping -c1 -W1 "$host" &>/dev/null; then
      echo "$host"; return
    fi
  done
  echo "api.github.com"
}

########################################
EXISTING_INSTALL=false
if [[ -f "$CONFIG_FILE" && -f "$CLIENTS_FILE" ]]; then
  echo -e "\n\e[33mXray already configured – adding a client…\e[0m"
  EXISTING_INSTALL=true
else
  echo -e "\n\e[34mFresh install – setting up server…\e[0m"
fi

########################################
# label
if $EXISTING_INSTALL; then
  CUR=$(jq -r '.clients | length' "$CLIENTS_FILE" 2>/dev/null || echo 0)
  CLIENT="client$(( CUR + 1 ))"
else
  CLIENT="vlessclient"
fi
echo "→ Client label: $CLIENT"

########################################
if ! $EXISTING_INSTALL; then
  # public IP
  PUB_IP=$(curl -s https://api.ipify.org || true)
  [[ -n "$PUB_IP" ]] || read -rp "Enter public IP: " PUB_IP

  # packages
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y --no-install-recommends curl jq iptables iptables-persistent

  # Xray-core
  bash <(curl -L https://github.com/XTLS/Xray-install/raw/main/install-release.sh) >/dev/null

  # allow low ports
  XRAY_BIN="$(command -v xray)"
  setcap 'cap_net_bind_service=+ep' "$XRAY_BIN"

  # dir
  install -d -m 755 "$XRAY_DIR"

  # keys (REALITY keypair)
if command -v sing-box >/dev/null 2>&1; then
  read -r PRIVKEY PUBKEY < <(sing-box generate reality-keypair | awk -F': ' '
    /^PrivateKey:/ {priv=$2}
    /^PublicKey:/  {pub=$2}
    END{print priv, pub}
  ')
else
  echo "sing-box not found; install it with:"
  echo "  curl -fsSL https://sing-box.app/install.sh | bash"
  exit 1
fi
  SHORT_ID=$(openssl rand -hex 8)
  SNI_DOMAIN=$(pick_sni)

  # UUIDs
  CLIENT_UUID=$("$XRAY_BIN" uuid)

  # config
  cat >"$CONFIG_FILE" <<EOF
{
  "log": { "loglevel": "info" },
  "inbounds": [{
    "port": $PORT,
    "protocol": "vless",
    "settings": {
      "clients": [{
        "id": "$CLIENT_UUID",
        "email": "$CLIENT",
        "flow": "$FLOW"
      }],
      "decryption": "none"
    },
    "streamSettings": {
      "network": "tcp",
      "security": "reality",
      "realitySettings": {
        "dest": "$SNI_DOMAIN:443",
        "serverNames": ["$SNI_DOMAIN"],
        "privateKey": "$PRIVKEY",
        "shortIds": ["$SHORT_ID"]
      }
    }
  }],
  "outbounds": [{ "protocol": "freedom" }]
}
EOF

  # tracking
  cat >"$CLIENTS_FILE" <<EOF
{
  "clients":[{ "id":"$CLIENT_UUID","email":"$CLIENT","flow":"$FLOW"}],
  "server_info":{
    "public_key":"$PUBKEY",
    "short_id":"$SHORT_ID",
    "sni_domain":"$SNI_DOMAIN",
    "server_ip":"$PUB_IP"
  }
}
EOF

  # forwarding + NAT
  echo 'net.ipv4.ip_forward=1' >/etc/sysctl.d/99-xray-forward.conf
  sysctl --quiet -p /etc/sysctl.d/99-xray-forward.conf
  EXT_IF=$(ip route get 1.1.1.1 | awk '{print $5; exit}')
  iptables -t nat -A POSTROUTING -s 10.0.0.0/8 -o "$EXT_IF" -j MASQUERADE
  iptables-save >/etc/iptables/rules.v4

  chmod 644 "$CONFIG_FILE" "$CLIENTS_FILE"

  systemctl enable --now xray

else
  # ── add client ──
  CLIENT_UUID=$(xray uuid)
  tmp=$(mktemp)
  jq --arg uuid "$CLIENT_UUID" --arg email "$CLIENT" --arg flow "$FLOW" \
     '.inbounds[0].settings.clients += [{"id":$uuid,"email":$email,"flow":$flow}]' \
     "$CONFIG_FILE" >"$tmp" && mv "$tmp" "$CONFIG_FILE"

  tmp=$(mktemp)
  jq --arg uuid "$CLIENT_UUID" --arg email "$CLIENT" --arg flow "$FLOW" \
     '.clients += [{"id":$uuid,"email":$email,"flow":$flow}]' \
     "$CLIENTS_FILE" >"$tmp" && mv "$tmp" "$CLIENTS_FILE"

  chmod 644 "$CONFIG_FILE" "$CLIENTS_FILE"

  systemctl restart xray

  # pull info
  PUB_IP=$(jq -r '.server_info.server_ip' "$CLIENTS_FILE")
  PUBKEY=$(jq -r '.server_info.public_key' "$CLIENTS_FILE")
  SHORT_ID=$(jq -r '.server_info.short_id' "$CLIENTS_FILE")
  SNI_DOMAIN=$(jq -r '.server_info.sni_domain' "$CLIENTS_FILE")
fi

########################################
VLESS_URL="vless://$CLIENT_UUID@$PUB_IP:$PORT?encryption=none&flow=$FLOW&security=reality&sni=$SNI_DOMAIN&fp=chrome&pbk=$PUBKEY&sid=$SHORT_ID&type=tcp#$CLIENT"

CLIENT_JSON=$(cat <<JSON
{
  "remarks":"$CLIENT",
  "server":"$PUB_IP",
  "serverPort":$PORT,
  "uuid":"$CLIENT_UUID",
  "flow":"$FLOW",
  "encryption":"none",
  "network":"tcp",
  "type":"none",
  "security":"reality",
  "sni":"$SNI_DOMAIN",
  "fingerprint":"chrome",
  "realityPublicKey":"$PUBKEY",
  "realityShortId":"$SHORT_ID"
}
JSON
)

sleep 3
systemctl restart xray

echo
echo -e "\e[32m✔ $CLIENT ready!\e[0m"
echo "$CLIENT_JSON" | jq .
echo
echo "VLESS URL:"
echo "$VLESS_URL"

echo "$VLESS_URL"   >/root/${CLIENT}_vless.txt
echo "$CLIENT_JSON" | jq . >/root/${CLIENT}_vless.json
echo -e "\nSaved to /root/${CLIENT}_vless.{txt,json}"
echo -e "\nNeed another user?  Re-run this script."
