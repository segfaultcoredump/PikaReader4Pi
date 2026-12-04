
#!/usr/bin/env bash
#
# Copyright (C) 2026 John Garner <segfaultcoredump@gmail.com>
#
#  This program is free software: you can redistribute it and/or modify
#  it under the terms of the GNU General Public License as published by
#  the Free Software Foundation, either version 3 of the License, or
#  (at your option) any later version.
#
#  This program is distributed in the hope that it will be useful,
#  but WITHOUT ANY WARRANTY; without even the implied warranty of
#  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
#  GNU General Public License for more details.
#
#  You should have received a copy of the GNU General Public License
#  along with this program.  If not, see <http://www.gnu.org/licenses/>.
#
# PikaReader4Pi guided installer.
#
# Sets up a stock Raspberry Pi OS (Trixie or newer) Pi as a PikaReader4Pi unit: asks a set of
# questions, shows what it will do, and after a "yes" configures the OS, the network, the
# GPS / RTC / chrony time sync, installs PikaReader and PikaReader4Pi under /opt/pikareader,
# writes both config files and enables the pikareader4pi systemd service.
#
#   curl -fsSL https://raw.githubusercontent.com/PikaTimer/PikaReader4Pi/main/setup.sh | sudo bash
#
# or from a copy on disk:  sudo bash setup.sh [--dry-run]
#
# If a reboot is needed part way through (I2C, serial port, overlays, journaling), the answers
# are saved in /root and the script tells you to run  sudo bash /root/pikareader-setup.sh
# after the reboot. Run it again later (sudo bash /opt/pikareader/bin/setup.sh) to update the
# software or change the setup.
#
# Environment overrides (put them after sudo, e.g. "... | sudo PR4PI_REF=v1.0 bash"):
#   PR4PI_REPO          git URL of PikaReader4Pi   (default https://github.com/PikaTimer/PikaReader4Pi.git)
#   PR4PI_REF           branch or tag to install    (default main)
#   PR4PI_SRC           install PikaReader4Pi from this local directory instead of git (testing)
#   PR4PI_SETUP_URL     where to download this script again for the post-reboot resume
#   PIKAREADER_REPO     GitHub owner/repo of PikaReader (default PikaTimer/PikaReader)
#   PIKAREADER_RELEASE  release to offer first: "latest" or a tag (default latest)
#   PIKAREADER_JAR      local path or URL of a PikaReader jar (skips the GitHub release lookup)
#   PIKA_SETUP_SKIP_PI_CHECK=1  run on something that isn't a Pi (testing, with --dry-run)
#
# The whole script is functions; nothing runs until the last line, so a partial download
# can never run half a script.

# Validators are called indirectly (by name) and /etc/os-release only exists on the target:
# shellcheck disable=SC2329,SC1091
set -Eeuo pipefail

PR4PI_REPO=${PR4PI_REPO:-https://github.com/PikaTimer/PikaReader4Pi.git}
PR4PI_REF=${PR4PI_REF:-main}
PR4PI_SRC=${PR4PI_SRC:-}
PR4PI_SETUP_URL=${PR4PI_SETUP_URL:-}
PIKAREADER_REPO=${PIKAREADER_REPO:-PikaTimer/PikaReader}
PIKAREADER_RELEASE=${PIKAREADER_RELEASE:-latest}
PIKAREADER_JAR=${PIKAREADER_JAR:-}
PIKA_SETUP_SKIP_PI_CHECK=${PIKA_SETUP_SKIP_PI_CHECK:-0}

BASE=/opt/pikareader
SVC_USER=pikareader
SERVICE=pikareader4pi
UNIT_FILE=/etc/systemd/system/$SERVICE.service
APP_DIR=$BASE/app/PikaReader4Pi
LAUNCHER=$BASE/bin/PikaReader.sh
INSTALLED_SETUP=$BASE/bin/setup.sh
PR_CONFIG=$BASE/config/PikaReader.toml
P4_CONFIG=$BASE/config/PikaReader4Pi.cfg
STATUS_FILE=/run/pikareader/status
ETC_DIR=/etc/pikareader
ANSWERS_FILE=$ETC_DIR/setup-answers.conf      # root-owned: it is sourced by root on a re-run
STATE_FILE=/root/.pikareader-setup.state      # answers + stage while a setup is in progress (has the wifi password)
STASH=/root/pikareader-setup.sh               # copy of this script for the post-reboot resume
LOG_FILE=/root/pikareader-setup.log
MOTD_NOTICE=/etc/motd.d/pikareader-setup
CHRONY_DROPIN=/etc/chrony/conf.d/pikareader.conf
RTC_UDEV_RULE=/etc/udev/rules.d/85-pikareader-rtc.rules
WIFI_DISPATCHER=/etc/NetworkManager/dispatcher.d/99-wifi-exclusive.sh
OUR_MARK="Written by PikaReader4Pi setup.sh"
MARK_BEGIN="# >>> PikaReader4Pi setup (managed by setup.sh: this block is replaced on every run)"
MARK_END="# <<< PikaReader4Pi setup"
READER_ROUTE_METRIC=50

DRY_RUN=n
REBOOT_NEEDED=n
RTC_OK=n
BACKUP_DIR=
SELF_COPY=          # a verified copy of this script (for the stash and bin/setup.sh)
STAGE=

########################################################################################
# Output and input

setup_colors() {
    if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
        C_B=$'\e[1m' C_R=$'\e[31m' C_G=$'\e[32m' C_Y=$'\e[33m' C_C=$'\e[36m' C_0=$'\e[0m'
    else
        C_B='' C_R='' C_G='' C_Y='' C_C='' C_0=''
    fi
}

say()     { printf '%s\n' "$*"; }
note()    { printf '   %s\n' "$*"; }
info()    { printf '%s->%s %s\n' "$C_G$C_B" "$C_0" "$*"; }
warn()    { printf '%sWARNING:%s %s\n' "$C_Y$C_B" "$C_0" "$*"; }
die()     { printf '%sERROR:%s %s\n' "$C_R$C_B" "$C_0" "$*"; exit 1; }
section() { printf '\n%s== %s ==%s\n' "$C_C$C_B" "$*" "$C_0"; }
bullet()  { printf '  * %s\n' "$*"; }

on_error() {
    local status=$? line=$1 cmd=$2
    printf '\n%sERROR:%s "%s" failed (exit %s) at line %s.\n' "$C_R$C_B" "$C_0" "$cmd" "$status" "$line"
    if [[ -f $STATE_FILE && -f $STASH ]]; then
        say "Your answers are saved. Fix the problem, then run:  sudo bash $STASH"
    fi
    if [[ -f $LOG_FILE ]]; then
        say "The full output is in $LOG_FILE"
    fi
    exit "$status"
}

trim() {
    local s=$1
    s=${s#"${s%%[![:space:]]*}"}
    s=${s%"${s##*[![:space:]]}"}
    printf '%s' "$s"
}

# Prompts are read from the terminal: when piped from curl, stdin is the script itself.
tty_read() {
    local line
    if [[ ${2:-} == -s ]]; then
        IFS= read -rs line </dev/tty || die "Can't read from the terminal."
        printf '\n'
    else
        IFS= read -r line </dev/tty || die "Can't read from the terminal."
    fi
    printf -v "$1" '%s' "$line"
}

# getv NAME [default]: the value of the variable called NAME
getv() {
    local name=$1
    printf '%s' "${!name:-${2-}}"
}

# ask VAR "question" [default] [validator]
# The validator gets the answer and returns 0 if it is OK; otherwise it prints why.
ask() {
    local var=$1 question=$2 def=${3-} check=${4-} ans
    while :; do
        if [[ -n $def ]]; then
            printf '%s%s%s [%s]: ' "$C_B" "$question" "$C_0" "$def"
        else
            printf '%s%s%s: ' "$C_B" "$question" "$C_0"
        fi
        tty_read ans
        ans=$(trim "$ans")
        if [[ -z $ans ]]; then ans=$def; fi
        if [[ -n $check ]]; then
            if "$check" "$ans"; then break; fi
        elif [[ -n $ans ]]; then
            break
        else
            note "An answer is needed."
        fi
    done
    printf -v "$var" '%s' "$ans"
}

# ask_secret VAR "question" validator
ask_secret() {
    local var=$1 question=$2 check=$3 ans
    while :; do
        printf '%s%s%s: ' "$C_B" "$question" "$C_0"
        tty_read ans -s
        if "$check" "$ans"; then break; fi
    done
    printf -v "$var" '%s' "$ans"
}

# ask_yn VAR "question" y|n
ask_yn() {
    local var=$1 question=$2 def=${3:-y} ans hint=y/N
    if [[ $def == y ]]; then hint=Y/n; fi
    while :; do
        printf '%s%s%s [%s]: ' "$C_B" "$question" "$C_0" "$hint"
        tty_read ans
        ans=$(trim "${ans,,}")
        case ${ans:-$def} in
            y|yes) printf -v "$var" y; return 0 ;;
            n|no)  printf -v "$var" n; return 0 ;;
        esac
        note "Please answer y or n."
    done
}

