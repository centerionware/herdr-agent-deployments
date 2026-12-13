#!/usr/bin/env bash
set -uo pipefail

# One read-only diagnostic for Codex startup failures in Herdr, including
# NetBird DNS, Kubernetes DNS, host/container routes, firewall visibility,
# TLS/HTTP reachability, and Codex's own network doctor.

ACCOUNT_URL=https://chatgpt.com/backend-api/wham/accounts/check
INFERENCE_URL=https://chatgpt.com/backend-api/codex/responses
COREDNS_IP=${HERDR_COREDNS_IP:-10.43.0.10}
CODEX_HOME_DIR=${CODEX_HOME:-"${HOME:-}/.codex"}
ACTIVE_DNS=$(awk '$1 == "nameserver" { print $2; exit }' /etc/resolv.conf 2>/dev/null)
SAVED_DNS=''
if [[ -r /etc/resolv.conf.original.netbird ]]; then
  SAVED_DNS=$(awk '$1 == "nameserver" { print $2; exit }' /etc/resolv.conf.original.netbird)
fi
DNS_ACTIVE_RESULT=UNKNOWN
DNS_SAVED_RESULT=UNKNOWN
DNS_COREDNS_RESULT=UNKNOWN
DOCTOR_STATUS=127
DOCTOR_OUTPUT=''

