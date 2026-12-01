#!/usr/bin/env bash
# /usr/local/bin/fw_stats.sh - OPTIMIZED VERSION 1.7.2 (Beelink EQi Edition)

set -o pipefail

IPT="/sbin/iptables -w 2"
IP6T="/sbin/ip6tables -w 2"
TC="/usr/sbin/tc"
WAN_IF="enp88s0"
JSON_FILE="/mnt/data/docker/homeassistant/fw_stats.json"
TMP_JSON="${JSON_FILE}.tmp.$$"
TIMEOUT=2

trap 'rm -f "$TMP_JSON"' EXIT

# Hilfsfunktion: CAKE-Stats in einem einzigen awk-Durchlauf parsen
# Ausgabe: delay_us dropped overlimits marks ack_drops backlog_bytes mem_kb
parse_cake_stats() {
    awk '
    function to_bytes(str,    num) {
        num = str
        gsub(/[^0-9.]/, "", num)
        if (str ~ /Mb$/) return int(num * 1048576)
        if (str ~ /Kb$/) return int(num * 1024)
        return int(num + 0)
    }
    /^qdisc / { in_cake = ($2 == "cake") }
    !in_cake { next }
    /dropped/ && !got_drop {
        gsub(/[(),]/, "")
        for (i=1; i<=NF; i++) {
            if ($i == "dropped") { dropped = $(i+1)+0; got_drop=1 }
            if ($i == "overlimits") { overlimits = $(i+1)+0 }
        }
    }
    /backlog/ && !got_bl {
        for (i=1; i<=NF; i++) {
            if ($i == "backlog") { backlog = to_bytes($(i+1)); got_bl=1 }
        }
    }
    /memory used:/ && !got_mem {
        for (i=1; i<=NF; i++) {
            if ($i == "used:") { mem_kb = int(to_bytes($(i+1)) / 1024); got_mem=1 }
        }
    }
    /av_delay/ && !got_delay {
        val = $3
        if (val ~ /ms$/) { gsub(/ms/, "", val); delay_us = int(val * 1000) }
        else { gsub(/[^0-9]/, "", val); delay_us = int(val + 0) }
        got_delay = 1
    }
    /^[[:space:]]*marks/ { marks = $2+$3+$4+$5 }
    /^[[:space:]]*ack_drop/ { ack_drops = $2+$3+$4+$5 }
    END {
        printf "%d %d %d %d %d %d %d\n", delay_us+0, dropped+0, overlimits+0, marks+0, ack_drops+0, backlog+0, mem_kb+0
    }'
}

# --- 1. DNS Stats (exakt Port 53) ---
V4_DNS_REDIR=$(timeout $TIMEOUT $IPT -t nat -v -n -x -L PREROUTING 2>/dev/null | \
    awk '($3=="REDIRECT" || $3=="DNAT") && /dpt:53([^0-9]|$)/ {sum+=$1} END {print sum+0}')

V6_DNS_REDIR=$(timeout $TIMEOUT $IP6T -t nat -v -n -x -L PREROUTING 2>/dev/null | \
    awk '($3=="REDIRECT" || $3=="DNAT") && /dpt:53([^0-9]|$)/ {sum+=$1} END {print sum+0}')

# --- 2 & 3. INPUT einmalig pro Protokoll auslesen (WireGuard & Drops) ---
read -r V4_SYN V4_DROP < <(timeout $TIMEOUT $IPT -v -n -x -L INPUT 2>/dev/null | \
    awk '/wg4_new/ {syn+=$1} $3=="DROP" && ($6=="enp88s0" || $6=="*") {drp+=$1} END {print syn+0, drp+0}')

read -r V6_SYN V6_DROP < <(timeout $TIMEOUT $IP6T -v -n -x -L INPUT 2>/dev/null | \
    awk '/wg6_new/ {syn+=$1} $3=="DROP" && ($6=="enp88s0" || $6=="*") {drp+=$1} END {print syn+0, drp+0}')

# --- 4. Connection Tracking ---
CONN_COUNT=$(< /proc/sys/net/netfilter/nf_conntrack_count) 2>/dev/null || CONN_COUNT=0
CONN_MAX=$(< /proc/sys/net/netfilter/nf_conntrack_max) 2>/dev/null || CONN_MAX=262144
CONN_PCT=$(awk -v c="$CONN_COUNT" -v m="$CONN_MAX" 'BEGIN {printf "%.2f", (m>0 ? (c/m)*100 : 0)}')

