#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
d=$(mktemp -d); runner_pid=''; unrelated_pid=''
trap '[ -z "$runner_pid" ] || { kill "$runner_pid" 2>/dev/null || :; wait "$runner_pid" 2>/dev/null || :; }; [ -z "$unrelated_pid" ] || { kill "$unrelated_pid" 2>/dev/null || :; wait "$unrelated_pid" 2>/dev/null || :; }; rm -rf "$d"' EXIT
sed -n '/^[A-Za-z_][A-Za-z_0-9]*() {/,/^}/p' "$repo/cfy.sh" > "$d/definitions"
mkdir "$d/bin"
cat > "$d/bin/curl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
headers='' key='' resolve=''
while [ "$#" -gt 0 ]; do
    case "$1" in
        --dump-header) headers="$2"; shift ;;
        --resolve) resolve="$2"; shift ;;
        --header)
            case "$2" in 'Sec-WebSocket-Key: '*) key="${2#*: }" ;; esac
            shift ;;
    esac
    shift
done
printf '%s %s\n' "$BASHPID" "$resolve" >> "$CFY_TEST_DIR/transports"
# Record the actual ownership chain before replacing the blocked transport.
# The deadline must reap the curl, probe and screening workers, not just return.
ancestor=$BASHPID
while [ "$ancestor" -gt 1 ] && [ "$ancestor" != "$CFY_TEST_ROOT_PID" ]; do
    printf '%s\n' "$ancestor" >> "$CFY_TEST_DIR/owned-$BASHPID"
    parent=''
    while read -r field value _; do
        if [ "$field" = PPid: ]; then parent=$value; break; fi
    done < "/proc/$ancestor/status"
    [ -n "$parent" ] || exit 1
    ancestor=$parent
done
if [[ "$resolve" == *:192.0.2.1 ]]; then
    accept=$(printf '%s' "${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11" |
        openssl dgst -sha1 -binary | openssl base64 -A)
    printf 'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n' "$accept" > "$headers"
    exit 0
fi
exec sleep 30
SH
chmod +x "$d/bin/curl"
cat > "$d/run.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
source "$1/definitions"
export CFY_TEST_DIR="$1" CFY_TEST_ROOT_PID=$BASHPID PATH="$1/bin:$PATH"
CFY_HEALTH_PROBE=1 CFY_HEALTH_CONCURRENCY=2 CFY_HEALTH_PROBE_ATTEMPTS=2
CFY_HEALTH_MIN_SUCCESS=1 CFY_HEALTH_MAX_TIME=15 CFY_HEALTH_CONNECT_TIMEOUT=15
CFY_HEALTH_TOTAL_TIME=5
ip_list=(192.0.2.1 192.0.2.2 192.0.2.3 192.0.2.4); isp_list=(A B C D)
template='vless://00000000-0000-4000-8000-000000000001@edge.example:443?security=tls&type=ws&host=tunnel.example&sni=tunnel.example&path=%2Fws'
screen_edge_candidates vless "$template"
printf '%s\n%s\n' "${ip_list[*]}" "${isp_list[*]}" > "$1/result"
SH
sleep 30 & unrelated_pid=$!
start=$(date +%s%N)
bash "$d/run.sh" "$d" > "$d/output" 2> "$d/progress" & runner_pid=$!
wait "$runner_pid"
runner_pid=''
end=$(date +%s%N)
elapsed_ms=$(( (end-start)/1000000 ))
[[ "$elapsed_ms" -ge 3500 && "$elapsed_ms" -lt 8500 ]]
[[ "$(cat "$d/result")" == $'192.0.2.1\nA' ]]
[[ "$(wc -l < "$d/transports")" == 3 ]]
! grep -q ':192.0.2.4$' "$d/transports"
grep -q '已达到 5 秒总预算' "$d/progress"
for file in "$d"/owned-*; do
    while read -r pid; do
        if kill -0 "$pid" 2>/dev/null; then
            printf 'deadline left an owned process alive: %s\n' "$pid" >&2
            exit 1
        fi
    done < "$file"
done
kill -0 "$unrelated_pid"

# Invalid budgets use the bounded default; checking a fast candidate does not
# need to wait for that budget to elapse.
source "$d/definitions"
export CFY_TEST_DIR="$d" CFY_TEST_ROOT_PID=$BASHPID PATH="$d/bin:$PATH"
CFY_HEALTH_PROBE=1 CFY_HEALTH_CONCURRENCY=1 CFY_HEALTH_TOTAL_TIME=invalid
ip_list=(192.0.2.1); isp_list=(A)
screen_edge_candidates vless 'vless://id@edge.example:443?security=tls&type=ws&host=tunnel.example&sni=tunnel.example&path=%2Fws' 2> "$d/fallback"
grep -q '总预算 45 秒' "$d/fallback"
printf 'Screening deadline: %sms; only confirmed success returned, queued work skipped and all owned workers reaped.\n' "$elapsed_ms"