section() { printf '\n\n========== %s ==========\n' "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }
find_bin() {
  local name="$1" path
  if have "$name"; then command -v "$name"; return; fi
  for path in "/usr/sbin/$name" "/sbin/$name" "/usr/bin/$name" "/bin/$name"; do
    if [[ -x "$path" ]]; then printf '%s\n' "$path"; return; fi
  done
}
IP_BIN=$(find_bin ip)
SUDO_BIN=$(find_bin sudo)

section 'Runtime identity and container context'
date -u 2>&1 || true
id 2>&1 || true
uname -a 2>&1 || true
printf 'PID 1: '
cat /proc/1/comm 2>/dev/null || true
printf 'cgroup: '
tr '\n' ' ' </proc/1/cgroup 2>/dev/null || true
printf '\nload: '
cat /proc/loadavg 2>/dev/null || true
printf 'Codex home: %s\n' "$CODEX_HOME_DIR"
printf 'proxy variables set: '
proxy_set=0
for name in HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy; do
  if [[ -n "${!name-}" ]]; then printf '%s ' "$name"; proxy_set=1; fi
done
(( proxy_set )) || printf 'none'
printf '\n'

section 'Codex version and local process state'
if have codex; then codex --version 2>&1 || true; else echo 'codex is not on PATH'; fi
if have ps; then ps -eo pid,user,comm 2>&1 | awk 'NR == 1 || tolower($0) ~ /codex|netbird/'; fi
if [[ -d "$CODEX_HOME_DIR/tmp/arg0-linux" ]]; then
  ls -ld "$CODEX_HOME_DIR" "$CODEX_HOME_DIR/tmp" "$CODEX_HOME_DIR/tmp/arg0-linux" 2>&1 || true
  find "$CODEX_HOME_DIR/tmp/arg0-linux" -mindepth 1 -maxdepth 1 ! -user "$(id -un 2>/dev/null)" \
    -printf 'non-current-owner: %M %u:%g %p\n' 2>&1 || true
fi

section 'NetBird status and daemon access'
if have netbird; then
  netbird version 2>&1 || true
  netbird status 2>&1 || true
  netbird status -d 2>&1 || true
  if [[ -n "$SUDO_BIN" ]]; then
    echo '--- detailed status as daemon owner (root) ---'
    "$SUDO_BIN" -n netbird status -d 2>&1 || true
  fi
else
  echo 'netbird CLI is not on PATH'
fi
if have systemctl; then
  systemctl show netbird --property=ActiveState --property=SubState --property=ExecMainStartTimestamp 2>&1 || true
  systemctl status netbird --no-pager 2>&1 | sed -n '1,35p' || true
else
  echo 'systemctl unavailable (often normal inside a container)'
fi
for socket in /run/netbird /var/run/netbird /var/run/netbird.sock /run/netbird.sock; do
  [[ -e "$socket" ]] && ls -ld "$socket" 2>&1
done

section 'Resolver files and search behavior'
printf '%s\n' '--- /etc/resolv.conf ---'
cat /etc/resolv.conf 2>&1 || true
printf '%s\n' '--- NetBird saved resolver, if present ---'
if [[ -r /etc/resolv.conf.original.netbird ]]; then
  cat /etc/resolv.conf.original.netbird 2>&1
else
  echo 'No readable /etc/resolv.conf.original.netbird'
fi
printf '%s\n' '--- NSS hosts order ---'
if [[ -r /etc/nsswitch.conf ]]; then grep '^hosts:' /etc/nsswitch.conf || true; else echo 'unavailable'; fi
printf '%s\n' '--- resolver answers (relative and absolute names) ---'
if have getent; then
  for host in chatgpt.com chatgpt.com.; do
    printf '%s: ' "$host"
    getent ahosts "$host" 2>&1 | awk '!seen[$1]++ { print $1 }' | head -n 8
    printf 'getent exit=%s\n' "${PIPESTATUS[0]}"
  done
else
  echo 'getent unavailable'
fi
if have resolvectl; then resolvectl status 2>&1 | sed -n '1,100p'; fi

probe_dns_server() {
  local server="$1" label="$2" name="$3" output rc result=FAIL
  [[ -n "$server" ]] || return 0
  printf '\n--- DNS %s: %s via %s ---\n' "$name" "$server" "$label"
  if have dig; then
    output=$(dig +time=2 +tries=1 +comments +noall +answer +stats @"$server" "$name" A 2>&1)
    rc=$?
    printf '%s\n' "$output"
    if (( rc == 0 )) && printf '%s\n' "$output" | grep -qE '^[^;[:space:]].*[[:space:]]A[[:space:]]'; then result=OK; fi
  elif have nslookup; then
    output=$(nslookup "$name" "$server" 2>&1)
    rc=$?
    printf '%s\n' "$output"
    if (( rc == 0 )) && printf '%s\n' "$output" | grep -Eqi '(^|[[:space:]])Name:[[:space:]]+chatgpt\.com\.?([[:space:]]|$)|chatgpt\.com has (IPv6 )?address'; then result=OK; fi
  elif have python3; then
    output=$(python3 - "$server" "$name" <<'PY'
import random, socket, struct, sys, time
server, name = sys.argv[1:]
ident = random.randrange(65536)
labels = name.rstrip('.').split('.')
qname = b''.join(bytes([len(x)]) + x.encode() for x in labels) + b'\0'
query = struct.pack('!HHHHHH', ident, 0x0100, 1, 0, 0, 0) + qname + struct.pack('!HH', 1, 1)
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(2)
start = time.monotonic()
try:
    s.sendto(query, (server, 53)); data, _ = s.recvfrom(4096)
    _, flags, _, answers, _, _ = struct.unpack('!HHHHHH', data[:12])
    print(f'rcode={flags & 15} answers={answers} elapsed={time.monotonic()-start:.3f}s')
    print('DNS_RESULT=OK' if (flags & 15) == 0 and answers else 'DNS_RESULT=FAIL')
except Exception as exc:
    print(f'DNS_RESULT=FAIL error={type(exc).__name__}: {exc}')
finally:
    s.close()
PY
    )
    rc=$?
    printf '%s\n' "$output"
    if (( rc == 0 )) && printf '%s\n' "$output" | grep -q 'DNS_RESULT=OK'; then result=OK; fi
  else
    echo 'No dig, nslookup, or python3 available for a direct DNS query.'
  fi
  case "$label" in
    active) DNS_ACTIVE_RESULT=$result ;;
    saved_pre_netbird) DNS_SAVED_RESULT=$result ;;
    kubernetes_coredns) DNS_COREDNS_RESULT=$result ;;
  esac
  printf 'DNS_RESULT_%s=%s\n' "$label" "$result"
}

