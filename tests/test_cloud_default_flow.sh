#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source <(sed -n '/^[A-Za-z_][A-Za-z_0-9]*() {/,/^}/p' "$repo/cfy.sh")
source <(grep '^CFY_.*=' "$repo/cfy.sh")
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
GREEN='' YELLOW='' RED='' NC=''
unset SING_BOX_TRANSACTION_GROUP
URL_FILE="$d/source.txt"
RESULT_FILE="$d/cfy-url.txt"; SUB_FILE="$d/cfy-sub.txt"
COMBINED_URL_FILE="$d/all-url.txt"; COMBINED_SUB_FILE="$d/all-sub.txt"
SERVED_SUB_FILE="$d/sub.txt"; RESULT_DIR="$d/history"
SUBSCRIPTION_LOCK_FILE="$d/sub.lock"
CFY_SOURCE_GENERATION_FILE="$d/generation"
SING_BOX_TRANSACTION_ROOT="$d/transactions"
CFY_IP_VERSION_SCOPE=''; CFY_PER_ISP_LIMIT=2; CFY_HEALTH_CONCURRENCY=1
template='vless://00000000-0000-4000-8000-000000000001@cdn.example.com:443?security=tls&type=ws&sni=tunnel.example.com&host=tunnel.example.com&path=%2Fsocket#template'
printf '%s\n' "$template" > "$URL_FILE"
curl() {
    printf '%s\n' "$*" >> "$d/fetched"
    case "${*: -1}" in
        */cloudflare/address_v4.html)
            [ "${SOURCE_MODE:-v4_only}" != v6_only ] || return 28
            cat <<'HTML'
<table>
<tr><td data-label="优选地址">192.0.2.1</td><td data-label="线路名称">移动</td><td data-label="Ping 延迟">5.1 ms</td></tr>
<tr><td data-label="优选地址">192.0.2.2</td><td data-label="线路名称">移动</td><td data-label="Ping 延迟">10.9 ms</td></tr>
<tr><td data-label="优选地址">192.0.2.3</td><td data-label="线路名称">移动</td><td data-label="Ping 延迟">11.2 ms</td></tr>
</table>
HTML
            ;;
        */cloudflare/address_v6.html)
            [ "${SOURCE_MODE:-v4_only}" == v6_only ] || return 28
            cat <<'HTML'
<tr><td data-label="优选地址">2001:db8::1</td><td data-label="线路名称">移动</td><td data-label="Ping 延迟">9.5 ms</td></tr>
HTML
            ;;
        *) return 1 ;;
    esac
}
probe_vless_edge_candidate() {
    [[ "$1" == *'sni=tunnel.example.com'* && "$1" == *'path=%2Fsocket'* ]]
    printf '%s\n' "$2" >> "$d/probed"
    [[ "${ALL_FAIL:-0}" == 0 && "$2" != 192.0.2.1 ]]
}
# Default template, cloud source and client IPv4 selection; execute the real
# parser, scheduler, post-check quota and transactional subscription publisher.
printf '\n\n\n' > "$d/choices"
main < "$d/choices" > "$d/first.log" 2>&1
[[ $(wc -l < "$d/probed") == 3 ]]
[[ $(wc -l < "$RESULT_FILE") == 2 ]]
grep -q '@192.0.2.2:443?' "$RESULT_FILE"
grep -q '@192.0.2.3:443?' "$RESULT_FILE"
if grep -q '@192.0.2.1:443?' "$RESULT_FILE"; then exit 1; fi
if grep -q 'address_v6' "$d/fetched"; then exit 1; fi
base64 -d "$SERVED_SUB_FILE" > "$d/served-decoded"
cmp "$d/served-decoded" "$COMBINED_URL_FILE"
before=$(sha256sum "$RESULT_FILE" "$SUB_FILE" "$COMBINED_URL_FILE" "$COMBINED_SUB_FILE" "$SERVED_SUB_FILE" "$CFY_SOURCE_GENERATION_FILE")
ALL_FAIL=1
if main < "$d/choices" > "$d/failure.log" 2>&1; then exit 1; fi
after=$(sha256sum "$RESULT_FILE" "$SUB_FILE" "$COMBINED_URL_FILE" "$COMBINED_SUB_FILE" "$SERVED_SUB_FILE" "$CFY_SOURCE_GENERATION_FILE")
[[ "$before" == "$after" ]]
# A dual-stack source request cannot quietly become one-family publication
# when the other provider page times out, even if that surviving family works.
ALL_FAIL=0
CFY_IP_VERSION_SCOPE=both
printf '\n\n0\n' > "$d/both-choices"
checked_before=$(wc -l < "$d/probed")
for SOURCE_MODE in v4_only v6_only; do
    if main < "$d/both-choices" > "$d/$SOURCE_MODE.log" 2>&1; then exit 1; fi
    grep -q '未取得完整双栈候选' "$d/$SOURCE_MODE.log"
    [[ $(wc -l < "$d/probed") == "$checked_before" ]]
    after=$(sha256sum "$RESULT_FILE" "$SUB_FILE" "$COMBINED_URL_FILE" "$COMBINED_SUB_FILE" "$SERVED_SUB_FILE" "$CFY_SOURCE_GENERATION_FILE")
    [[ "$before" == "$after" ]]
done
echo 'Default cloud flow validates before publishing, fills quotas from survivors, and preserves old results on failed checks or incomplete dual-stack sources.'