# ask_choice VAR "question" default "value|description" ...
ask_choice() {
    local var=$1 question=$2 def=$3
    shift 3
    local -a vals=()
    local i=1 o v d ans defnum=''
    say "$C_B$question$C_0"
    for o in "$@"; do
        v=${o%%|*}
        d=''
        if [[ $o == *"|"* ]]; then d=${o#*|}; fi
        vals+=("$v")
        printf '  %d) %s%s\n' "$i" "$v" "${d:+  - $d}"
        if [[ $v == "$def" ]]; then defnum=$i; fi
        i=$((i + 1))
    done
    while :; do
        printf 'Choice%s: ' "${defnum:+ [$defnum]}"
        tty_read ans
        ans=$(trim "$ans")
        if [[ -z $ans && -n $defnum ]]; then ans=$defnum; fi
        if [[ $ans =~ ^[0-9]+$ ]] && (( 10#$ans >= 1 && 10#$ans <= ${#vals[@]} )); then
            printf -v "$var" '%s' "${vals[10#$ans - 1]}"
            return 0
        fi
        for v in "${vals[@]}"; do
            if [[ -n $ans && ${ans,,} == "${v,,}" ]]; then
                printf -v "$var" '%s' "$v"
                return 0
            fi
        done
        note "Pick a number from 1 to ${#vals[@]}."
    done
}

confirm_word() {  # confirm_word "question": true only if the user types yes
    local ans
    printf '%s%s%s ' "$C_B" "$1" "$C_0"
    tty_read ans
    [[ $(trim "${ans,,}") == yes ]]
}

########################################################################################
# Validators (print the reason and return 1 on a bad answer)

int_between() { [[ $1 =~ ^[0-9]+$ ]] && (( 10#$1 >= $2 && 10#$1 <= $3 )); }

v_hostname() {
    if [[ ! $1 =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
        note "Use lowercase letters, digits and '-' (not at the start or end), up to 63 characters."
        return 1
    fi
    case $1 in
        raspberrypi|raspberry|pi|localhost)
            note "'$1' is a stock name. Pick one that is unique to this unit, e.g. pr4-01."
            return 1 ;;
    esac
    return 0
}
v_unitid() {
    if [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]; then return 0; fi
    note "Use letters, digits, '.', '_' and '-', starting with a letter or digit, up to 64 characters."
    return 1
}
v_relay_url() {
    if (( ${#1} <= 2048 )) && [[ $1 =~ ^[Hh][Tt][Tt][Pp][Ss]?://[^/?#[:space:]]+(/[^?#[:space:]]*)?$ ]]; then
        if [[ ${1,,} == http://* ]]; then
            note "Plain http:// works, but https:// is better: the API key and secret go with every request."
        fi
        return 0
    fi
    note "Enter an http:// or https:// address with no spaces, '?' or '#', e.g. https://relay.example.com"
    return 1
}
# PikaRelay API keys and secrets: printable ASCII, no spaces, up to 128 characters
v_relay_cred() {
    local LC_ALL=C
    [[ $1 =~ ^[[:graph:]]{1,128}$ ]]
}
v_relay_key() {
    v_relay_cred "$1" && return 0
    note "Paste the key from the relay's Admin page: no spaces, up to 128 characters."
    return 1
}
v_relay_secret() {
    v_relay_cred "$1" && return 0
    note "Paste the secret shown when the key was created: no spaces, up to 128 characters."
    return 1
}
v_tz() {
    if [[ -n $1 && $1 != *..* && -f /usr/share/zoneinfo/$1 ]]; then return 0; fi
    note "Not a known timezone. Examples: America/Denver, Europe/London, UTC."
    return 1
}
v_port()    { int_between "$1" 1024 65535 && return 0; note "Enter a port from 1024 to 65535 (PikaReader doesn't run as root)."; return 1; }
v_days()    { int_between "$1" 1 36500 && return 0; note "Enter a number of days (1 or more)."; return 1; }
v_volume()  { int_between "$1" 0 100 && return 0; note "Enter 0 to 100."; return 1; }
v_readers() { int_between "$1" 1 8 && return 0; note "Enter 1 to 8."; return 1; }
v_cells0()  { int_between "$1" 0 40 && return 0; note "Enter the number of cells in series (0 to give the label voltage instead)."; return 1; }
v_posnum() {
    if [[ $1 =~ ^[0-9]+([.][0-9]+)?$ ]] && [[ ! $1 =~ ^0+([.]0+)?$ ]]; then return 0; fi
    note "Enter a number greater than 0, e.g. 24 or 12.8."
    return 1
}
BOARD_GPIO_PINS=" 3 5 7 8 10 11 12 13 15 16 18 19 21 22 23 24 26 27 28 29 31 32 33 35 36 37 38 40 "
v_pin() {
    if [[ $A_PIN_NUMBERING == board ]]; then
        if [[ $1 =~ ^[0-9]+$ && $BOARD_GPIO_PINS == *" $((10#$1)) "* ]]; then return 0; fi
        note "Not a GPIO pin on the 40-pin header. GPIO pins are: $BOARD_GPIO_PINS"
    else
        if int_between "$1" 2 27; then return 0; fi
        note "Enter a BCM GPIO number from 2 to 27."
    fi
    return 1
}
v_country() {
    local c=${1^^}
    if [[ $c =~ ^[A-Z]{2}$ ]] && grep -q "^$c"$'\t' /usr/share/zoneinfo/iso3166.tab 2>/dev/null; then return 0; fi
    note "Enter a 2-letter ISO country code, e.g. US, CA, GB, DE."
    return 1
}
v_ssid() {
    local LC_ALL=C
    if (( ${#1} >= 1 && ${#1} <= 32 )); then return 0; fi
    note "The network name must be 1 to 32 characters."
    return 1
}
v_psk() {
    if [[ $1 =~ ^[0-9A-Fa-f]{64}$ ]]; then return 0; fi
    if (( ${#1} >= 8 && ${#1} <= 63 )); then return 0; fi
    note "A WPA password is 8 to 63 characters."
    return 1
}
v_jar_src() {
    if [[ $1 =~ ^https?:// ]]; then return 0; fi
    if [[ -f $1 && -r $1 ]]; then return 0; fi
    note "Enter the path of a jar file on this Pi, or an http(s) URL."
    return 1
}
v_yes_no_word() {
    case ${1,,} in yes|no) return 0 ;; esac
    note "Type yes or no."
    return 1
}

########################################################################################
# IPv4 helpers (python's ipaddress module does the arithmetic)

pyip() {
    python3 -I - "$@" <<'PY'
import ipaddress as ip, sys
op, *a = sys.argv[1:]
def iface(s):
    i = ip.IPv4Interface(s)
    return i
try:
    if op == "ip":          # a valid address
        ip.IPv4Address(a[0])
    elif op == "iface":     # address/prefix with a usable host address; prints it normalized
        i = iface(a[0])
        n = i.network
        if not 8 <= n.prefixlen <= 30 or i.ip in (n.network_address, n.broadcast_address):
            sys.exit(1)
        print(i)
    elif op == "net":       # a network (host bits zero), prefix 8-30; prints it normalized
        n = ip.IPv4Network(a[0], strict=True)
        if not 8 <= n.prefixlen <= 30:
            sys.exit(1)
        print(n)
    elif op == "in":        # in IP NET-OR-IFACE: IP is a usable host in that network
        n = iface(a[1]).network
        x = ip.IPv4Address(a[0])
        sys.exit(0 if x in n and x not in (n.network_address, n.broadcast_address) else 1)
    elif op == "overlap":   # two networks overlap
        sys.exit(0 if iface(a[0]).network.overlaps(iface(a[1]).network) else 1)
    elif op == "netof":
        print(iface(a[0]).network)
    elif op == "addr":
        print(iface(a[0]).ip)
    elif op == "prefix":
        print(iface(a[0]).network.prefixlen)
    elif op == "nth":       # nth NET k: the k-th address of the network, if it is a usable host
        n = iface(a[0]).network
        x = n.network_address + int(a[1])
        if x not in n or x == n.broadcast_address:
            sys.exit(1)
        print(x)
    else:
        sys.exit(2)
except (ValueError, IndexError):
    sys.exit(1)
PY
}

v_ip()     { pyip ip "$1" && return 0; note "Not a valid IPv4 address."; return 1; }
v_opt_dns() {
    local x
    for x in ${1//,/ }; do
        if ! pyip ip "$x"; then note "'$x' is not a valid IPv4 address. Separate several with commas."; return 1; fi
    done
    return 0
}
dns_list() { local x out=''; for x in ${1//,/ }; do out+=${out:+,}$x; done; printf '%s' "$out"; }

########################################################################################
# System detection

detect_system() {
    PI_MODEL=$(pi_model)
    case $PI_MODEL in
        *"Raspberry Pi 5"*|*"Compute Module 5"*) PI_GEN=5 ;;
        *"Raspberry Pi 4"*|*"Compute Module 4"*) PI_GEN=4 ;;
        *) PI_GEN=0 ;;
    esac
    MEM_MB=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)
    CONFIG_TXT=/boot/firmware/config.txt
    if [[ ! -f $CONFIG_TXT ]]; then CONFIG_TXT=/boot/config.txt; fi
    CMDLINE_TXT=${CONFIG_TXT%/*}/cmdline.txt
    JOURNAL_ON=n
    if root_journaled; then JOURNAL_ON=y; fi
    CURRENT_HOSTNAME=$(hostname)
    CURRENT_TZ=$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo UTC)
    scan_nics
}

pi_model() { tr -d '\0' </proc/device-tree/model 2>/dev/null || echo unknown; }

root_journaled() {
    local opts
    opts=$(findmnt -no OPTIONS / 2>/dev/null || true)
    [[ ,$opts, == *,data=journal,* ]]
}

# iface_has_ip IF IP: the interface has that address now
iface_has_ip() {
    local a
    for a in $(nic_addrs "$1"); do
        if [[ ${a%/*} == "$2" ]]; then return 0; fi
    done
    return 1
}

scan_nics() {
    WIRED_IFS=()
    WIFI_IF=''
    local d n
    for d in /sys/class/net/*; do
        n=${d##*/}
        if [[ $n == lo || ! -e $d/device ]]; then continue; fi   # skip loopback and virtual interfaces
        if [[ -d $d/wireless || -e $d/phy80211 ]]; then
            if [[ -z $WIFI_IF ]]; then WIFI_IF=$n; fi
            continue
        fi
        if [[ $(cat "$d/type" 2>/dev/null || true) == 1 ]]; then WIRED_IFS+=("$n"); fi
    done
}

nic_is_usb() { [[ $(readlink -f "/sys/class/net/$1/device") == */usb* ]]; }

# The link speed (Mb/s) of the USB device behind a network interface: 480 = USB-2, 5000+ = USB-3
nic_usb_speed() {
    local p
    p=$(readlink -f "/sys/class/net/$1/device")
    while [[ $p == /sys/* ]]; do
        if [[ -f $p/speed ]]; then cat "$p/speed"; return 0; fi
        p=${p%/*}
    done
    echo 0
}

nic_addrs() { ip -4 -o addr show dev "$1" 2>/dev/null | awk '{print $4}'; }

nic_describe() {
    local n=$1 kind link addrs speed
    if nic_is_usb "$n"; then
        speed=$(nic_usb_speed "$n")
        if (( ${speed%%.*} >= 5000 )); then
            kind="USB adapter on a USB-3 link"
        elif (( ${speed%%.*} >= 480 )); then
            kind="USB adapter on a USB-2 link"
        else
            kind="USB adapter"
        fi
    else
        kind=onboard
    fi
    link="no cable"
    if [[ $(cat "/sys/class/net/$n/carrier" 2>/dev/null || true) == 1 ]]; then link="link up"; fi
    addrs=$(nic_addrs "$n" | paste -sd, -)
    printf '%s (%s, %s%s)' "$n" "$kind" "$link" "${addrs:+, $addrs}"
}

nic_is_usb3() { nic_is_usb "$1" && (( $(nic_usb_speed "$1" | cut -d. -f1) >= 5000 )); }

onboard_nics() { local n; for n in "${WIRED_IFS[@]}"; do if ! nic_is_usb "$n"; then echo "$n"; fi; done; }
usb_nics()     { local n; for n in "${WIRED_IFS[@]}"; do if nic_is_usb "$n"; then echo "$n"; fi; done; }

# Addresses (address/prefix) on every interface except the ones named
other_addrs() {
    local n x skip
    for n in "${WIRED_IFS[@]}" ${WIFI_IF:+"$WIFI_IF"}; do
        skip=n
        for x in "$@"; do if [[ $n == "$x" ]]; then skip=y; fi; done
        if [[ $skip == n ]]; then nic_addrs "$n"; fi
    done
}

usb3_warning() {
    warn "$1 is plugged into a USB-3 (blue) port."
    note "USB-3 gives off radio noise at the frequencies GPS uses, and a network adapter in a"
    note "USB-3 port can drown out the GPS signal completely. Move it to a USB-2 (black) port."
}

current_wifi_country() {
    local c
    c=$(raspi-config nonint get_wifi_country 2>/dev/null || true)
    if [[ ! $c =~ ^[A-Z]{2}$ ]]; then
        c=$(iw reg get 2>/dev/null | awk '/^country/ {sub(":", "", $2); print $2; exit}' || true)
    fi
    if [[ $c =~ ^[A-Z]{2}$ ]]; then printf '%s' "$c"; fi
}

tz_country() { awk -F'\t' -v tz="$1" '$3 == tz {print $1; exit}' /usr/share/zoneinfo/zone.tab 2>/dev/null || true; }

auto_heap() { if (( MEM_MB <= 1100 )); then echo 192; else echo 256; fi; }

########################################################################################
# NetworkManager helpers

nm_exists() { nmcli -t -g connection.id con show "$1" >/dev/null 2>&1; }

# UUIDs of the wired connections that belong to an interface: bound to it by name, or active on it
nm_cons_for_if() {
    local ifn=$1 uuid type bound active
    active=$(nmcli -t -g UUID,DEVICE con show --active 2>/dev/null | awk -F: -v d="$ifn" '$2 == d && !f {print $1; f = 1}' || true)
    while IFS=: read -r uuid type; do
        [[ $type == 802-3-ethernet ]] || continue
        bound=$(nmcli -g connection.interface-name con show "$uuid" 2>/dev/null || true)
        if [[ $bound == "$ifn" || ( -z $bound && $uuid == "$active" ) ]]; then echo "$uuid"; fi
    done < <(nmcli -t -g UUID,TYPE con show 2>/dev/null)
}

# Show an interface's current connection(s) and what is wrong with them for a reader network.
# Sets EXISTING_READER_CIDR when there is one good static address on it.
report_reader_nic() {
    local ifn=$1 uuid name method addrs gw v6 problems
    local -a f problems
    local p found=n
    EXISTING_READER_CIDR=''
    while read -r uuid; do
        [[ -n $uuid ]] || continue
        found=y
        mapfile -t f < <(nmcli -g connection.id,ipv4.method,ipv4.addresses,ipv4.gateway,ipv6.method con show "$uuid" 2>/dev/null)
        name=${f[0]:-?} method=${f[1]:-?} addrs=${f[2]:-} gw=${f[3]:-} v6=${f[4]:-?}
        problems=()
        if [[ $method != manual ]]; then problems+=("it uses $method addressing, not a static address"); fi
        if [[ $addrs == *,* ]]; then problems+=("it has more than one address"); fi
        if [[ -n $gw ]]; then problems+=("it has a gateway ($gw), so it could take the default route"); fi
        if [[ $v6 != disabled && $v6 != ignore ]]; then problems+=("IPv6 is not disabled"); fi
        say "Current connection on $ifn: '$name' ($method${addrs:+, $addrs})"
        if (( ${#problems[@]} )); then
            for p in "${problems[@]}"; do note "- $p"; done
        elif [[ -n $addrs ]]; then
            EXISTING_READER_CIDR=$addrs
            note "This looks right for a reader network."
        fi
    done < <(nm_cons_for_if "$ifn")
    if [[ $found == n ]]; then say "$ifn has no saved connection yet."; fi
}

# nm_put NAME TYPE prop value ...: create the connection, or change it in place if it exists.
# (Changing in place never drops an active connection, e.g. the one this SSH session uses.)
nm_put() {
    local name=$1 type=$2
    shift 2
    if nm_exists "$name"; then
        nmcli con modify "$name" "$@"
    else
        nmcli con add type "$type" con-name "$name" "$@" >/dev/null
    fi
}

# Stop other saved connections from auto-connecting on an interface we now manage.
# They are kept (and backed up), not deleted, so the change is easy to undo.
nm_retire_others() {
    local ifn=$1 uuid name file keep x
    shift
    while read -r uuid; do
        [[ -n $uuid ]] || continue
        name=$(nmcli -g connection.id con show "$uuid" 2>/dev/null || true)
        keep=n
        for x in "$@"; do if [[ $name == "$x" ]]; then keep=y; fi; done
        [[ $keep == n ]] || continue
        file=$(nmcli -g GENERAL.FILENAME con show "$uuid" 2>/dev/null || true)
        if [[ -n $file && -f $file ]]; then backup_file "$file"; fi
        info "Connection '$name' on $ifn will no longer connect automatically"
        nmcli con modify "$uuid" connection.autoconnect no
    done < <(nm_cons_for_if "$ifn")
}

reader_routes() {
    local i ip out=''
    for (( i = 1; i <= A_READER_COUNT; i++ )); do
        ip=$(getv "A_READER_IP_$i")
        out+=${out:+, }"$ip/32 0.0.0.0 $READER_ROUTE_METRIC"
    done
    printf '%s' "$out"
}

########################################################################################
# Files

init_backup_dir() {
    if [[ -z $BACKUP_DIR ]]; then
        BACKUP_DIR=$BASE/backup/$(date +%Y%m%d-%H%M%S)
        install -d -m 700 "$BASE/backup" "$BACKUP_DIR"
    fi
}

backup_file() {
    local f
    init_backup_dir
    for f in "$@"; do
        if [[ -e $f ]]; then
            mkdir -p "$BACKUP_DIR$(dirname "$f")"
            cp -a "$f" "$BACKUP_DIR$f"
        fi
    done
}

# put_file PATH MODE OWNER:GROUP < content   (written to a temp file, then renamed into place)
put_file() {
    local tmp
    tmp=$(mktemp "$1.XXXXXX")
    cat >"$tmp"
    chmod "$2" "$tmp"
    chown "$3" "$tmp"
    mv -f "$tmp" "$1"
}

# Replace the managed block at the end of config.txt with the given lines (none = remove it)
config_txt_block() {
    local tmp
    tmp=$(mktemp)
    awk -v b="$MARK_BEGIN" -v e="$MARK_END" '
        $0 == b { skip = 1; while (n > 0 && line[n] == "") n--; next }
        $0 == e { skip = 0; next }
        !skip   { line[++n] = $0 }
        END     { for (i = 1; i <= n; i++) print line[i] }' "$CONFIG_TXT" >"$tmp"
    if (( $# )); then
        { printf '\n%s\n[all]\n' "$MARK_BEGIN"; printf '%s\n' "$@"; printf '%s\n' "$MARK_END"; } >>"$tmp"
    fi
    if ! cmp -s "$tmp" "$CONFIG_TXT"; then
        cat "$tmp" >"$CONFIG_TXT"   # cat, not mv: keeps the file on the FAT boot partition as it is
    fi
    rm -f "$tmp"
}

# toml_str VALUE: VALUE as a TOML basic string (the values are printable ASCII, so only \ and " need escaping)
toml_str() {
    local s=${1//\\/\\\\}
    printf '"%s"' "${s//\"/\\\"}"
}

# relay_probe URL [KEY SECRET]: ask a PikaRelay for this unit's commands (GET /commands/{UnitID},
# which changes nothing) and print one word: ok, auth (401), role (403: not a reader key),
# notsetup (503), badurl (anything else) or unreachable.
relay_probe() {
    local url=$1 key=${2:-} secret=${3:-} body code hdr=''
    local -a opts=()
    if ! command -v curl >/dev/null; then echo unreachable; return 0; fi
    # The credentials go in on stdin, so they never show up in ps
    if [[ -n $key ]]; then
        printf -v hdr 'X-Pika-Key: %s\nX-Pika-Secret: %s\n' "$key" "$secret"
        opts=(-H @-)
    fi
    body=$(mktemp)
    code=$(printf '%s' "$hdr" |
        curl -sS -m 8 -o "$body" -w '%{http_code}' "${opts[@]}" "$url/commands/$A_UNIT_ID" 2>/dev/null) || code=000
    case $code in
        200) if grep -q '"commands"' "$body"; then echo ok; else echo badurl; fi ;;
        401) echo auth ;;
        403) echo role ;;
        503) echo notsetup ;;
        000) echo unreachable ;;
        *)   echo badurl ;;
    esac
    rm -f "$body"
}

# pr_remote_current: the [Remote] settings in the current PikaReader config, as four NUL-terminated
# fields (Enabled true/false, URL, Key, Secret). Prints nothing if there's no readable config.
pr_remote_current() {
    [[ -r $PR_CONFIG ]] || return 0
    python3 - "$PR_CONFIG" <<'PY' 2>/dev/null || true
import sys, tomllib
with open(sys.argv[1], "rb") as f:
    r = tomllib.load(f).get("Remote", {})
fields = ["true" if r.get("Enabled") is True else "false"] + [str(r.get(k, "")) for k in ("URL", "Key", "Secret")]
sys.stdout.write("".join(v + "\0" for v in fields))
PY
}

boot_files_sum() { cat "$CONFIG_TXT" "$CMDLINE_TXT" /etc/fstab 2>/dev/null | sha256sum; }

########################################################################################
# Answers and the resume state

# save_answers FILE with-secrets(y|n) [STAGE]
save_answers() {
    local file=$1 secrets=$2 stage=${3:-} v tmp n
    tmp=$(mktemp "$file.XXXXXX")
    chmod 600 "$tmp"
    {
        echo "# PikaReader4Pi setup answers, $(date -Is). Written by setup.sh; used as defaults on a re-run."
        if [[ -n $stage ]]; then printf 'STAGE=%q\n' "$stage"; fi
        for v in "${!A_@}"; do
            if [[ $secrets == n && ( $v == A_WIFI_PSK || $v == A_RELAY_SECRET ) ]]; then continue; fi
            if [[ $v =~ ^A_READER_(TYPE|IP|POWER)_([0-9]+)$ ]] && (( BASH_REMATCH[2] > ${A_READER_COUNT:-0} )); then continue; fi
            printf '%s=%q\n' "$v" "${!v}"
        done
    } >"$tmp"
    if [[ $secrets == n ]]; then chmod 644 "$tmp"; fi
    mv -f "$tmp" "$file"
}

load_answers() {
    local file=$1 owner mode
    [[ -f $file ]] || return 1
    read -r owner mode < <(stat -c '%u %a' "$file")
    if [[ $owner != 0 || $(( 8#$mode & 8#022 )) != 0 ]]; then
        warn "Ignoring $file: it must belong to root and not be writable by others."
        return 1
    fi
    # shellcheck disable=SC1090
    source "$file"
}

save_state() { save_answers "$STATE_FILE" y "$1"; }

# Keep a checked copy of this script, so the resume after a reboot doesn't need the curl command.
fetch_self_copy() {
    local src=${BASH_SOURCE[0]:-} url
    rm -f "$STASH.new"
    if [[ -n $src && -f $src && -r $src ]]; then
        cp "$src" "$STASH.new"
    else
        url=$PR4PI_SETUP_URL
        if [[ -z $url && $PR4PI_REPO =~ ^https://github\.com/([^/]+)/([^/]+)$ ]]; then
            url="https://raw.githubusercontent.com/${BASH_REMATCH[1]}/${BASH_REMATCH[2]%.git}/$PR4PI_REF/setup.sh"
        fi
        if [[ -z $url ]] || ! curl -fsSL --retry 2 -o "$STASH.new" "$url"; then
            rm -f "$STASH.new"
            warn "Couldn't keep a copy of the installer. If a reboot is needed, you'll have to run the curl command again afterwards."
            return 0
        fi
    fi
    if bash -n "$STASH.new" 2>/dev/null; then
        chmod 700 "$STASH.new"
        SELF_COPY=$STASH.new
    else
        rm -f "$STASH.new"
        warn "The copy of the installer didn't check out; a resume will need the curl command."
    fi
}

install_stash() {
    if [[ -n $SELF_COPY && $SELF_COPY != "$STASH" ]]; then
        install -m 700 -o root -g root "$SELF_COPY" "$STASH"
        rm -f "$STASH.new"
        SELF_COPY=$STASH
    fi
}

prepare_resume() {
    save_state post-reboot
    install_stash
    mkdir -p "${MOTD_NOTICE%/*}"
    printf '\n*** PikaReader4Pi setup is not finished. To continue, run:  sudo bash %s\n\n' "$STASH" >"$MOTD_NOTICE"
}

resume_box() {
    local line="sudo bash $STASH"
    printf '\n%s+------------------------------------------------------------+%s\n' "$C_Y$C_B" "$C_0"
    printf '%s|%s  To finish the setup after the reboot, log in and run:       %s|%s\n' "$C_Y$C_B" "$C_0" "$C_Y$C_B" "$C_0"
    printf '%s|%s      %-54s%s|%s\n' "$C_Y$C_B" "$C_0$C_B" "$line" "$C_Y$C_B" "$C_0"
    printf '%s+------------------------------------------------------------+%s\n\n' "$C_Y$C_B" "$C_0"
}

cleanup_resume() {
    rm -f "$STATE_FILE" "$MOTD_NOTICE" "$STASH.new"
    if [[ -f $STASH ]]; then rm -f "$STASH"; fi
}

########################################################################################
# Preflight

preflight() {
    if [[ $DRY_RUN == n && $EUID -ne 0 ]]; then
        die "Run this as root, e.g.:  curl -fsSL <url>/setup.sh | sudo bash"
    fi
    if ! { : </dev/tty; } 2>/dev/null; then
        die "No terminal to ask questions on. Run it from an interactive SSH session or console."
    fi
    if [[ $PIKA_SETUP_SKIP_PI_CHECK != 1 ]]; then
        if [[ $(pi_model) != *"Raspberry Pi"* ]]; then
            die "This isn't a Raspberry Pi."
        fi
    fi
    if [[ -r /etc/os-release ]]; then
        local VERSION_ID='' PRETTY_NAME=''
        source /etc/os-release
        if [[ ! ${VERSION_ID%%.*} =~ ^[0-9]+$ ]] || (( ${VERSION_ID%%.*} < 13 )); then
            die "This needs Raspberry Pi OS Trixie (Debian 13) or newer; this is ${PRETTY_NAME:-unknown}."
        fi
    fi
    command -v python3 >/dev/null || die "python3 is missing."
    if ! python3 -c 'import sys; sys.exit(sys.version_info < (3, 12))'; then
        die "PikaReader4Pi needs Python 3.12 or newer; this has $(python3 -V 2>&1)."
    fi
    command -v nmcli >/dev/null || die "NetworkManager (nmcli) is missing. Use a stock Raspberry Pi OS image."
    if [[ $(uname -m) != aarch64 ]]; then
        warn "This isn't a 64-bit OS ($(uname -m)). The 64-bit Raspberry Pi OS Lite is recommended."
    fi
}

check_internet() {
    if ! curl -fsS -o /dev/null --max-time 10 https://github.com; then
        die "Can't reach github.com. Connect the Pi to the internet and try again."
    fi
}

########################################################################################
# The interview

iv_hostname() {
    section "Unit name"
    say "The unit ID defaults to the hostname in upper case (pr4-01 -> PR4-01). PikaReader reports"
    say "it to the timing software and the LCD shows it, so every unit needs its own short name."
    say "Current hostname: $CURRENT_HOSTNAME"
    local def=${A_HOSTNAME:-$CURRENT_HOSTNAME} old_host=${A_HOSTNAME:-$CURRENT_HOSTNAME}
    if ! v_hostname "$def" >/dev/null; then def=''; fi
    ask A_HOSTNAME "Hostname for this unit" "$def" v_hostname
    if (( ${#A_HOSTNAME} > 8 )); then
        warn "Long names are cut short on the LCD: the top row is 20 characters, shared with the IP address."
    fi
    local def_id=${A_UNIT_ID:-${A_HOSTNAME^^}}
    # A unit ID that followed the old hostname (in either case) follows the new one.
    if [[ ${A_UNIT_ID:-} == "$old_host" || ${A_UNIT_ID:-} == "${old_host^^}" ]]; then
        def_id=${A_HOSTNAME^^}
    fi
    ask A_UNIT_ID "Unit ID (shown on the LCD and reported to the timing software)" "$def_id" v_unitid
}

iv_unit() {
    section "PikaReader basics"
    say "Current timezone: $CURRENT_TZ (the LCD clock and the read times use it)"
    ask A_TIMEZONE "Timezone" "${A_TIMEZONE:-$CURRENT_TZ}" v_tz
    say ""
    say "${C_B}Chip numbers${C_0}"
    say "Each tag stores its chip number in a field called the EPC. The EPC is written in"
    say "hex (base 16: digits 0-9 plus A-F), not the everyday decimal (base 10) numbers."
    say "Tag encoders put chip number 1234 into the EPC in one of two ways:"
    say ""
    say "  Encoder converts 1234 to hex first:        EPC = 04D2"
    say "  Encoder copies the digits 1234 straight:   EPC = 1234"
    say ""
    say "PikaReader must undo whatever the encoder did, or the numbers come out wrong:"
    say ""
    say "                                      EPC = 04D2     EPC = 1234"
    say "  Decimal (convert the EPC back)        1234 right     4660 wrong"
    say "  Hex     (use the EPC digits as-is)     4D2 wrong     1234 right"
    say ""
    say "Not sure? Read a tag after setup: if the chip number doesn't match the one"
    say "printed on it, change this on PikaReader's Settings page."
    ask_choice A_CHIP_FORMAT "How should PikaReader report chip numbers?" "${A_CHIP_FORMAT:-Decimal}" \
        "Decimal|convert the EPC from hex (encoder converted the number to hex)" \
        "Hex|use the EPC as-is (encoder copied the digits straight in)"
    ask A_PORT "PikaReader web UI / API port" "${A_PORT:-8080}" v_port
    ask A_RETENTION "Days of chip reads to keep" "${A_RETENTION:-180}" v_days
}

iv_gpio() {
    section "Buttons, LED and buzzer"
    say "Standard wiring (the PikaReader4Pi HAT, and the GPIO Wiring wiki page), physical header pins:"
    note "start/stop button 40, trigger button 38, reading LED 36, buzzer 35"
    local std=y
    if [[ ${A_PIN_NUMBERING:-board} != board || ${A_PIN_START:-40} != 40 || ${A_PIN_TRIGGER:-38} != 38 ||
          ${A_PIN_LED:-36} != 36 || ${A_PIN_BUZZER:-35} != 35 ]]; then
        std=n
    fi
    ask_yn std "Use the standard pins?" "$std"
    if [[ $std == y ]]; then
        A_PIN_NUMBERING=board A_PIN_START=40 A_PIN_TRIGGER=38 A_PIN_LED=36 A_PIN_BUZZER=35
    else
        local prev=${A_PIN_NUMBERING:-board}
        ask_choice A_PIN_NUMBERING "How will you give the pin numbers?" "$prev" \
            "board|physical header pin numbers (1-40)" "bcm|BCM GPIO numbers (GPIO 2-27)"
        if [[ $A_PIN_NUMBERING != "$prev" ]]; then
            unset A_PIN_START A_PIN_TRIGGER A_PIN_LED A_PIN_BUZZER
        fi
        local d=(40 38 36 35)
        if [[ $A_PIN_NUMBERING == bcm ]]; then d=(21 20 16 19); fi
        while :; do
            ask A_PIN_START   "Start/stop button pin" "${A_PIN_START:-${d[0]}}" v_pin
            ask A_PIN_TRIGGER "Trigger button pin"    "${A_PIN_TRIGGER:-${d[1]}}" v_pin
            ask A_PIN_LED     "Reading LED pin"       "${A_PIN_LED:-${d[2]}}" v_pin
            ask A_PIN_BUZZER  "Buzzer pin"            "${A_PIN_BUZZER:-${d[3]}}" v_pin
            if [[ $(printf '%s\n' "$A_PIN_START" "$A_PIN_TRIGGER" "$A_PIN_LED" "$A_PIN_BUZZER" | sort -u | wc -l) == 4 ]]; then break; fi
            note "Each part needs its own pin."
        done
    fi
    ask A_VOL_BUTTON "Button beep volume, 0-100 (0 = off; 100 is loudest)" "${A_VOL_BUTTON:-100}" v_volume
    ask A_VOL_READ "Chip read beep volume, 0-100 (0 = off)" "${A_VOL_READ:-100}" v_volume
}

iv_battery() {
    section "Battery"
    local prev=${A_BAT_CHEM:-}
    ask_choice A_BAT_CHEM "Battery chemistry" "${A_BAT_CHEM:-LiPo}" \
        "LiPo|lithium polymer packs" "Li-ion|NMC 18650/21700 cell packs" "LiFePO4|lithium iron phosphate"
    local cells_def=${A_BAT_CELLS:-7}
    if [[ -z ${A_BAT_CELLS:-} || $prev != "$A_BAT_CHEM" ]]; then
        cells_def=7
        if [[ $A_BAT_CHEM == LiFePO4 ]]; then cells_def=4; fi
    fi
    say "Pack size: cells in series (e.g. 7 for a 24V LiPo, 4 for a 12V LiFePO4), or 0 to give the label voltage."
    ask A_BAT_CELLS "Cells in series (0 = use the label voltage)" "$cells_def" v_cells0
    A_BAT_CELLS=$((10#$A_BAT_CELLS))
    if [[ $A_BAT_CELLS == 0 ]]; then
        local nominal_def=${A_BAT_NOMINAL:-}
        if [[ $nominal_def == 0 ]]; then nominal_def=''; fi
        ask A_BAT_NOMINAL "Pack voltage on the label (e.g. 12, 12.8, 24)" "$nominal_def" v_posnum
    else
        A_BAT_NOMINAL=0
    fi
    ask A_BAT_CAPACITY "Capacity in Wh (Ah x nominal pack voltage)" "${A_BAT_CAPACITY:-160}" v_posnum
    say "For the best battery %, log one full charge-to-empty run and build a curve from it"
    note "(see the Battery Setup and Calibration wiki page)."
    ask_yn A_BAT_LOG "Log battery readings for a calibration run (to $BASE/logs/battery.csv)?" "${A_BAT_LOG:-n}"
}

iv_time() {
    section "Time sources"
    say "The GPS (the Adafruit Ultimate GPS HAT, or the GPS on the PikaReader4Pi HAT) uses the serial port"
    note "on pins 8/10 and sends its PPS pulse on GPIO 4 (pin 7)."
    ask_yn A_GPS "Is a GPS fitted?" "${A_GPS:-y}"
    local -a opts=("ds3231|DS3231 RTC (Adafruit PiRTC, or the RTC on the PikaReader4Pi HAT)")
    if (( PI_GEN == 5 )); then opts+=("pi5|the Pi 5's built-in RTC, with its backup battery fitted"); fi
    opts+=("none|no battery-backed clock")
    ask_choice A_RTC "Real-time clock" "${A_RTC:-ds3231}" "${opts[@]}"
    if [[ $A_RTC == none ]]; then
        warn "Without an RTC, chrony won't serve the local clock ('local stratum 8')."
        note "Indoors with no network, the unit waits on the time-sync screen until the trigger button is pressed."
    fi
}

iv_fan() {
    section "Fan"
    local -a opts=("pwm|4-wire PWM fan, control wire on pin 12 (GPIO 18); the kernel sets its speed")
    if (( PI_GEN == 5 )); then opts+=("pi5|a fan on the Pi 5's own fan connector (nothing to set up)"); fi
    opts+=("none|an always-on fan, or no fan")
    ask_choice A_FAN "Which fan is fitted?" "${A_FAN:-none}" "${opts[@]}"
}

show_nics() {
    local n
    say "Wired network ports found:"
    if (( ${#WIRED_IFS[@]} == 0 )); then note "(none)"; fi
    for n in "${WIRED_IFS[@]}"; do note "$(nic_describe "$n")"; done
    if [[ -n $WIFI_IF ]]; then note "$WIFI_IF (wifi)"; fi
    for n in "${WIRED_IFS[@]}"; do
        if nic_is_usb3 "$n"; then usb3_warning "$n"; fi
    done
}

iv_network() {
    section "Reader network"
    scan_nics
    show_nics
    say ""
    say "We recommend a dedicated USB network adapter (in a USB-2 port) for the readers, with every"
    say "reader on it. Each unit's readers can then use the same addresses (192.0.2.10, .11, ...)"
    say "without clashing with other units or the timing network."
    ask_choice A_NET_MODE "How are the readers connected?" "${A_NET_MODE:-dedicated}" \
        "dedicated|their own USB network adapter (recommended)" \
        "shared|the Pi's onboard network port, shared with the timing network (not recommended)"
    if [[ $A_NET_MODE == dedicated ]]; then iv_net_dedicated; else iv_net_shared; fi
}

v_reader_cidr() {
    local norm c
    if ! norm=$(pyip iface "$1"); then
        note "Enter an address with its prefix, e.g. 192.0.2.1/24 (prefix 8-30, not the network or broadcast address)."
        return 1
    fi
    for c in $(other_addrs "$A_READER_IF"); do
        if pyip overlap "$norm" "$c"; then
            note "$norm overlaps $c, which another interface already uses. Pick a range nothing else uses, e.g. 192.0.2.1/24."
            return 1
        fi
    done
    return 0
}

iv_net_dedicated() {
    local -a usb opts
    local c n
    while :; do
        scan_nics
        mapfile -t usb < <(usb_nics)
        if (( ${#usb[@]} == 0 )); then
            warn "No USB network adapter found."
            ask_choice c "What now?" rescan \
                "rescan|I've plugged one in (into a USB-2 port): look again" \
                "shared|use the onboard port for the readers instead (not recommended)" \
                "quit|stop setup"
            case $c in
                shared) A_NET_MODE=shared; iv_net_shared; return 0 ;;
                quit)   exit 0 ;;
            esac
            continue
        fi
        if (( ${#usb[@]} == 1 )); then
            A_READER_IF=${usb[0]}
            info "Reader network adapter: $(nic_describe "$A_READER_IF")"
        else
            opts=()
            for n in "${usb[@]}"; do opts+=("$n|$(nic_describe "$n")"); done
            ask_choice A_READER_IF "Which adapter are the readers on?" "${A_READER_IF:-${usb[0]}}" "${opts[@]}"
        fi
        if nic_is_usb3 "$A_READER_IF"; then
            usb3_warning "$A_READER_IF"
            ask_choice c "What now?" rescan \
                "rescan|I've moved it to a USB-2 port: look again" \
                "keep|keep it where it is (expect GPS problems)"
            if [[ $c == rescan ]]; then sleep 3; continue; fi
        fi
        break
    done
    say ""
    report_reader_nic "$A_READER_IF"
    say "The Pi's address on the reader network has no gateway, and IPv6 is turned off. Pick a range that"
    note "nothing else uses: 192.0.2.0/24 (TEST-NET-1) is almost never used by real networks."
    ask A_READER_CIDR "The Pi's address on the reader network (address/prefix)" \
        "${A_READER_CIDR:-${EXISTING_READER_CIDR:-192.0.2.1/24}}" v_reader_cidr
    A_READER_CIDR=$(pyip iface "$A_READER_CIDR")
    iv_primary
}

v_shared_ip() {
    if pyip in "$1" "$SHARED_NET"; then return 0; fi
    note "Enter a usable address inside $SHARED_NET."
    return 1
}
v_opt_gw() {
    if [[ -z $1 ]]; then return 0; fi
    if pyip in "$1" "$GW_NET" && [[ $1 != "$(pyip addr "$GW_IFACE")" ]]; then return 0; fi
    note "The gateway must be another address inside $GW_NET (or leave it blank)."
    return 1
}
v_net() {
    if pyip net "$1" >/dev/null; then return 0; fi
    note "Enter a network with its prefix and the host part zero, e.g. 192.168.10.0/24."
    return 1
}

iv_net_shared() {
    say ""
    warn "Sharing the onboard port with the readers is NOT recommended."
    note "The readers sit on the timing network, so this unit needs its own static IP, and every"
    note "reader needs its own unique IP in that subnet: no two units can reuse reader addresses."
    note "Busy or badly set up networks can also disrupt the readers."
    local ans
    ask ans "Type yes to share the onboard port anyway, or no to go back" "" v_yes_no_word
    if [[ ${ans,,} != yes ]]; then
        A_NET_MODE=dedicated
        iv_net_dedicated
        return 0
    fi
    scan_nics
    local -a onboard opts
    local n
    mapfile -t onboard < <(onboard_nics)
    if (( ${#onboard[@]} == 0 )); then onboard=("${WIRED_IFS[@]}"); fi
    if (( ${#onboard[@]} == 0 )); then die "No wired network port found."; fi
    if (( ${#onboard[@]} == 1 )); then
        A_PRIMARY_IF=${onboard[0]}
    else
        opts=()
        for n in "${onboard[@]}"; do opts+=("$n|$(nic_describe "$n")"); done
        ask_choice A_PRIMARY_IF "Which port are the readers and the timing network on?" "${A_PRIMARY_IF:-${onboard[0]}}" "${opts[@]}"
    fi
    A_READER_IF=$A_PRIMARY_IF
    A_PRIMARY_MODE=static
    info "Shared port: $(nic_describe "$A_PRIMARY_IF")"
    local net_def='' ip_def=''
    if [[ -n ${A_PRIMARY_CIDR:-} ]]; then
        net_def=$(pyip netof "$A_PRIMARY_CIDR")
        ip_def=$(pyip addr "$A_PRIMARY_CIDR")
    fi
    ask SHARED_NET "Network range of the timing network (e.g. 192.168.10.0/24)" "$net_def" v_net
    SHARED_NET=$(pyip net "$SHARED_NET")
    if [[ -n $ip_def ]] && ! pyip in "$ip_def" "$SHARED_NET"; then ip_def=''; fi
    local ip
    while :; do
        ask ip "This unit's static IP in $SHARED_NET" "$ip_def" v_shared_ip
        if iface_has_ip "$A_PRIMARY_IF" "$ip"; then break; fi
        if ping -c1 -W1 "$ip" >/dev/null 2>&1; then
            warn "Something already answers at $ip."
            local keep
            ask_yn keep "Use $ip anyway?" n
            if [[ $keep == n ]]; then ip_def=''; continue; fi
        fi
        break
    done
    A_PRIMARY_CIDR=$ip/$(pyip prefix "$SHARED_NET")
    A_READER_CIDR=$A_PRIMARY_CIDR
    GW_NET=$SHARED_NET GW_IFACE=$A_PRIMARY_CIDR
    ask A_PRIMARY_GW "Gateway (blank for none)" "${A_PRIMARY_GW:-}" v_opt_gw
    ask A_PRIMARY_DNS "DNS servers, comma separated (blank for none)" "${A_PRIMARY_DNS:-}" v_opt_dns
    A_PRIMARY_DNS=$(dns_list "$A_PRIMARY_DNS")
}

v_fallback_cidr() {
    local norm
    if ! norm=$(pyip iface "$1"); then
        note "Enter an address with its prefix, e.g. 192.168.1.250/24."
        return 1
    fi
    if pyip overlap "$norm" "$A_READER_CIDR"; then
        note "$norm overlaps the reader network ($A_READER_CIDR)."
        return 1
    fi
    return 0
}

iv_primary() {
    section "Main network"
    local -a cands opts
    local n
    cands=()
    for n in "${WIRED_IFS[@]}"; do if [[ $n != "$A_READER_IF" ]]; then cands+=("$n"); fi; done
    if (( ${#cands[@]} == 0 )); then
        note "There is no other wired port, so the main network is left as it is."
        A_PRIMARY_IF='' A_PRIMARY_MODE=keep
        return 0
    fi
    local def=${A_PRIMARY_IF:-}
    if [[ -z $def || " ${cands[*]} " != *" $def "* ]]; then
        local -a onboard
        mapfile -t onboard < <(onboard_nics)
        def=${onboard[0]:-${cands[0]}}
    fi
    if (( ${#cands[@]} == 1 )); then
        A_PRIMARY_IF=${cands[0]}
    else
        opts=()
        for n in "${cands[@]}"; do opts+=("$n|$(nic_describe "$n")"); done
        ask_choice A_PRIMARY_IF "Which port connects to the timing network / internet?" "$def" "${opts[@]}"
    fi
    say "Main network port: $(nic_describe "$A_PRIMARY_IF")"
    local mdef=${A_PRIMARY_MODE:-keep}
    if [[ $mdef == static ]]; then mdef=keep; fi
    ask_choice A_PRIMARY_MODE "How should $A_PRIMARY_IF get its address?" "$mdef" \
        "keep|DHCP, as it is now" \
        "fallback|DHCP, but use a static address if no DHCP server answers while the cable is plugged in"
    if [[ $A_PRIMARY_MODE == fallback ]]; then
        ask A_PRIMARY_CIDR "Fallback static address/prefix (e.g. 192.168.1.250/24)" "${A_PRIMARY_CIDR:-}" v_fallback_cidr
        A_PRIMARY_CIDR=$(pyip iface "$A_PRIMARY_CIDR")
        GW_NET=$(pyip netof "$A_PRIMARY_CIDR") GW_IFACE=$A_PRIMARY_CIDR
        ask A_PRIMARY_GW "Fallback gateway (blank for none)" "${A_PRIMARY_GW:-}" v_opt_gw
        ask A_PRIMARY_DNS "Fallback DNS servers, comma separated (blank for none)" "${A_PRIMARY_DNS:-}" v_opt_dns
        A_PRIMARY_DNS=$(dns_list "$A_PRIMARY_DNS")
        note "When the fallback is in use, DHCP is tried again when the cable is unplugged and plugged back in."
    else
        A_PRIMARY_CIDR='' A_PRIMARY_GW='' A_PRIMARY_DNS=''
    fi
}

v_reader_ip() {
    local j other
    if ! pyip in "$1" "$A_READER_CIDR"; then
        note "The reader must be on the reader network: a usable address in $(pyip netof "$A_READER_CIDR")."
        return 1
    fi
    if [[ $1 == "$(pyip addr "$A_READER_CIDR")" ]]; then note "That is the Pi's own address."; return 1; fi
    if [[ -n ${A_PRIMARY_GW:-} && $A_NET_MODE == shared && $1 == "$A_PRIMARY_GW" ]]; then note "That is the gateway."; return 1; fi
    for (( j = 1; j < CUR_READER; j++ )); do
        other=$(getv "A_READER_IP_$j")
        if [[ $1 == "$other" ]]; then note "Reader $j already uses $1."; return 1; fi
    done
    return 0
}

iv_readers() {
    section "RFID readers"
    ask A_READER_COUNT "How many readers?" "${A_READER_COUNT:-1}" v_readers
    A_READER_COUNT=$((10#$A_READER_COUNT))
    if (( A_READER_COUNT > 2 )); then note "The LCD shows the status of the first two readers."; fi
    if [[ $A_NET_MODE == dedicated ]]; then
        say "Set each reader to its address below, with subnet mask $(python3 -I -c "import ipaddress,sys; print(ipaddress.IPv4Interface(sys.argv[1]).netmask)" "$A_READER_CIDR")"
        note "and default router $(pyip addr "$A_READER_CIDR") (the Pi)."
    else
        note "Each reader needs a unique address on $(pyip netof "$A_READER_CIDR"), unused by anything else."
    fi
    local i def
    for (( i = 1; i <= A_READER_COUNT; i++ )); do
        say "${C_B}Reader $i${C_0}"
        ask_choice "A_READER_TYPE_$i" "Reader $i type" "$(getv "A_READER_TYPE_$i" IMPINJ)" \
            "IMPINJ|Impinj Speedway R220/R420, R700/R720" \
            "ZEBRA|Zebra FX7400/FX7500/FX9500/FX9600/FXR90"
        def=$(getv "A_READER_IP_$i")
        if [[ -n $def ]] && ! pyip in "$def" "$A_READER_CIDR"; then def=''; fi
        if [[ -z $def && $A_NET_MODE == dedicated ]]; then
            def=$(pyip nth "$A_READER_CIDR" $((9 + i)) || true)
        fi
        CUR_READER=$i
        ask "A_READER_IP_$i" "Reader $i IP address" "$def" v_reader_ip
        ask_choice "A_READER_POWER_$i" "Reader $i power level" "$(getv "A_READER_POWER_$i" High)" Low Medium High Max
    done
    ask_choice A_REGION "RFID region" "${A_REGION:-Auto}" \
        "Auto|use the region each reader reports" "fcc" "global_other" "etsi_lb" "etsi_hb" "japan"
    ask_choice A_GATING "How are repeat reads of a chip grouped?" "${A_GATING:-READER}" \
        "READER|per reader (default)" "BOX|for the whole unit" "ANTENNA|per antenna"
}

iv_wifi() {
    section "Wifi"
    if [[ -z $WIFI_IF ]]; then
        note "No wifi interface found; skipping."
        A_WIFI=n
        return 0
    fi
    ask_yn A_WIFI "Set up a wifi network on $WIFI_IF?" "${A_WIFI:-n}"
    if [[ $A_WIFI != y ]]; then return 0; fi
    local cur def
    cur=$(current_wifi_country)
    if [[ -n $cur ]]; then
        say "Wifi country (regulatory domain): $cur"
        def=${A_WIFI_COUNTRY:-$cur}
    else
        say "The wifi country (regulatory domain) isn't set yet; wifi stays off until it is."
        def=${A_WIFI_COUNTRY:-$(tz_country "${A_TIMEZONE:-$CURRENT_TZ}")}
    fi
    ask A_WIFI_COUNTRY "Wifi country code (2 letters, e.g. US)" "$def" v_country
    A_WIFI_COUNTRY=${A_WIFI_COUNTRY^^}
    local prev_ssid=${A_WIFI_SSID:-}
    ask A_WIFI_SSID "Network name (SSID)" "${A_WIFI_SSID:-}" v_ssid
    local keep=n
    if [[ $A_WIFI_SSID == "$prev_ssid" ]] && nm_exists pikareader-wifi; then
        ask_yn keep "Keep the saved password for $A_WIFI_SSID?" y
    fi
    if [[ $keep == y ]]; then
        A_WIFI_PSK=''
    else
        ask_secret A_WIFI_PSK "Password (not shown)" v_psk
    fi
    if [[ $A_NET_MODE == dedicated && -n ${A_PRIMARY_IF:-} ]]; then
        ask_yn A_WIFI_EXCLUSIVE "Turn wifi off while a network cable is plugged into $A_PRIMARY_IF?" "${A_WIFI_EXCLUSIVE:-y}"
    else
        A_WIFI_EXCLUSIVE=n
        if [[ $A_NET_MODE == shared ]]; then
            note "Wifi stays on alongside $A_PRIMARY_IF, which carries the readers. Host routes keep reader"
            note "traffic on $A_PRIMARY_IF even if the wifi network uses an overlapping subnet."
        fi
    fi
}

iv_relay() {
    section "PikaRelay"
    say "A PikaRelay web server passes reads, status and commands between this unit and the timing"
    say "software when there is no direct network path between them (e.g. the unit is on a cell modem)."
    local cur_on='' cur_url='' cur_key='' saved_secret='' probe need keep again
    if [[ -f $PR_CONFIG ]]; then
        { IFS= read -r -d '' cur_on && IFS= read -r -d '' cur_url &&
          IFS= read -r -d '' cur_key && IFS= read -r -d '' saved_secret; } < <(pr_remote_current) || true
    fi
    # Defaults: what PikaReader's config has now (its Settings page can change it), else the previous answers
    if [[ $cur_on == true ]]; then
        A_RELAY=y A_RELAY_URL=$cur_url A_RELAY_KEY=$cur_key
    elif [[ $cur_on == false ]]; then
        A_RELAY=n A_RELAY_URL=${cur_url:-${A_RELAY_URL:-}} A_RELAY_KEY=${cur_key:-${A_RELAY_KEY:-}}
    fi
    ask_yn A_RELAY "Send reads and status to a PikaRelay server?" "${A_RELAY:-n}"
    if [[ $A_RELAY != y ]]; then
        A_RELAY_URL='' A_RELAY_KEY='' A_RELAY_SECRET='' A_RELAY_AUTH=''
        return 0
    fi

    while :; do
        ask A_RELAY_URL "PikaRelay URL (add /index.php if its web server doesn't rewrite URLs)" "${A_RELAY_URL:-}" v_relay_url
        A_RELAY_URL=${A_RELAY_URL%/}
        info "Checking $A_RELAY_URL"
        probe=$(relay_probe "$A_RELAY_URL")
        case $probe in
            auth) say "The relay is in secure mode: it needs a reader API key and secret."
                  need=y; break ;;
            ok)   say "The relay accepts readers without a key (insecure mode)."
                  ask_yn A_RELAY_AUTH "Use an API key and secret anyway?" "${A_RELAY_AUTH:-n}"
                  need=$A_RELAY_AUTH; break ;;
            badurl)
                  warn "That address answered, but not like a PikaRelay. If its web server doesn't rewrite"
                  note "URLs, add /index.php, e.g. https://example.com/relay/index.php"
                  ask_yn again "Enter the URL again?" y
                  if [[ $again == y ]]; then continue; fi ;;
            notsetup)
                  warn "The relay isn't set up yet (or its database is down). Finish its setup page." ;;
            *)    warn "Couldn't reach the relay (no network yet?). The settings are saved anyway."
                  note "Once the unit is online, PikaReader's Settings page shows whether it connects." ;;
        esac
        ask_yn A_RELAY_AUTH "Does the relay need an API key and secret?" "${A_RELAY_AUTH:-y}"
        need=$A_RELAY_AUTH
        break
    done
    A_RELAY_AUTH=$need

    if [[ $need != y ]]; then
        A_RELAY_KEY='' A_RELAY_SECRET=''
        return 0
    fi
    while :; do
        local prev_key=${A_RELAY_KEY:-}
        say "Create a key with the 'reader' role on the relay's Admin page."
        ask A_RELAY_KEY "API key" "${A_RELAY_KEY:-}" v_relay_key
        # The secret in PikaReader's config only goes with the key saved beside it
        if [[ $A_RELAY_KEY != "$cur_key" ]]; then saved_secret=''; fi
        keep=n
        if [[ $A_RELAY_KEY == "$prev_key" && -n ${A_RELAY_SECRET:-$saved_secret} ]]; then
            ask_yn keep "Keep the saved secret for this key?" y
        fi
        if [[ $keep == y ]]; then
            A_RELAY_SECRET=${A_RELAY_SECRET:-$saved_secret}
        else
            ask_secret A_RELAY_SECRET "API secret (not shown)" v_relay_secret
        fi
        if [[ $probe != ok && $probe != auth ]]; then break; fi
        case $(relay_probe "$A_RELAY_URL" "$A_RELAY_KEY" "$A_RELAY_SECRET") in
            ok)   info "The relay accepted the key."; break ;;
            auth) warn "The relay rejected that key or secret." ;;
            role) warn "That key doesn't have the 'reader' role (it is probably a PikaDownloader key)." ;;
            *)    warn "Couldn't check the key: the relay stopped answering."; break ;;
        esac
        ask_yn again "Enter the key and secret again?" y
        if [[ $again != y ]]; then break; fi
        A_RELAY_SECRET=''
        saved_secret=''
    done
}

iv_journal() {
    section "SD card protection"
    if [[ $JOURNAL_ON == y ]]; then
        info "Full data journaling is already on for the root filesystem."
        A_JOURNAL=y
        return 0
    fi
    say "These units are usually switched off by cutting the power. Full data and metadata journaling"
    say "(data=journal, commit=1) on the root filesystem protects the chip reads and settings from that."
    ask_yn A_JOURNAL "Turn on full journaling for the root filesystem?" "${A_JOURNAL:-y}"
}

iv_pikareader() {
    section "PikaReader software"
    local def=${A_JAR_SOURCE:-latest}
    if [[ -n $PIKAREADER_JAR ]]; then
        def='file'
        A_JAR_PATH=$PIKAREADER_JAR
    elif [[ $PIKAREADER_RELEASE != latest ]]; then
        def=tag
        A_JAR_TAG=$PIKAREADER_RELEASE
    fi
    ask_choice A_JAR_SOURCE "Which PikaReader release?" "$def" \
        "latest|the newest release on GitHub ($PIKAREADER_REPO)" \
        "tag|a specific release tag" \
        "file|a jar file on this Pi, or a download URL"
    case $A_JAR_SOURCE in
        tag)  ask A_JAR_TAG "Release tag" "${A_JAR_TAG:-}" ;;
        file) ask A_JAR_PATH "Path or URL of the PikaReader jar" "${A_JAR_PATH:-}" v_jar_src ;;
    esac
    local auto
    auto=$(auto_heap)
    ask_choice A_HEAP "Java heap size for PikaReader" "${A_HEAP:-auto}" \
        "auto|${auto} MB, for this Pi's ${MEM_MB} MB of RAM" \
        "192|for 1 GB Pis" \
        "256|for 2 GB or more" \
        "384|if several timing clients rewind a large day of reads at the same time"
}

interview() {
    iv_hostname
    iv_unit
    iv_gpio
    iv_battery
    iv_time
    iv_fan
    iv_network
    iv_readers
    iv_wifi
    iv_relay
    iv_journal
    iv_pikareader
}

########################################################################################
# Summary

heap_mb() { if [[ ${A_HEAP:-auto} == auto ]]; then auto_heap; else echo "$A_HEAP"; fi; }

synopsis() {
    section "Summary: this is what setup will do"
    local i

    say "${C_B}System${C_0}"
    if [[ $A_HOSTNAME != "$CURRENT_HOSTNAME" ]]; then
        bullet "Rename the Pi: $CURRENT_HOSTNAME -> $A_HOSTNAME (and update /etc/hosts)"
    else
        bullet "Hostname: $A_HOSTNAME (no change)"
    fi
    bullet "Unit ID: $A_UNIT_ID    Timezone: $A_TIMEZONE"
    bullet "Install packages: git, i2c-tools, chrony$([[ $A_GPS == y ]] && echo ", gpsd, gpsd-clients, pps-tools"), the Python libraries, and Java 25 (21 if 25 isn't available)"
    bullet "Create the system user '$SVC_USER' (groups gpio, i2c, dialout) and $BASE"
    if [[ $A_JOURNAL == y && $JOURNAL_ON == n ]]; then
        bullet "Root filesystem: add data=journal,commit=1 to / in /etc/fstab and rootflags=data=journal to cmdline.txt"
    fi

    say "${C_B}Hardware (boot config)${C_0}"
    bullet "Turn on I2C (LCD 0x27, INA237 0x40, RTC 0x68)"
    if [[ $A_GPS == y ]]; then
        bullet "Serial console off, serial port on, for the GPS; dtoverlay=pps-gpio,gpiopin=4"
        if (( PI_GEN == 4 )); then bullet "dtoverlay=disable-bt (gives the GPS the full UART on a Pi 4)"; fi
        bullet "gpsd reads /dev/serial0 and /dev/pps0"
    fi
    case $A_RTC in
        ds3231) bullet "dtoverlay=i2c-rtc,ds3231$( (( PI_GEN == 5 )) && echo "; the Pi 5's built-in RTC is turned off (dtparam=rtc=off)"); remove fake-hwclock; set the clock from the RTC at boot" ;;
        pi5)    bullet "Use the Pi 5's built-in RTC; remove fake-hwclock; set the clock from the RTC at boot" ;;
        none)   bullet "No RTC" ;;
    esac
    case $A_FAN in
        pwm) bullet "dtoverlay=pwm-gpio-fan,fan_gpio=18 (PWM fan on pin 12)" ;;
        pi5) bullet "Fan on the Pi 5 fan connector (no setup)" ;;
    esac

    say "${C_B}Network${C_0}"
    if [[ $A_NET_MODE == dedicated ]]; then
        bullet "Readers on $A_READER_IF: connection 'readers', static $A_READER_CIDR, no gateway, IPv6 off"
        case $A_PRIMARY_MODE in
            fallback) bullet "$A_PRIMARY_IF: DHCP ('primary-dhcp', 20 s timeout), falling back to static $A_PRIMARY_CIDR${A_PRIMARY_GW:+ via $A_PRIMARY_GW}${A_PRIMARY_DNS:+, DNS $A_PRIMARY_DNS} ('primary-static')" ;;
            keep)     if [[ -n ${A_PRIMARY_IF:-} ]]; then bullet "$A_PRIMARY_IF: DHCP, as it is now"; fi ;;
        esac
    else
        bullet "SHARED port $A_PRIMARY_IF: static $A_PRIMARY_CIDR${A_PRIMARY_GW:+ via $A_PRIMARY_GW}${A_PRIMARY_DNS:+, DNS $A_PRIMARY_DNS} (connection 'primary-static')"
    fi
    bullet "Host routes (metric $READER_ROUTE_METRIC) so traffic to each reader always leaves on $A_READER_IF"
    if [[ $A_WIFI == y ]]; then
        bullet "Wifi on $WIFI_IF: country $A_WIFI_COUNTRY, network '$A_WIFI_SSID' (connection 'pikareader-wifi', password ********)"
        if [[ $A_WIFI_EXCLUSIVE == y ]]; then
            bullet "Wifi turns off while $A_PRIMARY_IF has a cable plugged in ($WIFI_DISPATCHER)"
        fi
    fi
    bullet "Other connections on these ports stop auto-connecting (they are kept, and backed up)"
    bullet "Boot without waiting for the network (NetworkManager-wait-online is masked)"
    if [[ $A_NET_MODE == shared || $A_PRIMARY_MODE == fallback ]]; then
        bullet "Changes to $A_PRIMARY_IF take effect at the reboot, so this SSH session isn't cut off"
    fi

    say "${C_B}Readers${C_0}"
    for (( i = 1; i <= A_READER_COUNT; i++ )); do
        bullet "Reader $i: $(getv "A_READER_TYPE_$i") at $(getv "A_READER_IP_$i"), power $(getv "A_READER_POWER_$i")"
    done
    bullet "Region $A_REGION, gating $A_GATING, chip format $A_CHIP_FORMAT, web port $A_PORT, keep reads $A_RETENTION days"

    say "${C_B}Time${C_0}"
    if [[ $A_GPS == y ]]; then
        bullet "Check that the GPS sends data, then add the GPS (NMEA + PPS) to chrony ($CHRONY_DROPIN)"
    fi
    if [[ $A_RTC != none ]]; then
        bullet "Check the RTC, then add 'local stratum 8' to chrony"
    fi

    say "${C_B}Software${C_0}"
    case $A_JAR_SOURCE in
        latest) bullet "PikaReader: the latest release of $PIKAREADER_REPO" ;;
        tag)    bullet "PikaReader: release $A_JAR_TAG of $PIKAREADER_REPO" ;;
        file)   bullet "PikaReader: $A_JAR_PATH" ;;
    esac
    if [[ -n $PR4PI_SRC ]]; then
        bullet "PikaReader4Pi: copied from $PR4PI_SRC"
    else
        bullet "PikaReader4Pi: $PR4PI_REPO ($PR4PI_REF)"
    fi
    bullet "Launcher $LAUNCHER: Serial GC, $(heap_mb) MB heap"
    bullet "Config files: $PR_CONFIG and $P4_CONFIG"
    if [[ ${A_RELAY:-n} == y ]]; then
        if [[ -n ${A_RELAY_KEY:-} ]]; then
            bullet "PikaRelay: send reads and status to $A_RELAY_URL (key $A_RELAY_KEY, secret ********)"
        else
            bullet "PikaRelay: send reads and status to $A_RELAY_URL (insecure mode, no key)"
        fi
    else
        bullet "PikaRelay: off"
    fi
    bullet "Service $SERVICE (runs as $SVC_USER, starts at boot)"
    if [[ $A_BAT_LOG == y ]]; then bullet "Battery calibration log: $BASE/logs/battery.csv"; fi

    if [[ $JOURNAL_ON == n && $A_JOURNAL == y ]] || [[ ! -e /dev/i2c-1 ]] ||
       [[ $A_GPS == y && ! -e /dev/pps0 ]] || [[ $A_NET_MODE == shared || $A_PRIMARY_MODE == fallback ]]; then
        say ""
        say "${C_Y}A reboot will be needed part way through. Setup will tell you how to continue afterwards.${C_0}"
    fi
}

########################################################################################
# Stage A: system changes (everything that may need a reboot)

a_packages() {
    info "Installing packages (this can take a few minutes)"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    local -a pkgs=(git curl ca-certificates i2c-tools chrony iputils-ping
                   python3-websockets python3-requests python3-tomlkit python3-smbus2 python3-lgpio)
    if [[ $A_GPS == y ]]; then pkgs+=(gpsd gpsd-clients pps-tools); fi
    if [[ $A_RTC != none ]]; then pkgs+=(util-linux-extra); fi
    if [[ $A_WIFI == y ]]; then pkgs+=(rfkill iw); fi
    local java p cand
    for p in openjdk-25-jre-headless openjdk-21-jre-headless; do
        cand=$(apt-cache policy "$p" 2>/dev/null | awk '/Candidate:/ {print $2}')
        if [[ $cand =~ ^[0-9] ]]; then java=$p; break; fi
    done
    if [[ -z ${java:-} ]]; then die "No Java 21 or 25 package is available from apt."; fi
    if [[ $java != openjdk-25-jre-headless ]]; then
        warn "Java 25 isn't available from apt; installing $java (PikaReader needs 21 or newer)."
    fi
    apt-get install -y --no-install-recommends "${pkgs[@]}" "$java"
}

a_user_dirs() {
    info "Creating the $SVC_USER user and $BASE"
    if ! id -u "$SVC_USER" >/dev/null 2>&1; then
        useradd --system --user-group --home-dir "$BASE" --no-create-home --shell /usr/sbin/nologin \
                --comment "PikaReader4Pi" "$SVC_USER"
    fi
    local g groups=()
    for g in gpio i2c dialout; do
        if getent group "$g" >/dev/null; then groups+=("$g"); fi
    done
    if (( ${#groups[@]} )); then usermod -aG "$(IFS=,; echo "${groups[*]}")" "$SVC_USER"; fi
    # Code, launcher and installer belong to root; only config, db and logs are the service's.
    install -d -o root -g root -m 755 "$BASE" "$BASE/app" "$BASE/lib" "$BASE/bin" "$ETC_DIR"
    install -d -o "$SVC_USER" -g "$SVC_USER" -m 755 "$BASE/db" "$BASE/logs"
    # 750: PikaReader's config can hold the PikaRelay secret, and PikaReader rewrites it as 644
    install -d -o "$SVC_USER" -g "$SVC_USER" -m 750 "$BASE/config"
    init_backup_dir
}

a_hostname_tz() {
    if [[ $(hostname) != "$A_HOSTNAME" ]]; then
        info "Setting the hostname to $A_HOSTNAME"
        backup_file /etc/hosts /etc/hostname
        hostnamectl set-hostname "$A_HOSTNAME"
        if grep -q '^127\.0\.1\.1[[:space:]]' /etc/hosts; then
            sed -i "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1\t$A_HOSTNAME/" /etc/hosts
        else
            printf '127.0.1.1\t%s\n' "$A_HOSTNAME" >>/etc/hosts
        fi
        systemctl try-restart avahi-daemon.service >/dev/null 2>&1 || true
    fi
    # Raspberry Pi OS applies the Imager settings with cloud-init, which can put the Imager's
    # hostname back into /etc/hosts at boot. Keep the name set here.
    if [[ -d /etc/cloud/cloud.cfg.d ]]; then
        put_file /etc/cloud/cloud.cfg.d/99-pikareader.cfg 644 root:root <<EOF2
# $OUR_MARK: keep the hostname setup.sh set
preserve_hostname: true
manage_etc_hosts: false
EOF2
    fi
    if [[ $(timedatectl show -p Timezone --value 2>/dev/null || true) != "$A_TIMEZONE" ]]; then
        info "Setting the timezone to $A_TIMEZONE"
        timedatectl set-timezone "$A_TIMEZONE"
    fi
}

a_boot_config() {
    backup_file "$CONFIG_TXT" "$CMDLINE_TXT"
    info "Turning on I2C"
    raspi-config nonint do_i2c 0
    if [[ $A_GPS == y ]]; then
        info "Turning off the serial console and turning on the serial port (for the GPS)"
        if ! { raspi-config nonint do_serial_cons 1 && raspi-config nonint do_serial_hw 0; } 2>/dev/null; then
            raspi-config nonint do_serial 2
        fi
        if (( PI_GEN == 4 )); then
            systemctl disable hciuart.service >/dev/null 2>&1 || true
        fi
    fi
    local -a lines=()
    if [[ $A_GPS == y ]]; then
        lines+=("# GPS PPS pulse on GPIO 4 (pin 7)" "dtoverlay=pps-gpio,gpiopin=4")
        if (( PI_GEN == 4 )); then
            lines+=("# Give the GPS the full PL011 UART instead of the mini-UART" "dtoverlay=disable-bt")
        fi
    fi
    if [[ $A_RTC == ds3231 ]]; then
        lines+=("# DS3231 battery-backed RTC" "dtoverlay=i2c-rtc,ds3231")
        if (( PI_GEN == 5 )); then
            lines+=("# Turn off the Pi 5's built-in RTC so the DS3231 is rtc0" "dtparam=rtc=off")
        fi
    fi
    if [[ $A_FAN == pwm ]]; then
        lines+=("# PWM fan, control wire on GPIO 18 (pin 12)" "dtoverlay=pwm-gpio-fan,fan_gpio=18")
    fi
    info "Updating the PikaReader4Pi block in $CONFIG_TXT"
    config_txt_block "${lines[@]}"
}

a_journaling() {
    if [[ $A_JOURNAL != y || $JOURNAL_ON == y ]]; then return 0; fi
    info "Turning on full data journaling for the root filesystem"
    backup_file /etc/fstab "$CMDLINE_TXT"
    local verify_before=y tmp rc=0
    if ! findmnt --verify --tab-file /etc/fstab >/dev/null 2>&1; then verify_before=n; fi
    tmp=$(mktemp)
    awk 'BEGIN { OFS = "\t" }
        !/^[[:space:]]*#/ && $2 == "/" {
            n = split($4, o, ","); j = 0; c = 0; s = ""
            for (i = 1; i <= n; i++) {
                if (o[i] ~ /^data=/)   { o[i] = "data=journal"; j = 1 }
                if (o[i] ~ /^commit=/) { o[i] = "commit=1"; c = 1 }
                s = s (s == "" ? "" : ",") o[i]
            }
            if (!j) s = s ",data=journal"
            if (!c) s = s ",commit=1"
            $4 = s; found = 1
        }
        { print }
        END { if (!found) exit 3 }' /etc/fstab >"$tmp" || rc=$?
    if (( rc != 0 )); then
        rm -f "$tmp"
        warn "No root (/) line in /etc/fstab; journaling was not turned on."
        return 0
    fi
    if ! cmp -s "$tmp" /etc/fstab; then cat "$tmp" >/etc/fstab; fi
    rm -f "$tmp"
    if [[ $verify_before == y ]] && ! findmnt --verify --tab-file /etc/fstab; then
        cp -a "$BACKUP_DIR/etc/fstab" /etc/fstab
        die "/etc/fstab didn't check out after the change, so it was put back. See $BACKUP_DIR/etc/fstab"
    fi
    if ! grep -qw 'rootflags=data=journal' "$CMDLINE_TXT"; then
        local line
        line=$(tr -d '\n' <"$CMDLINE_TXT" | sed -E 's/(^| )rootflags=[^ ]*//g')
        printf '%s rootflags=data=journal\n' "$line" >"$CMDLINE_TXT"
    fi
}

a_gpsd() {
    if [[ $A_GPS != y ]]; then return 0; fi
    info "Pointing gpsd at the GPS"
    backup_file /etc/default/gpsd
    put_file /etc/default/gpsd 644 root:root <<EOF
# $OUR_MARK
# GPS on the Pi's serial port (/dev/serial0), PPS pulse on GPIO 4 (/dev/pps0)
START_DAEMON="true"
USBAUTO="false"
DEVICES="/dev/serial0 /dev/pps0"
GPSD_OPTIONS="-n"
EOF
    systemctl enable gpsd.service >/dev/null 2>&1 || true
}

a_rtc() {
    if [[ $A_RTC == none ]]; then
        rm -f "$RTC_UDEV_RULE"
        return 0
    fi
    if dpkg -s fake-hwclock >/dev/null 2>&1; then
        info "Removing fake-hwclock (the RTC keeps the time instead)"
        apt-get purge -y fake-hwclock
    fi
    put_file "$RTC_UDEV_RULE" 644 root:root <<'EOF'
# Written by PikaReader4Pi setup.sh.
# Set the system clock from the battery-backed RTC as soon as its driver loads at boot, before
# chrony starts. The kernel only does this itself for RTC drivers built into the kernel.
ACTION=="add", SUBSYSTEM=="rtc", KERNEL=="rtc0", RUN+="/usr/sbin/hwclock --rtc=/dev/%k --hctosys"
EOF
}

a_network() {
    info "Configuring the network"
    systemctl disable NetworkManager-wait-online.service >/dev/null 2>&1 || true
    systemctl mask NetworkManager-wait-online.service >/dev/null 2>&1 || true
    local routes
    routes=$(reader_routes)
    local -a gw_props dns_props
    gw_props=(ipv4.gateway "${A_PRIMARY_GW:-}")
    dns_props=(ipv4.dns "${A_PRIMARY_DNS:-}")

    if [[ $A_NET_MODE == dedicated ]]; then
        nm_retire_others "$A_READER_IF" readers
        nm_put readers ethernet connection.interface-name "$A_READER_IF" \
            ipv4.method manual ipv4.addresses "$A_READER_CIDR" ipv4.gateway "" ipv4.never-default yes \
            ipv4.routes "$routes" ipv6.method disabled \
            connection.autoconnect yes connection.autoconnect-priority 50
        if ! nmcli --wait 15 con up readers >/dev/null 2>&1; then
            note "The reader network comes up when the readers are plugged in."
        fi
        case $A_PRIMARY_MODE in
            fallback)
                nm_retire_others "$A_PRIMARY_IF" primary-dhcp primary-static
                nm_put primary-dhcp ethernet connection.interface-name "$A_PRIMARY_IF" \
                    ipv4.method auto ipv4.dhcp-timeout 20 ipv4.may-fail no \
                    connection.autoconnect yes connection.autoconnect-priority 20 connection.autoconnect-retries 1
                nm_put primary-static ethernet connection.interface-name "$A_PRIMARY_IF" \
                    ipv4.method manual ipv4.addresses "$A_PRIMARY_CIDR" "${gw_props[@]}" "${dns_props[@]}" \
                    ipv4.routes "" connection.autoconnect yes connection.autoconnect-priority 10
                REBOOT_NEEDED=y
                ;;
            keep)
                # Coming back from a fallback or shared setup: plain DHCP again
                if nm_exists primary-static || nm_exists primary-dhcp; then
                    nm_put primary-dhcp ethernet connection.interface-name "$A_PRIMARY_IF" \
                        ipv4.method auto ipv4.dhcp-timeout 0 ipv4.may-fail yes \
                        connection.autoconnect yes connection.autoconnect-priority 20 connection.autoconnect-retries -1
                    if nm_exists primary-static; then nmcli con delete primary-static >/dev/null; fi
                    REBOOT_NEEDED=y
                fi
                ;;
        esac
    else
        if nm_exists readers; then nmcli con delete readers >/dev/null; fi
        nm_retire_others "$A_PRIMARY_IF" primary-static
        nm_put primary-static ethernet connection.interface-name "$A_PRIMARY_IF" \
            ipv4.method manual ipv4.addresses "$A_PRIMARY_CIDR" "${gw_props[@]}" "${dns_props[@]}" \
            ipv4.routes "$routes" ipv4.route-metric 100 \
            connection.autoconnect yes connection.autoconnect-priority 20
        if nm_exists primary-dhcp; then nmcli con delete primary-dhcp >/dev/null; fi
        REBOOT_NEEDED=y
    fi
    a_wifi
}

a_wifi() {
    if [[ $A_WIFI != y ]]; then
        remove_our_dispatcher
        return 0
    fi
    info "Setting the wifi country to $A_WIFI_COUNTRY"
    raspi-config nonint do_wifi_country "$A_WIFI_COUNTRY" || iw reg set "$A_WIFI_COUNTRY" || true
    rfkill unblock wifi >/dev/null 2>&1 || true
    nmcli radio wifi on || true
    local -a props=(connection.interface-name "$WIFI_IF" 802-11-wireless.ssid "$A_WIFI_SSID"
                    802-11-wireless-security.key-mgmt wpa-psk connection.autoconnect yes ipv4.route-metric 600)
    if [[ -n ${A_WIFI_PSK:-} ]]; then props+=(802-11-wireless-security.psk "$A_WIFI_PSK"); fi
    info "Saving the wifi network '$A_WIFI_SSID'"
    nm_put pikareader-wifi wifi "${props[@]}"
    if [[ $A_WIFI_EXCLUSIVE == y ]]; then
        info "Wifi will turn off while $A_PRIMARY_IF has a cable plugged in"
        put_file "$WIFI_DISPATCHER" 755 root:root <<EOF
#!/bin/sh
# $OUR_MARK
# Turn the wifi radio off while the primary wired port is connected, and back on when it isn't.
PRIMARY_INTERFACE="$A_PRIMARY_IF"

INTERFACE="\$1"
ACTION="\$2"

if [ "\$INTERFACE" = "\$PRIMARY_INTERFACE" ]; then
    case "\$ACTION" in
        up)   nmcli radio wifi off ;;
        down) nmcli radio wifi on ;;
    esac
fi
EOF
    else
        remove_our_dispatcher
    fi
}

remove_our_dispatcher() {
    if [[ -f $WIFI_DISPATCHER ]] && grep -q "$OUR_MARK" "$WIFI_DISPATCHER"; then
        rm -f "$WIFI_DISPATCHER"
        nmcli radio wifi on >/dev/null 2>&1 || true
    fi
}

stage_a() {
    section "Setting up the system"
    save_state stage-a
    install_stash
    local before
    before=$(boot_files_sum)
    a_packages
    a_user_dirs
    a_hostname_tz
    a_boot_config
    a_journaling
    a_gpsd
    a_rtc
    a_network
    if [[ $(boot_files_sum) != "$before" ]]; then REBOOT_NEEDED=y; fi
    if [[ ! -e /dev/i2c-1 ]]; then REBOOT_NEEDED=y; fi
    if [[ $A_GPS == y && ( ! -e /dev/serial0 || ! -e /dev/pps0 ) ]]; then REBOOT_NEEDED=y; fi
}

########################################################################################
# Stage B: checks and the install

i2c_present() { i2cdetect -y 1 "0x$1" "0x$1" 2>/dev/null | grep -Eq " ($1|UU)( |$)"; }

b_check_hardware() {
    section "Checking the hardware"
    if [[ $A_JOURNAL == y ]]; then
        if root_journaled; then
            info "Root filesystem: data=journal"
        else
            warn "The root filesystem isn't mounted with data=journal. Check /etc/fstab and $CMDLINE_TXT."
        fi
    fi
    if [[ -e /dev/i2c-1 ]]; then
        if i2c_present 27; then info "LCD found at 0x27"; else warn "No LCD at I2C address 0x27. Check its wiring (see the GPIO Wiring wiki page)."; fi
        if i2c_present 40; then info "INA237 battery monitor found at 0x40"; else warn "No INA237 at I2C address 0x40. The LCD will show BAT:ERR."; fi
    else
        warn "The I2C bus (/dev/i2c-1) isn't there. Check 'dtparam=i2c_arm=on' in $CONFIG_TXT and reboot."
    fi
    b_check_rtc
    b_check_gps
}

b_check_rtc() {
    RTC_OK=n
    if [[ $A_RTC == none ]]; then return 0; fi
    local name
    name=$(cat /sys/class/rtc/rtc0/name 2>/dev/null || true)
    if [[ -z $name ]]; then
        warn "No RTC found (/sys/class/rtc/rtc0 is missing)."
    elif [[ $A_RTC == ds3231 && $name != *ds1307* && $name != *ds3231* ]]; then
        warn "The first RTC (rtc0) is '$name', not the DS3231."
        if ! i2c_present 68; then note "Nothing answers at I2C address 0x68 either. Check the RTC and its coin cell."; fi
    else
        RTC_OK=y
        info "RTC: $name, reads $(/usr/sbin/hwclock -r 2>/dev/null || echo '(unreadable)')"
    fi
    if [[ $RTC_OK == n ]]; then
        ask_yn RTC_OK "Have chrony serve the local clock ('local stratum 8') anyway?" n
    fi
}

b_check_gps() {
    if [[ $A_GPS != y ]]; then return 0; fi
    local nmea c fix
    while :; do
        nmea=0
        if [[ ! -e /dev/serial0 ]]; then
            warn "/dev/serial0 is missing, so the serial port isn't on."
        else
            info "Listening for the GPS (up to 15 s)"
            systemctl restart gpsd.service >/dev/null 2>&1 || true
            sleep 2
            nmea=$(timeout 15 gpspipe -r -n 20 2>/dev/null | grep -c '^[$]G' || true)
        fi
        if (( ${nmea:-0} > 0 )); then
            info "GPS: receiving NMEA data"
            break
        fi
        warn "Nothing heard from the GPS on /dev/serial0."
        ask_choice c "What now?" retry \
            "retry|look again" \
            "nogps|carry on without the GPS" \
            "quit|stop here and finish later"
        case $c in
            nogps) A_GPS=n; save_state post-reboot; return 0 ;;
            quit)  prepare_resume; say "Run  sudo bash $STASH  to continue."; exit 1 ;;
        esac
    done
    local pulses=0
    if [[ -e /dev/pps0 ]]; then pulses=$(timeout 5 ppstest /dev/pps0 2>/dev/null | grep -c assert || true); fi
    if (( ${pulses:-0} > 0 )); then
        info "PPS pulses on /dev/pps0"
    else
        warn "No PPS pulses on /dev/pps0 yet. The GPS only sends them once it has a fix (normal indoors)."
    fi
    fix=$(timeout 10 gpscsv -f mode -n 1 --header 0 2>/dev/null | tr -dc '0-9' || true)
    case $fix in
        3) info "GPS fix: 3D" ;;
        2) info "GPS fix: 2D" ;;
        *) note "No GPS fix yet. It needs a view of the sky; the first fix can take several minutes." ;;
    esac
}

b_chrony() {
    section "Time sync (chrony)"
    local -a lines=()
    if [[ $A_GPS == y ]]; then
        lines+=("# GPS: NMEA time from gpsd for the seconds, PPS for the precise edge"
                "refclock SHM 0 refid NMEA offset 0.200 precision 1e-3 poll 3 noselect"
                "refclock PPS /dev/pps0 refid PPS lock NMEA poll 3")
    fi
    if [[ $RTC_OK == y ]]; then
        lines+=("# With no GPS and no network, serve the local (RTC-backed) clock at stratum 8"
                "local stratum 8")
    fi
    if (( ${#lines[@]} )); then
        install -d -m 755 "${CHRONY_DROPIN%/*}"
        { echo "# $OUR_MARK"; printf '%s\n' "${lines[@]}"; } | put_file "$CHRONY_DROPIN" 644 root:root
        if ! grep -Eq '^[[:space:]]*(confdir|include)[[:space:]]+/etc/chrony/conf\.d' /etc/chrony/chrony.conf; then
            backup_file /etc/chrony/chrony.conf
            printf '\n# Added by PikaReader4Pi setup.sh\nconfdir /etc/chrony/conf.d\n' >>/etc/chrony/chrony.conf
        fi
        info "Wrote $CHRONY_DROPIN"
    else
        rm -f "$CHRONY_DROPIN"
        note "No GPS and no RTC: chrony uses network time only."
    fi
    systemctl restart chrony.service
    sleep 3
    chronyc -n sources || true
}

b_install_app() {
    info "Installing PikaReader4Pi into $APP_DIR"
    if [[ -n $PR4PI_SRC ]]; then
        [[ -f $PR4PI_SRC/PikaReader4Pi.py ]] || die "$PR4PI_SRC doesn't look like a PikaReader4Pi checkout."
        rm -rf "$APP_DIR.new"
        mkdir -p "$APP_DIR.new"
        tar -C "$PR4PI_SRC" --exclude=.venv --exclude=__pycache__ --exclude=.idea -cf - . | tar -C "$APP_DIR.new" -xf -
        rm -rf "$APP_DIR"
        mv "$APP_DIR.new" "$APP_DIR"
    elif [[ -d $APP_DIR/.git ]]; then
        git -C "$APP_DIR" remote set-url origin "$PR4PI_REPO"
        git -C "$APP_DIR" fetch --depth 1 origin "$PR4PI_REF"
        git -C "$APP_DIR" reset --hard FETCH_HEAD
    else
        rm -rf "$APP_DIR"
        git clone --depth 1 --branch "$PR4PI_REF" "$PR4PI_REPO" "$APP_DIR"
    fi
    local f
    for f in PikaReader4Pi.py Config.py Display.py Gpio.py BatteryGauge.py LCD2004.py; do
        [[ -f $APP_DIR/$f ]] || die "$APP_DIR/$f is missing. Is $PR4PI_REF a release with setup.sh support?"
    done
    chown -R root:root "$APP_DIR"
    chmod -R go-w "$APP_DIR"
    python3 -m compileall -q "$APP_DIR" >/dev/null || true   # the service user can't write __pycache__
}

# Prints "tag url" of the jar in a GitHub release ("latest" or "tags/<tag>")
github_release_jar() {
    curl -fsSL --retry 2 -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/repos/$PIKAREADER_REPO/releases/$1" | python3 -I -c '
import json, sys
r = json.load(sys.stdin)
jars = [a for a in r.get("assets", []) if a.get("name", "").endswith(".jar")]
pick = [a for a in jars if a["name"].endswith("-uber.jar")] or jars
if not pick:
    sys.exit("release %s has no .jar file" % r.get("tag_name", "?"))
print(r.get("tag_name", "unknown"), pick[0]["browser_download_url"])'
}

b_install_jar() {
    local tmpd src name tag url c
    tmpd=$(mktemp -d)
    while :; do
        src='' name=''
        case $A_JAR_SOURCE in
            latest|tag)
                local rel=latest
                if [[ $A_JAR_SOURCE == tag ]]; then rel=tags/$A_JAR_TAG; fi
                info "Looking up PikaReader ($rel) on GitHub"
                if read -r tag url < <(github_release_jar "$rel" || true) && [[ -n ${url:-} ]]; then
                    src=$url
                    name=PikaReader-$tag.jar
                fi
                ;;
            file)
                src=$A_JAR_PATH
                name=$(basename "${src%%\?*}")
                ;;
        esac
        if [[ -n $src ]]; then
            info "Getting $src"
            rm -f "$tmpd/pr.jar"
            if [[ $src =~ ^https?:// ]]; then
                curl -fL --retry 3 -o "$tmpd/pr.jar" "$src" || true
            else
                cp "$src" "$tmpd/pr.jar" || true
            fi
            if [[ -s $tmpd/pr.jar && $(head -c2 "$tmpd/pr.jar") == PK ]]; then break; fi
            warn "That didn't give a jar file."
        else
            warn "Couldn't find a PikaReader release to download."
        fi
        ask_choice c "What now?" file \
            "file|give a jar file on this Pi, or a URL" \
            "retry|try again" \
            "quit|stop here and finish later"
        case $c in
            file) A_JAR_SOURCE='file'; ask A_JAR_PATH "Path or URL of the PikaReader jar" "${A_JAR_PATH:-}" v_jar_src ;;
            quit) rm -rf "$tmpd"; prepare_resume; say "Run  sudo bash $STASH  to continue."; exit 1 ;;
        esac
    done
    name=$(printf '%s' "$name" | tr -c 'A-Za-z0-9._-' '_')
    if [[ $name != *.jar ]]; then name=$name.jar; fi
    install -m 644 -o root -g root "$tmpd/pr.jar" "$BASE/lib/$name"
    ln -sfn "$name" "$BASE/lib/PikaReader.jar"
    rm -rf "$tmpd"
    info "PikaReader installed: $BASE/lib/$name"
}

java_major() { java -version 2>&1 | awk -F'"' '/version/ && !done {split($2, v, "."); print v[1]; done = 1}' || true; }

b_write_launcher() {
    local heap young compact=''
    heap=$(heap_mb)
    young=$((heap / 4))
    local major
    major=$(java_major)
    if (( ${major:-0} >= 25 )); then compact='-XX:+UseCompactObjectHeaders '; fi
    put_file "$LAUNCHER" 755 root:root <<EOF
#!/bin/sh
# PikaReader launcher. $OUR_MARK; re-running setup.sh rewrites it.
# PikaReader4Pi starts this, watches the process and restarts it if it exits or hangs, so java
# must run in the foreground (exec) and must exit on an OutOfMemoryError.
# Serial GC and a fixed ${heap} MB heap (see PikaReader's README, "Recommended JVM Settings").
export MALLOC_ARENA_MAX=2
cd $BASE || exit 1
exec java -XX:+UseSerialGC \\
     -Xms${heap}m -Xmx${heap}m -Xmn${young}m -XX:+AlwaysPreTouch ${compact}\\
     -XX:MaxMetaspaceSize=128m -XX:ReservedCodeCacheSize=64m -XX:MaxDirectMemorySize=64m \\
     -XX:+ExitOnOutOfMemoryError -XX:ErrorFile=$BASE/logs/hs_err_%p.log \\
     -Xlog:gc*:file=$BASE/logs/gc.log:time,uptime:filecount=3,filesize=5m \\
     -DCONFIG=$PR_CONFIG -DDB=$BASE/db -DPIKAREADER_LOG=$BASE/logs/pikareader.log \\
     -jar $BASE/lib/PikaReader.jar "\$@"
EOF
    info "Wrote $LAUNCHER"
}

b_write_pikareader_config() {
    local i
    {
        cat <<EOF
# PikaReader config file. See PikaReader's README.md and "Gory Details.md" for every option.
# $OUR_MARK; running setup.sh again rewrites it (the old one is kept in $BASE/backup).
# The basic settings and the readers can also be changed on the web UI's
# Settings page (http://<this unit>:$A_PORT/settings/).
# Stop PikaReader (sudo systemctl stop $SERVICE) before editing this file.
# The reader profile and whether the readers are reading are kept in
# .PikaReaderState.toml, next to this file.
#
# The config file version. Set by PikaReader.
Version = "1.0"

# The name this unit reports to the timing app.
UnitID = "$A_UNIT_ID"

# AUTO uses the system timezone (set by setup.sh). Or set a zone ID such as "America/Chicago".
Timezone = "AUTO"

# How chip numbers are reported. "Decimal" converts the tag's EPC from hex
# (EPC 04D2 -> 1234), for encoders that convert the chip number to hex first.
# "Hex" uses the EPC as-is (EPC 1234 -> 1234), for encoders that copy the
# chip number's digits straight into the EPC.
ChipFormat = "$A_CHIP_FORMAT"

# PikaReader4Pi writes the battery level here every 2 seconds.
StatusFile = "$STATUS_FILE"

[Web]
# The web UI and API port.
Port = $((10#$A_PORT))

[DB]
# Days of tag reads to keep. PikaReader adds the read directory ("Path") on
# the first run, from the -DDB setting in $LAUNCHER.
Retention = $((10#$A_RETENTION))

# Send reads and status to a PikaRelay server every 5 seconds and take
# commands (start, rewind, change profile) from it. Can also be set on the
# Settings page, where changes take effect right away.
[Remote]
Enabled = $([[ ${A_RELAY:-n} == y ]] && echo true || echo false)
# Where PikaRelay is installed, e.g. "https://relay.example.com", or
# "https://example.com/relay/index.php" if its web server doesn't rewrite URLs.
URL = $(toml_str "${A_RELAY_URL:-}")
# A reader API key and its secret from the relay's Admin page (secure mode).
# Leave both blank for an insecure relay.
Key = $(toml_str "${A_RELAY_KEY:-}")
Secret = $(toml_str "${A_RELAY_SECRET:-}")

# One [[Reader.Readers]] section per reader, each with a unique Index.
# Type is IMPINJ or ZEBRA. Everything except Index, Type and IP is optional.
[Reader]
# "Auto" uses the region each reader reports. Or fcc, global_other, etsi_lb,
# etsi_hb or japan.
Region = "$A_REGION"

# How reads are de-duplicated: READER, BOX or ANTENNA.
"Gating Style" = "$A_GATING"
EOF
        for (( i = 1; i <= A_READER_COUNT; i++ )); do
            cat <<EOF

[[Reader.Readers]]
Index = $i
Type = "$(getv "A_READER_TYPE_$i")"
IP = "$(getv "A_READER_IP_$i")"
# Low, Medium, High or Max.
"Power Level" = "$(getv "A_READER_POWER_$i")"
EOF
        done
    } | put_file "$PR_CONFIG" 640 "$SVC_USER:$SVC_USER"
    chmod 750 "$BASE/config"   # it can hold the PikaRelay secret (installs before this was 755)
    info "Wrote $PR_CONFIG"
}

b_write_p4_config() {
    local log_file='' gps_status=''
    if [[ $A_BAT_LOG == y ]]; then log_file=$BASE/logs/battery.csv; fi
    if [[ $A_GPS != y ]]; then gps_status='echo 0'; fi
    P4_APP_DIR=$APP_DIR P4_CFG=$P4_CONFIG \
    P4_NUMBERING=$A_PIN_NUMBERING P4_START=$A_PIN_START P4_TRIGGER=$A_PIN_TRIGGER P4_LED=$A_PIN_LED P4_BUZZER=$A_PIN_BUZZER \
    P4_START_CMD=$LAUNCHER P4_PORT=$A_PORT P4_STOP_CMD="pkill -u $SVC_USER -f PikaReader.jar" \
    P4_CONSOLE_LOG=$BASE/logs/PikaReader.console.log \
    P4_CAPACITY=$A_BAT_CAPACITY P4_CHEMISTRY=$A_BAT_CHEM P4_CELLS=$A_BAT_CELLS P4_NOMINAL=$A_BAT_NOMINAL \
    P4_BAT_LOG=$log_file P4_STATUS_FILE=$STATUS_FILE P4_GPS_STATUS=$gps_status \
    P4_VOL_BUTTON=$A_VOL_BUTTON P4_VOL_READ=$A_VOL_READ \
    python3 -I - <<'PY'
# Build the config from PikaReader4Pi's own defaults (Config.py), so every comment and any setting
# added later is there. An existing file keeps its other settings (e.g. a custom battery curve).
import os, sys
e = os.environ
sys.path.insert(0, e["P4_APP_DIR"])
import tomlkit
from Config import create_default_config

path = e["P4_CFG"]
defaults = create_default_config()
if os.path.exists(path):
    with open(path, encoding="utf-8") as f:
        doc = tomlkit.parse(f.read())
    for key in defaults:
        if key not in doc:
            doc.add(key, defaults[key])
        elif isinstance(defaults[key], tomlkit.items.Table):
            for sub in defaults[key]:
                if sub not in doc[key]:
                    doc[key].add(sub, defaults[key][sub])
else:
    doc = defaults

def num(s):
    f = float(s)
    return int(f) if f.is_integer() else f

doc["GPIO"]["pin_numbering"] = e["P4_NUMBERING"]
doc["GPIO"]["start_button"] = int(e["P4_START"])
doc["GPIO"]["trigger_button"] = int(e["P4_TRIGGER"])
doc["GPIO"]["reading_led"] = int(e["P4_LED"])
doc["GPIO"]["buzzer_pwm"] = int(e["P4_BUZZER"])
doc["PikaReader"]["start_cmd"] = e["P4_START_CMD"]
doc["PikaReader"]["port"] = int(e["P4_PORT"])
doc["PikaReader"]["stop_cmd"] = e["P4_STOP_CMD"]
doc["PikaReader"]["console_log"] = e["P4_CONSOLE_LOG"]
doc["Battery"]["capacity"] = num(e["P4_CAPACITY"])
doc["Battery"]["chemistry"] = e["P4_CHEMISTRY"]
doc["Battery"]["cells"] = int(e["P4_CELLS"])
doc["Battery"]["nominal_voltage"] = num(e["P4_NOMINAL"])
doc["Battery"]["log_file"] = e["P4_BAT_LOG"]
doc["Battery"]["status_file"] = e["P4_STATUS_FILE"]
doc["System"]["gps_status"] = e["P4_GPS_STATUS"] or defaults["System"]["gps_status"]
doc["Buzzer"]["button_vol"] = int(e["P4_VOL_BUTTON"])
doc["Buzzer"]["read_vol"] = int(e["P4_VOL_READ"])

tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    f.write(doc.as_string())
os.replace(tmp, path)
PY
    chown "$SVC_USER:$SVC_USER" "$P4_CONFIG"
    chmod 644 "$P4_CONFIG"
    info "Wrote $P4_CONFIG"
}

b_write_unit() {
    local after="chrony.service"
    if [[ $A_GPS == y ]]; then after+=" gpsd.service"; fi
    put_file "$UNIT_FILE" 644 root:root <<EOF
# $OUR_MARK; re-running setup.sh rewrites it.
[Unit]
Description=PikaReader4Pi front panel and PikaReader launcher
After=$after
Wants=chrony.service

[Service]
Type=simple
User=$SVC_USER
Group=$SVC_USER
Environment=PIKAREADER4PI_CONFIG=$P4_CONFIG
Environment=PYTHONDONTWRITEBYTECODE=1
# /run/pikareader holds the battery status file PikaReader reads, and lgpio's notification
# FIFOs (.lgd-nfy*): lgpio creates them in \$LG_WD but opens them relative to the cwd, so both
# must point at a directory the service user can write (tmpfs: no SD card writes)
RuntimeDirectory=pikareader
Environment=LG_WD=/run/pikareader
WorkingDirectory=/run/pikareader
ExecStart=/usr/bin/python3 -u $APP_DIR/PikaReader4Pi.py
Restart=on-failure
RestartSec=5
TimeoutStopSec=30

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "$SERVICE.service" >/dev/null 2>&1
    info "Installed and enabled $SERVICE.service"
}

b_start_and_test() {
    section "Starting PikaReader4Pi"
    systemctl restart "$SERVICE.service"
    sleep 5
    if ! systemctl is-active --quiet "$SERVICE.service"; then
        warn "$SERVICE didn't stay running. Its log:"
        journalctl -u "$SERVICE" -n 30 --no-pager || true
        return 0
    fi
    info "$SERVICE is running"
    say "Waiting for PikaReader to answer on port $A_PORT (up to 2 minutes). PikaReader4Pi starts it once the"
    note "clock is synced; press the trigger button to skip the time-sync wait."
    local t
    for (( t = 0; t < 120; t += 5 )); do
        if curl -fsS -o /dev/null --max-time 3 "http://localhost:$A_PORT/status"; then
            info "PikaReader is answering: http://$A_HOSTNAME.local:$A_PORT/"
            return 0
        fi
        sleep 5
    done
    warn "PikaReader isn't answering yet. Follow it with:  journalctl -u $SERVICE -f"
}

b_check_readers() {
    local i ip dev
    section "Readers"
    for (( i = 1; i <= A_READER_COUNT; i++ )); do
        ip=$(getv "A_READER_IP_$i")
        dev=$(ip route get "$ip" 2>/dev/null | grep -o 'dev [^ ]*' | head -n1 | cut -d' ' -f2 || true)
        if [[ $dev != "$A_READER_IF" ]]; then
            note "Reader $i ($ip): the route goes via '${dev:-none}', not $A_READER_IF yet (it will after the network comes up)."
        fi
        if ping -c1 -W1 -I "$A_READER_IF" "$ip" >/dev/null 2>&1; then
            info "Reader $i ($ip) answers"
        else
            note "Reader $i ($ip) doesn't answer yet. Check that it's on, cabled, and set to $ip."
        fi
    done
}

stage_b() {
    detect_system
    b_check_hardware
    b_chrony
    section "Installing PikaReader and PikaReader4Pi"
    if systemctl is-active --quiet "$SERVICE.service" 2>/dev/null; then
        info "Stopping $SERVICE"
        systemctl stop "$SERVICE.service"
    fi
    if [[ -d $BASE/config ]]; then
        local f
        for f in "$PR_CONFIG" "$P4_CONFIG"; do backup_file "$f"; done
    fi
    b_install_app
    b_install_jar
    b_write_launcher
    b_write_pikareader_config
    b_write_p4_config
    b_write_unit
    b_start_and_test
    b_check_readers
    finish
}

finish() {
    save_answers "$ANSWERS_FILE" n
    if [[ -n $SELF_COPY && -f $SELF_COPY ]]; then
        install -m 755 -o root -g root "$SELF_COPY" "$INSTALLED_SETUP.new"
        mv -f "$INSTALLED_SETUP.new" "$INSTALLED_SETUP"
    fi
    cleanup_resume
    section "Done"
    say "PikaReader4Pi is installed and starts at boot."
    bullet "Web UI:              http://$A_HOSTNAME.local:$A_PORT/"
    bullet "PikaReader4Pi log:   journalctl -u $SERVICE -f"
    bullet "PikaReader logs:     $BASE/logs/"
    bullet "Configs:             $PR_CONFIG, $P4_CONFIG"
    bullet "Restart / stop:      sudo systemctl restart $SERVICE / sudo systemctl stop $SERVICE"
    bullet "Update or change:    sudo bash $INSTALLED_SETUP"
    bullet "Setup log:           $LOG_FILE"
    if [[ -n $BACKUP_DIR ]]; then bullet "Backups of changed files: $BACKUP_DIR"; fi
}

########################################################################################
# Update an existing install

do_update() {
    section "Updating the software"
    detect_system
    iv_pikareader
    info "Making sure the packages are installed"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends git curl python3-websockets python3-requests python3-tomlkit python3-smbus2 python3-lgpio
    if systemctl is-active --quiet "$SERVICE.service"; then systemctl stop "$SERVICE.service"; fi
    init_backup_dir
    backup_file "$PR_CONFIG" "$P4_CONFIG"
    b_install_app
    b_install_jar
    b_write_launcher
    b_write_unit
    # New PikaReader4Pi settings are added to the config file by the app itself when it starts.
    b_start_and_test
    finish
}

########################################################################################
# Main

usage() {
    say "Usage: sudo bash setup.sh [--dry-run]"
    say "  --dry-run   ask the questions and show the summary, but change nothing"
}

main() {
    local arg
    for arg in "$@"; do
        case $arg in
            --dry-run) DRY_RUN=y ;;
            -h|--help) setup_colors; usage; exit 0 ;;
            *) setup_colors; usage; die "Unknown option: $arg" ;;
        esac
    done
    setup_colors
    preflight
    if [[ $DRY_RUN == n ]]; then
        touch "$LOG_FILE"
        chmod 600 "$LOG_FILE"
        exec > >(tee -a "$LOG_FILE") 2>&1
        printf '\n===== PikaReader4Pi setup, %s =====\n' "$(date -Is)" >>"$LOG_FILE"
    fi
    trap 'on_error $LINENO "$BASH_COMMAND"' ERR

    say "${C_B}PikaReader4Pi setup${C_0}"

    # A setup in progress: resume it
    if [[ $DRY_RUN == n && -f $STATE_FILE ]]; then
        load_answers "$STATE_FILE" || die "Can't read $STATE_FILE."
        detect_system
        SELF_COPY=''
        if [[ -f $STASH ]]; then SELF_COPY=$STASH; fi
        if [[ ${BASH_SOURCE[0]:-} != "$STASH" ]]; then fetch_self_copy; fi
        case ${STAGE:-} in
            post-reboot)
                section "Resuming setup after the reboot"
                bullet "Unit $A_UNIT_ID ($A_HOSTNAME), readers on $A_READER_IF ($A_NET_MODE), GPS: $A_GPS, RTC: $A_RTC"
                if ! confirm_word "Type yes to continue the setup:"; then say "Stopped. Run  sudo bash $STASH  when you're ready."; exit 0; fi
                stage_b
                return 0
                ;;
            stage-a)
                section "A setup was interrupted"
                note "It stopped while changing the system. It can run those steps again with the same answers."
                if ! confirm_word "Type yes to continue the interrupted setup (anything else starts over):"; then
                    rm -f "$STATE_FILE"
                    exec bash "${SELF_COPY:-$STASH}"
                fi
                stage_a
                after_stage_a
                return 0
                ;;
            *)
                warn "Ignoring $STATE_FILE (unknown stage '${STAGE:-}')."
                rm -f "$STATE_FILE"
                ;;
        esac
    fi

    if [[ $DRY_RUN == n ]]; then
        check_internet
        fetch_self_copy
    fi

    # An existing install: update, reconfigure or quit
    if [[ -f $UNIT_FILE && -d $BASE ]]; then
        local c
        section "PikaReader4Pi is already installed"
        load_answers "$ANSWERS_FILE" || true
        ask_choice c "What would you like to do?" update \
            "update|update PikaReader and PikaReader4Pi; keep all the settings" \
            "reconfigure|answer the setup questions again (the current answers are the defaults; configs are backed up)" \
            "quit|nothing"
        case $c in
            update)      if [[ $DRY_RUN == y ]]; then say "(dry run: stopping here)"; exit 0; fi; do_update; return 0 ;;
            quit)        exit 0 ;;
        esac
    else
        load_answers "$ANSWERS_FILE" || true
    fi

    detect_system
    say "Found: $PI_MODEL with ${MEM_MB} MB of RAM, $(. /etc/os-release && echo "$PRETTY_NAME")"
    if (( PI_GEN == 0 )); then warn "PikaReader4Pi is built for the Raspberry Pi 4 and 5. Other models may not work."; fi
    say "Answer each question, or press Enter to take the [default]. Nothing changes until you confirm."
    interview
    synopsis
    if [[ $DRY_RUN == y ]]; then
        say ""
        say "(dry run: nothing was changed)"
        exit 0
    fi
    say ""
    if ! confirm_word "Type yes to make these changes:"; then
        say "Stopped. Nothing was changed."
        rm -f "$STASH.new"
        exit 0
    fi
    stage_a
    after_stage_a
}

after_stage_a() {
    if [[ $REBOOT_NEEDED == y ]]; then
        prepare_resume
        section "Reboot needed"
        say "The changes so far need a reboot to take effect. Your answers are saved."
        if [[ $A_NET_MODE == shared ]]; then
            warn "After the reboot this Pi's address is $(pyip addr "$A_PRIMARY_CIDR") ($A_HOSTNAME.local). Reconnect to that."
        elif [[ $A_HOSTNAME != "$CURRENT_HOSTNAME" ]]; then
            note "After the reboot the Pi is $A_HOSTNAME.local."
        fi
        resume_box
        local r
        ask_yn r "Reboot now?" y
        if [[ $r == y ]]; then
            say "Rebooting..."
            sleep 1
            systemctl reboot
        else
            say "Reboot when you're ready (sudo reboot), then run the command above."
        fi
        exit 0
    fi
    stage_b
}

# Nothing above runs until this line, and the exit on the same line keeps bash from reading
# anything after it when the script is piped in.
main "$@"; exit $?
