# Ubuntu Server 26.04.1 LTS Router – Beelink EQi 304 (4.7 W Setup)

Complete installation and configuration guide for an energy-efficient, hardened Linux router based on **Ubuntu Server 26.04.1 LTS** (Beelink EQi 304) with **Deutsche Glasfaser (DS-Lite/CGNAT + IPv6 Prefix Delegation)**, **10GbE LAN**, **CAKE SQM**, **Arcane container management**, **AdGuard Home**, **WireGuard VPN**, and **Btrfs snapshot/backup automation** at **4.7 W idle power draw** at the wall.

## Table of Contents

* [Changelog](#changelog)
* [Overview & Architecture](#overview--architecture)
* [1. Base Installation & Packages](#1-base-installation--packages)
* [2. Kernel Network Stack & Hardening (`sysctl`)](#2-kernel-network-stack--hardening-sysctl)
* [3. Networking: Netplan, IPv6 RA & `systemd-resolved`](#3-networking-netplan-ipv6-ra--systemd-resolved)
* [4. IPv4 DHCP (`AdGuard Home`)](#4-ipv4-dhcp-adguard-home)
* [5. AdGuard Home (Docker, `network_mode: host`)](#5-adguard-home-docker-network_mode-host)
* [6. WireGuard VPN via wgdashboard](#6-wireguard-vpn-via-wgdashboard)
* [7. Firewall (`rules.v4` & `rules.v6`)](#7-firewall-rulesv4--rulesv6)
* [8. Power-Saving Setup (TLP & PCIe ASPM L1)](#8-power-saving-setup-tlp--pcie-aspm-l1)
* [9. Network Tuning, EEE & CAKE SQM](#9-network-tuning-eee--cake-sqm)
* [10. Maintenance, IPv6 Watchdog & Telemetry Scripts](#10-maintenance-ipv6-watchdog--telemetry-scripts)
* [11. Cutover to Production & Final Verification](#11-cutover-to-production--final-verification)

## Changelog

### 2026-12-19

* **AdGuard Home:** Disabled Safe Browsing (`safebrowsing_enabled: false`).
* **IPv4 firewall & export:** Added `PREROUTING` DNS DNAT rules for the default Docker bridge (`docker0`) to redirect external TCP and UDP port 53 queries to AdGuard Home (`192.168.178.254:53`). Refreshed the saved `rules.v4` and `rules.v6` exports with current runtime counters and timestamps.
* **Network tuning (`network-tuning.sh` & `network-tuning.service`):** Restricted `ethtool`/NIC hardware tuning to boot runs so `--reapply` re-applies qdiscs/SQM without triggering a NIC reset or resetting firewall counters. Updated `network-tuning.service` to order `After=network-online.target tlp.service netfilter-persistent.service docker.service wg-quick@wg0.service` (removing `multi-user.target` from `After=`).
* **Maintenance script (`logon.sh` v2.8.1):** Added a `backup_status` field (`ok`, `skipped`, `failed`) to `maintenance_status.json` so an unmounted external backup drive (`/mnt/data-extern`) is reported as `skipped` while missing or empty `/mnt/data` sources fail cleanly. Changed cache cleanup from `-atime +7` to `-mtime +7`, narrowed Docker cleanup from `docker system prune -f` to `docker image prune -f`, and set Zigbee OTAU firmware file permissions to `644` (keeping the directory at `755`).
* **Telemetry snapshots:** Added sample JSON status outputs `fw_stats.json` (from `fw_stats.sh`) and `maintenance_status.json` (from `logon.sh`).

### 2026-12-15

* **AdGuard Home:** Enabled Safe Browsing protection (`safebrowsing_enabled: true`).
* **IPv4 firewall:** Allowed TCP and UDP DNS traffic from the default Docker bridge (`docker0`) to AdGuard Home.
* **Firewall export:** Refreshed the saved `iptables` and `ip6tables` rulesets, including current runtime counters and timestamps.

### 2026-12-11

* **Kernel and IPv6 sysctl:** Added explicit IPv4/IPv6 secure-redirect and source-route protections. WAN IPv6 RA handling is now left to Netplan/`systemd-networkd` via `override_enp88s0.conf`; the sysctl file no longer sets `net.ipv6.conf.enp88s0.accept_ra`. IPv6 router solicitations are disabled on the `all` and `default` scopes.
* **LAN router advertisements:** Simplified `override_enp1s0.conf` by removing the explicit uplink mapping and custom RA interval settings.
* **Outbound email:** Added an `msmtprc` SMTP/TLS template and `aliases` mappings. Personal email details are anonymized and no password is included; configure valid sender, user, and credentials locally before using email notifications.

## Overview & Architecture

* **Hardware & OS:** Beelink EQi 304, Ubuntu Server 26.04.1 LTS, Btrfs data pool at `/mnt/data` (subvolumes `storage` and `docker`), plus optional external backup drive at `/mnt/data-extern`
* **WAN Interface:** `enp88s0` (Intel I226-V 2.5GbE) – DHCPv4/DHCPv6 + Prefix Delegation (`::/64`) for Deutsche Glasfaser (DS-Lite/CGNAT)
* **LAN Interface:** `enp1s0` (Realtek RTL8127 10GbE, PCI `0000:01:00.0`) – static `192.168.178.254/24` and ULA `fd00:1337:cafe:1::254/64`, native IPv6 RA via `systemd-networkd`
* **VPN Interface:** `wg0` (WireGuard UDP 51820), managed through wgdashboard in Docker – `10.0.0.254/24` and `fd00:1337:cafe:2::254/64`
* **DNS:** AdGuard Home (Docker, `network_mode: host`, bound to LAN IPs + loopback) combined with `systemd-resolved` (`DNSStubListener=yes` on `127.0.0.53` as host resolver with fallback DNS)
* **Power & Networking:** TLP 1.11 (`SAV`), `udev` ASPM L1 rule for RTL8127, `network-tuning.sh` (EEE, CAKE SQM, `fq`), and hardened `iptables`/`ip6tables` rules

> **Preparation:** After the base Ubuntu installation, place all backed-up configuration files from this repository into `~/beelink-config/`.

## 1. Base Installation & Packages

1. Install **Ubuntu Server 26.04.1 LTS** on the Beelink EQi. For the initial setup, connect only the WAN port (`enp88s0`) to your existing network and log in via SSH.

2. Update the system, remove `ufw`, and install all required base packages:

   ```bash
   sudo apt-get update && sudo apt-get upgrade -y
   sudo apt-get purge -y ufw
   sudo apt-get install -y \
     ca-certificates curl gnupg ethtool iproute2 pciutils \
     iptables-persistent netfilter-persistent nftables conntrack \
     wireguard btrfs-progs rsync python3 fwupd msmtp
   ```

   *(When prompted by `iptables-persistent` to save current rules, select **No** twice—the finalized rulesets will be installed in Step 7.)*

3. **Install TLP 1.11 from the official PPA** *(do not install `powertop.service`—TLP and the `udev` rule handle power management without conflicts)*:

   ```bash
   sudo add-apt-repository -y ppa:linrunner/tlp
   sudo apt-get update
   sudo apt-get install -y tlp tlp-pd tlp-rdw
   ```

4. **Install Docker Engine:**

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

   *Verification:* `docker --version` and `tlp-stat -s | head -n 5` return version/status information without errors.

5. **Deploy Arcane for Docker container management** using the included `compose_arcane.yaml`:

   For a new Arcane installation, generate a key with `openssl rand -hex 32`. If Arcane is already initialized, use its existing key instead; changing it can make stored encrypted data unreadable.

   ```bash
   sudo install -d -m 700 /etc/arcane
   openssl rand -hex 32
   sudoedit /etc/arcane/arcane.env
   ```

   Add `ARCANE_ENCRYPTION_KEY=<generated-value>` to `/etc/arcane/arcane.env`, replacing the placeholder with the generated key. Save the file, then run:

   ```bash
   sudo chmod 600 /etc/arcane/arcane.env
   sudo mkdir -p /mnt/data/docker/arcane
   sudo chown 1000:1000 /mnt/data/docker/arcane
   sudo docker compose --env-file /etc/arcane/arcane.env -f ~/beelink-config/compose_arcane.yaml up -d
   ```

   Open `http://192.168.178.254:3552` from the LAN and complete the initial setup. Keep the encryption key unchanged and back it up securely; Arcane needs it to decrypt stored data. The Compose file uses host networking and mounts the Docker socket. This grants Arcane control over Docker, so restrict access to trusted LAN/VPN clients and do not expose its web interface to the internet.

6. *(Optional)* **Webmin for read-only monitoring** (do not modify network settings via Webmin):

   ```bash
   curl -fsSL -o /tmp/webmin-setup-repo.sh https://raw.githubusercontent.com/webmin/webmin/master/webmin-setup-repo.sh
   sudo sh /tmp/webmin-setup-repo.sh
   sudo apt-get install -y webmin --install-recommends
   ```

## 2. Kernel Network Stack & Hardening (`sysctl`)

Copy `99-router.conf` to `/etc/sysctl.d/99-router.conf`. The file configures IPv4/IPv6 forwarding, strict reverse-path filtering, redirect/source-route protection, Martian logging, TCP/queue tuning, BBR and CAKE, and strict conntrack behavior.

For IPv6, the WAN interface (`enp88s0`) receives Router Advertisements through Netplan/`systemd-networkd`; there is intentionally no `accept_ra` override for that interface in `99-router.conf`, so the setting in `override_enp88s0.conf` remains authoritative. Router solicitations are disabled by `net.ipv6.conf.all.router_solicitations=0` and `net.ipv6.conf.default.router_solicitations=0`. The LAN interface keeps automatic configuration disabled in `sysctl` and receives its IPv6 Router Advertisement configuration from `override_enp1s0.conf`.

```bash
sudo install -m 644 ~/beelink-config/99-router.conf /etc/sysctl.d/99-router.conf
sudo sysctl --system
```

*Verification:* `sudo sysctl net.ipv4.ip_forward net.ipv6.conf.all.forwarding net.ipv4.tcp_congestion_control net.core.default_qdisc net.ipv6.conf.all.accept_ra net.ipv6.conf.enp88s0.accept_ra net.ipv6.conf.all.router_solicitations net.netfilter.nf_conntrack_tcp_loose` should show IPv4/IPv6 forwarding enabled, `bbr`, `cake`, `accept_ra=0` at the global scope, `accept_ra=1` on `enp88s0` as managed by `systemd-networkd`, router solicitations disabled, and strict conntrack (`tcp_loose=0`) enabled.

## 3. Networking: Netplan, IPv6 RA & `systemd-resolved`

1. **Remove default Netplan installer files and apply your custom configuration:**

   ```bash
   sudo rm -f /etc/netplan/00-installer-config.yaml /etc/netplan/50-cloud-init.yaml
   sudo install -m 600 ~/beelink-config/99-custom-config.yaml /etc/netplan/99-custom-config.yaml
   ```

   *(If `cloud-init` is active, disable its network management: `echo 'network: {config: disabled}' | sudo tee /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg`.)*

2. **Install `systemd-networkd` overrides for DHCPv6-PD and IPv6 RA** *(completely replaces `radvd`)*:

   ```bash
   sudo mkdir -p /etc/systemd/network/10-netplan-enp88s0.network.d
   sudo mkdir -p /etc/systemd/network/10-netplan-enp1s0.network.d

   sudo install -m 644 ~/beelink-config/override_enp88s0.conf \
     /etc/systemd/network/10-netplan-enp88s0.network.d/override.conf
   sudo install -m 644 ~/beelink-config/override_enp1s0.conf \
     /etc/systemd/network/10-netplan-enp1s0.network.d/override.conf
   ```

   > **Note on `override_enp1s0.conf`:** The line `DNS=fd00:1337:cafe:1::254 fe80::7a55:36ff:fe0c:c5d3` contains the link-local address of the LAN NIC (`enp1s0`). If you replace the hardware, verify this `fe80::` address with `ip -6 addr show dev enp1s0 scope link` and update it if needed.

3. **Apply Netplan:**

   ```bash
   sudo netplan apply
   ```

   *Verification:* `ip addr show enp1s0` shows `192.168.178.254/24` and `fd00:1337:cafe:1::254/64`; `networkctl status enp88s0` shows `routable`.

4. **Configure `systemd-resolved` (keep it enabled!):**
   Because `AdGuardHome.yaml` binds specifically to `192.168.178.254`, `fd00:1337:cafe:1::254`, `127.0.0.1`, and `::1` (and **not** to `127.0.0.53`), `systemd-resolved` stays enabled with `DNSStubListener=yes`. Host queries are routed through AdGuard Home during normal operation and automatically fall back to `FallbackDNS` if the container is down:

   ```bash
   sudo install -m 644 ~/beelink-config/resolved.conf /etc/systemd/resolved.conf
   sudo systemctl enable --now systemd-resolved
   sudo systemctl restart systemd-resolved
   ```

   *Verification:* `resolvectl status` shows `192.168.178.254` and `fd00:1337:cafe:1::254` as `Current DNS Server` along with the fallback list.

## 4. IPv4 DHCP (`AdGuard Home`)

The IPv4 DHCP server is now provided by AdGuard Home on `enp1s0`. The separate `isc-dhcp-server` service is not required and must not run at the same time.

The relevant settings in `AdGuardHome.yaml` are:

```yaml
dhcp:
  dhcpv4:
    gateway_ip: 192.168.178.254
    range_start: 192.168.178.10
    range_end: 192.168.178.200
    subnet_mask: 255.255.255.0
    options:
      - 42 ip 192.168.178.254
    lease_duration: 259200
  interface_name: enp1s0
  local_domain_name: home
  enabled: true
```

This assigns the router as gateway and DNS/NTP server, issues addresses from `192.168.178.10` to `192.168.178.200`, uses a 72-hour lease, and local domain suffix `home`.

Before enabling DHCP in AdGuard Home, stop and disable any legacy DHCP implementation:

```bash
sudo systemctl disable --now isc-dhcp-server 2>/dev/null || true
sudo ss -lunp | grep ':67 '
```

*Verification:* In the AdGuard Home web interface, open **Settings -> DHCP settings** and confirm that DHCP is enabled on `enp1s0`. Renew a client lease and confirm that it receives `192.168.178.254` as both gateway and DNS server.

## 5. AdGuard Home (Docker, `network_mode: host`)

1. Create the directories and copy `AdGuardHome.yaml` into place:

   ```bash
   mkdir -p /mnt/data/docker/adguard/{work,conf}
   install -m 644 ~/beelink-config/AdGuardHome.yaml /mnt/data/docker/adguard/conf/AdGuardHome.yaml
   ```

2. Create `docker-compose.yaml` and start the container:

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

   *Verification:* `sudo ss -tulpn | grep ':53 '` shows `AdGuardHome` listening on `192.168.178.254`, `fd00:1337:cafe:1::254`, `127.0.0.1`, and `::1`, while `systemd-resolve` listens separately on `127.0.0.53`; `dig @192.168.178.254 quad9.net +short` resolves an IP and `http://192.168.178.254:3000` is reachable. Safe Browsing is disabled in `AdGuardHome.yaml` (`safebrowsing_enabled: false`).

   `AdGuardHome.yaml` also enables DHCP on `enp1s0` and has a local DNS rewrite for `vaultwarden.home -> 192.168.178.254`.

### Optional: Caddy reverse proxy for Vaultwarden

The repository also contains `Caddyfile` for an internal Caddy service:

```caddy
vaultwarden.home:8443 {
    tls internal
    encode zstd gzip
    reverse_proxy vaultwarden:80
}
```

Copy it to the Caddy container configuration directory and place Caddy and Vaultwarden on the same Docker network:

```bash
sudo install -m 644 ~/beelink-config/Caddyfile /mnt/data/docker/caddy/Caddyfile
```

Vaultwarden is reachable through `https://vaultwarden.home:8443` only after `vaultwarden.home` resolves via AdGuard Home and the Caddy container can reach the `vaultwarden` service. Caddy uses a locally signed certificate (`tls internal`), so the issuer certificate must be trusted on client devices if they do not already trust Caddy's local CA.

## 6. WireGuard VPN via wgdashboard

WireGuard is managed through the wgdashboard Docker deployment. Create and manage the `wg0` interface and client peers in wgdashboard; do not configure the tunnel separately in `/etc/wireguard/wg0.conf` or start `wg-quick@wg0`.

Use these network settings for the server interface:

```text
Address:     10.0.0.254/24, fd00:1337:cafe:2::254/64
Listen port: 51820
```

The firewall, forwarding, DNS DNAT, and NAT rules for `wg0` (`10.0.0.0/24` and `fd00:1337:cafe:2::/64`) are defined in `rules.v4` and `rules.v6`. Create client peers in wgdashboard and use its generated client configuration.

*Verification:* `sudo wg show` displays `interface: wg0` and `listening port: 51820`.

## 7. Firewall (`rules.v4` & `rules.v6`)

> **Important:** Start your remaining Docker stacks first (so the `br-nextcloud` network exists), or restart Docker once after loading the rules (`sudo systemctl restart docker`) so Docker cleanly re-injects its dynamic container rules into `rules.v4`.

The IPv4 rules accept DNS queries over TCP and UDP from both `br-nextcloud` and `docker0`, and DNAT-redirect external port 53 TCP/UDP traffic from `br-nextcloud`, `docker0`, and `wg0` to AdGuard Home (`192.168.178.254:53`).

```bash
sudo install -m 640 ~/beelink-config/rules.v4 /etc/iptables/rules.v4
sudo install -m 640 ~/beelink-config/rules.v6 /etc/iptables/rules.v6
sudo systemctl enable netfilter-persistent
sudo netfilter-persistent reload
```

*Verification:* `sudo iptables -L INPUT -n --line-numbers` shows `192.168.178.0/24` and DHCPv4 traffic accepted on `enp1s0`; `sudo iptables -L FORWARD -n --line-numbers` shows invalid connections dropped and established/related connections accepted. `sudo ip6tables -L INPUT -n` shows `policy DROP`, while LAN and WireGuard traffic are explicitly accepted by the rules.

## 8. Power-Saving Setup (TLP & PCIe ASPM L1)

1. **Install TLP configuration** (`SAV` profile, `PCIE_ASPM_ON_SAV=powersave`, runtime PM denylist `mei_me igc r8169`):

   ```bash
   sudo install -m 644 ~/beelink-config/tlp.conf /etc/tlp.conf
   sudo systemctl enable --now tlp.service
   sudo tlp start
   ```

2. **Install the `udev` rule for ASPM L1 on the Realtek RTL8127 (`0000:01:00.0`):**

   ```bash
   sudo install -m 644 ~/beelink-config/99-rtl8127-aspm.rules /etc/udev/rules.d/99-rtl8127-aspm.rules
   sudo udevadm control --reload-rules
   sudo udevadm trigger --subsystem-match=pci --sysname-match=0000:01:00.0
   ```

   *Verification:* `sudo lspci -vv -s 01:00.0 | grep LnkCtl:` shows `ASPM L1 Enabled`; `sudo dmesg -T | grep -i AER` shows no errors.

## 9. Network Tuning, EEE & CAKE SQM

1. **Install the tuning script and cycle-free `systemd` unit:**

   ```bash
   sudo install -m 755 ~/beelink-config/network-tuning.sh /usr/local/bin/network-tuning.sh
   sudo bash -n /usr/local/bin/network-tuning.sh

   sudo install -m 644 ~/beelink-config/network-tuning.service /etc/systemd/system/network-tuning.service
   sudo systemctl daemon-reload
   sudo systemd-analyze verify /etc/systemd/system/network-tuning.service
   sudo systemctl enable --now network-tuning.service
   ```

   `network-tuning.service` runs after `network-online.target`, `tlp.service`, `netfilter-persistent.service`, `docker.service`, and `wg-quick@wg0.service`. The boot run applies NIC/`ethtool` hardware tuning and resets firewall counters. To reapply queue/SQM tuning later without running `ethtool` (avoiding a NIC reset) and without resetting firewall counters, use:

   ```bash
   sudo /usr/local/bin/network-tuning.sh --reapply
   ```

   The script also creates `/etc/udev/rules.d/99-docker-veth-fq.rules`, which applies `fq` to newly created Docker/veth/bridge interfaces.

   *Verification:*
   * `systemctl status network-tuning.service --no-pager` shows `active (exited)` with no `ordering cycle`.
   * `tc qdisc show dev enp88s0` and `tc qdisc show dev ifb0` both show `qdisc cake`.
   * `sudo ethtool --show-eee enp88s0` shows `EEE status: enabled - active`.

## 10. Maintenance, IPv6 Watchdog & Telemetry Scripts

1. **Install the scripts:**

   ```bash
   sudo install -m 755 ~/beelink-config/logon.sh /usr/local/bin/logon.sh
   sudo install -m 755 ~/beelink-config/fw_stats.sh /usr/local/bin/fw_stats.sh
   sudo install -m 755 ~/beelink-config/btrfs-snapshot-manager.sh /usr/local/bin/btrfs-snapshot-manager.sh
   sudo install -m 755 ~/beelink-config/ipv6-watchdog.sh /usr/local/bin/ipv6-watchdog.sh
   ```

   `logon.sh` (v2.8.1) handles APT updates, journal/`-mtime +7` cache cleanup, `docker image prune -f`, Zigbee OTAU firmware updates (`755` directory, `644` files), and Btrfs-RO-snapshot external backups to `/mnt/data-extern`. It writes its run summary—including `backup_status` (`ok`, `skipped` when `/mnt/data-extern` is not mounted, or `failed`)—to `maintenance_status.json`, while `fw_stats.sh` exports firewall, conntrack, and CAKE metrics to `fw_stats.json` (sample outputs are included in this repository).

   The IPv6 watchdog reads the first global dynamic address on `enp88s0`, stores it in `/var/lib/misc/current_ipv6.txt`, and sends an email via `msmtp` after an address change. Configure the recipient inside `ipv6-watchdog.sh`, then test it with:

   ```bash
   sudo /usr/local/bin/ipv6-watchdog.sh
   cat /var/lib/misc/current_ipv6.txt
   ```

   Run it regularly, for example every hour via root's crontab:

   ```bash
   sudo crontab -e
   ```

   ```cron
   15 * * * * /usr/local/bin/ipv6-watchdog.sh
   ```

## 11. Cutover to Production & Final Verification

1. Power off your old router, the Beelink, and the fiber ONT. Rewire the connections (`enp88s0` to the ONT, `enp1s0` to your 10GbE switch), then boot the Beelink first, followed by the ONT.

2. After a full reboot, run the complete reference check:

   ```bash
   systemctl is-active tlp.service network-tuning.service docker netfilter-persistent
   sudo lspci -vv 2>/dev/null | grep -E '^(01|56|57|58):|LnkCtl:'
   sudo ethtool --show-eee enp88s0
   sudo ethtool enp1s0 | grep -E 'Speed:|Link detected:'
   sudo dmesg -T | grep -i AER | tail -n 5
   ```

   *Expected result:* All services `active`, all 4 PCIe devices showing `ASPM L1 Enabled`, `enp88s0` at `EEE enabled - active`, `enp1s0` at `10000Mb/s`, and no AER errors in the log.