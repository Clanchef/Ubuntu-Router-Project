#!/usr/bin/env bash
# /usr/local/bin/logon.sh
# Wartung & Backup Skript für Beelink EQi
# Version: 2.8.1 (Hardened APT, Btrfs-RO-Snapshot Backup, Fast OTAU, Pre-Reboot JSON, Backup-Status)
set -euo pipefail

# --- 0. Root-Prüfung & Lock gegen überlappende Läufe ---
if [ "$EUID" -ne 0 ]; then
    echo "ERROR: Dieses Skript muss als root ausgeführt werden (sudo)!" >&2
    exit 1
fi

exec 200>/run/beelink-maintenance.lock
flock -n 200 || { echo "Läuft bereits, breche ab."; exit 1; }

export DEBIAN_FRONTEND=noninteractive

TEMP_INDEX=""
DOCKER_SNAP="/mnt/data/.docker-backup-snap"

cleanup() {
    [ -n "$TEMP_INDEX" ] && rm -f "$TEMP_INDEX"
    if [ -d "$DOCKER_SNAP" ] && command -v btrfs &>/dev/null; then
        btrfs subvolume delete "$DOCKER_SNAP" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

# --- Boot-Erkennung: Prüfen ob seit dem letzten Lauf gebootet wurde ---
BOOT_TIME=$(uptime -s 2>/dev/null || uptime | awk -F'up' '{print $1}')
BOOT_STATE_FILE="/var/lib/beelink-last-boot"

if [ -f "$BOOT_STATE_FILE" ]; then
    LAST_BOOT=$(cat "$BOOT_STATE_FILE")
    if [ "$BOOT_TIME" != "$LAST_BOOT" ]; then
        echo "[i] System-Neustart seit dem letzten Lauf erkannt!"
        rm -f /var/run/reboot-required
        echo "$BOOT_TIME" > "$BOOT_STATE_FILE"
    fi
else
    echo "$BOOT_TIME" > "$BOOT_STATE_FILE"
fi

STATUS_FILE="/mnt/data/docker/homeassistant/maintenance_status.json"
APT_OK=1
BACKUP_OK=1
BACKUP_STATUS="ok"

rsync_safe() {
    local rc=0
    rsync "$@" || rc=$?
    if [ "$rc" -eq 0 ] || [ "$rc" -eq 24 ]; then
        return 0
    fi
    echo "⚠️ rsync fehlgeschlagen (rc=$rc): $*" >&2
    BACKUP_OK=0
    BACKUP_STATUS="failed"
    return 0
}

write_status_json() {
    local rebooting_now="$1"
    tee "$STATUS_FILE" > /dev/null <<EOF || echo "WARNUNG: Status-Datei konnte nicht geschrieben werden" >&2
{
  "last_run": "$(date -Iseconds)",
  "apt_ok": $APT_OK,
  "backup_ok": $BACKUP_OK,
  "backup_status": "$BACKUP_STATUS",
  "reboot_pending": $([ "$REBOOT_PENDING" -eq 1 ] && echo true || echo false),
  "rebooting_now": $rebooting_now,
  "freed_mb": ${SAVED}
}
EOF
    chown martin:martin "$STATUS_FILE" 2>/dev/null || true
}

# --- Initialisierung ---
BEFORE=$(df / --output=avail | tail -1 | tr -d ' ')
echo "--- Starte Systemwartung auf Beelink EQi ($(hostname)) ---"
echo "Zeitpunkt: $(date)"

# --- 1. APT: Updates & Kernel ---
echo "--- Updates: APT & System ---"

if ! apt-get update -o Acquire::Retries=3 -o Acquire::http::Timeout="10"; then
    echo -e "\033[1;33m⚠️  APT update fehlgeschlagen (auch nach Retries). Markiere für Status-Datei...\033[0m"
    APT_OK=0
fi

if ! apt-get dist-upgrade -y \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    --fix-missing; then
    echo -e "\033[1;33m⚠️  Upgrade unvollständig, aber System bleibt konsistent...\033[0m"
    APT_OK=0
fi

apt-get autoremove --purge -y
apt-get autoclean -y

# --- 2. Cleanup: Journal & Cache ---
echo "--- Cleanup: Journal & Cache ---"
journalctl --vacuum-time=3d --vacuum-size=50M || true
find /home/martin/.cache/ -type f -mtime +7 -delete 2>/dev/null || true

# --- 2b. Papierkörbe direkt leeren (per find) ---
echo "--- Cleanup: Papierkörbe leeren (Direktlöschung) ---"

if [ -d "/home/martin/.local/share/Trash/files" ]; then
    find /home/martin/.local/share/Trash/files -mindepth 1 -delete 2>/dev/null || true
    find /home/martin/.local/share/Trash/info -mindepth 1 -delete 2>/dev/null || true
fi

if [ -d "/root/.local/share/Trash/files" ]; then
    find /root/.local/share/Trash/files -mindepth 1 -delete 2>/dev/null || true
    find /root/.local/share/Trash/info -mindepth 1 -delete 2>/dev/null || true
fi

# Samba-Papierkörbe auf /mnt/data/storage (.recycle) erst nach 7 Tagen bereinigen
while IFS= read -r -d '' recycle_dir; do
    find "$recycle_dir" -mindepth 1 -mtime +7 -delete 2>/dev/null || true
done < <(find /mnt/data/storage -type d -name ".recycle" -print0 2>/dev/null)

if [ -d "/home/martin/.local/share/Trash" ]; then
    du -sh /home/martin/.local/share/Trash 2>/dev/null || true
fi

echo "-> Papierkörbe bereinigt (.recycle älter als 7 Tage entfernt)."

# --- 3. Hardware: Firmware & Intel Microcode ---
echo "--- Hardware: Firmware & Microcode (Beelink EQi) ---"
if command -v fwupdmgr &>/dev/null; then
    fwupdmgr refresh > /dev/null || true
    if fwupdmgr get-updates 2>/dev/null | grep -q "available"; then
        fwupdmgr update -y || true
    else
        echo "Firmware/BIOS ist aktuell."
    fi
fi

# --- 4. Snaps ---
if command -v snap &>/dev/null; then
    echo "--- Updates: Snap ---"
    snap refresh || true
    LANG=en_US.UTF-8 snap list --all | awk '/disabled/{print $1, $3}' | \
        while read -r name rev; do
            snap remove "$name" --revision="$rev" 2>/dev/null || true
        done
fi

# --- 5. Docker: Aufräumen ---
if command -v docker &>/dev/null; then
    echo "--- Docker Cleanup ---"
    docker image prune -f
fi

# --- 5b. Zigbee OTAU Firmware Downloads (Phoscon/deCONZ) ---
echo "--- Zigbee OTAU: Firmware-Updates laden ---"

OTAU_DIR="/mnt/data/docker/deconz/otau"
mkdir -p "$OTAU_DIR"

echo "-> Synchronisiere Koenkk OTA Index (alle Hersteller)..."
INDEX_URL="https://raw.githubusercontent.com/Koenkk/zigbee-OTA/master/index.json"
TEMP_INDEX="/tmp/zigbee_ota_index.$$.json"

if curl -fsSL --max-time 20 -o "$TEMP_INDEX" "$INDEX_URL"; then
    # Ein einzelner Python-Lauf parst JSON, bereinigt Altdateien und liefert nur fehlende (URL, Name)-Paare NUL-getrennt
    python3 - "$TEMP_INDEX" "$OTAU_DIR" <<'PYEOF' | xargs -0 -r -P 8 -n 2 bash -c '
        set -euo pipefail
        url="$1"
        target="$2"
        part_file="${target}.part.$$"
        if curl -fsSL --max-time 15 -o "$part_file" "$url"; then
            mv "$part_file" "$target"
            echo "   [OTAU] Neu: $(basename "$target")"
        else
            rm -f "$part_file"
        fi
    ' _
import json, os, sys, urllib.parse

index_path, otau_dir = sys.argv[1], sys.argv[2]

def clean_name(raw_url: str):
    path = urllib.parse.urlparse(raw_url).path
    decoded = os.path.basename(urllib.parse.unquote(os.path.basename(path)))
    if not decoded or decoded in (".", "..") or decoded.startswith(".") or "/" in decoded or "\x00" in decoded:
        return None
    return decoded

with open(index_path, "r", encoding="utf-8") as fh:
    data = json.load(fh)

valid = {}
for item in data:
    url = item.get("url")
    if isinstance(url, str):
        name = clean_name(url)
        if name:
            valid[name] = url

print(f"   {len(valid)} Firmware-Dateien im Index gefunden.", file=sys.stderr)

if len(valid) < 100:
    print(f"\033[1;33m⚠️  Nur {len(valid)} URLs im Index — wirkt unvollständig. Cleanup übersprungen.\033[0m", file=sys.stderr)
else:
    for entry in os.scandir(otau_dir):
        if not entry.is_file() or ".part." in entry.name:
            continue
        if entry.name not in valid:
            print(f"   [OTAU] Entferne veraltet: {entry.name}", file=sys.stderr)
            try:
                os.remove(entry.path)
            except OSError:
                pass

out = sys.stdout.buffer
for name, url in valid.items():
    target = os.path.join(otau_dir, name)
    if not os.path.isfile(target):
        out.write(url.encode("utf-8") + b"\x00" + target.encode("utf-8") + b"\x00")
PYEOF
    rm -f "$TEMP_INDEX"
    TEMP_INDEX=""
else
    echo -e "\033[1;33m⚠️  Koenkk OTA Index nicht erreichbar — OTAU-Update übersprungen.\033[0m"
fi

chown -R martin:martin "$OTAU_DIR"
chmod 755 "$OTAU_DIR"
find "$OTAU_DIR" -type f -exec chmod 644 {} +
echo "-> OTAU-Verzeichnis enthält jetzt $(find "$OTAU_DIR" -maxdepth 1 -type f | wc -l) Firmware-Dateien."

# --- 6. Datensicherung extern ---
echo "--- Datensicherung extern ---"

EXT_BACKUP_DIR="/mnt/data-extern"
SRC_BASE="/mnt/data"

if ! mountpoint -q "$EXT_BACKUP_DIR"; then
    echo "-> Externes Laufwerk ($EXT_BACKUP_DIR) nicht gemountet — überspringe externes Backup."
    BACKUP_STATUS="skipped"
elif ! mountpoint -q "$SRC_BASE"; then
    echo "⚠️ Quelle $SRC_BASE ist nicht gemountet — breche externes Backup ab."
    BACKUP_OK=0
    BACKUP_STATUS="failed"
elif [ -n "$(ls -A "$SRC_BASE/storage/Public" 2>/dev/null)" ] && [ -n "$(ls -A "$SRC_BASE/docker" 2>/dev/null)" ]; then
    echo "-> Externes Laufwerk und Quelle erkannt -> Starte Synchronisation..."

    rsync_safe -a --delete --stats "$SRC_BASE/storage/Public/" "$EXT_BACKUP_DIR/Public/"
    rsync_safe -a --delete --stats "$SRC_BASE/storage/Transfer/" "$EXT_BACKUP_DIR/Transfer/"
    rsync_safe -a --delete --stats "$SRC_BASE/storage/XBMC/" "$EXT_BACKUP_DIR/XBMC/"

    # Konsistentes Docker-Backup über kurzlebigen Btrfs-RO-Snapshot (falls Subvolume)
    if command -v btrfs &>/dev/null && btrfs subvolume show "$SRC_BASE/docker" &>/dev/null; then
        echo "-> Erstelle Btrfs-RO-Snapshot für docker/..."
        [ -d "$DOCKER_SNAP" ] && btrfs subvolume delete "$DOCKER_SNAP" >/dev/null 2>&1 || true
        btrfs subvolume snapshot -r "$SRC_BASE/docker" "$DOCKER_SNAP" >/dev/null
        rsync_safe -a --delete --stats "$DOCKER_SNAP/" "$EXT_BACKUP_DIR/docker/"
        btrfs subvolume delete "$DOCKER_SNAP" >/dev/null
    else
        rsync_safe -a --delete --stats "$SRC_BASE/docker/" "$EXT_BACKUP_DIR/docker/"
    fi

    echo "-> Externes Backup abgeschlossen (Status: $BACKUP_STATUS, BACKUP_OK=$BACKUP_OK)."
else
    echo "⚠️ Quellverzeichnisse unter $SRC_BASE wirken leer — überspringe rsync --delete zum Schutz des Backups."
    BACKUP_OK=0
    BACKUP_STATUS="failed"
fi

# --- 7. Statistik ---
AFTER=$(df / --output=avail | tail -1 | tr -d ' ')
SAVED=$(( (AFTER - BEFORE) / 1024 ))
echo "-------------------------------------------"
echo "Wartung abgeschlossen! Freigegeben: ${SAVED} MB"
echo "Verfügbarer Speicher: $(( AFTER / 1024 / 1024 )) GB"
echo "-------------------------------------------"

# --- 8. Release-Check ---
echo "--- Release-Check ---"
CURRENT_VER=$(lsb_release -rs 2>/dev/null || echo "26.04")
if [[ "$CURRENT_VER" == "26.04" ]]; then
    UPGRADE_AVAILABLE=$(do-release-upgrade -c 2>/dev/null | \
        grep -oE "New release '[0-9]+\.[0-9]+" || true)
    if [[ -n "$UPGRADE_AVAILABLE" ]]; then
        NEXT_VER=$(echo "$UPGRADE_AVAILABLE" | grep -oE "[0-9]+\.[0-9]+")
        echo -e "\n\033[1;35m[★] UPGRADE-INFO: Ubuntu $NEXT_VER LTS steht bereit!\033[0m"
        echo "Dein Beelink EQi läuft aktuell auf $CURRENT_VER."
        echo "Empfehlung: Warte bis .1-Release für maximale Stabilität."
        echo "Upgrade-Befehl: sudo do-release-upgrade"
    else
        echo "Ubuntu $CURRENT_VER ist auf dem neuesten Stand."
    fi
fi

# --- 9. Netzwerk-Tuning anwenden ---
if [ -x "/usr/local/bin/network-tuning.sh" ]; then
    echo "--- Netzwerk-Tuning & CAKE SQM Shaper ---"
    /usr/local/bin/network-tuning.sh --reapply || echo "⚠️ Warnung: Netzwerk-Tuning mit Fehler beendet."
else
    echo "⚠️ Netzwerk-Tuning Skript nicht gefunden oder nicht ausführbar."
fi

# --- 10. Status-JSON für Home Assistant schreiben ---
REBOOT_FILE="/var/run/reboot-required"
REBOOT_PENDING=0
if [ -f "$REBOOT_FILE" ]; then
    REBOOT_PENDING=1
    echo -e "\n\033[1;31m[!] REBOOT ERFORDERLICH: System-Update registriert!\033[0m"
fi

write_status_json false

# --- 11. Reboot-Check (erst NACH dem Schreiben der Status-JSON) ---
if [ "$REBOOT_PENDING" -eq 1 ]; then
    if [ -t 0 ]; then
        read -r -p "Jetzt neu starten? (y/n): " choice
        if [[ "$choice" =~ ^[YyJj]$ ]]; then
            write_status_json true
            reboot
        fi
    else
        echo "Nicht-interaktiver Lauf (Timer/Cron) — Neustart erforderlich, aber automatischer Reboot ist deaktiviert."
    fi
else
    echo "Kein System-Neustart erforderlich."
fi