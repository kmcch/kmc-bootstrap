#!/usr/bin/env bash
#
# KMC jump.sh
# Post-Install fuer die Jump-VM (Notzugang ins Kundennetz): installiert den Splashtop Streamer fuer Linux, bindet ihn
# mit dem Deploy-Code an unser Splashtop-Konto, prueft Firefox (Snap) und zeigt am Schluss Hostname, IP,
# Splashtop-Status und Firefox-Version. Idempotent: ein erneuter Lauf installiert nur, was fehlt oder aelter ist, und
# deployt nur auf Nachfrage neu.
#
# Ausfuehrung: root (sudo), interaktiv an der Konsole der VM oder per Splashtop. Ubuntu Server LTS amd64 mit Xfce (X11),
#              aufgesetzt mit autoinstall/user-data
# Aufruf:      sudo kmc-jump                    der Installer kopiert jump.sh von cidata.iso nach /usr/local/sbin
#              sudo bash jump.sh
#              curl -fsSL raw.githubusercontent.com/kmcch/kmc-bootstrap/main/j | sudo bash
#                                               oeffentliche Kopie, die Eingaben kommen dann von /dev/tty
# Abfrage:     Splashtop Deploy-Code, verdeckt. Leer lassen = nicht deployen. Der Code steht nie in einer Datei, im Log
#              oder in einer Ausgabe
# Log:         /var/log/kmc-jump.log (nur root), ab 1 MB nach kmc-jump.1.log. Nie der Deploy-Code
# Exitcodes:   0 ok, 1 Fehler (kein Netz, apt, snap), 2 falsches System (nicht root, nicht Ubuntu, nicht amd64),
#              3 Splashtop-Paket nicht geladen oder SHA256 falsch, 4 Deploy fehlgeschlagen
#
# Version 1.0, 11.12.2026 JB
# 1.0: Erste Version
#

set -euo pipefail
umask 077

SCRIPT_VERSION='1.0'
LOG='/var/log/kmc-jump.log'
LOG_MAX=1048576

# Splashtop Streamer fuer Linux, Ubuntu/Debian amd64. Quelle: Splashtop-Doku "Download Splashtop Streamer for Linux"
# (support-splashtopbusiness.splashtop.com, Artikel 360035513772) und README.md im Paket (Install, Deploy mit
# "splashtop-streamer deploy <Code>", Dienst SRStreamer.service). Das .tar.gz enthaelt die .deb und zwei READMEs.
# Neue Version: ST_VERSION, ST_SHA256 und ST_MD5 zusammen aendern.
ST_VERSION='3.8.6.0'
ST_HOST='download.splashtop.com'
ST_URL="https://$ST_HOST/linux/STB_CSRS_Ubuntu_v${ST_VERSION}_amd64.tar.gz"
# SHA256 des .tar.gz, von uns am 11.12.2026 berechnet. MD5 des .tar.gz von der Download-Seite, passte dazu.
ST_SHA256='4586a11dd313b6c2516df4491a3994d12ea800664eb2e344aaa69d669bf91769'
ST_MD5='ede9615d0e03146f68e6b4db29e27afe'
ST_PKG='splashtop-streamer'
ST_UNIT='SRStreamer.service'
# Datum des letzten erfolgreichen Deploy, nie der Code
ST_STATE='/var/lib/kmc-jump/splashtop-deployed'

export LC_ALL=C
export DEBIAN_FRONTEND=noninteractive

TMP=''
cleanup() { if [ -n "$TMP" ]; then rm -rf -- "$TMP"; fi; }
trap cleanup EXIT

ts() { date '+%Y-%m-%d %H:%M:%S'; }
log() {
    printf '%s\n' "$*"
    printf '%s %s\n' "$(ts)" "$*" >>"$LOG"
}
die() {
    local rc=$1
    shift
    log "FEHLER $*"
    log "Ende mit Exitcode $rc, Details in $LOG"
    exit "$rc"
}
# Befehl mit Ausgabe nur ins Log. Nie fuer einen Befehl mit dem Deploy-Code verwenden.
run() {
    printf '%s $ %s\n' "$(ts)" "$*" >>"$LOG"
    "$@" </dev/null >>"$LOG" 2>&1
}
have_tty() { { : </dev/tty; } 2>/dev/null; }