section 'Direct DNS comparison (absolute name bypasses search suffixes)'
if [[ -n "$ACTIVE_DNS" ]]; then probe_dns_server "$ACTIVE_DNS" active chatgpt.com.; else echo 'No active nameserver found'; fi
if [[ -n "$SAVED_DNS" && "$SAVED_DNS" != "$ACTIVE_DNS" ]]; then
  probe_dns_server "$SAVED_DNS" saved_pre_netbird chatgpt.com.
fi
if [[ -n "$COREDNS_IP" && "$COREDNS_IP" != "$ACTIVE_DNS" && "$COREDNS_IP" != "$SAVED_DNS" ]]; then
  probe_dns_server "$COREDNS_IP" kubernetes_coredns chatgpt.com.
fi

section 'Policy rules, interfaces, and routes'
if [[ -n "$IP_BIN" ]]; then
  echo "ip tool: $IP_BIN"
  "$IP_BIN" -brief address 2>&1 || true
  "$IP_BIN" -details -4 rule show 2>&1 || true
  "$IP_BIN" -details -6 rule show 2>&1 || true
  "$IP_BIN" -details -4 route show table all 2>&1 || true
  "$IP_BIN" -details -6 route show table all 2>&1 || true
  "$IP_BIN" -4 route get 100.116.255.254 2>&1 || true
  "$IP_BIN" -4 route get 104.18.32.47 2>&1 || true
  "$IP_BIN" -6 route get 2a06:98c1:3101::6812:202f 2>&1 || true
else
  echo 'iproute2 unavailable; kernel route tables follow (IPv6 routes are raw kernel hex):'
  cat /proc/net/route /proc/net/ipv6_route 2>&1 || true
  cat /proc/net/dev 2>&1 || true
fi
SS_BIN=$(find_bin ss)
if [[ -n "$SS_BIN" ]]; then "$SS_BIN" -lntup 2>&1 | grep -E '(:53|netbird)' || true; fi

section 'Firewall, forwarding, and reverse-path checks'
for path in \
  /proc/sys/net/ipv4/ip_forward /proc/sys/net/ipv6/conf/all/forwarding \
  /proc/sys/net/ipv4/conf/all/rp_filter /proc/sys/net/ipv4/conf/default/rp_filter \
  /proc/sys/net/ipv6/conf/all/disable_ipv6; do
  [[ -r "$path" ]] && printf '%s = %s\n' "$path" "$(cat "$path")"
done
NFT_BIN=$(find_bin nft)
if [[ -n "$NFT_BIN" ]]; then
  if [[ -n "$SUDO_BIN" ]]; then "$SUDO_BIN" -n "$NFT_BIN" list tables 2>&1 || true; fi
  if [[ -n "$SUDO_BIN" ]]; then "$SUDO_BIN" -n "$NFT_BIN" list ruleset 2>&1; else "$NFT_BIN" list ruleset 2>&1; fi \
    | grep -Ei -C 2 'hook (input|output|forward|prerouting)|netbird|cilium|drop|reject|100\.116\.255\.254|10\.43\.0\.10' | head -n 240 || true
else
  echo 'nft command unavailable'
fi
for fw in ip6tables-save iptables-save; do
  fw_bin=$(find_bin "$fw")
  if [[ -n "$fw_bin" ]]; then
    if [[ -n "$SUDO_BIN" ]]; then "$SUDO_BIN" -n "$fw_bin" 2>&1; else "$fw_bin" 2>&1; fi \
      | grep -Ei '(^\*|^-P (INPUT|OUTPUT|FORWARD)|DROP|REJECT|NETBIRD|CILIUM|MARK|MASQUERADE|SNAT)' | head -n 180 || true
  fi
