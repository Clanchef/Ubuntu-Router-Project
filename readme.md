# Ubuntu Server 26.04.1 LTS Router – Beelink EQi 304 (4,7-W-Setup)

Vollständige Installations- und Konfigurationsanleitung für einen energiesparenden, gehärteten Linux-Router auf Basis von **Ubuntu Server 26.04.1 LTS** (Beelink EQi 304) mit **Deutsche Glasfaser (DS-Lite/CGNAT + IPv6 Prefix Delegation)**, **10GbE LAN**, **CAKE SQM**, **AdGuard Home**, **WireGuard VPN** und **Btrfs-Snapshot/Backup-Automatisierung** bei **4,7 W Idle-Verbrauch** an der Steckdose.

## Inhaltsverzeichnis

- [Übersicht & Architektur](#übersicht--architektur)
- [1. Grundinstallation & Basispakete](#1-grundinstallation--basispakete)
- [2. Kernel-Netzwerkstack & Härtung (`sysctl`)](#2-kernel-netzwerkstack--härtung-sysctl)
- [3. Netzwerk: Netplan, IPv6-RA & `systemd-resolved`](#3-netzwerk-netplan-ipv6-ra--systemd-resolved)
- [4. IPv4 DHCP-Server (`isc-dhcp-server`)](#4-ipv4-dhcp-server-isc-dhcp-server)
- [5. AdGuard Home (Docker, `network_mode: host`)](#5-adguard-home-docker-network_mode-host)
- [6. WireGuard VPN (`wg0`)](#6-wireguard-vpn-wg0)
- [7. Firewall (`rules.v4` & `rules.v6`)](#7-firewall-rulesv4--rulesv6)
- [8. Energiespar-Setup (TLP & PCIe ASPM L1)](#8-energiespar-setup-tlp--pcie-aspm-l1)
- [9. Netzwerk-Tuning, EEE & CAKE SQM](#9-netzwerk-tuning-eee--cake-sqm)
- [10. Wartungs-, Snapshot- & Telemetrie-Skripte](#10-wartungs--snapshot---telemetrie-skripte)
- [11. Umstellung in den Produktivbetrieb & Abschluss-Check](#11-umstellung-in-den-produktivbetrieb--abschluss-check)

---

## Übersicht & Architektur

* **Hardware & OS:** Beelink EQi 304, Ubuntu Server 26.04.1 LTS, Btrfs-Datenpool unter `/mnt/data` (Subvolumes `storage` und `docker`) sowie optionales externes Backup-Laufwerk unter `/mnt/data-extern`
* **WAN-Interface:** `enp88s0` (Intel I226-V 2,5GbE) – DHCPv4/DHCPv6 + Prefix Delegation (`::/64`) für Deutsche Glasfaser (DS-Lite/CGNAT)
* **LAN-Interface:** `enp1s0` (Realtek RTL8127 10GbE, PCI `0000:01:00.0`) – statisch `192.168.178.254/24` und ULA `fd00:1337:cafe:1::254/64`, IPv6-RA nativ über `systemd-networkd`
* **VPN-Interface:** `wg0` (WireGuard UDP 51820) – `10.0.0.254/24` und `fd00:1337:cafe:2::254/64`
* **DNS:** AdGuard Home (Docker, `network_mode: host`, gebunden an LAN-IPs + Loopback) kombiniert mit `systemd-resolved` (`DNSStubListener=yes` auf `127.0.0.53` als Host-Resolver mit Fallback-DNS)
* **Energie & Netzwerk:** TLP 1.11 (`SAV`), `udev`-ASPM-L1 für RTL8127, `network-tuning.sh` (EEE, CAKE SQM, `fq`) und gehärtete `iptables`/`ip6tables`-Regeln

> **Vorbereitung:** Lege nach der Ubuntu-Grundinstallation alle gesicherten Konfigurationsdateien aus diesem Repository im Verzeichnis `~/beelink-config/` ab.

---

## 1. Grundinstallation & Basispakete

1. Installiere **Ubuntu Server 26.04.1 LTS** auf dem Beelink EQi. Verbinde für die Einrichtung zunächst nur den WAN-Port (`enp88s0`) mit deinem bisherigen Netzwerk und melde dich per SSH an.
2. Aktualisiere das System, entferne `ufw` und installiere alle benötigten Basispakete:
   ```bash
   sudo apt-get update && sudo apt-get upgrade -y
   sudo apt-get purge -y ufw
   sudo apt-get install -y \
     ca-certificates curl gnupg ethtool iproute2 pciutils \
     iptables-persistent netfilter-persistent nftables conntrack \
     isc-dhcp-server wireguard btrfs-progs rsync python3 fwupd
   ```
   *(Bei den Abfragen von `iptables-persistent` zweimal **Nein** wählen – die fertigen Regelwerke folgen in Schritt 7.)*
3. **TLP 1.11 über das offizielle PPA installieren** *(kein `powertop.service` installieren – TLP und die `udev`-Regel übernehmen das konfliktfrei)*:
   ```bash
   sudo add-apt-repository -y ppa:linrunner/tlp
   sudo apt-get update
   sudo apt-get install -y tlp tlp-pd tlp-rdw
   ```
4. **Docker Engine installieren:**
   ```bash
   sudo install -m 0755 -d /etc/apt/keyrings
   sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
   sudo chmod a+r /etc/apt/keyrings/docker.asc

   sudo tee /etc/apt/sources.list.d/docker.sources <<EOF
   Types: deb
   URIs: https://download.docker.com/linux/ubuntu
   Suites: $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
   Components: stable
   Architectures: $(dpkg --print-architecture)
   Signed-By: /etc/apt/keyrings/docker.asc
   EOF

   sudo apt-get update
   sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
   ```
   *Verifizierung:* `docker --version` und `tlp-stat -s | head -n 5` geben Versions- bzw. Statusinfos ohne Fehler aus.

5. *(Optional)* **Webmin nur zur Ansicht** (keine Netzwerkeinstellungen darüber ändern):
   ```bash
   curl -fsSL -o /tmp/webmin-setup-repo.sh https://raw.githubusercontent.com/webmin/webmin/master/webmin-setup-repo.sh
   sudo sh /tmp/webmin-setup-repo.sh
   sudo apt-get install -y webmin --install-recommends
   ```

---

## 2. Kernel-Netzwerkstack & Härtung (`sysctl`)

Kopiere `99-router.conf` nach `/etc/sysctl.d/99-router.conf` (Routing, BBR, CAKE als Default-qdisc, striktes Conntrack, `accept_ra=2` nur auf `enp88s0`, `rp_filter`, `log_martians`):

```bash
sudo install -m 644 ~/beelink-config/99-router.conf /etc/sysctl.d/99-router.conf
sudo sysctl --system
```

*Verifizierung:* `sysctl net.ipv4.ip_forward net.ipv6.conf.all.forwarding net.ipv4.tcp_congestion_control net.core.default_qdisc` gibt `1`, `1`, `bbr` und `cake` zurück.

---

## 3. Netzwerk: Netplan, IPv6-RA & `systemd-resolved`

1. **Alte Netplan-Installer-Dateien entfernen und eigene Konfiguration einspielen:**
   ```bash
   sudo rm -f /etc/netplan/00-installer-config.yaml /etc/netplan/50-cloud-init.yaml
   sudo install -m 600 ~/beelink-config/99-custom-config.yaml /etc/netplan/99-custom-config.yaml
   ```
   *(Falls `cloud-init` aktiv ist, dessen Netzwerk-Steuerung deaktivieren: `echo 'network: {config: disabled}' | sudo tee /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg`.)*

2. **`systemd-networkd`-Overrides für DHCPv6-PD und IPv6-RA einspielen** *(ersetzt `radvd` vollständig)*:
   ```bash
   sudo mkdir -p /etc/systemd/network/10-netplan-enp88s0.network.d
   sudo mkdir -p /etc/systemd/network/10-netplan-enp1s0.network.d

   sudo install -m 644 ~/beelink-config/override_enp88s0.conf \
     /etc/systemd/network/10-netplan-enp88s0.network.d/override.conf
   sudo install -m 644 ~/beelink-config/override_enp1s0.conf \
     /etc/systemd/network/10-netplan-enp1s0.network.d/override.conf
   ```
   > **Hinweis zu `override_enp1s0.conf`:** Die Zeile `DNS=fd00:1337:cafe:1::254 fe80::7a55:36ff:fe0c:c5d3` enthält die Link-Local-Adresse der LAN-NIC (`enp1s0`). Bei einem Hardware-Tausch diese `fe80::`-Adresse mit `ip -6 addr show dev enp1s0 scope link` prüfen und ggf. aktualisieren.

3. **Netplan anwenden:**
   ```bash
   sudo netplan apply
   ```
   *Verifizierung:* `ip addr show enp1s0` zeigt `192.168.178.254/24` und `fd00:1337:cafe:1::254/64`; `networkctl status enp88s0` zeigt `routable`.

4. **`systemd-resolved` konfigurieren (bleibt aktiv!):**
   Da `AdGuardHome.yaml` gezielt an `192.168.178.254`, `fd00:1337:cafe:1::254`, `127.0.0.1` und `::1` bindet (und **nicht** an `127.0.0.53`), bleibt `systemd-resolved` mit `DNSStubListener=yes` aktiv. Dadurch gehen Host-Anfragen im Normalbetrieb über AdGuard Home und nutzen bei einem Container-Ausfall automatisch `FallbackDNS`:
   ```bash
   sudo install -m 644 ~/beelink-config/resolved.conf /etc/systemd/resolved.conf
   sudo systemctl enable --now systemd-resolved
   sudo systemctl restart systemd-resolved
   ```
   *Verifizierung:* `resolvectl status` zeigt `192.168.178.254` und `fd00:1337:cafe:1::254` als `Current DNS Server` sowie die Fallback-Liste.

---

## 4. IPv4 DHCP-Server (`isc-dhcp-server`)

1. Binde den DHCP-Server ausschließlich an das LAN-Interface `enp1s0`:
   ```bash
   sudo tee /etc/default/isc-dhcp-server <<'EOF'
   INTERFACESv4="enp1s0"
   INTERFACESv6=""
   EOF
   ```
2. Konfiguriere das Subnetz in `/etc/dhcp/dhcpd.conf`:
   ```bash
   sudo tee /etc/dhcp/dhcpd.conf <<'EOF'
   option domain-name "lan";
   option domain-name-servers 192.168.178.254;
   default-lease-time 86400;
   max-lease-time 172800;
   authoritative;

   subnet 192.168.178.0 netmask 255.255.255.0 {
     range 192.168.178.10 192.168.178.250;
     option routers 192.168.178.254;
     option domain-name-servers 192.168.178.254;
     option domain-name "lan";
   }
   EOF
   ```
3. Dienst aktivieren und starten:
   ```bash
   sudo dhcpd -t -cf /etc/dhcp/dhcpd.conf
   sudo systemctl enable --now isc-dhcp-server
   ```
   *Verifizierung:* `systemctl status isc-dhcp-server --no-pager` zeigt `active (running)`.

---

## 5. AdGuard Home (Docker, `network_mode: host`)

1. Lege die Verzeichnisse an und kopiere `AdGuardHome.yaml` hinein:
   ```bash
   mkdir -p /mnt/data/docker/adguard/{work,conf}
   install -m 644 ~/beelink-config/AdGuardHome.yaml /mnt/data/docker/adguard/conf/AdGuardHome.yaml
   ```
2. Erstelle `docker-compose.yaml` und starte den Container:
   ```bash
   cat <<'EOF' > /mnt/data/docker/adguard/docker-compose.yaml
   services:
     adguardhome:
       container_name: adguardhome
       image: adguard/adguardhome:latest
       restart: unless-stopped
       network_mode: host
       volumes:
         - /mnt/data/docker/adguard/work:/opt/adguardhome/work
         - /mnt/data/docker/adguard/conf:/opt/adguardhome/conf
   EOF

   cd /mnt/data/docker/adguard && sudo docker compose up -d
   ```
   *Verifizierung:* `sudo ss -tulpn | grep ':53 '` zeigt `AdGuardHome` auf `192.168.178.254`, `fd00:1337:cafe:1::254`, `127.0.0.1` und `::1` sowie `systemd-resolve` getrennt auf `127.0.0.53`; `dig @192.168.178.254 quad9.net +short` liefert eine IP und `http://192.168.178.254:3000` ist erreichbar.

---

## 6. WireGuard VPN (`wg0`)

Da sämtliche Firewall-, Forwarding-, DNS-DNAT- und NAT-Regeln für `wg0` (`10.0.0.0/24` und `fd00:1337:cafe:2::/64`) bereits sauber in `rules.v4` und `rules.v6` hinterlegt sind, benötigt `wg0.conf` **keine `PostUp`/`PostDown`-Befehle**.

1. Erstelle `/etc/wireguard/wg0.conf` mit deinen Keys und setze strikte Dateirechte:
   ```bash
   sudo tee /etc/wireguard/wg0.conf <<'EOF'
   [Interface]
   Address = 10.0.0.254/24, fd00:1337:cafe:2::254/64
   PrivateKey = <SERVER_PRIVATE_KEY>
   ListenPort = 51820

   [Peer]
   # Mobiltelefon / Client 1
   PublicKey = <CLIENT_PUBLIC_KEY>
   PresharedKey = <PRESHARED_KEY>
   AllowedIPs = 10.0.0.1/32, fd00:1337:cafe:2::1/128
   EOF

   sudo chmod 600 /etc/wireguard/wg0.conf
   sudo systemctl enable --now wg-quick@wg0
   ```
2. **Client-Konfiguration (Beispiel):**
   ```ini
   [Interface]
   PrivateKey = <CLIENT_PRIVATE_KEY>
   Address = 10.0.0.1/24, fd00:1337:cafe:2::1/64
   DNS = 192.168.178.254, fd00:1337:cafe:1::254

   [Peer]
   PublicKey = <SERVER_PUBLIC_KEY>
   PresharedKey = <PRESHARED_KEY>
   Endpoint = <DEIN_IPV6_DYNDNS>:51820
   AllowedIPs = 0.0.0.0/0, ::/0
   PersistentKeepalive = 25
   ```
   *Verifizierung:* `sudo wg show` zeigt `interface: wg0` und `listening port: 51820`.

---

## 7. Firewall (`rules.v4` & `rules.v6`)

> **Wichtig:** Starte zunächst deine übrigen Docker-Stacks (damit das Netzwerk `br-nextcloud` existiert) oder starte Docker direkt nach dem Laden der Regeln einmal neu (`sudo systemctl restart docker`), damit Docker seine dynamischen Container-Regeln sauber in `rules.v4` einhängt.

```bash
sudo install -m 640 ~/beelink-config/rules.v4 /etc/iptables/rules.v4
sudo install -m 640 ~/beelink-config/rules.v6 /etc/iptables/rules.v6
sudo systemctl enable netfilter-persistent
sudo netfilter-persistent reload
```

*Verifizierung:* `sudo iptables -L FORWARD -n --line-numbers` zeigt auf Position 3 `ctstate INVALID` (`DROP`) und auf Position 4 `ctstate RELATED,ESTABLISHED` (`ACCEPT`); `sudo ip6tables -L INPUT -n` zeigt `policy DROP`.

---

## 8. Energiespar-Setup (TLP & PCIe ASPM L1)

1. **TLP-Konfiguration installieren** (Profil `SAV`, `PCIE_ASPM_ON_SAV=powersave`, Runtime-PM-Denylist `mei_me igc r8169`):
   ```bash
   sudo install -m 644 ~/beelink-config/tlp.conf /etc/tlp.conf
   sudo systemctl enable --now tlp.service
   sudo tlp start
   ```
2. **`udev`-Regel für ASPM L1 auf der Realtek RTL8127 (`0000:01:00.0`) installieren:**
   ```bash
   sudo install -m 644 ~/beelink-config/99-rtl8127-aspm.rules /etc/udev/rules.d/99-rtl8127-aspm.rules
   sudo udevadm control --reload-rules
   sudo udevadm trigger --subsystem-match=pci --sysname-match=0000:01:00.0
   ```
   *Verifizierung:* `sudo lspci -vv -s 01:00.0 | grep LnkCtl:` zeigt `ASPM L1 Enabled`; `sudo dmesg -T | grep -i AER` zeigt keine Fehler.

---

## 9. Netzwerk-Tuning, EEE & CAKE SQM

1. **Skript und zyklusfreie `systemd`-Unit installieren:**
   ```bash
   sudo install -m 755 ~/beelink-config/network-tuning.sh /usr/local/bin/network-tuning.sh
   sudo bash -n /usr/local/bin/network-tuning.sh

   sudo install -m 644 ~/beelink-config/network-tuning.service /etc/systemd/system/network-tuning.service
   sudo systemctl daemon-reload
   sudo systemd-analyze verify /etc/systemd/system/network-tuning.service
   sudo systemctl enable --now network-tuning.service
   ```
   *Verifizierung:*
   * `systemctl status network-tuning.service --no-pager` zeigt `active (exited)` ohne `ordering cycle`.
   * `tc qdisc show dev enp88s0` und `tc qdisc show dev ifb0` zeigen jeweils `qdisc cake`.
   * `sudo ethtool --show-eee enp88s0` zeigt `EEE status: enabled - active`.

---

## 10. Wartungs-, Snapshot- & Telemetrie-Skripte

1. **Skripte installieren:**
   ```bash
   sudo install -m 755 ~/beelink-config/logon.sh /usr/local/bin/logon.sh
   sudo install -m 755 ~/beelink-config/fw_stats.sh /usr/local/bin/fw_stats.sh
   sudo install -m 755 ~/beelink-config/btrfs-snapshot-manager.sh /usr/local/bin/btrfs-snapshot-manager.sh
   ```
2. **Zielverzeichnis für Home-Assistant-JSONs sicherstellen:**
   ```bash
   sudo mkdir -p /mnt/data/docker/homeassistant
   sudo chown martin:martin /mnt/data/docker/homeassistant
   ```
3. **Funktionstest:**
   ```bash
   sudo /usr/local/bin/fw_stats.sh && cat /mnt/data/docker/homeassistant/fw_stats.json
   ```
   *Verifizierung:* Valide JSON-Ausgabe mit befüllten Feldern (`active_conns`, `cake_dl_lat_us`, `uptime_days`).

---

## 11. Umstellung in den Produktivbetrieb & Abschluss-Check

1. Alten Router, Beelink und Glasfaser-ONT ausschalten, Verkabelung umstecken (`enp88s0` ans ONT, `enp1s0` an den 10GbE-Switch), erst Beelink und dann das ONT starten.
2. Nach einem vollständigen Reboot den Referenz-Check ausführen:
   ```bash
   systemctl is-active tlp.service network-tuning.service isc-dhcp-server wg-quick@wg0 netfilter-persistent
   sudo lspci -vv 2>/dev/null | grep -E '^(01|56|57|58):|LnkCtl:'
   sudo ethtool --show-eee enp88s0
   sudo ethtool enp1s0 | grep -E 'Speed:|Link detected:'
   sudo dmesg -T | grep -i AER | tail -n 5
   ```
   *Erwartetes Ergebnis:* Alle Dienste `active`, alle 4 PCIe-Geräte auf `ASPM L1 Enabled`, `enp88s0` auf `EEE enabled - active`, `enp1s0` auf `10000Mb/s` und keine AER-Fehler im Log.