start_log() {
    if [ -f "$LOG" ] && [ "$(stat -c %s "$LOG")" -gt "$LOG_MAX" ]; then
        mv -f -- "$LOG" "${LOG%.log}.1.log"
    fi
    touch "$LOG"
    chmod 600 "$LOG"
    log "kmc-jump $SCRIPT_VERSION, Start $(ts)"
}

check_system() {
    local id ver arch
    # In einer Subshell, damit os-release keine Variablen des Scripts ueberschreibt
    # shellcheck source=/dev/null
    id=$(. /etc/os-release && printf '%s' "${ID:-}") || id=''
    # shellcheck source=/dev/null
    ver=$(. /etc/os-release && printf '%s' "${VERSION_ID:-}") || ver=''
    [ "$id" = 'ubuntu' ] || die 2 "nur fuer Ubuntu, gefunden: ${id:-unbekannt}"
    arch=$(dpkg --print-architecture) || arch=''
    [ "$arch" = 'amd64' ] || die 2 "nur fuer amd64, gefunden: $arch"
    log "System: Ubuntu $ver $arch, Hostname $(hostname)"
    [ "$ver" = '26.04' ] || log "WARN aufgebaut fuer Ubuntu 26.04, hier $ver"
}

check_net() {
    if ! getent ahosts "$ST_HOST" >/dev/null 2>&1; then
        die 1 "$ST_HOST nicht aufloesbar: Netz und DNS pruefen (ip -br a, resolvectl status)"
    fi
    log 'Netz: ok'
}

# Leer, wenn das Paket fehlt: dpkg-query endet dann mit 1, das darf mit pipefail und set -e nicht abbrechen
splashtop_version() {
    { dpkg-query -W -f='${Status} ${Version}\n' "$ST_PKG" 2>/dev/null || true; } |
        awk '$1 == "install" && $3 == "installed" { print $4 }'
}
install_splashtop() {
    local cur tgz deb pkg
    local -a debs
    cur=$(splashtop_version)
    if [ -n "$cur" ] && dpkg --compare-versions "$cur" ge "$ST_VERSION"; then
        log "Splashtop: $cur installiert, aktuell"
    else
        log "Splashtop: lade $ST_VERSION von $ST_HOST${cur:+ (installiert: $cur)}"
        TMP=$(mktemp -d)
        chmod 755 "$TMP"
        tgz="$TMP/streamer.tar.gz"
        run curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --max-time 600 -o "$tgz" "$ST_URL" ||
            die 3 "Download fehlgeschlagen: $ST_URL"
        [ "$(sha256sum "$tgz" | awk '{ print $1 }')" = "$ST_SHA256" ] ||
            die 3 'SHA256 des Splashtop-Pakets passt nicht, nichts installiert'
        [ "$(md5sum "$tgz" | awk '{ print $1 }')" = "$ST_MD5" ] ||
            die 3 'MD5 des Splashtop-Pakets passt nicht zur Download-Seite, nichts installiert'
        mkdir "$TMP/x"
        run tar -xzf "$tgz" -C "$TMP/x" --no-same-owner || die 3 'Splashtop-Paket nicht lesbar'
        mapfile -t debs < <(find "$TMP/x" -type f -name '*.deb')
        [ "${#debs[@]}" -eq 1 ] || die 3 "Splashtop-Paket enthaelt ${#debs[@]} statt genau einer .deb"
        deb=${debs[0]}
        pkg=$(dpkg-deb -f "$deb" Package) || die 3 'Splashtop-Paket nicht lesbar (dpkg-deb)'
        [ "$pkg" = "$ST_PKG" ] || die 3 "Splashtop-Paket heisst $pkg statt $ST_PKG, nichts installiert"
        chmod -R a+rX "$TMP/x"
        run apt-get update || die 1 'apt-get update fehlgeschlagen'
        # postinst von Splashtop ruft setfacl auf (Paket acl), ohne es als Abhaengigkeit zu nennen
        run apt-get install -y acl || die 1 'Paket acl nicht installiert'
        run apt-get install -y "$deb" || die 1 'Splashtop nicht installiert, Details im Log'
        log "Splashtop: $(splashtop_version) installiert"
    fi
    if ! systemctl is-active --quiet "$ST_UNIT"; then
        run systemctl enable --now "$ST_UNIT" || log "WARN Dienst $ST_UNIT startet nicht"
    fi
}