done
if have firewall-cmd; then firewall-cmd --state 2>&1 || true; firewall-cmd --get-active-zones 2>&1 || true; fi

probe_http() {
  local family="$1" label="$2" url="$3"
  printf '%-38s ' "$label"
  curl "$family" -sS -o /dev/null \
    -w 'HTTP=%{http_code} remote=%{remote_ip} TLS=%{ssl_verify_result} connect=%{time_connect}s total=%{time_total}s\n' \
    --connect-timeout 5 --max-time 15 "$url" 2>&1 || true
}

section 'HTTPS reachability (4xx is expected for unauthenticated GET probes)'
if have curl; then
  for family in -4 -6; do
    probe_http "$family" "account-check $family" "$ACCOUNT_URL"
    probe_http "$family" "Codex inference $family" "$INFERENCE_URL"
    probe_http "$family" "OpenAI OAuth $family" https://auth.openai.com/oauth/token
  done
else
  echo 'curl unavailable'
fi

section 'Codex network doctor'
if have codex; then
  DOCTOR_OUTPUT=$(codex doctor --network-only 2>&1)
  DOCTOR_STATUS=$?
  printf '%s\n' "$DOCTOR_OUTPUT"
else
  echo 'codex unavailable'
fi

section 'Automatic diagnosis'
if [[ "$ACTIVE_DNS" == 100.*.255.254 ]]; then
  if [[ "$DNS_ACTIVE_RESULT" == FAIL && ( "$DNS_COREDNS_RESULT" == OK || "$DNS_SAVED_RESULT" == OK ) ]]; then
    echo "LIKELY ROOT CAUSE: NetBird DNS proxy $ACTIVE_DNS fails the direct external lookup while another configured resolver succeeds. Fix NetBird DNS/upstream or its startup ordering."
  elif [[ "$DNS_ACTIVE_RESULT" == OK && "$DNS_COREDNS_RESULT" == FAIL ]]; then
    echo "LIKELY ROOT CAUSE: NetBird DNS works but Kubernetes CoreDNS ($COREDNS_IP) fails. NetBird has replaced the pod resolver; restore cluster DNS and scope NetBird DNS to private domains."
  elif [[ "$DNS_ACTIVE_RESULT" == OK && "$DOCTOR_STATUS" -ne 0 ]] && printf '%s' "$DOCTOR_OUTPUT" | grep -qi 'unreachable over HTTP'; then
    echo 'LIKELY ROOT CAUSE: direct NetBird DNS and HTTPS probes work, while Codex doctor fails. This isolates the fault to Codex workspace-routing/bootstrap or DNS behavior at startup, rather than general DNS or IPv6 reachability.'
  else
    echo "NetBird resolver is active ($ACTIVE_DNS); direct DNS results: active=$DNS_ACTIVE_RESULT saved=$DNS_SAVED_RESULT CoreDNS=$DNS_COREDNS_RESULT."
  fi
else
  echo "Active resolver is '$ACTIVE_DNS'; direct DNS results: active=$DNS_ACTIVE_RESULT saved=$DNS_SAVED_RESULT CoreDNS=$DNS_COREDNS_RESULT."
fi
if printf '%s' "$DOCTOR_OUTPUT" | grep -qi 'failed to lookup address information'; then
  echo 'Codex doctor specifically reported a resolver lookup error.'
fi
if printf '%s' "$DOCTOR_OUTPUT" | grep -qi 'workspace routing discovery timed out'; then
  echo 'Codex account/workspace routing discovery timed out; this is the failing startup stage.'
fi
if printf '%s' "$DOCTOR_OUTPUT" | grep -qi 'connection belongs to another user'; then
  echo 'NetBird daemon detail access is blocked by a user/daemon ownership mismatch; run the same diagnostic in the daemon owner context to inspect host routes.'
fi
if ! have ip; then echo 'Container limitation: iproute2 is absent, so host policy routes cannot be inspected from this container.'; fi
