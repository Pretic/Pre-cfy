#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source <(sed -n '/^[A-Za-z_][A-Za-z_0-9]*() {/,/^}/p' "$repo/cfy.sh")
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
cat > "$d/candidates" <<'CANDIDATES'
192.0.2.1|Mobile|5.1
192.0.2.3|Mobile|11.2
192.0.2.2|Mobile|10.9
192.0.2.4|Mobile|
198.51.100.1|Unicom|20.5
CANDIDATES
CFY_PER_ISP_LIMIT=2
CFY_DEFER_CANDIDATE_LIMIT=1
CFY_HEALTH_PROBE=1
CFY_HEALTH_CONCURRENCY=2
collect_ranked_optimized_pairs "$d/candidates" 2 ipv4
[[ "${ip_list[*]}" == '192.0.2.1 192.0.2.2 192.0.2.3 192.0.2.4 198.51.100.1' ]]
probe_vless_edge_candidate() {
    printf '%s\n' "$2" >> "$d/checked"
    [[ "$2" != 192.0.2.1 ]]
}
screen_edge_candidates vless fixture 2> "$d/progress"
limit_cloud_candidate_groups
[[ "${ip_list[*]}" == '192.0.2.2 192.0.2.3 198.51.100.1' ]]
[[ "${isp_list[*]}" == 'Mobile Mobile Unicom' ]]
[[ "$(wc -l < "$d/checked")" -eq 5 ]]
# Explicit offline generation still obeys the requested quota.
CFY_HEALTH_PROBE=0
collect_ranked_optimized_pairs "$d/candidates" 2 ipv4
screen_edge_candidates vless fixture
limit_cloud_candidate_groups
[[ "${ip_list[*]}" == '192.0.2.1 192.0.2.2 198.51.100.1' ]]
CFY_PER_ISP_LIMIT=0
collect_ranked_optimized_pairs "$d/candidates" 0 ipv4
limit_cloud_candidate_groups
[[ "${#ip_list[@]}" -eq 5 ]]
echo 'Failed top candidates do not consume group quotas; ranked fallback, offline and unlimited results passed.'
