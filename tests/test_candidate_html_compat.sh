#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
for name in is_ipv6_edge get_edge_ip_version is_valid_edge_address is_valid_ipv4_literal \
    is_valid_ipv6_literal is_valid_optimized_ip_literal normalize_edge_latency \
    decimal_latency_less_than collect_ranked_optimized_pairs get_candidate_group_limit \
    parse_wetest_api_payload parse_wetest_html_payload get_all_optimized_ips; do
    source <(sed -n "/^${name}() {/,/^}/p" "$repo_root/cfy.sh")
done
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
work_dir=$(mktemp -d)
trap 'rm -rf "$work_dir"' EXIT

parse_wetest_html_payload "$(<"$repo_root/tests/fixtures/wetest_ping_decimal_v4.html")" "$work_dir/v4" ipv4
expected=$'104.17.113.92|移动|148.5\n104.20.61.187|移动|157.16\n104.21.94.150|移动|80.45'
[[ "$(<"$work_dir/v4")" == "$expected" ]] || fail 'current IPv4 Ping 延迟 cells were not parsed exactly'
parse_wetest_html_payload "$(<"$repo_root/tests/fixtures/wetest_ping_decimal_v6.html")" "$work_dir/v6" ipv6
expected=$'2606:4700:90cd::9ccc:c212|移动|203.16\n2606:4700:8d72::7904:e222|移动|222.43\n2606:4700:8d91::7a7f:4997|移动|181.94'
[[ "$(<"$work_dir/v6")" == "$expected" ]] || fail 'current IPv6 Ping 延迟 cells were not parsed exactly'

cat > "$work_dir/variants.html" <<'HTML'
<table>
<!-- <tr><td data-label="优选地址">104.17.0.99</td></tr> -->
<script>var example = '<tr><td data-label="优选地址">104.17.0.98</td></tr>';</script>
<tr class="result">
  <td class="ip" data-label = ' 优选地址 '><a href="#"><span>104.17.0.1</span></a></td>
  <td data-label='线路名称'><b>Test Carrier</b></td>
  <td title="old layout" data-label=' 往 返 延 迟 '><span>023.500</span> <small>MS</small></td>
</tr>
<TR data-row="second">
  <TD DATA-LABEL="优选地址"><code>104.17.0.2</code></TD>
  <TD DATA-LABEL="线路名称">Test Carrier</TD>
  <TD DATA-LABEL="Ping&nbsp;延迟"><strong>8.075</strong><span>&nbsp;毫秒</span></TD>
</TR>
<tr><td data-label="优选地址">104.17.0.3</td><td data-label="延迟"><span>0.500</span>&#160;<small>ms</small></td></tr>
<tr><td data-label="优选地址">104.17.0.4</td><td data-label="Ping 延迟">-1 ms</td></tr>
<tr><td data-label="优选地址">104.17.0.5</td><td data-label="往返延迟"><span>timeout</span></td></tr>
<tr><td data-label="优选地址">104.17.0.6</td><td data-label="延迟">000.000 ms</td></tr>
<tr><td data-label="优选地址">104.17.0.7</td></tr>
<tr><td data-label="优选地址">999.999.999.999</td><td data-label="Ping 延迟">0.1</td></tr>
<tr><td data-label="优选地址">2606:4700::1</td><td data-label="Ping 延迟">0.1</td></tr>
</table>
<table>
  <thead><tr><th><span>优选地址</span></th><th>线路名称</th><th>Ping <span>延迟</span></th></tr></thead>
  <tbody><tr class="no-labels"><td><code>104.17.0.8</code></td><td>Header Carrier</td><td><strong>9.125</strong><br>ms</td></tr></tbody>
</table>
HTML
parse_wetest_html_payload "$(<"$work_dir/variants.html")" "$work_dir/variants" ipv4
expected=$'104.17.0.1|Test_Carrier|23.5\n104.17.0.2|Test_Carrier|8.075\n104.17.0.3|CF|0.5\n104.17.0.4|CF|\n104.17.0.5|CF|\n104.17.0.6|CF|\n104.17.0.7|CF|\n104.17.0.8|Header_Carrier|9.125'
[[ "$(<"$work_dir/variants")" == "$expected" ]] || fail "HTML compatibility or unknown RTT preservation failed: $(<"$work_dir/variants")"

GREEN=''; YELLOW=''; RED=''; NC=''
CFY_CURL_CONNECT_TIMEOUT=1; CFY_CURL_MAX_TIME=1; IP_VERSION_SCOPE=both
CFY_PER_ISP_LIMIT=2
# Exercise the real fetch path, including an unavailable API falling back to
# current public HTML. The fixture server makes no external network requests.
CFY_OPTIMIZED_IP_API_KEY=fixture-key
curl() {
    case "${!#}" in
        *address_v4.html) cat "$repo_root/tests/fixtures/wetest_ping_decimal_v4.html" ;;
        *address_v6.html) cat "$repo_root/tests/fixtures/wetest_ping_decimal_v6.html" ;;
        *) return 22 ;;
    esac
}
get_all_optimized_ips > "$work_dir/fetch.log" || fail 'public HTML fallback failed'
expected='104.21.94.150 104.17.113.92 2606:4700:8d91::7a7f:4997 2606:4700:90cd::9ccc:c212'
[[ "${ip_list[*]}" == "$expected" ]] || fail "public HTML did not rank decimal RTTs: ${ip_list[*]}"
printf 'WeTest real HTML, legacy labels, nested cells and decimal fallback ranking tests passed.\n'
