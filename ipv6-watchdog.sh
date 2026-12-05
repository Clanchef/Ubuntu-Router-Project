#!/usr/bin/env bash
# /usr/local/bin/ipv6-watchdog.sh
set -euo pipefail

# --- Konfiguration ---
INTERFACE="enp88s0"
# Fester Pfad, um unabhaengig vom ausfuehrenden User (z.B. root) zu sein
CACHE_FILE="/var/lib/misc/current_ipv6.txt"
EMAIL="martin_unger@web.de"

# Stellt sicher, dass das Cache-Verzeichnis existiert
mkdir -p "$(dirname "$CACHE_FILE")"

# --- 1. Aktuelle IPv6 extrahieren ---
# Erfasst gezielt die globale, nicht-temporaere EUI-64/SLAAC-Adresse
CURRENT_IPV6=$(ip -6 addr show dev "$INTERFACE" scope global dynamic 2>/dev/null | \
               grep -v "temporary" | \
               awk '/inet6/ {print $2}' | \
               cut -d/ -f1 | \
               head -n1 || true)

# --- 2. Validierung ---
if [ -z "$CURRENT_IPV6" ]; then
    echo "WARNUNG: Keine globale IPv6-Adresse auf $INTERFACE gefunden."
    exit 0 # Verhindert Fehler-Spam im Mailer/Cron
fi

# --- 3. Vergleichs-Logik ---
if [ -f "$CACHE_FILE" ]; then
    OLD_IPV6=$(cat "$CACHE_FILE")
else
    OLD_IPV6="Keine (Erster Lauf)"
fi

if [ "$CURRENT_IPV6" != "$OLD_IPV6" ]; then
    echo "IPv6 Wechsel erkannt!"
    echo "Alt: $OLD_IPV6"
    echo "Neu: $CURRENT_IPV6"

# --- 4. Benachrichtigung via msmtp (vollstaendige RFC-Header) ---
    printf "To: %s\nFrom: %s\nSubject: IPv6 Adresswechsel auf beelink\nContent-Type: text/plain; charset=utf-8\n\nHallo Martin,\n\ndein System hat eine neue IPv6-Adresse erhalten.\n\nAlte IP: %s\nNeue IP: %s\n\nZeitpunkt: %s\n" \
    "$EMAIL" "$EMAIL" "$OLD_IPV6" "$CURRENT_IPV6" "$(date)" | /usr/bin/msmtp "$EMAIL"

    # --- 5. Cache aktualisieren ---
    echo "$CURRENT_IPV6" > "$CACHE_FILE"
else
    echo "IPv6 ist unveraendert: $CURRENT_IPV6"
fi