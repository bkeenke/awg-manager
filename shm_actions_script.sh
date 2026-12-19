#!/bin/bash
set -euo pipefail

EVENT="{{ event_name }}"
AWG_MANAGER="/etc/amnezia/amneziawg/awg-manager.sh"
SESSION_ID="{{ user.gen_session.id }}"
API_URL="{{ config.api.url }}"
USER_ID="vpn-{{ us.id }}"
STORAGE="$API_URL/shm/v1/storage/manage"

store_profile() {
    local key
    for key in vpn_awg{{ us.id }} vpn_awg_raw{{ us.id }}; do
        printf '%s\n' "$USER_CFG" | curl -fsS -X PUT \
            -H "session-id: $SESSION_ID" -H "Content-Type: text/plain" \
            "$STORAGE/$key" --data-binary @- >/dev/null
    done
}

case $EVENT in
    INIT)
        SERVER_HOST="{{ server.settings.host_name }}"
        if [[ -z $SERVER_HOST ]]; then
            SERVER_HOST=$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<NF;i++) if($i=="src") print $(i+1)}')
        fi
        curl -fsS "$API_URL/shm/v1/test" >/dev/null
        if [[ ! -x $AWG_MANAGER ]]; then
            curl -fsSL https://raw.githubusercontent.com/jafnhaar/awg-manager/master/init.sh |
                bash -s -- install
        fi
        "$AWG_MANAGER" -i -s "$SERVER_HOST" -v 3.0
        ;;
    CREATE)
        USER_CFG=$("$AWG_MANAGER" -u "$USER_ID" -c -p)
        store_profile
        ;;
    REFRESH)
        USER_CFG=$("$AWG_MANAGER" -u "$USER_ID" -p)
        store_profile
        ;;
    ACTIVATE) "$AWG_MANAGER" -u "$USER_ID" -U ;;
    BLOCK) "$AWG_MANAGER" -u "$USER_ID" -L ;;
    REMOVE)
        "$AWG_MANAGER" -u "$USER_ID" -d
        for key in vpn_awg{{ us.id }} vpn_awg_raw{{ us.id }}; do
            curl -fsS -X DELETE -H "session-id: $SESSION_ID" "$STORAGE/$key" >/dev/null
        done
        ;;
    *) echo "Unknown event: $EVENT" >&2 ;;
esac