# Fragt den Deploy-Code verdeckt ab und gibt ihn nur als Argument an splashtop-streamer (so dokumentiert, als root
# ruft es SRUtility --deploy auf und startet den Dienst neu). Der Code kommt nie in Log, Datei oder Ausgabe: die
# Ausgabe von splashtop-streamer wird vor dem Log maskiert. Waehrend des Aufrufs steht er in der Prozessliste.
deploy_splashtop() {
    local code='' out='' rc=0 try when=''
    command -v splashtop-streamer >/dev/null 2>&1 || die 4 'splashtop-streamer nicht gefunden'
    if ! have_tty; then
        log 'WARN keine Konsole fuer die Abfrage, Deploy uebersprungen'
        return 0
    fi
    if [ -f "$ST_STATE" ]; then
        when=$(cat "$ST_STATE") || when='?'
        log "Splashtop: schon deployed am $when, neuer Code nur bei Bedarf"
    fi
    for try in 1 2 3; do
        IFS= read -rsp 'Splashtop Deploy-Code (verdeckt, leer = ueberspringen): ' code </dev/tty || code=''
        printf '\n' >/dev/tty
        code=${code//[[:space:]]/}
        if [ -z "$code" ] || [[ $code =~ ^[A-Za-z0-9]{8,32}$ ]]; then
            break
        fi
        log "Format ungueltig (nur Buchstaben und Ziffern, 8 bis 32 Zeichen), Versuch $try von 3"
        code=''
    done
    if [ -z "$code" ]; then
        log 'Splashtop: Deploy uebersprungen'
        return 0
    fi
    log 'Splashtop: Deploy laeuft'
    out=$(splashtop-streamer deploy "$code" </dev/null 2>&1) || rc=$?
    out=${out//"$code"/[Code]}
    code=''
    unset code
    printf '%s splashtop-streamer deploy [Code], rc %s\n%s\n' "$(ts)" "$rc" "$out" >>"$LOG"
    if [ "$rc" -ne 0 ]; then
        printf '%s\n' "$out" | tail -n 5 | LC_ALL=C tr -cd '\11\12\40-\176'
        die 4 "Deploy fehlgeschlagen (rc $rc), Code pruefen und kmc-jump neu starten"
    fi
    mkdir -p "$(dirname "$ST_STATE")"
    date '+%d.%m.%Y %H:%M' >"$ST_STATE"
    log 'Splashtop: Deploy ok, VM in der Splashtop-Konsole pruefen'
}

splashtop_status() {
    local v a d='nicht deployed'
    v=$(splashtop_version)
    if [ -z "$v" ]; then
        printf 'nicht installiert'
        return 0
    fi
    a="${ST_UNIT%.service} $(systemctl is-active "$ST_UNIT" 2>/dev/null || true)"
    if [ -f "$ST_STATE" ]; then
        d="deployed $(cat "$ST_STATE")"
    fi
    printf '%s, %s, %s' "$v" "$a" "$d"
}

ensure_firefox() {
    if snap list firefox >/dev/null 2>&1; then
        run snap refresh firefox || log 'WARN Firefox nicht aktualisiert (laeuft Firefox gerade?), snapd holt es spaeter'
    else
        log 'Firefox: installiere Snap'
        run snap install firefox || die 1 'Firefox (Snap) nicht installiert'
    fi
    log "Firefox: $(firefox_version)"
}
firefox_version() {
    { snap list firefox 2>/dev/null || true; } | awk 'NR == 2 { print $2 }'
}

main_ip() {
    local ip
    ip=$({ ip -4 -o route get 1.1.1.1 2>/dev/null || true; } |
        awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }')
    [ -n "$ip" ] || ip=$({ hostname -I 2>/dev/null || true; } | awk '{ print $1 }')
    printf '%s' "${ip:-keine}"
}

summary() {
    local line='------------------------------------------------------------'
    log "$line"
    log "Hostname:   $(hostname)"
    log "IP:         $(main_ip)"
    log "Splashtop:  $(splashtop_status)"
    log "Firefox:    $(firefox_version)"
    log "$line"
}

main() {
    if [ "$(id -u)" -ne 0 ]; then
        printf 'FEHLER bitte mit sudo starten: sudo kmc-jump\n' >&2
        exit 2
    fi
    start_log
    check_system
    check_net
    install_splashtop
    deploy_splashtop
    ensure_firefox
    summary
    log 'Ende, ok'
}

main "$@"
