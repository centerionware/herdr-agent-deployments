#!/usr/bin/env bash
set -euo pipefail

K=/usr/local/bin/k3s
SYSCTL_FILE=/etc/sysctl.d/90-cilium-ipv6-egress.conf
DESIRED_SYSCTLS=$(printf '%s\n' \
  'net.ipv6.conf.all.forwarding=1' \
  'net.ipv6.conf.enp0s6.accept_ra=2')
MODE=${1:-check}

if [[ -x /usr/local/bin/cilium ]]; then
  CILIUM=/usr/local/bin/cilium
elif command -v cilium >/dev/null 2>&1; then
  CILIUM=$(command -v cilium)
else
  CILIUM=
fi

upgrade_cilium() {
  "$CILIUM" upgrade \
    --version v1.19.1 \
    --reuse-values \
    --set ipv6.enabled=true \
    --set ipam.operator.clusterPoolIPv6PodCIDRList=fd00::/104 \
    --set ipam.operator.clusterPoolIPv6MaskSize=120 \
    --set enableIPv6Masquerade=true \
    "$@"
}

case "$MODE" in
  firewall)
    [[ "$(id -u)" == 0 ]] || { echo 'Run as root on the K3s host.' >&2; exit 1; }
    VETH=${2:-}
    echo '=== firewalld state and active zones ==='
    firewall-cmd --state 2>&1 || true
    firewall-cmd --get-default-zone 2>&1 || true
    firewall-cmd --get-active-zones 2>&1 || true
    if [[ -n "$VETH" ]]; then
      echo "=== Zone for $VETH ==="
      ZONE=$(firewall-cmd --get-zone-of-interface="$VETH" 2>/dev/null || true)
      echo "${ZONE:-unassigned}"
      if [[ -n "$ZONE" ]]; then firewall-cmd --zone="$ZONE" --list-all 2>&1 || true; fi
    fi
    echo '=== firewalld policies ==='
    POLICIES=$(firewall-cmd --get-policies 2>/dev/null || true)
    echo "${POLICIES:-none}"
    for POLICY in $POLICIES; do firewall-cmd --policy="$POLICY" --list-all 2>&1 || true; done
    echo '=== firewalld direct rules ==='
    firewall-cmd --direct --get-all-rules 2>&1 || true
    ;;
  allow-egress|remove-egress)
    [[ "$(id -u)" == 0 ]] || { echo 'Run as root on the K3s host.' >&2; exit 1; }
    command -v firewall-cmd >/dev/null 2>&1 || { echo 'firewalld is not installed.' >&2; exit 1; }
    firewall-cmd --state >/dev/null 2>&1 || { echo 'firewalld is not running.' >&2; exit 1; }
    [[ -e /sys/class/net/enp0s6 ]] || { echo 'IPv6 uplink enp0s6 not found.' >&2; exit 1; }
    CONFIG=$("$K" kubectl -n kube-system get configmap cilium-config -o jsonpath='{.data.enable-ipv6}{" "}{.data.cluster-pool-ipv6-cidr}{" "}{.data.cluster-pool-ipv6-mask-size}' 2>/dev/null || true)
    [[ "$CONFIG" == 'true fd00::/104 120' ]] || {
      echo 'Live Cilium IPv6 pool does not match fd00::/104. Run trace/check and inspect before changing the firewall.' >&2
      printf '%s\n' "$CONFIG"
      exit 1
    }
    firewall_rule() {
      SCOPE=$1
      shift
      if [[ "$SCOPE" == permanent ]]; then
        firewall-cmd --permanent --direct "$@" ipv6 filter FORWARD 0 -s fd00::/104 -o enp0s6 -j ACCEPT
      else
        firewall-cmd --direct "$@" ipv6 filter FORWARD 0 -s fd00::/104 -o enp0s6 -j ACCEPT
      fi
    }
    DEFAULT_ZONE=$(firewall-cmd --get-default-zone)
    RICH_RULE='rule family="ipv6" source address="fd00::/104" accept'
    if [[ "$MODE" == allow-egress ]]; then
      FW_CONF=/etc/firewalld/firewalld.conf
      [[ -f "$FW_CONF" ]] || { echo "Missing firewalld config: $FW_CONF" >&2; exit 1; }
      CURRENT_RPF=$(sed -n 's/^[[:space:]]*IPv6_rpfilter[[:space:]]*=[[:space:]]*\([^[:space:]#]*\).*$/\1/p' "$FW_CONF" | tail -1)
      if [[ "$CURRENT_RPF" != loose ]]; then
        if [[ ! -e "$FW_CONF.cilium-ipv6.bak" ]]; then
          cp -p "$FW_CONF" "$FW_CONF.cilium-ipv6.bak"
        fi
        if grep -Eq '^[[:space:]]*IPv6_rpfilter[[:space:]]*=' "$FW_CONF"; then
          sed -i -E 's/^[[:space:]]*IPv6_rpfilter[[:space:]]*=.*/IPv6_rpfilter=loose/' "$FW_CONF"
        else
          printf '\nIPv6_rpfilter=loose\n' >> "$FW_CONF"
        fi
        echo 'Setting firewalld IPv6 reverse-path filtering to loose and restarting firewalld.'
        systemctl restart firewalld
      fi
    fi
    for SCOPE in runtime permanent; do
      if [[ "$MODE" == allow-egress ]]; then
        if [[ "$SCOPE" == permanent ]]; then
          if ! firewall-cmd --permanent --zone="$DEFAULT_ZONE" --query-rich-rule="$RICH_RULE" >/dev/null 2>&1; then
            firewall-cmd --permanent --zone="$DEFAULT_ZONE" --add-rich-rule="$RICH_RULE"
          fi
        else
          if ! firewall-cmd --zone="$DEFAULT_ZONE" --query-rich-rule="$RICH_RULE" >/dev/null 2>&1; then
            firewall-cmd --zone="$DEFAULT_ZONE" --add-rich-rule="$RICH_RULE"
          fi
        fi
        # Remove the earlier direct rule: with firewalld's nftables backend,
        # an iptables direct ACCEPT does not override firewalld's nftables reject.
        if firewall_rule "$SCOPE" --query-rule >/dev/null 2>&1; then
          firewall_rule "$SCOPE" --remove-rule
        fi
      elif firewall_rule "$SCOPE" --query-rule >/dev/null 2>&1; then
        firewall_rule "$SCOPE" --remove-rule
      fi
      if [[ "$MODE" == remove-egress ]]; then
        if [[ "$SCOPE" == permanent ]]; then
          firewall-cmd --permanent --zone="$DEFAULT_ZONE" --remove-rich-rule="$RICH_RULE" >/dev/null 2>&1 || true
        else
          firewall-cmd --zone="$DEFAULT_ZONE" --remove-rich-rule="$RICH_RULE" >/dev/null 2>&1 || true
        fi
      fi
    done
    if [[ "$MODE" == allow-egress ]]; then
      echo "Allowed Cilium IPv6 source fd00::/104 in firewalld zone $DEFAULT_ZONE; IPv6_rpfilter=$(sed -n 's/^[[:space:]]*IPv6_rpfilter[[:space:]]*=[[:space:]]*\([^[:space:]#]*\).*$/\1/p' /etc/firewalld/firewalld.conf | tail -1)."
      HERDR_POD=$("$K" kubectl -n holyclaude get pods -l kube-deploy/app=herdr-codex -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
      if [[ -n "$HERDR_POD" ]]; then
        echo '=== IPv6 egress probe ==='
        "$K" kubectl -n holyclaude exec "$HERDR_POD" -- curl -6 -sS -o /dev/null -w 'HTTP %{http_code} IPv6 %{remote_ip}\n' --connect-timeout 5 --max-time 10 https://chatgpt.com/backend-api/wham/accounts/check || true
      fi
      echo '=== IPv6 masquerade counters ==='
      ip6tables -t nat -vnL CILIUM_POST_nat 2>&1 || true
    else
      echo 'Removed the Cilium IPv6 egress forwarding rule (runtime and permanent).'
    fi
    echo "=== Effective-zone IPv6 rich rules ($DEFAULT_ZONE) ==="
    firewall-cmd --zone="$DEFAULT_ZONE" --list-rich-rules
    echo '=== Remaining direct rules ==='
    firewall-cmd --direct --get-all-rules
    ;;
  check)
    echo '=== Host IPv6 ==='
    cat "$SYSCTL_FILE" 2>/dev/null || true
    sysctl net.ipv6.conf.all.forwarding net.ipv6.conf.enp0s6.accept_ra 2>&1 || true
    ip -6 route show default
    echo '=== Cilium Helm release ==='
    helm list -n kube-system --filter '^cilium$' 2>&1 || true
    echo '=== Cilium config and pod ranges ==='
    "$K" kubectl -n kube-system get configmap cilium-config -o jsonpath='{.data.enable-ipv6}{" "}{.data.cluster-pool-ipv6-cidr}{" "}{.data.cluster-pool-ipv6-mask-size}{" ipv6-masq="}{.data.enable-ipv6-masquerade}{" bpf-masq="}{.data.enable-bpf-masquerade}{" devices="}{.data.devices}{" egress-masq-ifaces="}{.data.egress-masquerade-interfaces}{" requireIPv6PodCIDR="}{.data.k8s-require-ipv6-pod-cidr}{"\n"}' 2>&1 || true
    echo '=== Operator config source ==='
    "$K" kubectl -n kube-system get deployment cilium-operator -o jsonpath='{range .spec.template.spec.containers[*]}{.name}{" command="}{.command}{" args="}{.args}{" volumeMounts="}{.volumeMounts}{"\n"}{end}' 2>&1 || true
    "$K" kubectl -n kube-system get configmap cilium-config -o jsonpath='{.data.cluster-pool-ipv6-cidr}{" / "}{.data.cluster-pool-ipv6-mask-size}{"\n"}' 2>&1 || true
    "$K" kubectl get ciliumnodes.cilium.io -o jsonpath='{range .items[*]}{.metadata.name}{" cidrs="}{.spec.ipam.podCIDRs}{" operatorStatus="}{.status.ipam.operator-status}{"\n"}{end}' 2>&1 || true
    "$K" kubectl -n kube-system get pods -o wide 2>&1 | grep -E 'cilium|NAME' || true
    POD=$("$K" kubectl -n kube-system get pods -l k8s-app=cilium -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
    if [[ -n "$POD" ]]; then
      echo "=== $POD relevant agent logs ==="
      "$K" kubectl -n kube-system logs "$POD" -c cilium-agent --tail=300 2>&1 | grep -Ei 'required IPv6 PodCIDR|level=(error|warn)|allocator|masquerad' | tail -30 || true
    fi
    echo '=== Cilium operator allocation logs ==='
    "$K" kubectl -n kube-system logs deployment/cilium-operator --tail=300 2>&1 | grep -Ei 'level=(error|warn)|allocator|ipv6CIDRs|cluster-pool' | tail -30 || true
    echo '=== Cilium IPv6 masquerading status ==='
    "$K" kubectl -n kube-system exec ds/cilium -- cilium-dbg status --verbose 2>&1 | grep -Ei 'masquerad|ipv6|routing mode' | head -50 || true
    echo '=== Host IPv6 route and NAT rules ==='
    ip -6 route get 2606:4700:4700::1111 2>&1 || true
    if command -v ip6tables >/dev/null 2>&1; then
      ip6tables -t nat -vnL CILIUM_POST_nat 2>&1 || true
      ip6tables -t filter -vnL CILIUM_FORWARD 2>&1 || true
    fi
    if [[ -n "$CILIUM" ]]; then "$CILIUM" status 2>&1 || true; fi
    ;;
  preview)
    [[ -n "$CILIUM" ]] || { echo 'Cilium CLI not found.' >&2; exit 1; }
    upgrade_cilium --dry-run-helm-values
    ;;
  apply)
    [[ "$(id -u)" == 0 ]] || { echo 'Run as root on the K3s host.' >&2; exit 1; }
    [[ -n "$CILIUM" ]] || { echo 'Cilium CLI not found.' >&2; exit 1; }
    [[ -e /sys/class/net/enp0s6 ]] || { echo 'IPv6 uplink enp0s6 not found.' >&2; exit 1; }
    if [[ -e "$SYSCTL_FILE" ]] && [[ "$(cat "$SYSCTL_FILE")" != "$DESIRED_SYSCTLS" ]]; then
      echo "$SYSCTL_FILE exists with different contents; inspect it first." >&2
      exit 1
    fi
    if ! "$CILIUM" upgrade --help 2>&1 | grep -q -- '--restart'; then
      echo 'Cilium CLI lacks --restart; update the CLI first.' >&2
      exit 1
    fi
    if [[ ! -e "$SYSCTL_FILE" ]]; then printf '%s\n' "$DESIRED_SYSCTLS" > "$SYSCTL_FILE"; fi
    sysctl -p "$SYSCTL_FILE"
    upgrade_cilium --restart
    "$CILIUM" status --wait
    "$K" kubectl -n kube-system get configmap cilium-config -o jsonpath='{.data.enable-ipv6}{" "}{.data.cluster-pool-ipv6-cidr}{" "}{.data.enable-ipv6-masquerade}{"\n"}'
    "$K" kubectl get ciliumnodes.cilium.io -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.ipam.podCIDRs}{"\n"}{end}'
    ;;
  restart-operator)
    [[ "$(id -u)" == 0 ]] || { echo 'Run as root on the K3s host.' >&2; exit 1; }
    CONFIG=$("$K" kubectl -n kube-system get configmap cilium-config -o jsonpath='{.data.enable-ipv6}{" "}{.data.cluster-pool-ipv6-cidr}{" "}{.data.cluster-pool-ipv6-mask-size}')
    [[ "$CONFIG" == 'true fd00::/104 120' ]] || {
      echo 'The live Cilium config does not match the expected IPv6 pool. Run check before changing it.' >&2
      printf '%s\n' "$CONFIG"
      exit 1
    }
    "$K" kubectl -n kube-system rollout restart deployment/cilium-operator
    "$K" kubectl -n kube-system rollout status deployment/cilium-operator --timeout=180s
    sleep 10
    "$K" kubectl -n kube-system get ciliumnodes.cilium.io -o jsonpath='{range .items[*]}{.metadata.name}{" cidrs="}{.spec.ipam.podCIDRs}{" operatorStatus="}{.status.ipam.operator-status}{"\n"}{end}'
    "$K" kubectl -n kube-system get pods -l k8s-app=cilium -o wide
    ;;
  trace)
    [[ "$(id -u)" == 0 ]] || { echo 'Run as root on the K3s host.' >&2; exit 1; }
    CILIUM_POD=$("$K" kubectl -n kube-system get pods -l k8s-app=cilium -o jsonpath='{.items[0].metadata.name}')
    HERDR_POD=$("$K" kubectl -n holyclaude get pods -l kube-deploy/app=herdr-codex -o jsonpath='{.items[0].metadata.name}')
    [[ -n "$CILIUM_POD" && -n "$HERDR_POD" ]] || { echo 'Could not find the Cilium or Herdr Codex pod.' >&2; exit 1; }
    LOG=/tmp/herdr-ipv6-drop.log
    CAPTURE=/tmp/herdr-ipv6-packets.log
    NFT_TRACE=/tmp/herdr-ipv6-nft-trace.log
    echo '=== Herdr pod IPv6 route and gateway neighbor ==='
    "$K" kubectl -n holyclaude exec "$HERDR_POD" -- sh -c '/usr/sbin/ip -6 route; /usr/sbin/ip -6 neigh show dev eth0' 2>&1 || true
    HERDR_IPS=$("$K" kubectl -n holyclaude get pod "$HERDR_POD" -o jsonpath='{range .status.podIPs[*]}{.ip}{"\n"}{end}')
    HERDR_IPV6=
    for HERDR_IP in $HERDR_IPS; do case "$HERDR_IP" in *:*) HERDR_IPV6=$HERDR_IP ;; esac; done
    echo '=== Cilium endpoint ==='
    ENDPOINTS=$("$K" kubectl -n kube-system exec "$CILIUM_POD" -c cilium-agent -- cilium-dbg endpoint list 2>&1 || true)
    for HERDR_IP in $HERDR_IPS; do grep -F "$HERDR_IP" <<<"$ENDPOINTS" || true; done
    ENDPOINT_ID=$(awk -v ip="$HERDR_IPV6" 'index($0, ip) {print $1; exit}' <<<"$ENDPOINTS")
    echo '=== Host Cilium IPv6 address ==='
    ip -6 addr show dev cilium_host 2>&1 || true
    echo '=== Host IPv6 policy rules and route from Herdr source ==='
    ip -6 rule show 2>&1 || true
    if [[ -n "$HERDR_IPV6" ]]; then
      ip -6 route get 2606:4700:4408::ac40:9bd1 from "$HERDR_IPV6" 2>&1 || true
      echo '=== Cilium fwmark route lookup ==='
      ip -6 route show table 2004 2>&1 || true
      ip -6 route get 2606:4700:4408::ac40:9bd1 from "$HERDR_IPV6" mark 0x200 2>&1 || true
    fi
    if ! command -v tcpdump >/dev/null 2>&1; then dnf -y install tcpdump >/dev/null 2>&1 || true; fi
    if command -v tcpdump >/dev/null 2>&1; then
      timeout 15s tcpdump -ni any -c 30 'ip6 and tcp port 443' > "$CAPTURE" 2>&1 &
      CAPTURE_PID=$!
      sleep 1
    else
      CAPTURE_PID=
    fi
    NFT_TRACE_PID=
    NFT_TRACE_TABLE=herdr_ipv6_diag
    if command -v nft >/dev/null 2>&1 && [[ -n "$HERDR_IPV6" ]]; then
      # Trace only this pod's IPv6 TCP/443 packets during this probe. The
      # temporary table is removed immediately after the capture.
      nft delete table inet "$NFT_TRACE_TABLE" >/dev/null 2>&1 || true
      if nft add table inet "$NFT_TRACE_TABLE" 2>/dev/null && nft -f - 2>/dev/null <<NFT_RULES
