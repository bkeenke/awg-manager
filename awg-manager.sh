#!/usr/bin/env bash
set -euo pipefail
umask 077
export LC_ALL=C

die() { echo "ERROR: $*" >&2; exit 1; }
usage() {
    cat <<'HELP'
awg-manager.sh -i -s HOST [-I OUTBOUND_INTERFACE] [-v 3.0|2.0]
awg-manager.sh -u USER [-c|-d|-L|-U] [-p|-q]
awg-manager.sh --status | --migrate 3.0 [--dry-run] | --rollback
  -c create, -d delete, -L lock, -U unlock, -p print config, -q print QR
HELP
}

action= output= user= endpoint= iface= version= dry=0
case ${1:-} in
    --status|--rollback) action=$1; shift ;;
    --migrate)
        [[ ${2:-} == 3.0 ]] || die 'Expected --migrate 3.0'
        action=$1; shift 2
        if [[ ${1:-} == --dry-run ]]; then dry=1; shift; fi ;;
    --help) usage; exit ;;
esac
while getopts ':icdpqhLUu:I:s:v:' opt; do
    case $opt in
        i|c|d|L|U) [[ -z $action ]] || die 'Choose one action'; action=$opt ;;
        p|q) [[ -z $output ]] || die 'Choose one export format'; output=$opt ;;
        u) user=$OPTARG ;;
        I) iface=$OPTARG ;;
        s) endpoint=$OPTARG ;;
        v) version=$OPTARG ;;
        h) usage; exit ;;
        *) usage >&2; exit 2 ;;
    esac
