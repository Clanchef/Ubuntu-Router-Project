#!/usr/bin/env bash
# /usr/local/bin/network-tuning.sh
#
# Aufruf:
#    network-tuning.sh           -> Normalbetrieb (Boot-Hook): Hardware-Tuning + Firewall-Counter Reset
#    network-tuning.sh --reapply -> manuelles Re-Tuning: kein ethtool/NIC-Reset, Counter bleiben unangetastet
#
set -euo pipefail

# --- 0. Root-Pruefung ---
if [ "$EUID" -ne 0 ]; then
    echo "ERROR: Dieses Skript muss als root ausgefuehrt werden (sudo)!" >&2
    exit 1
fi

MODE="${1:-boot}"

# --- 1. Physische Interfaces & Hardware-Treiber tunen (NUR beim Boot-Lauf) ---
# Grund: ethtool -G/-L/-K resettet das Interface und wirft alle tc qdiscs raus!
if [ "$MODE" = "boot" ]; then
    # Realtek 10GbE (LAN-Interface: enp1s0; max. Ring 256, kein -l/-c Support)
    if [ -d "/sys/class/net/enp1s0" ]; then
        echo "Optimiere Realtek 10GbE (enp1s0)..."
        ethtool -G enp1s0 rx 256 tx 256 2>/dev/null || true
        ethtool --set-eee enp1s0 eee on tx-lpi on 2>/dev/null || true
        ethtool -K enp1s0 gro on gso on tx-tcp-segmentation on tx-tcp6-segmentation on rx-udp-gro-forwarding on hw-tc-offload off 2>/dev/null || true
        [ -w /sys/bus/pci/devices/0000:01:00.0/link/l1_aspm ] && echo 1 > /sys/bus/pci/devices/0000:01:00.0/link/l1_aspm || true
    fi

    # Intel i226V (WAN-Interface: enp88s0)
    if [ -d "/sys/class/net/enp88s0" ]; then
        echo "Optimiere Intel i226V (enp88s0)..."
        ethtool -G enp88s0 rx 1024 tx 1024 2>/dev/null || true
        ethtool --set-eee enp88s0 eee on 2>/dev/null || true
        ethtool -C enp88s0 rx-usecs 30 tx-usecs 30 2>/dev/null || true
        ethtool -L enp88s0 combined 4 2>/dev/null || true
        ethtool -K enp88s0 gro on gso on tx-tcp-segmentation on tx-tcp6-segmentation on rx-udp-gro-forwarding on hw-tc-offload off 2>/dev/null || true
    fi
else
    echo "Reapply-Modus: Hardware-Treiber/ethtool uebersprungen (kein NIC-Reset)."
fi

# --- 2. Ingress-Interface (IFB) vorbereiten ---
echo "Bereite virtuelles Ingress-Interface (ifb0) vor..."
if ! ip link show ifb0 &>/dev/null; then
    modprobe ifb numifbs=1 2>/dev/null || true
fi
ip link set ifb0 up 2>/dev/null || true

# --- 3. Traffic Control (tc) & CAKE SQM Shaper anwenden ---
echo "Wende CAKE SQM Shaper an..."

# Upload-Shaping auf enp88s0 (WAN / Intel)
tc qdisc replace dev enp88s0 root cake bandwidth 485mbit nat diffserv4 ack-filter dual-srchost rtt 10ms

# Ingress-Umleitung fuer Download-Shaping auf ifb0 leiten (greift auf dem WAN-Interface enp88s0)
tc qdisc replace dev enp88s0 handle ffff: ingress
tc filter del dev enp88s0 parent ffff: 2>/dev/null || true
tc filter add dev enp88s0 parent ffff: protocol all u32 match u32 0 0 action mirred egress redirect dev ifb0

# Download-Shaping auf dem virtuellen ifb0
tc qdisc replace dev ifb0 root cake bandwidth 930mbit nat diffserv4 dual-dsthost rtt 10ms

# --- 4. Virtuelle Interfaces (WireGuard & Docker) ---
echo "Optimiere virtuelle Queue-Disciplines (WireGuard & Docker)..."
if ip link show wg0 &>/dev/null; then
    tc qdisc replace dev wg0 root fq limit 1000 quantum 1500
fi

for IFACE in $(ip -o link show | awk -F': ' '{print $2}' | cut -d'@' -f1 | grep -E '^(docker|veth|br-)' || true); do
    if [ -d "/sys/class/net/$IFACE" ]; then
        tc qdisc replace dev "$IFACE" root fq quantum 1500 2>/dev/null || true
    fi
done

# --- 4b. Persistente Regel fuer KUENFTIGE veth/docker/br-Interfaces ---
UDEV_RULE_FILE="/etc/udev/rules.d/99-docker-veth-fq.rules"
UDEV_RULE_CONTENT='ACTION=="add", SUBSYSTEM=="net", KERNEL=="veth*|docker*|br-*", RUN+="/usr/sbin/tc qdisc replace dev %k root fq quantum 1500"'
if [ ! -f "$UDEV_RULE_FILE" ] || ! grep -qF "$UDEV_RULE_CONTENT" "$UDEV_RULE_FILE" 2>/dev/null; then
    echo "Installiere udev-Regel fuer automatisches fq auf neuen veth/docker/br-Interfaces..."
    echo "$UDEV_RULE_CONTENT" > "$UDEV_RULE_FILE"
    udevadm control --reload-rules
fi

# --- 5. Sysctl anwenden ---
sysctl -p /etc/sysctl.d/99-router.conf >/dev/null || echo "⚠️ sysctl -p meldete Fehler"

# --- 6. Firewall-Counter zuruecksetzen (NUR beim echten Boot-Lauf) ---
if [ "$MODE" = "boot" ]; then
    echo "Boot-Modus: setze Firewall-Counter zurueck..."
    for FAM in ip ip6; do
        for TBL in raw mangle filter nat; do
            nft reset counters table "$FAM" "$TBL" 2>/dev/null || true
        done
    done
else
    echo "Reapply-Modus: Firewall-Counter bleiben unveraendert."
fi

echo "Network tuning erfolgreich in korrekter Reihenfolge angewendet! (Modus: $MODE)"