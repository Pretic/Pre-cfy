#!/usr/bin/env bash

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cfy_script="${repo_root}/cfy.sh"

function_source="$(sed -n '/^resolve_ip_version_scope() {/,/^}/p' "${cfy_script}")"
if [[ -z "${function_source}" ]]; then
    echo 'FAIL: resolve_ip_version_scope is not implemented' >&2
    exit 1
fi
source <(printf '%s\n' "${function_source}")
selector_source="$(sed -n '/^choose_ip_version_scope() {/,/^}/p' "${cfy_script}")"
source <(printf '%s\n' "${selector_source}")

[[ "$(resolve_ip_version_scope '' 1 1)" == 'ipv4' ]] || exit 1
[[ "$(resolve_ip_version_scope '' 1 0)" == 'ipv4' ]] || exit 1
[[ "$(resolve_ip_version_scope '' 0 1)" == 'ipv4' ]] || exit 1
[[ "$(resolve_ip_version_scope 'ipv6' 1 1)" == 'ipv6' ]] || exit 1
[[ "$(resolve_ip_version_scope '' 0 0)" == 'ipv4' ]] || exit 1
[[ "$(resolve_ip_version_scope both)" == both ]] || exit 1
if resolve_ip_version_scope typo >/dev/null; then
    echo 'FAIL: invalid explicit family accepted' >&2
    exit 1
fi

GREEN=''
YELLOW=''
NC=''
CFY_IP_VERSION_SCOPE=''
calls=0
curl() {
    calls=$((calls + 1))
    return 1
}
IP_VERSION_SCOPE=''
choose_ip_version_scope <<< '' >/dev/null
[[ "${IP_VERSION_SCOPE}" == 'ipv4' && "$calls" == 0 ]] || {
    echo 'FAIL: the IPv4 client default must not probe VPS connectivity' >&2
    exit 1
}

choose_ip_version_scope <<< $'9\n2' >/dev/null 2>&1
[[ "$IP_VERSION_SCOPE" == both && "$calls" == 0 ]]
choose_ip_version_scope <<< '3' >/dev/null
[[ "$IP_VERSION_SCOPE" == ipv6 && "$calls" == 0 ]]
if choose_ip_version_scope <<< '0' >/dev/null; then exit 1; fi
if choose_ip_version_scope < /dev/null >/dev/null; then exit 1; fi

CFY_IP_VERSION_SCOPE=ipv6
choose_ip_version_scope < /dev/null >/dev/null
[[ "$IP_VERSION_SCOPE" == ipv6 && "$calls" == 0 ]]
CFY_IP_VERSION_SCOPE=both
choose_ip_version_scope < /dev/null >/dev/null
[[ "$IP_VERSION_SCOPE" == both && "$calls" == 0 ]]
CFY_IP_VERSION_SCOPE=typo
if choose_ip_version_scope < /dev/null >/dev/null 2>&1; then exit 1; fi
echo 'IPv4 client default, explicit dual-stack/IPv6, cancel, EOF and no VPS inference tests passed.'
