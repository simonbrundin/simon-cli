#!/usr/bin/env bash

KVM_SSH_TARGET="${KVM_SSH_TARGET:-pxe}"
KVM_WEB_URL="${KVM_WEB_URL:-http://10.10.10.81}"
KVM_CDP_ENDPOINT="${KVM_CDP_ENDPOINT:-http://127.0.0.1:9222}"
KVM_CHROMIUM_BIN="${KVM_CHROMIUM_BIN:-chromium}"
KVM_PORTS_CONFIG="${KVM_PORTS_CONFIG:-$HOME/repos/infrastructure/kvm/kvm-switch-config.example.json}"

kvm_error() {
    printf '❌ %s\n' "$1" >&2
}

kvm_switch_port() {
    local port="$1"
    local kvmctl_source="${KVMCTL_SOURCE:-$HOME/repos/infrastructure/kvm/kvmctl.py}"

    if [[ ! -f "$kvmctl_source" ]]; then
        kvm_error "kvmctl.py saknas: $kvmctl_source"
        return 1
    fi

    # Kör den verifierade kvmctl-versionen via stdin på PXE-servern, så
    # kommandot inte beror på att /usr/local/bin/kvmctl.py hunnit installeras.
    ssh -T "$KVM_SSH_TARGET" python3 - switch "$port" <"$kvmctl_source"
}

kvm_page_is_open() {
    local targets clients

    if command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
        targets=$(curl -fsS --max-time 1 "$KVM_CDP_ENDPOINT/json/list" 2>/dev/null) || targets=""
        if [[ -n "$targets" ]] && printf '%s' "$targets" | jq -e \
            --arg url "$KVM_WEB_URL" \
            'any(.[]; .type == "page" and (.url | startswith($url)))' \
            >/dev/null 2>&1; then
            return 0
        fi
    fi

    # Fallback för Chromium som inte startats med DevTools-porten aktiverad:
    # den dedikerade KVM-fliken har sidtiteln "KVM".
    if command -v hyprctl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
        clients=$(hyprctl clients -j 2>/dev/null) || clients=""
        if [[ -n "$clients" ]] && printf '%s' "$clients" | jq -e \
            'any(.[]; ((.class // "") | ascii_downcase | contains("chromium")) and
                ((.title // "") == "KVM" or (.title // "") == "KVM - Chromium"))' \
            >/dev/null 2>&1; then
            return 0
        fi
    fi

    return 1
}

kvm_chromium_window_address() {
    local clients

    command -v hyprctl >/dev/null 2>&1 || return 1
    command -v jq >/dev/null 2>&1 || return 1
    clients=$(hyprctl clients -j 2>/dev/null) || return 1
    printf '%s' "$clients" | jq -er \
        '[.[] | select(((.class // "") | ascii_downcase | contains("chromium")))]
         | sort_by(.focusHistoryID // 999999)
         | .[0].address // empty' 2>/dev/null
}

kvm_open_web_page() {
    local chromium_address

    if kvm_page_is_open; then
        printf 'KVM-sidan är redan öppen i Chromium.\n'
        return 0
    fi

    if ! command -v "$KVM_CHROMIUM_BIN" >/dev/null 2>&1; then
        kvm_error "Chromium hittades inte: $KVM_CHROMIUM_BIN"
        return 1
    fi

    # hyprctl clients listar fönster på alla workspaces. Fokusera befintligt
    # Chromium-fönster och öppna en flik där i stället för att skapa ett nytt
    # fönster på den aktiva workspacen.
    chromium_address=$(kvm_chromium_window_address 2>/dev/null) || chromium_address=""
    if [[ -n "$chromium_address" ]]; then
        hyprctl dispatch focuswindow "address:$chromium_address" >/dev/null 2>&1 || true
        "$KVM_CHROMIUM_BIN" "$KVM_WEB_URL" >/dev/null 2>&1 </dev/null &
        printf 'Öppnar KVM-sidan i befintligt Chromium-fönster.\n'
        return 0
    fi

    "$KVM_CHROMIUM_BIN" "$KVM_WEB_URL" >/dev/null 2>&1 </dev/null &
    printf 'Öppnar %s i Chromium.\n' "$KVM_WEB_URL"
}

main_kvm() {
    local mapping selected fzf_status port switch_status=0
    local -A port_names=()
    local -a choices=()

    if ! command -v fzf >/dev/null 2>&1; then
        kvm_error 'fzf saknas.'
        return 1
    fi
    if ! command -v ssh >/dev/null 2>&1; then
        kvm_error 'ssh saknas.'
        return 1
    fi
    if ! command -v jq >/dev/null 2>&1; then
        kvm_error 'jq saknas.'
        return 1
    fi
    if [[ ! -r "$KVM_PORTS_CONFIG" ]]; then
        kvm_error "KVM-portmappningen saknas: $KVM_PORTS_CONFIG"
        return 1
    fi

    mapping=$(jq -r '.ports // {} | to_entries[] | "\(.value) \(.key)"' \
        "$KVM_PORTS_CONFIG") || {
        kvm_error "Kunde inte läsa portmappningen från $KVM_PORTS_CONFIG."
        return 1
    }

    while read -r port name; do
        [[ "$port" =~ ^[0-9]+$ && -n "$name" ]] || continue
        ((port >= 1 && port <= 16)) || continue
        port_names["$port"]="$name"
    done <<<"$mapping"

    for ((port = 1; port <= 16; port++)); do
        choices+=("Port $port - ${port_names[$port]:-Ej konfigurerad}")
    done

    selected=$(printf '%s\n' "${choices[@]}" | fzf \
        --prompt='KVM-port> ' \
        --header='Välj dator att styra (Enter = byt KVM-port)' \
        --height=100% --reverse)
    fzf_status=$?
    if ((fzf_status != 0)) || [[ -z "$selected" ]]; then
        return 0
    fi

    if [[ ! "$selected" =~ ^Port[[:space:]]+([0-9]+)[[:space:]]+- ]]; then
        kvm_error "Ogiltigt fzf-val: $selected"
        return 1
    fi
    port="${BASH_REMATCH[1]}"

    printf 'Byter KVM till port %s (%s).\n' "$port" "${port_names[$port]:-Ej konfigurerad}"
    kvm_switch_port "$port" || switch_status=$?

    # Öppna webbgränssnittet även om portbytet misslyckas, så användaren kan
    # fortfarande undersöka KVM:en där.
    kvm_open_web_page || return 1
    return "$switch_status"
}
