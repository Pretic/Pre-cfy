#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
for name in is_ipv6_edge get_edge_ip_version is_valid_edge_address \
    normalize_edge_latency decimal_latency_less_than collect_ranked_optimized_pairs; do
    source <(sed -n "/^${name}() {/,/^}/p" "$repo_root/cfy.sh")
done

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
while IFS='|' read -r input expected; do
    actual=$(normalize_edge_latency "$input") || fail "decimal RTT rejected: $input"
    [[ "$actual" == "$expected" ]] || fail "RTT changed precision: $input -> $actual"
done <<'CASES'
148.5 ms|148.5
157.16 ms|157.16
  00080.4500 毫秒  |80.45
000.05000 MS|0.05
00063 ms|63
63.000|63
999999999999999999999999999999.0000000000000000000000001|999999999999999999999999999999.0000000000000000000000001
CASES
for input in '' -1 '-1.5 ms' 0 0.000 '000.000 ms' timeout N/A 1.2.3 1e2 '1,25 ms'; do
    if normalize_edge_latency "$input" >/dev/null; then fail "invalid/unknown RTT accepted: $input"; fi
done

while IFS='|' read -r left right; do
    decimal_latency_less_than "$left" "$right" || fail "expected $left < $right"
    if decimal_latency_less_than "$right" "$left"; then fail "inverted decimal comparison: $right < $left"; fi
done <<'PAIRS'
9.5|10
80.45|80.5
80.45|80.4501
80.45000000000000000000000000000001|80.4501
99999999999999999999999999999.9|100000000000000000000000000000.01
100000000000000000000000000000.01|100000000000000000000000000000.02
0.00000000000000000000000000000001|0.0000000000000000000000000000001
PAIRS
for equal in 80.45 99999999999999999999999999999.9; do
    if decimal_latency_less_than "$equal" "$equal"; then fail "equal RTT was ordered before itself"; fi
done
if decimal_latency_less_than '' 80.45; then fail 'unknown RTT outranked a known RTT'; fi
decimal_latency_less_than 80.45 '' || fail 'known RTT did not outrank unknown RTT'

work_dir=$(mktemp -d)
trap 'rm -rf "$work_dir"' EXIT
cat > "$work_dir/candidates" <<'ROWS'
104.17.0.1|Mobile|80.5
104.17.0.2|Mobile|80.45
104.17.0.3|Mobile|9.5
104.17.0.4|Mobile|10
104.17.0.5|Mobile|99999999999999999999999999999.9
104.17.0.6|Mobile|100000000000000000000000000000.01
104.17.0.7|Mobile|80.4501
104.17.0.8|Mobile|80.45000000000000000000000000000001
104.17.0.9|Mobile|000.050
104.17.0.10|Mobile|80.4500
104.17.0.11|Mobile|timeout
104.17.0.12|Mobile|0.0
104.17.0.13|Mobile|5e1
104.17.0.14|Mobile|1.2.3
ROWS
collect_ranked_optimized_pairs "$work_dir/candidates" 30 both 2>"$work_dir/stderr"
[[ ! -s "$work_dir/stderr" ]] || fail "decimal ranking produced errors: $(<"$work_dir/stderr")"
expected='104.17.0.9 104.17.0.3 104.17.0.4 104.17.0.2 104.17.0.10 104.17.0.8 104.17.0.7 104.17.0.1 104.17.0.5 104.17.0.6 104.17.0.11 104.17.0.12 104.17.0.13 104.17.0.14'
[[ "${ip_list[*]}" == "$expected" ]] || fail "decimal ranking changed order or dropped unknown RTTs: ${ip_list[*]}"
printf 'Decimal RTT normalization, exact ranking and unknown RTT preservation tests passed.\n'