add chain inet $NFT_TRACE_TABLE prerouting { type filter hook prerouting priority raw; policy accept; }
add rule inet $NFT_TRACE_TABLE prerouting ip6 saddr $HERDR_IPV6 tcp dport 443 meta nftrace set 1
NFT_RULES
      then
        timeout 15s nft monitor trace > "$NFT_TRACE" 2>&1 &
        NFT_TRACE_PID=$!
        sleep 1
      else
        nft delete table inet "$NFT_TRACE_TABLE" >/dev/null 2>&1 || true
        echo 'Could not install the temporary nftables trace rule.' > "$NFT_TRACE"
      fi
    else
      echo 'nft or the pod IPv6 address is unavailable.' > "$NFT_TRACE"
    fi
    if [[ -n "$ENDPOINT_ID" ]]; then
      timeout 18s "$K" kubectl -n kube-system exec "$CILIUM_POD" -c cilium-agent -- cilium-dbg monitor --related-to "$ENDPOINT_ID" --type drop --type trace > "$LOG" 2>&1 &
    else
      timeout 18s "$K" kubectl -n kube-system exec "$CILIUM_POD" -c cilium-agent -- cilium-dbg monitor --type drop --type trace > "$LOG" 2>&1 &
    fi
    MONITOR_PID=$!
    sleep 2
    echo "=== IPv6 curl from $HERDR_POD ==="
    "$K" kubectl -n holyclaude exec "$HERDR_POD" -- curl -6 -sS -o /dev/null -w 'HTTP %{http_code} IPv6 %{remote_ip}\n' --connect-timeout 5 --max-time 10 https://chatgpt.com/backend-api/wham/accounts/check || true
    wait "$MONITOR_PID" || true
    if [[ -n "$CAPTURE_PID" ]]; then wait "$CAPTURE_PID" || true; fi
    if [[ -n "$NFT_TRACE_PID" ]]; then wait "$NFT_TRACE_PID" || true; fi
    nft delete table inet "$NFT_TRACE_TABLE" >/dev/null 2>&1 || true
    echo '=== nftables packet trace for the Herdr IPv6 probe ==='
    sed -n '1,180p' "$NFT_TRACE" 2>/dev/null || true
    echo '=== Host IPv6 TCP capture ==='
    if [[ -f "$CAPTURE" ]]; then cat "$CAPTURE"; else echo 'tcpdump unavailable'; fi
    HOST_VETH=$(awk -v source="$HERDR_IPV6" '$3 == "In" && $4 == "IP6" && index($5, source ".") == 1 {print $2; exit}' "$CAPTURE" 2>/dev/null || true)
    if [[ -n "$HOST_VETH" ]]; then
      echo "=== Forwarded route lookup from $HERDR_IPV6 arriving on $HOST_VETH ==="
      ip -6 route get 2606:4700:4408::ac40:9bd1 from "$HERDR_IPV6" iif "$HOST_VETH" 2>&1 || true
      echo '=== IPv6 forwarding sysctls ==='
      sysctl net.ipv6.conf.all.forwarding net.ipv6.conf.default.forwarding \
        net.ipv6.conf.enp0s6.forwarding "net.ipv6.conf.${HOST_VETH}.forwarding" 2>&1 || true
      echo '=== firewalld state, zones, and forwarding policies ==='
      if command -v firewall-cmd >/dev/null 2>&1; then
        firewall-cmd --state 2>&1 || true
        grep -E '^[[:space:]]*IPv6_rpfilter[[:space:]]*=' /etc/firewalld/firewalld.conf 2>&1 || true
        firewall-cmd --get-default-zone 2>&1 || true
        firewall-cmd --get-active-zones 2>&1 || true
        ZONE=$(firewall-cmd --get-zone-of-interface="$HOST_VETH" 2>/dev/null || true)
        echo "Pod veth zone: ${ZONE:-unassigned (default zone applies)}"
        DEFAULT_ZONE=$(firewall-cmd --get-default-zone 2>/dev/null || true)
        if [[ -z "$ZONE" && -n "$DEFAULT_ZONE" ]]; then ZONE=$DEFAULT_ZONE; fi
        if [[ -n "$ZONE" ]]; then
          firewall-cmd --zone="$ZONE" --list-all 2>&1 || true
          firewall-cmd --zone="$ZONE" --query-forward 2>&1 || true
        fi
        POLICIES=$(firewall-cmd --get-policies 2>/dev/null || true)
        echo "Policies: ${POLICIES:-none}"
        for POLICY in $POLICIES; do firewall-cmd --policy="$POLICY" --list-all 2>&1 || true; done
        firewall-cmd --direct --get-all-rules 2>&1 || true
      else
        echo 'firewall-cmd not installed'
      fi
      echo "=== Cilium tc programs on $HOST_VETH ==="
      tc qdisc show dev "$HOST_VETH" 2>&1 || true
      tc -s filter show dev "$HOST_VETH" ingress 2>&1 || true
      tc -s filter show dev "$HOST_VETH" egress 2>&1 || true
      if ! command -v bpftool >/dev/null 2>&1; then dnf -y install bpftool >/dev/null 2>&1 || true; fi
      if command -v bpftool >/dev/null 2>&1; then
        echo '=== BPF programs attached to network interfaces ==='
        bpftool net 2>&1 | grep -E "$HOST_VETH|enp0s6|cilium_host|cilium_net" || true
      else
        echo 'bpftool is not installed'
      fi
      echo '=== Cilium endpoint details ==='
      if [[ -n "$ENDPOINT_ID" ]]; then
        "$K" kubectl -n kube-system exec "$CILIUM_POD" -c cilium-agent -- cilium-dbg endpoint get "$ENDPOINT_ID" 2>&1 | grep -Ei -C1 'id:|interface|state:|status:|addressing|host policy|policy|bpf|error' | head -60 || true
      fi
    fi
    echo '=== Cilium drop events ==='
    cat "$LOG"
    echo '=== IPv6 masquerade counters ==='
    ip6tables -t nat -vnL CILIUM_POST_nat 2>&1 || true
    echo '=== IPv6 Cilium forwarding counters ==='
    ip6tables -t filter -vnL CILIUM_FORWARD 2>&1 || true
    echo '=== IPv6 forwarding counters ==='
    ip6tables -t filter -vnL FORWARD 2>&1 || true
    if command -v nft >/dev/null 2>&1; then
      echo '=== nftables forwarding chains and firewalld rejects ==='
      nft -a list ruleset 2>&1 | grep -Ei -B2 -A15 'hook forward|chain filter_FORWARD|chain filter_FORWARD_ZONES|admin-prohibited|ip6 .*reject|drop' | head -180 || true
    fi
    ;;
  *)
    echo "Usage: bash cilium-ipv6.sh [check|preview|apply|restart-operator|trace|firewall [pod-veth]|allow-egress|remove-egress]" >&2
    exit 2
    ;;
esac