done
shift "$((OPTIND-1))"
[[ $# == 0 && -n $action$output ]] || { usage >&2; exit 2; }
[[ $action == i || -z $version$endpoint$iface ]] || die 'Use -v/-s/-I with -i'
[[ -z $output || -z $action || $action == c ]] || die 'Invalid export combination'

cd "${AWG_DIR:-/etc/amnezia/amneziawg}"
exec 9>.manager.lock
flock -n 9 || die 'Another operation is in progress'
work=$(mktemp -d .manager.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
server=awg0.conf
unit=awg-quick@awg0
shopt -s nullglob
valid_user() { [[ $1 =~ ^[A-Za-z0-9_][A-Za-z0-9_.@+-]*$ && $1 != awg0 ]]; }
require_awg3() {
    awg --version | grep -Eq 'amneziawg-tools v3\.' ||
        die 'Install AWG 3.x tools with init.sh update first'
}

# Read only the interface section. Never evaluate config values as shell code.
field() {
    awk -v key="$1" '
        { sub(/#.*/, ""); gsub(/^[ \t]+|[ \t\r]+$/, "") }
        /^\[/ { inside = (tolower($0) == "[interface]"); next }
        inside && index($0,"=") {
            name=$0; sub(/[ \t]*=.*/, "", name)
            if (tolower(name)==tolower(key)) {
                if (++seen>1) exit 2
                sub(/^[^=]*=[ \t]*/, ""); print
            }
        }' "$2"
}

params=(Jc Jmin Jmax S1 S2 S3 S4 H1 H2 H3 H4 I1 I2 I3 I4 I5
        HeaderProtectionKey ContentPaddingAddition RekeyAfterTime RekeyTimeout
        RejectAfterTime KeepaliveTimeout MaxHandshakeAttempts)
declare -A values
load_profile() {
    local key val file=$1
    values=()
    awk -v fields="${params[*]}" '
        BEGIN {n=split(fields,names," "); for(i=1;i<=n;i++) keys[tolower(names[i])]=names[i]}
        {sub(/#.*/, ""); gsub(/^[ \t]+|[ \t\r]+$/, "")}
        /^\[/ {inside=(tolower($0)=="[interface]"); next}
        inside && index($0,"=") {
            k=$0; sub(/[ \t]*=.*/, "", k); k=keys[tolower(k)]
            if (!k) next
            sub(/^[^=]*=[ \t]*/, "")
            if (++seen[k]>1 || !length($0)) exit 1
            print k, $0
        }' "$file" > "$work/params" || die "Duplicate or empty parameter in $file"
    while read -r key val; do values[$key]=$val; done < "$work/params"
    version=2.0
    if [[ -n ${values[HeaderProtectionKey]:-} ]]; then
        version=3.0
        [[ ${values[HeaderProtectionKey]} =~ ^[A-Za-z0-9+/]{43}=$ ]] || die 'Invalid HeaderProtectionKey'
        for key in S1 S2 S3 S4; do
            val=${values[$key]:-}
            [[ $val =~ ^[0-9]{1,5}$ ]] && ((10#$val >= 12 && 10#$val <= 65535)) ||
                die "Invalid $key for header protection"
        done
    fi
}

render_params() {
    local key
    for key in "${params[@]}"; do
        if [[ -n ${values[$key]:-} ]]; then printf '%s = %s\n' "$key" "${values[$key]}"; fi
    done
}

generate_params() {
    local key start end
    values[Jc]=$((4 + RANDOM % 9))
    values[Jmin]=$((64 + RANDOM % 100))
    values[Jmax]=$((500 + RANDOM % 500))
    start=5
    for key in H1 H2 H3 H4; do
        start=$((start + RANDOM + 1))
        end=$((start + (RANDOM << 13) + RANDOM + 1))
        values[$key]=$start-$end
        start=$end
    done
    for key in S1 S2 S3 S4; do values[$key]=$((12 + RANDOM % 21)); done
    if [[ $version == 3.0 ]]; then
        values[HeaderProtectionKey]=$(awg genkey)
    fi
    generate_signature
    values[I1]=$AWG_I1
}

generate_signature() {
    local -a ADDR
    local i part hex_char
    local DOMAINS=(
    "cloudflare.com" "ajax.googleapis.com" "cdn.jsdelivr.net" "fonts.gstatic.com"
    "s3.amazonaws.com" "fastly.net" "akamai.net" "akamaized.net"
    "googleapis.com" "gstatic.com" "googleusercontent.com"
    "cloudfront.net" "azureedge.net" "windowsupdate.com"

    "captive.apple.com" "time.apple.com" "connectivitycheck.gstatic.com"
    "clients3.google.com" "msftconnecttest.com" "dns.msftncsi.com"
    "ntp.ubuntu.com" "pool.ntp.org" "push.apple.com"

    "microsoft.com" "apple.com" "amazon.com" "google.com"
    "facebook.com" "whatsapp.net" "office.com"
    "icloud.com" "outlook.com" "live.com"

    "yandex.ru" "ya.ru" "mail.ru" "vk.com" "ok.ru"
    "sberbank.ru" "gosuslugi.ru" "wildberries.ru"
    "st.ozone.ru" "ir.ozone.ru" "p.ozon.ru"
    "a.wb.ru" "basket-19.wbbasket.ru" "basket-38.wbbasket.ru"
    "statcheker.yandex.ru" "static.dzeninfra.ru" "yastatic.net"

    "baidu.com" "qq.com" "wechat.com" "taobao.com"
    "aljazeera.net" "binance.com"
)

    local RANDOM_DOMAIN=${DOMAINS[$RANDOM % ${#DOMAINS[@]}]}

    # Random transaction ID (16 bits) created purely with bash math
    local TRANS_ID=$(printf "%04x" $(( (RANDOM << 1) | (RANDOM & 1) )))

    # DNS Response flags: 0x8180 (Standard response, recursion desired+available)
    local DNS_FLAGS="8180"


    local QNAME_HEX=""
    local IFS='.'
    read -ra ADDR <<< "$RANDOM_DOMAIN"
    for part in "${ADDR[@]}"; do
        local len_hex=$(printf "%02x" ${#part})
        local str_hex=""
        for (( i=0; i<${#part}; i++ )); do
            printf -v hex_char "%02x" "'${part:$i:1}"
            str_hex+="$hex_char"
        done
        QNAME_HEX="${QNAME_HEX}${len_hex}${str_hex}"
    done
    QNAME_HEX="${QNAME_HEX}00"

    # Question section tail: QTYPE=A (0x0001), QCLASS=IN (0x0001)
    local DNS_QTAIL="00010001"

    # Answer section:
    # Name pointer back to offset 12 (0xc00c)
    local ANS_NAME="c00c"
    # TYPE=A, CLASS=IN
    local ANS_TYPE_CLASS="00010001"
    # TTL: randomized between ~60s and ~3600s
    local TTL_VAL=$(( (RANDOM % 3541) + 60 ))
    local ANS_TTL=$(printf "%08x" $TTL_VAL)
    # RDLENGTH=4
    local ANS_RDLEN="0004"
    # RDATA: random IPv4 (avoiding 0.x and 255.x)
    local IP1=$(( (RANDOM % 223) + 1 ))
    local IP2=$(( RANDOM % 256 ))
    local IP3=$(( RANDOM % 256 ))
    local IP4=$(( (RANDOM % 254) + 1 ))
    local ANS_RDATA=$(printf "%02x%02x%02x%02x" $IP1 $IP2 $IP3 $IP4)

    local DNS_ANSWER="${ANS_NAME}${ANS_TYPE_CLASS}${ANS_TTL}${ANS_RDLEN}${ANS_RDATA}"

    # Export the final I1 variable
    AWG_I1="<b 0x${TRANS_ID}${DNS_FLAGS}><r 2><b 0x00010001000000000000${QNAME_HEX}${DNS_QTAIL}${DNS_ANSWER}>"
}

verify_live() {
    local expected actual
    awg showconf awg0 > "$work/live" || return 1
    expected=$(field HeaderProtectionKey "$server") || return 1
    actual=$(field HeaderProtectionKey "$work/live") || return 1
    [[ $expected == "$actual" ]]
}

init_server() {
    [[ ! -e $server && ! -d .pre-awg3 ]] || die 'Already initialized. Use --status or --migrate'
    version=${version:-3.0}
    [[ $version == 2.0 || $version == 3.0 ]] || die 'Unsupported version'
    if [[ $version == 3.0 ]]; then require_awg3; fi
    [[ $endpoint =~ ^[a-zA-Z0-9._-]+$ || $endpoint =~ ^\[[a-fA-F0-9:]+\]$ ]] || die 'Invalid or missing host'
    if [[ -z $iface ]]; then
        iface=$(ip -4 route show default | awk '/ dev / && !found {for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); found=1;break}}')
    fi
    [[ $iface =~ ^[a-zA-Z0-9_.:-]+$ ]] || die 'Invalid outbound interface'
    mkdir -p keys/awg0
    if [[ ! -f keys/awg0/private.key ]]; then
        awg genkey > "$work/private"
        mv "$work/private" keys/awg0/private.key
    fi
    awg pubkey < keys/awg0/private.key > "$work/public"
    mv "$work/public" keys/awg0/public.key
    generate_params
    local requested=$version
    cat > "$work/$server" <<EOF
[Interface]
Address = 10.10.10.1/24
ListenPort = $((10000 + ((RANDOM << 15 | RANDOM) % 55000)))
PrivateKey = $(<keys/awg0/private.key)
PostUp = iptables -t nat -A POSTROUTING -o $iface -j MASQUERADE
PostDown = iptables -t nat -D POSTROUTING -o $iface -j MASQUERADE
EOF
    render_params >> "$work/$server"
    load_profile "$work/$server"
    [[ $version == "$requested" ]] || die "Missing header protection key"
    sysctl -w net.ipv4.ip_forward=1
    printf '%s\n' "$endpoint" > keys/.server
    mv "$work/$server" "$server"
    if ! systemctl enable --now "$unit" || ! verify_live; then
        systemctl disable --now "$unit" || true
        mv "$server" "$work/failed"
        die 'Startup failed. Check journalctl -u awg-quick@awg0 and installed AWG versions'
    fi
    echo "Initialized AWG $version"
}

# Existing installs may have been started manually by awg-quick.
restart_server() {
    if ! systemctl is-active --quiet "$unit" && awg show awg0 >/dev/null 2>&1; then
        awg-quick down awg0 || return 1
    fi
    systemctl restart "$unit" && verify_live
}

sync_server() {
    awg-quick strip awg0 > "$work/stripped" &&
        awg syncconf awg0 "$work/stripped" && verify_live
}

new_ip() {
    local files=(keys/*/*.conf) i
    awk '/^[ \t]*(Address|AllowedIPs)[ \t]*=/ {sub(/^.*=[ \t]*/, ""); sub(/\/.*/, "");print}' \
        "$server" "${files[@]}" > "$work/ips"
    for ((i=2; i<=254; i++)); do
        if ! grep -Fxq "10.10.10.$i" "$work/ips"; then
            echo "10.10.10.$i/32"
            return
        fi
    done
    die 'No free addresses'
}

create_client() {
    local ip port
    load_profile "$server"
    port=$(field ListenPort "$server")
    [[ $port =~ ^[0-9]+$ && -s keys/.server ]] || die 'Missing endpoint or port'
    ip=$(new_ip)
    mkdir "$work/client"
    awg genkey > "$work/client/private.key"
    awg pubkey < "$work/client/private.key" > "$work/client/public.key"
    awg genpsk > "$work/client/psk.key"
    cat > "$work/client/$user.conf" <<EOF
[Interface]
PrivateKey = $(<"$work/client/private.key")
Address = $ip
DNS = 1.1.1.1, 1.0.0.1
EOF
    render_params >> "$work/client/$user.conf"
    cat >> "$work/client/$user.conf" <<EOF

[Peer]
PublicKey = $(<keys/awg0/public.key)
Endpoint = $(<keys/.server):$port
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 20
PresharedKey = $(<"$work/client/psk.key")
EOF
}

change_peer() {
    local dir=$1 ip
    cp "$server" "$work/old"
    if [[ $action == c || $action == U ]]; then
        if grep -Fxq "# BEGIN $user" "$server"; then
            [[ $action == U ]] && return 0
            die 'Peer already present'
        fi
        ip=$(field Address "$dir/$user.conf")
        [[ $ip =~ ^10\.10\.10\.[0-9]+/32$ && -s $dir/public.key && -s $dir/psk.key ]] || die 'Invalid peer files'
        cp "$server" "$work/new"
        cat >> "$work/new" <<EOF

# BEGIN $user
[Peer]
PublicKey = $(<"$dir/public.key")
AllowedIPs = $ip
PresharedKey = $(<"$dir/psk.key")
# END $user
EOF
    else
        awk -v user="$user" '
            $0=="# BEGIN "user {skip=1}
            !skip {print}
            $0=="# END "user {skip=0}
            END {if(skip) exit 1}' "$server" > "$work/new"
    fi
    mv "$work/new" "$server"
    if ! sync_server; then
        mv "$work/old" "$server"
        sync_server || echo 'Failed to restore live interface' >&2
        die 'Peer change failed'
    fi
}

# Keep a snapshot only of the configs we modify. Refuse rollback after peer edits.
backup=.pre-awg3
manifest() { sha256sum "$server" keys/*/*.conf; }

restore_configs() {
    local file
    for file in "$backup/$server" "$backup"/keys/*/*.conf; do
        cp "$file" "$work/restore" || return 1
        mv "$work/restore" "${file#*/}" || return 1
    done
}

rollback() {
    [[ -d $backup ]] || die 'No migration backup'
    if [[ -f $backup/after ]]; then
        manifest > "$work/current"
        cmp -s "$backup/after" "$work/current" || die 'Configs changed since migration. Review backup manually'
    fi
    restore_configs && restart_server || die "Recovery failed. Backup retained at $backup"
    mv "$backup" "$work/restored"
    echo 'Restored pre-migration profiles'
}

migrate() {
    require_awg3
    load_profile "$server"
    [[ $version == 2.0 ]] || die 'Already using header protection'
    [[ ! -e $backup ]] || die 'Migration backup exists'
    local file key val dir name
    local files=("$server")
    for dir in keys/*/; do
        name=${dir%/}; name=${name#keys/}
        [[ $name == awg0 ]] && continue
        [[ ! -L ${dir%/} && -s $dir$name.conf && ! -L $dir$name.conf ]] || die "Incomplete client $name"
        files+=("$dir$name.conf")
    done
    for key in S1 S2 S3 S4; do
        val=${values[$key]:-}
        [[ $val =~ ^[0-9]{1,5}$ ]] || die "Missing or invalid $key"
        if ((10#$val < 12)); then values[$key]=12; fi
    done
    local -A original
    for key in H1 H2 H3 H4; do original[$key]=${values[$key]:-}; done
    values[HeaderProtectionKey]=$(awg genkey)
    [[ -n ${values[HeaderProtectionKey]} ]] || die 'Failed to generate header protection key'
    for file in "${files[@]}"; do
        dir=$(dirname "$file")
        mkdir -p "$work/before/$dir" "$work/next/$dir"
        cp "$file" "$work/before/$file"
        [[ -n $(field PrivateKey "$file") ]] || die "Missing private key in $file"
        {
            echo '[Interface]'
            for key in S1 S2 S3 S4 HeaderProtectionKey; do
                printf '%s = %s\n' "$key" "${values[$key]}"
            done
            awk '
                /^[ \t]*\[/ {inside=(tolower($0) ~ /^[ \t]*\[interface\][ \t\r]*$/)}
                inside && tolower($0) ~ /^[ \t]*(\[interface\]|(s[1-4]|headerprotectionkey)[ \t]*=)/ {next}
                {print}' "$file"
        } > "$work/next/$file"
        load_profile "$work/next/$file"
        for key in H1 H2 H3 H4; do
            [[ ${values[$key]:-} == "${original[$key]}" ]] || die "Mismatched $key in $file"
        done
    done
    awg-quick strip "$PWD/$work/next/$server" > "$work/check"
    echo "AWG 3.0 migration requires reimporting $((${#files[@]} - 1)) client profiles"
    if ((dry)); then return; fi
    mv "$work/before" "$backup"
    trap 'restore_configs && restart_server && mv "$backup" "$work/recovered" || echo "Check .pre-awg3 backup" >&2; rm -rf -- "$work"' EXIT
    for file in "${files[@]}"; do mv "$work/next/$file" "$file"; done
    restart_server || die 'Migration failed. Restoring previous configuration'
    manifest > "$work/after"
    mv "$work/after" "$backup/after"
    trap 'rm -rf -- "$work"' EXIT
    echo 'Migration complete. Export updated profiles with -u USER -p'
}

if [[ $action == i ]]; then init_server; exit; fi
[[ -s $server && -s keys/awg0/public.key ]] || die 'Initialize the server first'
case $action in
    --status)
        load_profile "$server"
        echo "Managed profile: AWG $version"
        awg --version
        amneziawg-go --version
        verify_live || die 'Interface down or header protection mismatch'
        exit ;;
    --migrate) migrate; exit ;;
    --rollback) rollback; exit ;;
esac
valid_user "$user" || die 'Invalid or reserved user identifier'
dir=keys/$user
conf=$dir/$user.conf
[[ ! -L $dir && ! -L $conf ]] || die 'Unexpected symlink'
if [[ $action == c && ! -e $dir ]]; then
    create_client
    change_peer "$work/client"
    mv "$work/client" "$dir"
fi
[[ -s $conf ]] || die 'Missing client configuration'
case $action in
    d) change_peer "$dir"; mv "$dir" "$work/deleted" ;;
    L|U) change_peer "$dir" ;;
esac
case $output in
    p) cat "$conf" ;;
    q) qrencode -t ansiutf8 < "$conf" ;;
esac
