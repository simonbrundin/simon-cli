#!/usr/bin/env bash

set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(dirname "$here")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

source "$repo/scripts/kvm.sh"

failures=0
tests=0

assert_equals() {
    local expected="$1" actual="$2" description="$3"
    tests=$((tests + 1))
    if [[ "$expected" != "$actual" ]]; then
        failures=$((failures + 1))
        printf 'FAIL: %s\nexpected: <%s>\nactual:   <%s>\n' \
            "$description" "$expected" "$actual" >&2
    fi
}

assert_contains() {
    local haystack="$1" needle="$2" description="$3"
    tests=$((tests + 1))
    if ! grep -Fq -- "$needle" <<<"$haystack"; then
        failures=$((failures + 1))
        printf 'FAIL: %s\nmissing: <%s>\n' "$description" "$needle" >&2
    fi
}

cat >"$tmp/kvmctl.py" <<'PY'
# stand-in for the local, corrected kvmctl.py sent to the PXE server
PY
cat >"$tmp/kvm-ports.json" <<'JSON'
{"ports":{"controlplane-1":1,"worker-1":4,"worker-9":12}}
JSON
export KVMCTL_SOURCE="$tmp/kvmctl.py"
export KVM_PORTS_CONFIG="$tmp/kvm-ports.json"
export KVM_TEST_FZF_CHOICE='Port 4 - worker-1'
export KVM_TEST_FZF_INPUT="$tmp/fzf-input"
export KVM_TEST_FZF_ARGS="$tmp/fzf-args"
export KVM_TEST_SSH_CALL="$tmp/ssh-call"
export KVM_TEST_SSH_STDIN="$tmp/ssh-stdin"
export KVM_TEST_HYPR_ACTIONS="$tmp/hypr-actions"
export KVM_TEST_CHROMIUM_CALL="$tmp/chromium-call"
export KVM_TEST_CDP_RESPONSE=''
export KVM_TEST_HYPR_JSON='[]'

ssh() {
    printf '%s\n' "$*" >"$KVM_TEST_SSH_CALL"
    cat >"$KVM_TEST_SSH_STDIN"
}

fzf() {
    printf '%s\n' "$*" >"$KVM_TEST_FZF_ARGS"
    cat >"$KVM_TEST_FZF_INPUT"
    printf '%s\n' "$KVM_TEST_FZF_CHOICE"
}

curl() {
    if [[ -n "$KVM_TEST_CDP_RESPONSE" ]]; then
        printf '%s' "$KVM_TEST_CDP_RESPONSE"
        return 0
    fi
    return 7
}

hyprctl() {
    if [[ "${1:-}" == 'clients' ]]; then
        printf '%s\n' "$KVM_TEST_HYPR_JSON"
    elif [[ "${1:-}" == 'dispatch' ]]; then
        printf '%s\n' "$*" >>"$KVM_TEST_HYPR_ACTIONS"
    fi
}

chromium() {
    printf '%s\n' "$*" >>"$KVM_TEST_CHROMIUM_CALL"
}

# Selecting a mapped slot lists all 16 ports and forwards its ID + corrected
# local kvmctl implementation to the PXE server, then opens the KVM UI.
help_output=$("$repo/simon" --help)
assert_contains "$help_output" 'kvm' 'simon --help lists the kvm command'
main_kvm >/dev/null
choices="$(cat "$KVM_TEST_FZF_INPUT")"
assert_equals 16 "$(wc -l <"$KVM_TEST_FZF_INPUT" | tr -d ' ')" \
    'fzf visar alla 16 portar'
assert_contains "$(cat "$KVM_TEST_FZF_ARGS")" '--height=100%' 'fzf använder hela terminalhöjden så alla portar syns samtidigt'
assert_contains "$choices" 'Port 1 - controlplane-1' \
    'portmappningen visas från PXE-konfigurationen'
assert_contains "$choices" 'Port 4 - worker-1' 'vald dator visas på rätt port'
assert_contains "$choices" 'Port 13 - Ej konfigurerad' \
    'omappade portar visas tydligt'
assert_equals '-T pxe python3 - switch 4' "$(cat "$KVM_TEST_SSH_CALL")" \
    'valt portnummer skickas till PXE med korrigerat kvmctl'
assert_equals '# stand-in for the local, corrected kvmctl.py sent to the PXE server' \
    "$(cat "$KVM_TEST_SSH_STDIN")" 'kvmctl-källan skickas till PXE'
sleep 0.1
assert_equals 'http://10.10.10.81' "$(cat "$KVM_TEST_CHROMIUM_CALL")" \
    'KVM-sidan öppnas när Chromium inte körs'

# Reuse a Chromium window on another workspace instead of opening a new
# window in the current workspace.
: >"$KVM_TEST_CHROMIUM_CALL"
: >"$KVM_TEST_HYPR_ACTIONS"
export KVM_TEST_HYPR_JSON='[{"class":"chromium","title":"Other page - Chromium","address":"0xabc","workspace":{"id":2},"focusHistoryID":1}]'
main_kvm >/dev/null
sleep 0.1
assert_equals 'http://10.10.10.81' "$(cat "$KVM_TEST_CHROMIUM_CALL")" \
    'KVM-URL skickas till befintligt Chromium-fönster utan nyfönsterflagga'
assert_contains "$(cat "$KVM_TEST_HYPR_ACTIONS")" \
    'dispatch focuswindow address:0xabc' 'Chromium-fönstret på annan workspace fokuseras'

# Chromium DevTools can inspect all tabs, including background tabs.
: >"$KVM_TEST_CHROMIUM_CALL"
export KVM_TEST_CDP_RESPONSE='[{"type":"page","url":"http://10.10.10.81/"}]'
export KVM_TEST_FZF_CHOICE='Port 1 - controlplane-1'
main_kvm >/dev/null
sleep 0.1
assert_equals '' "$(cat "$KVM_TEST_CHROMIUM_CALL")" \
    'befintlig Chromium-flik dupliceras inte via DevTools'

# Hyprland window title is the fallback when Chromium has no DevTools port.
export KVM_TEST_CDP_RESPONSE=''
export KVM_TEST_HYPR_JSON='[{"class":"chromium","title":"KVM - Chromium"}]'
main_kvm >/dev/null
sleep 0.1
assert_equals '' "$(cat "$KVM_TEST_CHROMIUM_CALL")" \
    'befintligt KVM-fönster dupliceras inte'

# The public command must route `simon kvm` to the same flow.
export -f ssh fzf curl hyprctl chromium
export KVM_TEST_HYPR_JSON='[]'
"$repo/simon" kvm >/dev/null
sleep 0.1
assert_contains "$(cat "$KVM_TEST_CHROMIUM_CALL")" \
    'http://10.10.10.81' 'simon kvm går via KVM-väljaren'

if (( failures > 0 )); then
    printf '\n%d/%d tests failed\n' "$failures" "$tests" >&2
    exit 1
fi
printf 'All %d kvm tests passed\n' "$tests"
