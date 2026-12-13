#!/bin/sh
PATH="$PATH:/usr/sbin:/sbin"
export PATH
if ! command -v ip >/dev/null 2>&1; then
  echo 'Installing iproute for route diagnostics:'
  sudo dnf install -y iproute || true
fi
echo 'IPv6 addresses:'
if command -v ip >/dev/null 2>&1; then
  ip -6 addr show scope global 2>&1
else
  cat /proc/net/if_inet6 2>&1 || true
fi
echo 'IPv6 default route:'
if command -v ip >/dev/null 2>&1; then
  ip -6 route show default 2>&1
else
  awk '$1 ~ /^0+$/ && $2 == "00" { print }' /proc/net/ipv6_route 2>&1 || true
fi
echo 'ChatGPT IPv6 HTTPS:'
if curl -6 -sS -o /dev/null -w 'HTTP %{http_code} IPv6 %{remote_ip}\n' \
  --connect-timeout 8 --max-time 15 \
  https://chatgpt.com/backend-api/wham/accounts/check; then
  :
else
  result=$?
  echo "curl failed (exit $result)"
fi