# --- 5. WAN IPv6 & System Uptime ---
WAN_IPV6=$(ip -6 -o addr show dev "$WAN_IF" scope global 2>/dev/null | \
    awk '{split($4, a, "/"); print a[1]; exit}')
UPTIME_DAYS=$(awk '{printf "%.2f", $1/86400}' /proc/uptime 2>/dev/null || echo "0.00")

# --- 6, 7 & 8. CAKE QDisc Stats (Download ifb0 & Upload enp88s0) ---
read -r CAKE_DL_DELAY CAKE_DL_DROPPED CAKE_DL_OVERLIMITS CAKE_DL_MARKS _ CAKE_DL_BACKLOG CAKE_MEM_IFB0 \
    < <($TC -s qdisc show dev ifb0 2>/dev/null | parse_cake_stats)

read -r CAKE_UL_DELAY CAKE_UL_DROPPED CAKE_UL_OVERLIMITS _ CAKE_UL_ACK_DROPS CAKE_UL_BACKLOG CAKE_MEM_WAN \
    < <($TC -s qdisc show dev "$WAN_IF" 2>/dev/null | parse_cake_stats)

CAKE_MEM_KB=$(( ${CAKE_MEM_IFB0:-0} + ${CAKE_MEM_WAN:-0} ))

# --- 9. TCP/UDP Health (ein Durchlauf über /proc/net/snmp) ---
read -r TCP_OUT_SEGS TCP_RETRANS TCP_RETRANS_PCT UDP_ERRORS < <(awk '
    /^Tcp:/ { tcp_out = $12+0; tcp_ret = $13+0 }
    /^Udp:/ { udp_err = $4+0 }
    END {
        pct = (tcp_out > 0) ? (tcp_ret / tcp_out) * 100 : 0
        printf "%d %d %.2f %d\n", tcp_out+0, tcp_ret+0, pct, udp_err+0
    }' /proc/net/snmp 2>/dev/null)

# --- 10. JSON atomar schreiben ---
cat <<EOF > "$TMP_JSON"
{
  "v4_dns_redir": ${V4_DNS_REDIR:-0},
  "v6_dns_redir": ${V6_DNS_REDIR:-0},
  "v4_syn": ${V4_SYN:-0},
  "v4_drop": ${V4_DROP:-0},
  "v6_syn": ${V6_SYN:-0},
  "v6_drop": ${V6_DROP:-0},
  "active_conns": ${CONN_COUNT:-0},
  "conn_pct": ${CONN_PCT:-0},
  "wan_ipv6": "${WAN_IPV6:-}",
  "uptime_days": ${UPTIME_DAYS:-0},
  "cake_dl_lat_us": ${CAKE_DL_DELAY:-0},
  "cake_dl_dropped": ${CAKE_DL_DROPPED:-0},
  "cake_dl_overlimits": ${CAKE_DL_OVERLIMITS:-0},
  "cake_dl_marks": ${CAKE_DL_MARKS:-0},
  "cake_ul_lat_us": ${CAKE_UL_DELAY:-0},
  "cake_ul_dropped": ${CAKE_UL_DROPPED:-0},
  "cake_ul_ack_drops": ${CAKE_UL_ACK_DROPS:-0},
  "cake_ul_overlimits": ${CAKE_UL_OVERLIMITS:-0},
  "cake_mem_kb": ${CAKE_MEM_KB:-0},
  "tcp_out_segs": ${TCP_OUT_SEGS:-0},
  "tcp_retrans": ${TCP_RETRANS:-0},
  "tcp_retrans_pct": ${TCP_RETRANS_PCT:-0},
  "udp_errors": ${UDP_ERRORS:-0},
  "cake_download_backlog": ${CAKE_DL_BACKLOG:-0},
  "cake_upload_backlog": ${CAKE_UL_BACKLOG:-0},
  "timestamp": $(date +%s),
  "script_version": "1.7.2"
}
EOF

if [ -f "$TMP_JSON" ]; then
    chmod 644 "$TMP_JSON"
    mv "$TMP_JSON" "$JSON_FILE"
    exit 0
else
    echo "ERROR: Failed to create temporary JSON file" >&2
    exit 1
fi