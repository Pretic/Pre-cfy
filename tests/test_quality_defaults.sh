#!/usr/bin/env bash
set -euo pipefail
script="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/cfy.sh"
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
unset CFY_HEALTH_PROBE
source <(grep '^CFY_HEALTH_PROBE=' "$script")
[[ "$CFY_HEALTH_PROBE" == 1 ]]
unset CFY_HEALTH_PROBE_ATTEMPTS CFY_HEALTH_MAX_TIME CFY_HEALTH_CONNECT_TIMEOUT CFY_HEALTH_TOTAL_TIME
source <(grep -E '^CFY_HEALTH_(PROBE_ATTEMPTS|MAX_TIME|CONNECT_TIMEOUT|TOTAL_TIME)=' "$script")
[[ "$CFY_HEALTH_PROBE_ATTEMPTS" == 2 && "$CFY_HEALTH_MAX_TIME" == 5 && "$CFY_HEALTH_CONNECT_TIMEOUT" == 3 && "$CFY_HEALTH_TOTAL_TIME" == 45 ]]
for f in main screen_edge_candidates screen_edge_candidates_impl cfy_probe_reason read_cfy_cgroup_budget scan_cfy_cgroup_path get_cfy_memory_budget get_cfy_probe_concurrency get_edge_ip_version is_ipv6_edge resolve_ip_version_scope choose_ip_version_scope; do
 source <(sed -n "/^${f}() {/,/^}/p" "$script")
done
URL_FILE="$d/input"; touch "$URL_FILE"; GREEN=''; RED=''; YELLOW=''; NC=''
CFY_CURL_CONNECT_TIMEOUT=1; CFY_CURL_MAX_TIME=1
load_source_urls() { urls=('vless://fixture'); }
select_vless_template() { valid_urls=('vless://fixture'); valid_ps_names=('fixture'); valid_types=('vless'); }
select_vmess_template() { :; }
get_vless_ps() { echo fixture; }
curl() { echo 104.16.0.0/13; }
cidr_to_usable_ip() { echo 104.16.0.1; }
probe_vless_edge_candidate() { : > "$d/probed"; return "${PROBE_RC:-0}"; }
update_vless_url() { echo "vless://fixture#$3"; }
finalize_generated_urls() { echo "$1" > "$d/published"; }
printf '1\n1\n3\n' > "$d/choices"
PROBE_RC=0
(main < "$d/choices") > "$d/log" 2>&1
# The default confirms a local handshake, while offline mode remains explicit.
[[ "$(cat "$d/published")" == 1 && -f "$d/probed" ]]
rm "$d/probed"
CFY_HEALTH_PROBE=0; PROBE_RC=1
(main < "$d/choices") > "$d/log" 2>&1
[[ "$(cat "$d/published")" == 1 && ! -e "$d/probed" ]]
printf 'old-success\n' > "$d/published"
CFY_HEALTH_PROBE=1
if (main < "$d/choices") > "$d/log" 2>&1; then exit 1; fi
[[ "$(cat "$d/published")" == old-success ]]

# One reachable family must not silently delete the other family's old nodes.
CFY_IP_VERSION_SCOPE=both
get_all_optimized_ips() { ip_list=(192.0.2.1 2001:db8::1); isp_list=(A A); }
probe_vless_edge_candidate() { ! is_ipv6_edge "$2"; }
printf '1\n2\n' > "$d/mixed-choices"
if (main < "$d/mixed-choices") > "$d/log" 2>&1; then exit 1; fi
[[ "$(cat "$d/published")" == old-success ]]
grep -q '地址族未确认可用' "$d/log"
if (main </dev/null) > "$d/log" 2>&1; then exit 1; fi
# Run only the CLI dispatcher with a failing updater, not the bootstrap.
printf 'update_self() { return 42; }\n' > "$d/dispatch.sh"
sed -n '/^case /,/^esac/p' "$script" >> "$d/dispatch.sh"
rc=0
bash "$d/dispatch.sh" --update || rc=$?
[[ "$rc" == 42 ]]
echo 'Default handshakes, explicit offline mode, all-failed/mixed-family preservation, EOF and update status tests passed.'
