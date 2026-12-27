#!/bin/bash

INSTALL_PATH="/usr/local/bin/cfy"
REMOTE_URL="https://raw.githubusercontent.com/Pretic/Pre-cfy/main/cfy.sh"
umask 077

clear_inherited_transaction_lock_state() {
    unset \
        SUBSCRIPTION_LOCK_HELD \
        STABLE_TX_MUTATION_DEPTH STABLE_TX_MUTATION_FD \
        STABLE_TX_SUBSCRIPTION_DEPTH STABLE_TX_SUBSCRIPTION_FD \
        STABLE_TX_FIREWALL_DEPTH STABLE_TX_FIREWALL_FD \
        LEGACY_TX_MUTATION_DEPTH LEGACY_TX_MUTATION_FD LEGACY_TX_MUTATION_PATH \
        LEGACY_TX_SUBSCRIPTION_DEPTH LEGACY_TX_SUBSCRIPTION_FD LEGACY_TX_SUBSCRIPTION_PATH \
        LEGACY_TX_FIREWALL_DEPTH LEGACY_TX_FIREWALL_FD LEGACY_TX_FIREWALL_PATH
}

clear_inherited_transaction_lock_state || exit 2
URL_FILE="${URL_FILE:-/etc/sing-box/url.txt}"
RESULT_FILE="${RESULT_FILE:-/etc/sing-box/cfy-url.txt}"
SUB_FILE="${SUB_FILE:-/etc/sing-box/cfy-sub.txt}"
COMBINED_URL_FILE="${COMBINED_URL_FILE:-/etc/sing-box/all-url.txt}"
COMBINED_SUB_FILE="${COMBINED_SUB_FILE:-/etc/sing-box/all-sub.txt}"
SERVED_SUB_FILE="${SERVED_SUB_FILE:-/etc/sing-box/sub.txt}"
SUBSCRIPTION_LOCK_FILE="${SUBSCRIPTION_LOCK_FILE:-/etc/sing-box/.subscription.lock}"
CFY_SOURCE_GENERATION_FILE="${CFY_SOURCE_GENERATION_FILE:-/etc/sing-box/cfy-source.generation}"
RESULT_DIR="${RESULT_DIR:-/etc/sing-box/cfy-results}"
CFY_CURL_CONNECT_TIMEOUT="${CFY_CURL_CONNECT_TIMEOUT:-3}"
CFY_CURL_MAX_TIME="${CFY_CURL_MAX_TIME:-6}"
CFY_SOURCE_MAX_TIME="${CFY_SOURCE_MAX_TIME:-16}"
CFY_OPTIMIZED_IP_API_URL="${CFY_OPTIMIZED_IP_API_URL:-https://www.wetest.vip/api/cf2dns/get_cloudflare_ip}"
CFY_OPTIMIZED_IP_API_KEY="${CFY_OPTIMIZED_IP_API_KEY:-}"
CFY_IP_VERSION_SCOPE="${CFY_IP_VERSION_SCOPE:-}"
CFY_PER_ISP_LIMIT="${CFY_PER_ISP_LIMIT:-}"
CFY_HEALTH_PROBE="${CFY_HEALTH_PROBE:-1}"
CFY_HEALTH_PROBE_ATTEMPTS="${CFY_HEALTH_PROBE_ATTEMPTS:-2}"
CFY_HEALTH_MIN_SUCCESS="${CFY_HEALTH_MIN_SUCCESS:-1}"
CFY_HEALTH_CONCURRENCY="${CFY_HEALTH_CONCURRENCY:-}"
CFY_HEALTH_CONNECT_TIMEOUT="${CFY_HEALTH_CONNECT_TIMEOUT:-3}"
CFY_HEALTH_MAX_TIME="${CFY_HEALTH_MAX_TIME:-5}"
CFY_HEALTH_TOTAL_TIME="${CFY_HEALTH_TOTAL_TIME:-45}"

repair_served_subscription_file() {
    [ ! -L "$SERVED_SUB_FILE" ] || return 1
    [ -e "$SERVED_SUB_FILE" ] || return 0
    [ -f "$SERVED_SUB_FILE" ] || return 1
    chmod 644 "$SERVED_SUB_FILE"
}

check_update_dependencies() {
    local cmd

    for cmd in flock sha256sum stat; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            case "$cmd" in
                flock)
                    echo "错误: 安装或更新前需要命令 'flock'。Debian/Ubuntu 与 Alpine 均请安装 util-linux。" >&2
                    ;;
                sha256sum|stat)
                    echo "错误: 安装或更新前需要命令 '$cmd'，请安装 coreutils。" >&2
                    ;;
            esac
            return 1
        fi
    done
    if [ -n "${SING_BOX_TRANSACTION_GROUP:-}" ] && \
       [[ ! "${SING_BOX_TRANSACTION_GROUP}" =~ ^[0-9]+$ ]] && \
       ! command -v getent >/dev/null 2>&1; then
        echo "错误: 使用命名的 SING_BOX_TRANSACTION_GROUP 时需要命令 'getent'。" >&2
        return 1
    fi
}

is_stdin_script() {
    case "$(basename "$0")" in
        bash|sh|-bash)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

is_process_substitution_script() {
    [[ "$0" == /dev/fd/* || "$0" == /proc/*/fd/* ]]
}

drain_bootstrap_input() {
    # Bash executes this installer before the download has necessarily finished.
    # Consume the remaining stream before exit/exec closes curl's output pipe.
    if is_process_substitution_script; then
        cat -- "$0" >/dev/null
    elif is_stdin_script && [ ! -t 0 ]; then
        cat >/dev/null
    fi
}

install_validated_script() {
    (
        local source_file="$1" target_dir lock_file lock_fd stage='' backup=''
        target_dir=$(dirname -- "$INSTALL_PATH") || exit 1
        [ -s "$source_file" ] && bash -n "$source_file" || exit 1
        [ -d "$target_dir" ] && [ ! -L "$target_dir" ] || exit 1
        [[ "$INSTALL_PATH" == /* ]] && [ ! -L "$INSTALL_PATH" ] &&
            { [ ! -e "$INSTALL_PATH" ] || [ -f "$INSTALL_PATH" ]; } || exit 1
        lock_file="$target_dir/.cfy-update.lock"
        [ ! -L "$lock_file" ] && { [ ! -e "$lock_file" ] || { [ -f "$lock_file" ] && [ -O "$lock_file" ]; }; } || exit 1
        exec {lock_fd}>>"$lock_file" || exit 1
        chmod 600 "$lock_file" && flock -w 15 "$lock_fd" || exit 1
        trap 'rm -f -- "$stage" "$backup"' EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM HUP
        stage=$(mktemp "$target_dir/.cfy-bootstrap.XXXXXX") || exit 1
        install -m 755 -- "$source_file" "$stage" && bash -n "$stage" || exit 1
        # Recheck after staging; never follow a replaced installed-file link.
        [ ! -L "$INSTALL_PATH" ] && { [ ! -e "$INSTALL_PATH" ] || [ -f "$INSTALL_PATH" ]; } || exit 1
        if [ -f "$INSTALL_PATH" ]; then
            backup=$(mktemp "$target_dir/.cfy-backup.XXXXXX") || exit 1
            cp -p -- "$INSTALL_PATH" "$backup" && mv -Tf -- "$backup" "$target_dir/.cfy-previous" || exit 1
        fi
        mv -Tf -- "$stage" "$INSTALL_PATH"
    )
}

install_from_remote() {
    if ! command -v curl >/dev/null 2>&1; then
        echo "错误: 未找到 curl，无法从远端安装 cfy。"
        return 1
    fi

    local tmp_file
    tmp_file="$(mktemp)"
    echo "正在从 GitHub 下载最新 cfy 脚本..."

    if ! curl -q -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 60 "$REMOTE_URL" -o "$tmp_file"; then
        rm -f "$tmp_file"
        echo "下载失败: 无法访问 $REMOTE_URL"
        return 1
    fi

    if ! bash -n "$tmp_file" || ! grep -q 'REMOTE_URL="https://raw.githubusercontent.com/Pretic/Pre-cfy/main/cfy.sh"' "$tmp_file"; then
        rm -f "$tmp_file"
        echo "下载内容校验失败，未覆盖本地 cfy。"
        return 1
    fi

    if ! install_validated_script "$tmp_file"; then
        rm -f "$tmp_file"
        echo "❌ 写入脚本失败，请重试。"
        return 1
    fi

    rm -f "$tmp_file"
}

finish_install() {
    if ! chmod +x "$INSTALL_PATH"; then
        echo "❌ 安装后赋权失败，请检查权限。"
        exit 1
    fi

    if ! repair_served_subscription_file; then
        echo "警告: 无法修复 $SERVED_SUB_FILE 的读取权限，请检查它是否为普通文件及其权限。"
    fi

    echo "✅ 安装成功! 您现在可以随时随地运行 'cfy' 命令。"
    case "${1:-}" in
        --update|--upgrade)
            echo "cfy updated at $INSTALL_PATH."
            exit 0
            ;;
    esac

    echo "---"
    echo "首次运行..."
    exec "$INSTALL_PATH" "$@"
}

if [ "$0" != "$INSTALL_PATH" ]; then
    echo "正在安装 [cfy 节点优选生成器]..."

    if [ "$(id -u)" -ne 0 ]; then
        echo "错误: 安装需要管理员权限。请使用 'curl ... | sudo bash' 或 'sudo bash <(curl ...)' 命令来运行。"
        exit 1
    fi

    check_update_dependencies || exit 1

    echo "正在将脚本写入到 $INSTALL_PATH..."

    if is_stdin_script || is_process_substitution_script; then
        drain_bootstrap_input || exit 1
        install_from_remote || exit 1
    else
        if ! install_validated_script "$0"; then
            echo "❌ 复制脚本失败，请重试。"
            exit 1
        fi
    fi

    finish_install "$@"
fi
# --- 主程序从这里开始 ---

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'
declare -a generated_urls

atomic_write_file() {
    local target_file="$1"
    local mode="${2:-644}"
    local target_dir target_name tmp_file

    target_dir=$(dirname "$target_file")
    target_name=$(basename "$target_file")
    mkdir -p "$target_dir" || return 1
    tmp_file=$(mktemp "${target_dir}/.tmp.${target_name}.XXXXXX") || return 1

    if ! cat > "$tmp_file"; then
        rm -f "$tmp_file"
        return 1
    fi
    chmod "$mode" "$tmp_file" 2>/dev/null || true
    mv -f "$tmp_file" "$target_file"
}

write_text_file() {
    local target_file="$1"
    shift

    if [ "$#" -eq 0 ]; then
        printf '' | atomic_write_file "$target_file" 600
    else
        printf '%s\n' "$@" | atomic_write_file "$target_file" 600
    fi
}

show_help() {
    echo "用法: cfy [参数]"
    echo "  无参数        读取本机节点；没有节点时可手动导入"
    echo "  -m, --manual  手动导入其他来源的节点，结果独立保存"
    echo "  -f, --file 文件  从节点文件导入，支持逐行链接或 Base64 订阅"
    echo "  -c, --check   查看最近一次生成的优选节点"
    echo "      --update  更新 cfy 脚本后退出"
    echo "  -h, --help    显示帮助"
    echo "  本地入口文件: CFY_EDGE_FILE=/路径/ips.txt cfy（跳过云数据源）"
    echo "  跳过本机检查: CFY_HEALTH_PROBE=0 cfy"
    echo "VLESS/VMess WS+TLS 支持 Cloudflare CDN、Tunnel、Workers；默认检查 TLS/WS，云优选默认 IPv4。"
}

show_update_done() {
    echo -e "${GREEN}cfy 已更新到 $INSTALL_PATH。${NC}"
    echo -e "${GREEN}更新命令不会修改 sing-box 已有节点或最近一次优选结果。${NC}"
}

update_self() {
    # The subshell owns the update lock and always removes staging files.
    (
        if [ "$(id -u)" -ne 0 ]; then
            echo -e "${RED}错误: 更新需要 root 权限。${NC}" >&2
            exit 1
        fi
        check_update_dependencies || exit 1
        command -v curl >/dev/null 2>&1 || {
            echo -e "${RED}错误: 未找到 curl。${NC}" >&2; exit 1;
        }
        [[ "$REMOTE_URL" == https://* && "$REMOTE_URL" != *$'\n'* ]] || {
            echo -e "${RED}更新地址必须使用 HTTPS。${NC}" >&2; exit 1;
        }
        local target_dir lock_file lock_fd tmp_file='' stage_file='' backup_stage=''
        local expected_sha="${CFY_UPDATE_SHA256:-}" actual_sha
        target_dir=$(dirname -- "$INSTALL_PATH") || exit 1
        [ -d "$target_dir" ] && [ ! -L "$target_dir" ] && [ -w "$target_dir" ] || exit 1
        [[ "$INSTALL_PATH" == /* ]] && [ ! -L "$INSTALL_PATH" ] && \
            { [ ! -e "$INSTALL_PATH" ] || [ -f "$INSTALL_PATH" ]; } || {
                echo -e "${RED}更新目标不是安全的普通文件，未覆盖。${NC}" >&2; exit 1;
            }
        if [ -n "$expected_sha" ] && [[ ! "$expected_sha" =~ ^[0-9A-Fa-f]{64}$ ]]; then
            echo -e "${RED}CFY_UPDATE_SHA256 必须为 64 位十六进制校验值。${NC}" >&2; exit 1
        fi
        lock_file="${target_dir}/.cfy-update.lock"
        [ ! -L "$lock_file" ] && { [ ! -e "$lock_file" ] || { [ -f "$lock_file" ] && [ -O "$lock_file" ]; }; } || exit 1
        exec {lock_fd}>>"$lock_file" || exit 1
        chmod 600 "$lock_file" || exit 1
        flock -w 15 "$lock_fd" || {
            echo -e "${YELLOW}另一个 cfy 更新正在进行，未修改本地文件。${NC}" >&2; exit 1;
        }
        trap 'rm -f -- "$tmp_file" "$stage_file" "$backup_stage"' EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM HUP
        tmp_file=$(mktemp "${target_dir}/.cfy-download.XXXXXX") || exit 1
        echo -e "${YELLOW}正在从 GitHub 下载 cfy 脚本...${NC}"
        if ! curl -fsSL --proto '=https' --proto-redir '=https' \
            --connect-timeout 10 --max-time 45 --retry 2 --retry-max-time 60 \
            "$REMOTE_URL" -o "$tmp_file"; then
            echo -e "${RED}下载失败，原 cfy 保持不变。${NC}" >&2; exit 1
        fi
        if [ ! -s "$tmp_file" ] || ! bash -n "$tmp_file" 2>/dev/null || \
            ! grep -q 'INSTALL_PATH="/usr/local/bin/cfy"' "$tmp_file"; then
            echo -e "${RED}下载内容或 Bash 语法校验失败，未覆盖本地 cfy。${NC}" >&2; exit 1
        fi
        if [ -n "$expected_sha" ]; then
            actual_sha=$(sha256sum -- "$tmp_file") || exit 1
            actual_sha=${actual_sha%%[[:space:]]*}
            [ "${actual_sha,,}" = "${expected_sha,,}" ] || {
                echo -e "${RED}SHA256 不匹配，未覆盖本地 cfy。${NC}" >&2; exit 1;
            }
        fi
        stage_file=$(mktemp "${target_dir}/.cfy-install.XXXXXX") || exit 1
        install -m 755 "$tmp_file" "$stage_file" && bash -n "$stage_file" || exit 1
        # Recheck after download. Never follow a replacement symlink/directory.
        [ ! -L "$INSTALL_PATH" ] && { [ ! -e "$INSTALL_PATH" ] || [ -f "$INSTALL_PATH" ]; } || exit 1
        if [ -f "$INSTALL_PATH" ]; then
            backup_stage=$(mktemp "${target_dir}/.cfy-backup.XXXXXX") || exit 1
            cp -p -- "$INSTALL_PATH" "$backup_stage" && \
                mv -Tf -- "$backup_stage" "${target_dir}/.cfy-previous" || exit 1
        fi
        mv -Tf -- "$stage_file" "$INSTALL_PATH" || {
            echo -e "${RED}原子替换失败，原 cfy 保持不变。${NC}" >&2; exit 1;
        }
        if ! repair_served_subscription_file; then
            echo -e "${YELLOW}cfy 已更新，但订阅读取权限修复失败。${NC}" >&2
        fi
        show_update_done
    )
}

show_saved_results() {
    with_subscription_lock show_saved_results_locked
}

show_saved_results_locked() {
    local current_generation saved_generation

    [ "${SUBSCRIPTION_LOCK_HELD:-0}" = 1 ] || return 1
    if [ ! -s "$RESULT_FILE" ]; then
        echo -e "${YELLOW}尚未找到已保存的优选节点，请先运行 cfy 生成一次。${NC}"
        if show_source_templates; then
            echo -e "${YELLOW}以上是已有 WS+TLS 模板节点，运行 cfy 后会生成优选节点并保存。${NC}"
            return 0
        fi
        return 1
    fi

    if ! { [ -f "$RESULT_FILE" ] && [ ! -L "$RESULT_FILE" ] &&
        current_generation=$(get_subscription_source_generation) &&
        saved_generation=$(read_cfy_source_generation_file) &&
        [ "$current_generation" = "$saved_generation" ]; }; then
        echo -e "${YELLOW}优选结果已过期或无法核对：基础节点可能已变化，请重新运行 cfy。旧结果不会加入当前订阅。${NC}"
        return 1
    fi

    echo -e "${GREEN}=== 当前优选节点 ===${NC}"
    cat "$RESULT_FILE"
    echo ""
    [ -s "$SUB_FILE" ] && echo -e "${GREEN}Base64订阅文件: ${SUB_FILE}${NC}"
    [ -s "$COMBINED_SUB_FILE" ] && echo -e "${GREEN}综合订阅文件: ${COMBINED_SUB_FILE} -> ${SERVED_SUB_FILE}${NC}"
    [ -d "$RESULT_DIR" ] && echo -e "${GREEN}历史结果目录: ${RESULT_DIR}${NC}"
    return 0
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# Shared, versioned control-plane transaction namespace. Lock files are
# permanent inode anchors: callers may flock them, but must never truncate,
# rename, or unlink them. SING_BOX_TRANSACTION_ROOT exists for tests/chroots;
# production shares the root-owned default with Sing-box.
transaction_root_path() {
    local root="${SING_BOX_TRANSACTION_ROOT:-/var/lib/sing-box-transactions}"

    [ -n "$root" ] && [ "$root" != / ] && [[ "$root" = /* ]] || return 1
    [[ "$root" != *$'\n'* && "$root" != *$'\r'* ]] || return 1
    case "$root" in
        *//*|*/./*|*/../*|*/.|*/..) return 1 ;;
    esac
    root="${root%/}"
    [ -n "$root" ] && [ "$root" != / ] || return 1
    printf '%s\n' "$root"
}

transaction_expected_dir_mode() {
    if [ -n "${SING_BOX_TRANSACTION_GROUP:-}" ]; then
        printf '750\n'
    else
        printf '700\n'
    fi
}

transaction_expected_file_mode() {
    if [ -n "${SING_BOX_TRANSACTION_GROUP:-}" ]; then
        printf '640\n'
    else
        printf '600\n'
    fi
}

transaction_expected_gid() {
    local requested_group="${SING_BOX_TRANSACTION_GROUP:-}" group_entry gid

    if [ -z "$requested_group" ]; then
        id -g
        return
    fi
    [[ "$requested_group" != *$'\n'* && "$requested_group" != *$'\r'* ]] || return 1
    if command -v getent >/dev/null 2>&1; then
        group_entry=$(getent group "$requested_group" 2>/dev/null) || return 1
        gid=$(printf '%s\n' "$group_entry" | awk -F: 'NR == 1 { print $3 }') || return 1
    elif [[ "$requested_group" =~ ^[0-9]+$ ]]; then
        gid="$requested_group"
        if [ "$gid" != "$(id -g)" ] && \
           ! awk -F: -v wanted="$gid" '$3 == wanted { found=1 } END { exit !found }' /etc/group 2>/dev/null; then
            return 1
        fi
    else
        gid=$(awk -F: -v wanted="$requested_group" \
            '$1 == wanted { print $3; found=1; exit } END { exit !found }' \
            /etc/group 2>/dev/null) || return 1
    fi
    [[ "$gid" =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "$gid"
}

validate_transaction_path_components() {
    local path="${1:-}" component current=''
    local -a components=()

    [ -n "$path" ] && [ "$path" != / ] && [[ "$path" = /* ]] || return 1
    [[ "$path" != *$'\n'* && "$path" != *$'\r'* ]] || return 1
    case "$path" in
        *//*|*/./*|*/../*|*/.|*/..) return 1 ;;
    esac
    IFS='/' read -r -a components <<< "${path#/}"
    for component in "${components[@]}"; do
        [ -n "$component" ] || return 1
        current="${current}/${component}"
        if [ -e "$current" ] || [ -L "$current" ]; then
            [ -d "$current" ] && [ ! -L "$current" ] || return 1
        else
            break
        fi
    done
}

validate_transaction_directory() {
    local path="${1:-}" expected_mode="${2:-}" expected_gid="${3:-}"
    local actual_uid actual_gid actual_mode

    [ -d "$path" ] && [ ! -L "$path" ] || return 1
    actual_uid=$(stat -c '%u' -- "$path" 2>/dev/null) || return 1
    actual_gid=$(stat -c '%g' -- "$path" 2>/dev/null) || return 1
    actual_mode=$(stat -c '%a' -- "$path" 2>/dev/null) || return 1
    [ "$actual_uid" = "$(id -u)" ] && [ "$actual_gid" = "$expected_gid" ] && \
        [ "$actual_mode" = "$expected_mode" ]
}

ensure_transaction_directory() {
    local path="${1:-}" expected_mode="${2:-}" expected_gid="${3:-}"
    local actual_uid

    [ -n "$path" ] && [[ "$expected_mode" =~ ^7[05]0$ ]] && \
        [[ "$expected_gid" =~ ^[0-9]+$ ]] || return 1
    if [ -e "$path" ] || [ -L "$path" ]; then
        [ -d "$path" ] && [ ! -L "$path" ] || return 2
    elif ! (umask 077 && mkdir -- "$path"); then
        [ -d "$path" ] && [ ! -L "$path" ] || return 1
    fi
    actual_uid=$(stat -c '%u' -- "$path" 2>/dev/null) || return 2
    [ "$actual_uid" = "$(id -u)" ] || return 2
    chgrp "$expected_gid" -- "$path" 2>/dev/null || return 1
    chmod "$expected_mode" -- "$path" || return 1
    validate_transaction_directory "$path" "$expected_mode" "$expected_gid" || return 2
}

validate_transaction_regular_file() {
    local path="${1:-}" expected_mode="${2:-}" expected_gid="${3:-}"
    local actual_uid actual_gid actual_mode link_count

    [ -f "$path" ] && [ ! -L "$path" ] || return 1
    actual_uid=$(stat -c '%u' -- "$path" 2>/dev/null) || return 1
    actual_gid=$(stat -c '%g' -- "$path" 2>/dev/null) || return 1
    actual_mode=$(stat -c '%a' -- "$path" 2>/dev/null) || return 1
    link_count=$(stat -c '%h' -- "$path" 2>/dev/null) || return 1
    [ "$actual_uid" = "$(id -u)" ] && [ "$actual_gid" = "$expected_gid" ] && \
        [ "$actual_mode" = "$expected_mode" ] && [ "$link_count" = 1 ]
}

ensure_transaction_regular_file() {
    local path="${1:-}" expected_mode="${2:-}" expected_gid="${3:-}"
    local file_dir file_name tmp_file actual_uid link_count

    [ -n "$path" ] && [[ "$expected_mode" =~ ^6[04]0$ ]] && \
        [[ "$expected_gid" =~ ^[0-9]+$ ]] || return 1
    file_dir=$(dirname "$path") || return 1
    file_name=$(basename "$path") || return 1
    [ -d "$file_dir" ] && [ ! -L "$file_dir" ] || return 2
    if [ ! -e "$path" ] && [ ! -L "$path" ]; then
        tmp_file=$(mktemp "${file_dir}/.transaction-${file_name}.XXXXXX") || return 1
        if ! chgrp "$expected_gid" -- "$tmp_file" 2>/dev/null || \
           ! chmod "$expected_mode" -- "$tmp_file" || \
           ! ln -- "$tmp_file" "$path" 2>/dev/null; then
            rm -f -- "$tmp_file"
            [ -e "$path" ] || [ -L "$path" ] || return 1
        else
            rm -f -- "$tmp_file" || return 1
        fi
    fi
    [ -f "$path" ] && [ ! -L "$path" ] || return 2
    actual_uid=$(stat -c '%u' -- "$path" 2>/dev/null) || return 2
    link_count=$(stat -c '%h' -- "$path" 2>/dev/null) || return 2
    [ "$actual_uid" = "$(id -u)" ] && [ "$link_count" = 1 ] || return 2
    chgrp "$expected_gid" -- "$path" 2>/dev/null || return 1
    chmod "$expected_mode" -- "$path" || return 1
    validate_transaction_regular_file "$path" "$expected_mode" "$expected_gid" || return 2
}

write_transaction_schema_file() {
    local schema_file="${1:-}" expected_mode="${2:-}" expected_gid="${3:-}"
    local schema_dir schema_name tmp_file schema_value schema_size

    [ -n "$schema_file" ] || return 1
    schema_dir=$(dirname "$schema_file") || return 1
    schema_name=$(basename "$schema_file") || return 1
    if [ ! -e "$schema_file" ] && [ ! -L "$schema_file" ]; then
        tmp_file=$(mktemp "${schema_dir}/.transaction-${schema_name}.XXXXXX") || return 1
        if ! printf '1\n' > "$tmp_file" || \
           ! chgrp "$expected_gid" -- "$tmp_file" 2>/dev/null || \
           ! chmod "$expected_mode" -- "$tmp_file" || \
           ! ln -- "$tmp_file" "$schema_file" 2>/dev/null; then
            rm -f -- "$tmp_file"
            [ -e "$schema_file" ] || [ -L "$schema_file" ] || return 1
        else
            rm -f -- "$tmp_file" || return 1
        fi
    fi
    ensure_transaction_regular_file "$schema_file" "$expected_mode" "$expected_gid" || return $?
    schema_size=$(LC_ALL=C wc -c < "$schema_file" 2>/dev/null | tr -d '[:space:]') || return 2
    IFS= read -r schema_value < "$schema_file" || return 2
    [ "$schema_size" = 2 ] && [ "$schema_value" = 1 ] || return 2
}

ensure_stable_transaction_root() {
    local root dir_mode file_mode expected_gid lock_kind lock_path

    root=$(transaction_root_path) || return 2
    validate_transaction_path_components "$root" || return 2
    dir_mode=$(transaction_expected_dir_mode) || return 2
    file_mode=$(transaction_expected_file_mode) || return 2
    expected_gid=$(transaction_expected_gid) || return 2

    ensure_transaction_directory "$root" "$dir_mode" "$expected_gid" || return $?
    ensure_transaction_directory "$root/pending" "$dir_mode" "$expected_gid" || return $?
    ensure_transaction_directory "$root/recoveries" "$dir_mode" "$expected_gid" || return $?
    write_transaction_schema_file "$root/schema-version" "$file_mode" "$expected_gid" || return $?
    for lock_kind in mutation subscription firewall; do
        lock_path="$root/${lock_kind}.lock"
        ensure_transaction_regular_file "$lock_path" "$file_mode" "$expected_gid" || return $?
        [ ! -s "$lock_path" ] || return 2
    done
}

stable_transaction_lock_path() {
    local kind="${1:-}" root

    case "$kind" in mutation|subscription|firewall) ;; *) return 1 ;; esac
    root=$(transaction_root_path) || return 1
    printf '%s/%s.lock\n' "$root" "$kind"
}

stable_transaction_lock_rank() {
    case "${1:-}" in
        mutation) printf '1\n' ;;
        subscription) printf '2\n' ;;
        firewall) printf '3\n' ;;
        *) return 1 ;;
    esac
}

stable_transaction_lock_is_held() {
    case "${1:-}" in
        mutation) [ "${STABLE_TX_MUTATION_DEPTH:-0}" -gt 0 ] 2>/dev/null ;;
        subscription) [ "${STABLE_TX_SUBSCRIPTION_DEPTH:-0}" -gt 0 ] 2>/dev/null ;;
        firewall) [ "${STABLE_TX_FIREWALL_DEPTH:-0}" -gt 0 ] 2>/dev/null ;;
        *) return 1 ;;
    esac
}

stable_transaction_highest_rank() {
    if stable_transaction_lock_is_held firewall; then
        printf '3\n'
    elif stable_transaction_lock_is_held subscription; then
        printf '2\n'
    elif stable_transaction_lock_is_held mutation; then
        printf '1\n'
    else
        printf '0\n'
    fi
}

stable_transaction_lock_hook() {
    :
}

legacy_transaction_lock_hook() {
    :
}

reset_stable_transaction_lock_state() {
    local depth fd saved_path

    [ "$(stable_transaction_highest_rank)" -eq 0 ] || return 2
    for depth in \
        "${STABLE_TX_MUTATION_DEPTH:-0}" \
        "${STABLE_TX_SUBSCRIPTION_DEPTH:-0}" \
        "${STABLE_TX_FIREWALL_DEPTH:-0}" \
        "${LEGACY_TX_MUTATION_DEPTH:-0}" \
        "${LEGACY_TX_SUBSCRIPTION_DEPTH:-0}" \
        "${LEGACY_TX_FIREWALL_DEPTH:-0}"; do
        [ "$depth" = 0 ] || return 2
    done
    for fd in \
        "${STABLE_TX_MUTATION_FD:-}" \
        "${STABLE_TX_SUBSCRIPTION_FD:-}" \
        "${STABLE_TX_FIREWALL_FD:-}" \
        "${LEGACY_TX_MUTATION_FD:-}" \
        "${LEGACY_TX_SUBSCRIPTION_FD:-}" \
        "${LEGACY_TX_FIREWALL_FD:-}"; do
        [ -z "$fd" ] || return 2
    done
    for saved_path in \
        "${LEGACY_TX_MUTATION_PATH:-}" \
        "${LEGACY_TX_SUBSCRIPTION_PATH:-}" \
        "${LEGACY_TX_FIREWALL_PATH:-}"; do
        [ -z "$saved_path" ] || return 2
    done
    STABLE_TX_MUTATION_DEPTH=0
    STABLE_TX_MUTATION_FD=''
    STABLE_TX_SUBSCRIPTION_DEPTH=0
    STABLE_TX_SUBSCRIPTION_FD=''
    STABLE_TX_FIREWALL_DEPTH=0
    STABLE_TX_FIREWALL_FD=''
    LEGACY_TX_MUTATION_DEPTH=0
    LEGACY_TX_MUTATION_FD=''
    LEGACY_TX_MUTATION_PATH=''
    LEGACY_TX_SUBSCRIPTION_DEPTH=0
    LEGACY_TX_SUBSCRIPTION_FD=''
    LEGACY_TX_SUBSCRIPTION_PATH=''
    LEGACY_TX_FIREWALL_DEPTH=0
    LEGACY_TX_FIREWALL_FD=''
    LEGACY_TX_FIREWALL_PATH=''
}

acquire_stable_transaction_lock() {
    local kind="${1:-}" timeout_seconds="${2:-${STABLE_TRANSACTION_LOCK_TIMEOUT_SECONDS:-30}}"
    local rank highest_rank depth_var fd_var depth lock_path lock_fd
    local path_identity fd_identity file_mode expected_gid

    [[ "$timeout_seconds" =~ ^[0-9]+$ ]] || return 1
    rank=$(stable_transaction_lock_rank "$kind") || return 1
    case "$kind" in
        mutation) depth_var=STABLE_TX_MUTATION_DEPTH; fd_var=STABLE_TX_MUTATION_FD ;;
        subscription) depth_var=STABLE_TX_SUBSCRIPTION_DEPTH; fd_var=STABLE_TX_SUBSCRIPTION_FD ;;
        firewall) depth_var=STABLE_TX_FIREWALL_DEPTH; fd_var=STABLE_TX_FIREWALL_FD ;;
        *) return 1 ;;
    esac
    depth="${!depth_var:-0}"
    [[ "$depth" =~ ^[0-9]+$ ]] || return 2
    highest_rank=$(stable_transaction_highest_rank) || return 2
    [ "$highest_rank" -le "$rank" ] || return 2
    if [ "$depth" -gt 0 ]; then
        printf -v "$depth_var" '%s' "$((depth + 1))"
        return 0
    fi

    command_exists flock || return 1
    ensure_stable_transaction_root || return $?
    lock_path=$(stable_transaction_lock_path "$kind") || return 2
    file_mode=$(transaction_expected_file_mode) || return 2
    expected_gid=$(transaction_expected_gid) || return 2
    path_identity=$(stat -c '%d:%i' -- "$lock_path" 2>/dev/null) || return 2
    exec {lock_fd}>>"$lock_path" || return 1
    fd_identity=$(stat -Lc '%d:%i' -- "/proc/${BASHPID}/fd/${lock_fd}" 2>/dev/null) || {
        exec {lock_fd}>&-
        return 2
    }
    if [ "$fd_identity" != "$path_identity" ]; then
        exec {lock_fd}>&-
        return 2
    fi
    if ! flock -x -w "$timeout_seconds" "$lock_fd"; then
        exec {lock_fd}>&-
        return 1
    fi
    if ! validate_transaction_regular_file "$lock_path" "$file_mode" "$expected_gid" || \
       [ "$(stat -c '%d:%i' -- "$lock_path" 2>/dev/null)" != "$path_identity" ]; then
        exec {lock_fd}>&-
        return 2
    fi
    printf -v "$fd_var" '%s' "$lock_fd"
    printf -v "$depth_var" '1'
    if ! stable_transaction_lock_hook acquired "$kind" "$lock_path"; then
        release_stable_transaction_lock "$kind" >/dev/null 2>&1 || true
        return 2
    fi
}

release_stable_transaction_lock() {
    local kind="${1:-}" rank highest_rank depth_var fd_var depth lock_fd

    rank=$(stable_transaction_lock_rank "$kind") || return 1
    case "$kind" in
        mutation) depth_var=STABLE_TX_MUTATION_DEPTH; fd_var=STABLE_TX_MUTATION_FD ;;
        subscription) depth_var=STABLE_TX_SUBSCRIPTION_DEPTH; fd_var=STABLE_TX_SUBSCRIPTION_FD ;;
        firewall) depth_var=STABLE_TX_FIREWALL_DEPTH; fd_var=STABLE_TX_FIREWALL_FD ;;
        *) return 1 ;;
    esac
    depth="${!depth_var:-0}"
    [[ "$depth" =~ ^[1-9][0-9]*$ ]] || return 2
    highest_rank=$(stable_transaction_highest_rank) || return 2
    [ "$highest_rank" -le "$rank" ] || return 2
    if [ "$depth" -gt 1 ]; then
        printf -v "$depth_var" '%s' "$((depth - 1))"
        return 0
    fi
    lock_fd="${!fd_var:-}"
    [[ "$lock_fd" =~ ^[0-9]+$ ]] || return 2
    flock -u "$lock_fd" >/dev/null 2>&1 || true
    exec {lock_fd}>&-
    printf -v "$fd_var" ''
    printf -v "$depth_var" '0'
    stable_transaction_lock_hook released "$kind" '' || return 2
}

with_stable_transaction_lock() {
    local kind="${1:-}" callback="${2:-}" callback_status=0 release_status=0
    shift 2 || return 1

    declare -F "$callback" >/dev/null 2>&1 || return 1
    acquire_stable_transaction_lock "$kind" || return $?
    "$callback" "$@" || callback_status=$?
    release_stable_transaction_lock "$kind" || release_status=$?
    [ "$release_status" -eq 0 ] || return 2
    return "$callback_status"
}

validate_safe_legacy_lock() {
    local lock_path="${1:-}" expected_gid file_mode actual_uid actual_gid actual_mode
    local link_count lock_dir

    [ -n "$lock_path" ] && [[ "$lock_path" = /* ]] || return 1
    [[ "$lock_path" != *$'\n'* && "$lock_path" != *$'\r'* ]] || return 1
    lock_dir=$(dirname "$lock_path") || return 1
    validate_transaction_path_components "$lock_dir" || return 1
    [ -f "$lock_path" ] && [ ! -L "$lock_path" ] || return 1
    actual_uid=$(stat -c '%u' -- "$lock_path" 2>/dev/null) || return 1
    actual_gid=$(stat -c '%g' -- "$lock_path" 2>/dev/null) || return 1
    actual_mode=$(stat -c '%a' -- "$lock_path" 2>/dev/null) || return 1
    link_count=$(stat -c '%h' -- "$lock_path" 2>/dev/null) || return 1
    expected_gid=$(transaction_expected_gid) || return 1
    file_mode=$(transaction_expected_file_mode) || return 1
    [ "$actual_uid" = "$(id -u)" ] && [ "$link_count" = 1 ] || return 1
    if [ "$actual_mode" = 600 ]; then
        return 0
    fi
    [ "$actual_mode" = "$file_mode" ] && [ "$actual_gid" = "$expected_gid" ]
}

acquire_safe_legacy_lock() {
    local kind="${1:-}" lock_path="${2:-}" timeout_seconds="${3:-${STABLE_TRANSACTION_LOCK_TIMEOUT_SECONDS:-30}}"
    local depth_var fd_var path_var depth saved_path lock_fd path_identity fd_identity

    [[ "$timeout_seconds" =~ ^[0-9]+$ ]] || return 1
    case "$kind" in
        mutation) depth_var=LEGACY_TX_MUTATION_DEPTH; fd_var=LEGACY_TX_MUTATION_FD; path_var=LEGACY_TX_MUTATION_PATH ;;
        subscription) depth_var=LEGACY_TX_SUBSCRIPTION_DEPTH; fd_var=LEGACY_TX_SUBSCRIPTION_FD; path_var=LEGACY_TX_SUBSCRIPTION_PATH ;;
        firewall) depth_var=LEGACY_TX_FIREWALL_DEPTH; fd_var=LEGACY_TX_FIREWALL_FD; path_var=LEGACY_TX_FIREWALL_PATH ;;
        *) return 1 ;;
    esac
    depth="${!depth_var:-0}"
    saved_path="${!path_var:-}"
    [[ "$depth" =~ ^[0-9]+$ ]] || return 2
    if [ "$depth" -gt 0 ]; then
        [ "$saved_path" = "$lock_path" ] || return 2
        printf -v "$depth_var" '%s' "$((depth + 1))"
        return 0
    fi
    [[ "$lock_path" != *$'\n'* && "$lock_path" != *$'\r'* ]] || return 2
    if [ -z "$lock_path" ] || { [ ! -e "$lock_path" ] && [ ! -L "$lock_path" ]; }; then
        printf -v "$path_var" '%s' "$lock_path"
        printf -v "$fd_var" ''
        printf -v "$depth_var" '1'
        if ! legacy_transaction_lock_hook skipped "$kind" "$lock_path"; then
            printf -v "$path_var" ''
            printf -v "$fd_var" ''
            printf -v "$depth_var" '0'
            return 2
        fi
        return 0
    fi
    command_exists flock || return 1
    validate_safe_legacy_lock "$lock_path" || return 2
    path_identity=$(stat -c '%d:%i' -- "$lock_path" 2>/dev/null) || return 2
    exec {lock_fd}<"$lock_path" || return 2
    fd_identity=$(stat -Lc '%d:%i' -- "/proc/${BASHPID}/fd/${lock_fd}" 2>/dev/null) || {
        exec {lock_fd}>&-
        return 2
    }
    if [ "$fd_identity" != "$path_identity" ]; then
        exec {lock_fd}>&-
        return 2
    fi
    if ! flock -x -w "$timeout_seconds" "$lock_fd"; then
        exec {lock_fd}>&-
        return 1
    fi
    if ! validate_safe_legacy_lock "$lock_path" || \
       [ "$(stat -c '%d:%i' -- "$lock_path" 2>/dev/null)" != "$path_identity" ]; then
        exec {lock_fd}>&-
        return 2
    fi
    printf -v "$path_var" '%s' "$lock_path"
    printf -v "$fd_var" '%s' "$lock_fd"
    printf -v "$depth_var" '1'
    if ! legacy_transaction_lock_hook acquired "$kind" "$lock_path"; then
        release_safe_legacy_lock "$kind" >/dev/null 2>&1 || true
        return 2
    fi
}

release_safe_legacy_lock() {
    local kind="${1:-}" depth_var fd_var path_var depth lock_fd

    case "$kind" in
        mutation) depth_var=LEGACY_TX_MUTATION_DEPTH; fd_var=LEGACY_TX_MUTATION_FD; path_var=LEGACY_TX_MUTATION_PATH ;;
        subscription) depth_var=LEGACY_TX_SUBSCRIPTION_DEPTH; fd_var=LEGACY_TX_SUBSCRIPTION_FD; path_var=LEGACY_TX_SUBSCRIPTION_PATH ;;
        firewall) depth_var=LEGACY_TX_FIREWALL_DEPTH; fd_var=LEGACY_TX_FIREWALL_FD; path_var=LEGACY_TX_FIREWALL_PATH ;;
        *) return 1 ;;
    esac
    depth="${!depth_var:-0}"
    [[ "$depth" =~ ^[1-9][0-9]*$ ]] || return 2
    if [ "$depth" -gt 1 ]; then
        printf -v "$depth_var" '%s' "$((depth - 1))"
        return 0
    fi
    lock_fd="${!fd_var:-}"
    if [ -n "$lock_fd" ]; then
        [[ "$lock_fd" =~ ^[0-9]+$ ]] || return 2
        flock -u "$lock_fd" >/dev/null 2>&1 || true
        exec {lock_fd}>&-
    fi
    printf -v "$fd_var" ''
    printf -v "$path_var" ''
    printf -v "$depth_var" '0'
    legacy_transaction_lock_hook released "$kind" '' || return 2
}

acquire_transaction_lock_with_legacy() {
    local kind="${1:-}" legacy_path="${2:-}" timeout_seconds="${3:-${STABLE_TRANSACTION_LOCK_TIMEOUT_SECONDS:-30}}"
    local status stable_release_status=0

    acquire_stable_transaction_lock "$kind" "$timeout_seconds" || return $?
    acquire_safe_legacy_lock "$kind" "$legacy_path" "$timeout_seconds"
    status=$?
    if [ "$status" -ne 0 ]; then
        release_stable_transaction_lock "$kind" >/dev/null 2>&1 || stable_release_status=$?
        [ "$stable_release_status" -eq 0 ] || return 2
        return "$status"
    fi
}

release_transaction_lock_with_legacy() {
    local kind="${1:-}" legacy_status=0 stable_status=0

    release_safe_legacy_lock "$kind" || legacy_status=$?
    release_stable_transaction_lock "$kind" || stable_status=$?
    [ "$legacy_status" -eq 0 ] && [ "$stable_status" -eq 0 ] || return 2
}

with_transaction_lock_with_legacy() {
    local kind="${1:-}" legacy_path="${2:-}" callback="${3:-}"
    local callback_status=0 release_status=0
    shift 3 || return 1

    declare -F "$callback" >/dev/null 2>&1 || return 1
    acquire_transaction_lock_with_legacy "$kind" "$legacy_path" || return $?
    "$callback" "$@" || callback_status=$?
    release_transaction_lock_with_legacy "$kind" || release_status=$?
    [ "$release_status" -eq 0 ] || return 2
    return "$callback_status"
}

with_subscription_lock() {
    local lock_file="${SUBSCRIPTION_LOCK_FILE:-/etc/sing-box/.subscription.lock}"
    local timeout_seconds="${SUBSCRIPTION_LOCK_TIMEOUT_SECONDS:-30}"
    local lock_status=0 release_status=0

    if [ "${SUBSCRIPTION_LOCK_HELD:-0}" = 1 ]; then
        "$@"
        return $?
    fi
    [[ "$timeout_seconds" =~ ^[0-9]+$ ]] || return 1
    command -v flock >/dev/null 2>&1 || return 1
    acquire_transaction_lock_with_legacy subscription "$lock_file" "$timeout_seconds" || return $?

    local SUBSCRIPTION_LOCK_HELD=1
    "$@" || lock_status=$?
    release_transaction_lock_with_legacy subscription || release_status=$?
    [ "$release_status" -eq 0 ] || return 2
    return "$lock_status"
}

get_subscription_source_generation() {
    local source_file="${1:-$URL_FILE}"
    local digest byte_count

    [ -f "$source_file" ] && [ ! -L "$source_file" ] || return 1
    digest=$(sha256sum "$source_file" 2>/dev/null) || return 1
    digest=${digest%%[[:space:]]*}
    [[ "$digest" =~ ^[0-9A-Fa-f]{64}$ ]] || return 1
    byte_count=$(wc -c < "$source_file") || return 1
    byte_count=${byte_count//[[:space:]]/}
    [[ "$byte_count" =~ ^[0-9]+$ ]] || return 1
    printf '%s:%s\n' "${digest,,}" "$byte_count"
}

read_strict_subscription_generation_file() {
    local generation_file="${1:-}"
    local generation file_mode

    [ -n "$generation_file" ] || return 1
    [ -f "$generation_file" ] && [ ! -L "$generation_file" ] || return 1
    file_mode=$(stat -c '%a' -- "$generation_file" 2>/dev/null) || return 1
    [ "$file_mode" = 600 ] || return 1
    generation=$(awk '
        NR == 1 { value = $0; next }
        { invalid = 1 }
        END {
            if (NR != 1 || invalid) exit 1
            printf "%s", value
        }
    ' "$generation_file") || return 1
    [[ "$generation" =~ ^[0-9a-f]{64}:[0-9]+$ ]] || return 1
    printf '%s\n' "$generation"
}

read_cfy_source_generation_file() {
    local generation_file="${1:-$CFY_SOURCE_GENERATION_FILE}"

    read_strict_subscription_generation_file "$generation_file"
}

select_existing_cfy_subscription_source_locked() {
    local current_generation="${1:-}"
    local cfy_generation

    [ "${SUBSCRIPTION_LOCK_HELD:-0}" = 1 ] || return 1
    [[ "$current_generation" =~ ^[0-9a-f]{64}:[0-9]+$ ]] || return 1
    if [ -f "$RESULT_FILE" ] && [ ! -L "$RESULT_FILE" ] &&
       cfy_generation=$(read_cfy_source_generation_file "$CFY_SOURCE_GENERATION_FILE") &&
       [ "$cfy_generation" = "$current_generation" ]; then
        chmod 600 "$RESULT_FILE" || return 1
        printf '%s\n' "$RESULT_FILE"
    else
        printf '/dev/null\n'
    fi
}

verify_subscription_source_generation_locked() {
    local expected_generation="${1:-}"
    local current_generation

    [ "${SUBSCRIPTION_LOCK_HELD:-0}" = 1 ] || return 1
    [ -n "$expected_generation" ] || {
        echo -e "${RED}订阅源代际未知；拒绝发布长任务结果。${NC}" >&2
        return 1
    }
    current_generation=$(get_subscription_source_generation "$URL_FILE") || return 1
    if [ "$current_generation" != "$expected_generation" ]; then
        echo -e "${RED}Sing-box 订阅源已变化；丢弃基于旧代际生成的结果。${NC}" >&2
        return 1
    fi
}

encode_subscription_source() {
    local source_file="$1"
    local output_file="$2"

    if [ ! -s "$source_file" ]; then
        : > "$output_file"
    elif base64 -w0 "$source_file" > "$output_file" 2>/dev/null; then
        return 0
    else
        (set -o pipefail; base64 "$source_file" | tr -d '\n\r' > "$output_file")
    fi
}

write_base64_file() {
    local source_file="${1:-$RESULT_FILE}"
    local sub_file="${2:-$SUB_FILE}"
    local output_mode="${3:-600}"
    local sub_dir sub_name tmp_file

    case "$output_mode" in
        600|644) ;;
        *) return 1 ;;
    esac

    sub_dir=$(dirname "$sub_file")
    sub_name=$(basename "$sub_file")
    mkdir -p "$sub_dir" || return 1
    tmp_file=$(mktemp "${sub_dir}/.tmp.${sub_name}.XXXXXX") || return 1

    if [ -e "$sub_file" ] || [ -L "$sub_file" ]; then
        [ -f "$sub_file" ] && [ ! -L "$sub_file" ] || { rm -f "$tmp_file"; return 1; }
    fi
    encode_subscription_source "$source_file" "$tmp_file" || { rm -f "$tmp_file"; return 1; }
    chmod "$output_mode" "$tmp_file" || { rm -f "$tmp_file"; return 1; }
    mv -f "$tmp_file" "$sub_file" || { rm -f "$tmp_file"; return 1; }
}
normalize_url_candidate() {
    local line="$1"
    local candidate=""
    local esc=$'\033'

    line="${line//$'\r'/}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"

    if [[ "$line" =~ ^[A-Za-z][A-Za-z0-9+.-]*:// ]]; then
        candidate="$line"
    elif [[ "$line" =~ ((vless|vmess|trojan|hysteria2|hy2|tuic|ss|ssr|hysteria|socks|socks5)://[^[:space:]]+) ]]; then
        candidate="${BASH_REMATCH[1]}"
    else
        return 1
    fi

    candidate="${candidate%%${esc}*}"
    candidate="${candidate%$'\r'}"
    [ -n "$candidate" ] || return 1
    printf '%s\n' "$candidate"
}

add_url_candidate() {
    local line="$1" existing normalized found=0

    normalized=$(normalize_url_candidate "$line" || true)
    [ -n "$normalized" ] || return 0
    # Preserve other imported node protocols in the base subscription; only
    # VLESS/VMess are offered as templates for Cloudflare generation.
    for existing in "${SOURCE_BASE_URLS[@]}"; do
        if [ "$existing" = "$normalized" ]; then found=1; break; fi
    done
    [ "$found" = 1 ] || SOURCE_BASE_URLS+=("$normalized")
    [[ "$normalized" == vless://* || "$normalized" == vmess://* ]] || return 0
    for existing in "${urls[@]}"; do
        [ "$existing" = "$normalized" ] && return 0
    done
    urls+=("$normalized")
}

load_urls_from_file() {
    local source_file="$1" line

    [ -s "$source_file" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line//$'\r'/}"
        [ -z "$line" ] && continue
        add_url_candidate "$line"
    done < "$source_file"
}

load_urls_from_base64_file() {
    local source_file="$1" encoded decoded line padding

    [ -s "$source_file" ] || return 1
    encoded=$(tr -d '[:space:]' < "$source_file") || return 1
    encoded=${encoded//-/+}; encoded=${encoded//_/\/}
    [[ "$encoded" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || return 1
    # Normalize optional padding, then decode exactly once. Never concatenate
    # partial output from two failing decoder invocations.
    encoded=${encoded%%=*}
    [ $(( ${#encoded} % 4 )) -ne 1 ] || return 1
    padding=$(( (4 - ${#encoded} % 4) % 4 ))
    while [ "$padding" -gt 0 ]; do encoded+='='; padding=$((padding - 1)); done
    decoded=$(printf '%s' "$encoded" | base64 -d 2>/dev/null) || return 1
    [ -n "$decoded" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line//$'\r'/}"
        [ -z "$line" ] && continue
        add_url_candidate "$line"
    done <<< "$decoded"
}

load_source_urls_locked() {
    local source_generation

    [ "${SUBSCRIPTION_LOCK_HELD:-0}" = 1 ] || return 1
    source_generation=$(get_subscription_source_generation "$URL_FILE") || return 1
    urls=(); SOURCE_BASE_URLS=()
    load_urls_from_file "$URL_FILE" || true
    if [ ${#SOURCE_BASE_URLS[@]} -eq 0 ] && [ "${CFY_EXTERNAL_SOURCE:-0}" = 1 ]; then
        load_urls_from_base64_file "$URL_FILE" || {
            echo '节点文件不是有效的逐行链接或 Base64 订阅，未修改结果。' >&2
            return 1
        }
    fi
    [ "$source_generation" = "$(get_subscription_source_generation "$URL_FILE")" ] || return 1
    if [ "${CFY_EXTERNAL_SOURCE:-0}" = 1 ]; then
        # Keep the caller's import read-only and publish decoded URI lines, not
        # the original Base64 envelope. This snapshot shares the source lock.
        write_text_file "$EXTERNAL_NORMALIZED_URL_FILE" "$(printf '%s\n' "${SOURCE_BASE_URLS[@]}")" || return 1
    fi
    SOURCE_URL_GENERATION="$source_generation"
}

load_source_urls() {
    with_subscription_lock load_source_urls_locked
}

publish_subscriptions_locked() {
    local staged_result_file="${1:-}"
    local expected_source_generation="${2:-}"
    local cfy_source_file=/dev/null
    local tmp_base_sub tmp_cfy_sub tmp_all_url tmp_all_sub tmp_sub tmp_sidecar='' target_file
    local base_sub_file="${BASE_SUB_FILE:-$(dirname "$URL_FILE")/base-sub.txt}"
    local current_source_generation base_source_file="$URL_FILE"
    local backup_file commit_failed=0 rollback_failed=0 index restore_index restore_start
    local commit_interrupted=0 move_status saved_commit_signals
    local -a commit_sources=() commit_targets=() backup_files=() target_existed=()

    [ "${SUBSCRIPTION_LOCK_HELD:-0}" = 1 ] || return 1
    for target_file in "$URL_FILE" "$base_sub_file" "$SUB_FILE" \
        "$COMBINED_URL_FILE" "$COMBINED_SUB_FILE" "$SERVED_SUB_FILE"; do
        mkdir -p "$(dirname "$target_file")" || return 1
        if [ -e "$target_file" ] || [ -L "$target_file" ]; then
            [ -f "$target_file" ] && [ ! -L "$target_file" ] || return 1
        fi
    done
    mkdir -p "$(dirname "$RESULT_FILE")" "$(dirname "$CFY_SOURCE_GENERATION_FILE")" || return 1
    [ -f "$URL_FILE" ] || return 1
    if [ "${CFY_EXTERNAL_SOURCE:-0}" = 1 ]; then
        base_source_file="${EXTERNAL_NORMALIZED_URL_FILE:-}"
        [ -f "$base_source_file" ] && [ ! -L "$base_source_file" ] || return 1
    else
        chmod 600 "$URL_FILE" || return 1
    fi
    current_source_generation=$(get_subscription_source_generation "$URL_FILE") || return 1

    if [ -n "$staged_result_file" ]; then
        [[ "$expected_source_generation" =~ ^[0-9a-f]{64}:[0-9]+$ ]] || return 1
        verify_subscription_source_generation_locked "$expected_source_generation" || return 1
        [ -f "$staged_result_file" ] && [ ! -L "$staged_result_file" ] || return 1
        chmod 600 "$staged_result_file" || return 1
        for target_file in "$RESULT_FILE" "$CFY_SOURCE_GENERATION_FILE"; do
            if [ -e "$target_file" ] || [ -L "$target_file" ]; then
                [ -f "$target_file" ] && [ ! -L "$target_file" ] || return 1
            fi
        done
        cfy_source_file="$staged_result_file"
    else
        cfy_source_file=$(select_existing_cfy_subscription_source_locked "$current_source_generation") || return 1
    fi

    tmp_base_sub=$(mktemp "$(dirname "$base_sub_file")/.tmp.$(basename "$base_sub_file").XXXXXX") || return 1
    tmp_cfy_sub=$(mktemp "$(dirname "$SUB_FILE")/.tmp.$(basename "$SUB_FILE").XXXXXX") || { rm -f "$tmp_base_sub"; return 1; }
    tmp_all_url=$(mktemp "$(dirname "$COMBINED_URL_FILE")/.tmp.$(basename "$COMBINED_URL_FILE").XXXXXX") || { rm -f "$tmp_base_sub" "$tmp_cfy_sub"; return 1; }
    tmp_all_sub=$(mktemp "$(dirname "$COMBINED_SUB_FILE")/.tmp.$(basename "$COMBINED_SUB_FILE").XXXXXX") || { rm -f "$tmp_base_sub" "$tmp_cfy_sub" "$tmp_all_url"; return 1; }
    tmp_sub=$(mktemp "$(dirname "$SERVED_SUB_FILE")/.tmp.$(basename "$SERVED_SUB_FILE").XXXXXX") || { rm -f "$tmp_base_sub" "$tmp_cfy_sub" "$tmp_all_url" "$tmp_all_sub"; return 1; }
    if [ -n "$staged_result_file" ]; then
        tmp_sidecar=$(mktemp "$(dirname "$CFY_SOURCE_GENERATION_FILE")/.tmp.$(basename "$CFY_SOURCE_GENERATION_FILE").XXXXXX") || {
            rm -f "$tmp_base_sub" "$tmp_cfy_sub" "$tmp_all_url" "$tmp_all_sub" "$tmp_sub"
            return 1
        }
        printf '%s\n' "$expected_source_generation" > "$tmp_sidecar" || {
            rm -f "$tmp_base_sub" "$tmp_cfy_sub" "$tmp_all_url" "$tmp_all_sub" "$tmp_sub" "$tmp_sidecar"
            return 1
        }
        chmod 600 "$tmp_sidecar" || {
            rm -f "$tmp_base_sub" "$tmp_cfy_sub" "$tmp_all_url" "$tmp_all_sub" "$tmp_sub" "$tmp_sidecar"
            return 1
        }
    fi

    if ! awk '{ sub(/\r$/, ""); if ($0 ~ /^[[:space:]]*$/) next; if (!seen[$0]++) print }' \
        "$base_source_file" "$cfy_source_file" 2>/dev/null > "$tmp_all_url" ||
       ! encode_subscription_source "$base_source_file" "$tmp_base_sub" ||
       ! encode_subscription_source "$cfy_source_file" "$tmp_cfy_sub" ||
       ! encode_subscription_source "$tmp_all_url" "$tmp_all_sub" ||
       ! encode_subscription_source "$tmp_all_url" "$tmp_sub" ||
       ! chmod 600 "$tmp_base_sub" "$tmp_cfy_sub" "$tmp_all_url" "$tmp_all_sub" ||
       ! chmod 644 "$tmp_sub"; then
        rm -f "$tmp_base_sub" "$tmp_cfy_sub" "$tmp_all_url" "$tmp_all_sub" "$tmp_sub"
        [ -n "$tmp_sidecar" ] && rm -f "$tmp_sidecar"
        return 1
    fi

    if [ -n "$expected_source_generation" ] &&
       ! verify_subscription_source_generation_locked "$expected_source_generation"; then
        rm -f "$tmp_base_sub" "$tmp_cfy_sub" "$tmp_all_url" "$tmp_all_sub" "$tmp_sub"
        [ -n "$tmp_sidecar" ] && rm -f "$tmp_sidecar"
        return 1
    fi

    if [ -n "$staged_result_file" ]; then
        commit_sources+=("$staged_result_file")
        commit_targets+=("$RESULT_FILE")
        commit_sources+=("$tmp_sidecar")
        commit_targets+=("$CFY_SOURCE_GENERATION_FILE")
    fi
    commit_sources+=("$tmp_base_sub" "$tmp_cfy_sub" "$tmp_all_url" "$tmp_all_sub" "$tmp_sub")
    commit_targets+=("$base_sub_file" "$SUB_FILE" "$COMBINED_URL_FILE" "$COMBINED_SUB_FILE" "$SERVED_SUB_FILE")

    for ((index = 0; index < ${#commit_targets[@]}; index++)); do
        target_file="${commit_targets[$index]}"
        backup_file=$(mktemp "$(dirname "$target_file")/.tmp.$(basename "$target_file").rollback.XXXXXX") || {
            rm -f "${commit_sources[@]}" "${backup_files[@]}"
            return 1
        }
        if [ -f "$target_file" ]; then
            cp -p -- "$target_file" "$backup_file" || {
                rm -f "$backup_file" "${commit_sources[@]}" "${backup_files[@]}"
                return 1
            }
            target_existed+=(1)
        else
            rm -f "$backup_file"
            target_existed+=(0)
        fi
        backup_files+=("$backup_file")
    done

    saved_commit_signals=$(trap -p INT TERM HUP)
    trap 'commit_interrupted=130' INT
    trap 'commit_interrupted=143' TERM HUP
    for ((index = 0; index < ${#commit_targets[@]}; index++)); do
        move_status=0
        mv -f -- "${commit_sources[$index]}" "${commit_targets[$index]}" || move_status=$?
        if [ "$move_status" -ne 0 ] || [ "$commit_interrupted" -ne 0 ]; then
            commit_failed=1
            # Even a nonzero mv may have renamed before a signal arrived.
            # Restoring the current target is safe whether or not it moved.
            restore_start=$index
            for ((restore_index = restore_start; restore_index >= 0; restore_index--)); do
                if [ "${target_existed[$restore_index]}" = 1 ]; then
                    if ! mv -f -- "${backup_files[$restore_index]}" "${commit_targets[$restore_index]}"; then
                        rollback_failed=1
                        printf 'FATAL: subscription rollback failed; preserved backup %s for %s\n' \
                            "${backup_files[$restore_index]}" "${commit_targets[$restore_index]}" >&2
                    fi
                else
                    if ! rm -f -- "${commit_targets[$restore_index]}"; then
                        rollback_failed=1
                        printf 'FATAL: subscription rollback failed; remove manually: %s\n' \
                            "${commit_targets[$restore_index]}" >&2
                    fi
                fi
            done
            break
        fi
    done
    trap - INT TERM HUP
    [ -z "$saved_commit_signals" ] || eval "$saved_commit_signals"
    rm -f "${commit_sources[@]}"
    if [ "$commit_failed" -eq 0 ]; then
        rm -f "${backup_files[@]}"
        return 0
    fi
    if [ "$rollback_failed" -ne 0 ]; then
        printf 'FATAL: subscription rollback was incomplete; recovery files remain beside the subscription targets\n' >&2
        return 2
    fi
    rm -f "${backup_files[@]}"
    [ "$commit_interrupted" -eq 0 ] || return "$commit_interrupted"
    return 1
}

sync_combined_subscription() {
    with_subscription_lock publish_subscriptions_locked
}

save_generated_urls_locked() {
    local result_dir staged_result_file history_file publish_status
    local expected_source_generation="${SOURCE_URL_GENERATION:-}"

    [ ${#generated_urls[@]} -eq 0 ] && return 0
    verify_subscription_source_generation_locked "$expected_source_generation" || return 1

    result_dir=$(dirname "$RESULT_FILE") || return 1
    mkdir -p "$result_dir" "$RESULT_DIR" || return 1
    if [ -e "$RESULT_FILE" ] || [ -L "$RESULT_FILE" ]; then
        [ -f "$RESULT_FILE" ] && [ ! -L "$RESULT_FILE" ] || return 1
    fi
    staged_result_file=$(mktemp "${result_dir}/.tmp.$(basename "$RESULT_FILE").XXXXXX") || return 1
    printf '%s\n' "${generated_urls[@]}" > "$staged_result_file" || { rm -f "$staged_result_file"; return 1; }
    chmod 600 "$staged_result_file" || { rm -f "$staged_result_file"; return 1; }
    publish_subscriptions_locked "$staged_result_file" "$expected_source_generation" || {
        publish_status=$?
        rm -f "$staged_result_file"
        return "$publish_status"
    }

    history_file="${RESULT_DIR}/$(date +%Y%m%d-%H%M%S).txt"
    cp "$RESULT_FILE" "$history_file" 2>/dev/null || true

    echo -e "${GREEN}已保存最近一次优选结果: ${RESULT_FILE}${NC}"
    echo -e "${GREEN}已同步到综合订阅: ${SERVED_SUB_FILE}${NC}"
    if [ "${CFY_EXTERNAL_SOURCE:-0}" = 1 ]; then
        echo -e "${GREEN}外部节点结果独立保存，未修改 sb 订阅。${NC}"
    else
        echo -e "${GREEN}后续可运行 cfy -c 再次查看。${NC}"
    fi
}

save_generated_urls() {
    with_subscription_lock save_generated_urls_locked
}

is_valid_edge_address() {
    local edge="$1"
    local host="$edge"

    [ -n "$host" ] || return 1
    host="${host%%/*}"
    if [[ "$host" =~ ^\[([0-9A-Fa-f:.]+)\](:[0-9]+)?$ ]]; then
        return 0
    fi
    if [[ "$host" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(:[0-9]+)?$ ]]; then
        return 0
    fi
    if [[ "$host" =~ ^[0-9A-Fa-f:]+$ ]] && [[ "$host" == *:* ]]; then
        return 0
    fi
    [[ "$host" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?$ ]] && [[ "$host" == *.* ]]
}

is_valid_ipv4_literal() {
    local address="$1" octet
    local -a octets

    [[ "$address" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS='.' read -r -a octets <<< "$address"
    [ "${#octets[@]}" -eq 4 ] || return 1
    for octet in "${octets[@]}"; do
        (( 10#$octet <= 255 )) || return 1
    done
}

is_valid_ipv6_literal() {
    local address="$1" left right remainder segment
    local count=0
    local -a groups

    [[ "$address" =~ ^[0-9A-Fa-f:]+$ ]] && [[ "$address" == *:* ]] || return 1
    [[ "$address" != *:::* ]] || return 1
    [[ "$address" != :* || "$address" == ::* ]] || return 1
    [[ "$address" != *: || "$address" == *:: ]] || return 1

    if [[ "$address" == *"::"* ]]; then
        remainder="${address#*::}"
        [[ "$remainder" != *"::"* ]] || return 1
        left="${address%%::*}"
        right="${address#*::}"
        for remainder in "$left" "$right"; do
            [ -n "$remainder" ] || continue
            IFS=':' read -r -a groups <<< "$remainder"
            for segment in "${groups[@]}"; do
                [[ "$segment" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
                count=$((count + 1))
            done
        done
        [ "$count" -lt 8 ]
        return
    fi

    [[ "$address" != :* && "$address" != *: ]] || return 1
    IFS=':' read -r -a groups <<< "$address"
    [ "${#groups[@]}" -eq 8 ] || return 1
    for segment in "${groups[@]}"; do
        [[ "$segment" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
    done
}

is_valid_optimized_ip_literal() {
    local address="$1" expected_version="${2:-both}"

    case "$expected_version" in
        ipv4) is_valid_ipv4_literal "$address" ;;
        ipv6) is_valid_ipv6_literal "$address" ;;
        both) is_valid_ipv4_literal "$address" || is_valid_ipv6_literal "$address" ;;
        *) return 1 ;;
    esac
}

normalize_edge_latency() {
    local latency="$1" digits fraction

    latency=$(printf '%s' "$latency" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    [[ "$latency" =~ ^([0-9]+)(\.([0-9]+))?[[:space:]]*([mM][sS]|毫秒)?$ ]] || return 1
    digits="${BASH_REMATCH[1]}"
    fraction="${BASH_REMATCH[3]}"
    while [ "${#digits}" -gt 1 ] && [ "${digits:0:1}" = "0" ]; do
        digits="${digits:1}"
    done
    while [ -n "$fraction" ] && [ "${fraction: -1}" = "0" ]; do
        fraction="${fraction%0}"
    done
    [ "$digits" != "0" ] || [ -n "$fraction" ] || return 1
    printf '%s\n' "${digits}${fraction:+.$fraction}"
}

decimal_latency_less_than() {
    local left="$1" right="$2" index left_digit right_digit
    local left_integer right_integer left_fraction='' right_fraction='' precision

    # An absent or unrecognized RTT is unknown, not a failed endpoint.
    [ -n "$left" ] || return 1
    [ -n "$right" ] || return 0
    left_integer="${left%%.*}"; right_integer="${right%%.*}"
    [[ "$left" != *.* ]] || left_fraction="${left#*.}"
    [[ "$right" != *.* ]] || right_fraction="${right#*.}"
    # Compare normalized decimal strings without integer overflow or floating
    # point rounding, including provider values longer than machine integers.
    if [ "${#left_integer}" -lt "${#right_integer}" ]; then
        return 0
    elif [ "${#left_integer}" -gt "${#right_integer}" ]; then
        return 1
    fi
    for ((index=0; index<${#left_integer}; index++)); do
        left_digit="${left_integer:index:1}"
        right_digit="${right_integer:index:1}"
        [ "$left_digit" = "$right_digit" ] && continue
        [ "$left_digit" -lt "$right_digit" ]
        return
    done
    precision=${#left_fraction}
    [ "${#right_fraction}" -le "$precision" ] || precision=${#right_fraction}
    for ((index=0; index<precision; index++)); do
        left_digit="${left_fraction:index:1}"; left_digit="${left_digit:-0}"
        right_digit="${right_fraction:index:1}"; right_digit="${right_digit:-0}"
        [ "$left_digit" = "$right_digit" ] && continue
        [ "$left_digit" -lt "$right_digit" ]
        return
    done
    return 1
}

check_deps() {
    local cmd
    local -a required_commands=(jq curl base64 grep sed awk mktemp flock sha256sum stat)
    [ "${CFY_HEALTH_PROBE:-1}" = 0 ] || required_commands+=(openssl)
    for cmd in "${required_commands[@]}"; do
        if ! command -v "$cmd" &> /dev/null; then
            if [ "$cmd" = flock ]; then
                echo -e "${RED}错误: 命令 'flock' 未找到。Debian/Ubuntu 与 Alpine 均请安装 util-linux.${NC}"
            else
                echo -e "${RED}错误: 命令 '$cmd' 未找到. 请先安装它.${NC}"
            fi
            exit 1
        fi
    done
    if [ -n "${SING_BOX_TRANSACTION_GROUP:-}" ] && \
       [[ ! "${SING_BOX_TRANSACTION_GROUP}" =~ ^[0-9]+$ ]] && \
       ! command -v getent >/dev/null 2>&1; then
        echo -e "${RED}错误: 使用命名的 SING_BOX_TRANSACTION_GROUP 时需要命令 'getent'.${NC}"
        exit 1
    fi
}

collect_ranked_optimized_pairs() {
    local source_file="$1"
    local per_group_limit="${2:-0}"
    local ip_scope="${3:-both}"
    local line edge_ip edge_isp edge_latency edge_version group_key
    local index group slot best_index best_latency desired_version
    local -a candidate_ips candidate_isps candidate_latencies candidate_groups group_order
    declare -A seen_edges=()
    declare -A seen_groups=()
    declare -A selected_indices=()

    [[ "$per_group_limit" =~ ^[0-9]{1,9}$ ]] || per_group_limit=0
    per_group_limit=$((10#$per_group_limit))

    while IFS='|' read -r edge_ip edge_isp edge_latency || [ -n "$edge_ip" ]; do
        edge_ip=$(printf '%s' "$edge_ip" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        edge_isp=$(printf '%s' "${edge_isp:-CF}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/[[:space:]]\+/_/g')
        is_valid_edge_address "$edge_ip" || continue
        edge_latency=$(normalize_edge_latency "$edge_latency") || edge_latency=''
        if [[ -n "${seen_edges[$edge_ip]+x}" ]]; then
            continue
        fi
        seen_edges["$edge_ip"]=1

        edge_version=$(get_edge_ip_version "$edge_ip")
        case "$ip_scope" in
            ipv4) [ "$edge_version" = "ipv4" ] || continue ;;
            ipv6) [ "$edge_version" = "ipv6" ] || continue ;;
        esac
        group_key="${edge_isp:-CF}|${edge_version}"
        if [[ -z "${seen_groups[$group_key]+x}" ]]; then
            seen_groups["$group_key"]=1
            group_order+=("$group_key")
        fi
        candidate_ips+=("$edge_ip")
        candidate_isps+=("${edge_isp:-CF}")
        candidate_latencies+=("$edge_latency")
        candidate_groups+=("$group_key")
    done < "$source_file"

    ip_list=()
    isp_list=()
    # By default keep every distinct source candidate. Provider RTTs describe
    # the provider's network, so they must not prune the client's choices.
    if [ "$per_group_limit" -eq 0 ]; then
        for desired_version in ipv4 ipv6; do
            for ((index=0; index<${#candidate_ips[@]}; index++)); do
                [ "${candidate_groups[$index]##*|}" = "$desired_version" ] || continue
                ip_list+=("${candidate_ips[$index]}")
                isp_list+=("${candidate_isps[$index]}")
            done
        done
        return 0
    fi
    # Keep the ranked fallback candidates until the connection checks finish.
    # A failed top-ranked address must not consume the caller's output quota.
    if [ "${CFY_DEFER_CANDIDATE_LIMIT:-0}" = 1 ]; then
        per_group_limit=${#candidate_ips[@]}
    fi
    for desired_version in ipv4 ipv6; do
        case "$ip_scope" in
            ipv4) [ "$desired_version" = "ipv4" ] || continue ;;
            ipv6) [ "$desired_version" = "ipv6" ] || continue ;;
        esac
        for group in "${group_order[@]}"; do
            [ "${group##*|}" = "$desired_version" ] || continue
            for ((slot=0; slot<per_group_limit; slot++)); do
                best_index=-1
                best_latency=''
                for ((index=0; index<${#candidate_ips[@]}; index++)); do
                    [ "${candidate_groups[$index]}" = "$group" ] || continue
                    [[ -z "${selected_indices[$index]+x}" ]] || continue
                    if [ "$best_index" -lt 0 ] || decimal_latency_less_than "${candidate_latencies[$index]}" "$best_latency"; then
                        best_index=$index
                        best_latency=${candidate_latencies[$index]}
                    fi
                done
                [ "$best_index" -ge 0 ] || break
                selected_indices["$best_index"]=1
                ip_list+=("${candidate_ips[$best_index]}")
                isp_list+=("${candidate_isps[$best_index]}")
            done
        done
    done
}

get_candidate_group_limit() {
    if [[ "${CFY_PER_ISP_LIMIT:-}" =~ ^[0-9]{1,9}$ ]]; then
        printf '%s\n' "$((10#$CFY_PER_ISP_LIMIT))"
    else
        printf '%s\n' "0"
    fi
}

limit_cloud_candidate_groups() {
    local limit index group
    local -a kept_ips=() kept_isps=()
    local -A counts=()
    limit=$(get_candidate_group_limit)
    [ "$limit" -gt 0 ] || return 0
    for ((index=0; index<${#ip_list[@]}; index++)); do
        group="${isp_list[$index]:-CF}|$(get_edge_ip_version "${ip_list[$index]}")"
        [ "${counts[$group]:-0}" -lt "$limit" ] || continue
        counts[$group]=$(( ${counts[$group]:-0} + 1 ))
        kept_ips+=("${ip_list[$index]}")
        kept_isps+=("${isp_list[$index]:-CF}")
    done
    ip_list=("${kept_ips[@]}")
    isp_list=("${kept_isps[@]}")
}

parse_wetest_api_payload() {
    local payload="$1"
    local target_file="$2"
    local expected_version="${3:-both}"
    local rows ip isp latency normalized_latency actual_version normalized_isp
    local appended=0

    rows=$(printf '%s' "$payload" | jq -r '
        def candidate_row($fallback):
            [
                (.ip // ""),
                (.line_name // .line // $fallback),
                ((.rtt_avg // .latency // "")
                    | if type == "number" then (. * 1000 | round) else . end)
            ]
            | @tsv;
        if (.status == true and ((.code | tostring) == "200")) then
            if ((.info | type) == "object") then
                .info
                | to_entries[]
                | select(.key == "CM" or .key == "CU" or .key == "CT")
                | .key as $group
                | select((.value | type) == "array")
                | .value[]
                | select(type == "object")
                | candidate_row($group)
            elif ((.info | type) == "array") then
                .info[]
                | select(type == "object")
                | candidate_row("CF")
            else
                empty
            end
        else
            empty
        end
    ' 2>/dev/null) || return 1

    while IFS=$'\t' read -r ip isp latency || [ -n "$ip" ]; do
        ip=$(printf '%s' "$ip" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        isp=$(printf '%s' "${isp:-CF}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/[[:space:]|]\+/_/g')
        is_valid_optimized_ip_literal "$ip" "$expected_version" || continue
        actual_version=$(get_edge_ip_version "$ip")
        case "$expected_version" in
            ipv4|ipv6) [ "$actual_version" = "$expected_version" ] || continue ;;
        esac
        normalized_latency=$(normalize_edge_latency "$latency") || normalized_latency=''
        normalized_isp=$(printf '%s' "$isp" | tr '[:upper:]' '[:lower:]')
        case "$normalized_isp" in
            cm) isp="Mobile" ;;
            cu) isp="Unicom" ;;
            ct) isp="Telecom" ;;
        esac
        printf '%s|%s|%s\n' "$ip" "${isp:-CF}" "$normalized_latency" >> "$target_file"
        appended=$((appended + 1))
    done <<< "$rows"

    [ "$appended" -gt 0 ]
}

parse_wetest_html_payload() {
    local payload="$1" target_file="$2" expected_version="${3:-both}"
    local rows ip isp latency appended=0

    # Read cells instead of matching a whole row greedily. WeTest changed its
    # RTT label from 往返延迟 to Ping 延迟; nested markup and label spacing must
    # not discard otherwise valid addresses or turn decimal RTTs into unknowns.
    rows=$(printf '%s' "$payload" | awk '
        function clean(value) {
            gsub(/&nbsp;|&#0*160;|&#[xX]0*[aA]0;|&#0*32;|&thinsp;|&ensp;|&emsp;/, " ", value)
            gsub(/ /, " ", value)
            gsub(/[[:space:]]+/, " ", value)
            sub(/^ /, "", value); sub(/ $/, "", value)
            gsub(/\|/, "_", value)
            return value
        }
        function field_kind(value) {
            value = tolower(clean(value))
            gsub(/[[:space:]]/, "", value)
            if (value == "优选地址") return "ip"
            if (value == "线路名称") return "isp"
            if (value == "往返延迟" || value == "ping延迟" || value == "延迟") return "latency"
            return ""
        }
        function data_label(tag, rest, quote, end) {
            if (!match(tolower(tag), /(^|[[:space:]])data-label[[:space:]]*=[[:space:]]*/)) return ""
            rest = substr(tag, RSTART + RLENGTH)
            quote = substr(rest, 1, 1)
            if (quote == "\"" || quote == sprintf("%c", 39)) {
                rest = substr(rest, 2)
                end = index(rest, quote)
                return end ? substr(rest, 1, end - 1) : ""
            }
            sub(/[[:space:]].*$/, "", rest)
            return rest
        }
        BEGIN { RS = "<" }
        {
            if (substr($0, 1, 3) == "!--") in_comment = 1
            if (in_comment) {
                if (index($0, "-->")) in_comment = 0
                next
            }
            separator = index($0, ">")
            if (!separator) next
            tag = substr($0, 1, separator - 1)
            body = substr($0, separator + 1)
            closing = tag ~ /^[[:space:]]*\//
            name = tolower(tag)
            sub(/^[[:space:]\/]+/, "", name)
            sub(/[[:space:]\/].*$/, "", name)
            if (name == "script" || name == "style") {
                if (closing && skipped == name) skipped = ""
                else if (!closing) skipped = name
                next
            }
            if (skipped != "") next
            if (name == "table" && !closing) {
                for (key in headers) delete headers[key]
            }
            if (name == "tr") {
                if (closing) {
                    if (row_ip != "") printf "%s|%s|%s\n", row_ip, row_isp, row_latency
                    in_row = in_cell = 0
                } else {
                    in_row = 1; in_cell = column = 0
                    row_ip = row_isp = row_latency = ""
                }
            } else if (in_row && (name == "td" || name == "th")) {
                if (closing) {
                    value = clean(cell_text)
                    if (header_cell) headers[column] = field_kind(value)
                    else if (cell_kind == "ip") row_ip = value
                    else if (cell_kind == "isp") row_isp = value
                    else if (cell_kind == "latency") row_latency = value
                    in_cell = 0
                } else {
                    column++; in_cell = 1; header_cell = name == "th"
                    cell_text = ""; cell_kind = field_kind(data_label(tag))
                    if (cell_kind == "") cell_kind = headers[column]
                }
            } else if (name == "br" && in_cell) cell_text = cell_text " "
            if (in_cell) cell_text = cell_text body
        }
    ') || return 1

    while IFS='|' read -r ip isp latency || [ -n "$ip" ]; do
        is_valid_optimized_ip_literal "$ip" "$expected_version" || continue
        isp=$(printf '%s' "${isp:-CF}" | sed 's/[[:space:]]\+/_/g')
        latency=$(normalize_edge_latency "$latency") || latency=''
        printf '%s|%s|%s\n' "$ip" "${isp:-CF}" "$latency" >> "$target_file"
        appended=$((appended + 1))
    done <<< "$rows"
    [ "$appended" -gt 0 ]
}

get_all_optimized_ips() {
    local url_v4="https://www.wetest.vip/page/cloudflare/address_v4.html"
    local url_v6="https://www.wetest.vip/page/cloudflare/address_v6.html"
    local api_url="${CFY_OPTIMIZED_IP_API_URL:-https://www.wetest.vip/api/cf2dns/get_cloudflare_ip}"
    local api_key="${CFY_OPTIMIZED_IP_API_KEY:-}"

    case "$IP_VERSION_SCOPE" in
        ipv4|ipv6|both) ;;
        *) echo -e "${RED}Invalid IP scope: ${IP_VERSION_SCOPE}.${NC}"; return 1 ;;
    esac
    echo -e "${YELLOW}正在获取优选入口（${IP_VERSION_SCOPE}）...${NC}"

    local paired_data_file source_budget source_deadline request_share request_budget
    source_budget="${CFY_SOURCE_MAX_TIME:-16}"
    [[ "$source_budget" =~ ^[0-9]{1,3}$ ]] && [ "$source_budget" -ge 4 ] && [ "$source_budget" -le 120 ] || source_budget=16
    source_budget=$((10#$source_budget))
    source_deadline=$((SECONDS + source_budget))
    # Reserve a fair attempt for each family and its fallback. A slow IPv4
    # provider must not consume the entire IPv6 opportunity.
    request_share=1; [ "$IP_VERSION_SCOPE" != both ] || request_share=2
    [ -z "$api_key" ] || request_share=$((request_share * 2))
    request_budget=$((source_budget / request_share))
    printf '云数据源总等待预算 %s 秒；超时可改用本地入口文件。\n' "$source_budget"
    paired_data_file=$(mktemp) || return 1

    fetch_candidate_source() {
        local remaining=$((source_deadline - SECONDS)) max_time="${CFY_CURL_MAX_TIME:-6}" connect_time="${CFY_CURL_CONNECT_TIMEOUT:-3}"
        [ "$remaining" -gt 0 ] || return 28
        [[ "$max_time" =~ ^[1-9][0-9]{0,2}$ ]] || max_time=6
        [[ "$connect_time" =~ ^[1-9][0-9]{0,2}$ ]] || connect_time=3
        [ "$max_time" -le "$request_budget" ] || max_time=$request_budget
        [ "$max_time" -le "$remaining" ] || max_time=$remaining
        [ "$connect_time" -le "$max_time" ] || connect_time=$max_time
        local response response_status=0
        response=$(set -o pipefail
            curl -q -fsSL --retry 0 --max-filesize 1048576 --connect-timeout "$connect_time" --max-time "$max_time" "$@" |
                head -c 1048577
        ) || response_status=$?
        [ "$response_status" -eq 0 ] || return "$response_status"
        [ "$(LC_ALL=C printf '%s' "$response" | wc -c)" -le 1048576 ] || return 63
        printf '%s' "$response"
    }

    parse_html_url() {
        local url="$1" type_desc="$2" expected_version="$3"
        local html_content

        echo -e "  -> 正在获取 ${type_desc} 列表..."
        html_content=$(fetch_candidate_source "$url" 2>/dev/null || true)
        if [ -z "$html_content" ]; then
            echo -e "${RED}  -> Failed to fetch ${type_desc} list.${NC}"
            return
        fi

        parse_wetest_html_payload "$html_content" "$paired_data_file" "$expected_version" || true
    }

    fetch_family() {
        local api_type="$1" expected_version="$2" html_url="$3" type_desc="$4" api_content

        # Public pages work without an API account. Use the API only when the
        # caller supplied their own key; never ship a shared embedded token.
        if [ -n "$api_key" ]; then
            echo -e "  -> 正在获取 ${type_desc} API 列表..."
            api_content=$(fetch_candidate_source --get \
                --data-urlencode "key=${api_key}" \
                --data-urlencode "type=${api_type}" \
                "$api_url" 2>/dev/null || true)
            if [ -n "$api_content" ] && \
               parse_wetest_api_payload "$api_content" "$paired_data_file" "$expected_version"; then
                return 0
            fi
            echo -e "${YELLOW}  -> ${type_desc} API 暂不可用，改用公开网页。${NC}"
        fi
        parse_html_url "$html_url" "$type_desc" "$expected_version"
    }

    if [ "$IP_VERSION_SCOPE" != ipv6 ]; then
        fetch_family "v4" "ipv4" "$url_v4" "IPv4"
    fi
    if [ "$IP_VERSION_SCOPE" != ipv4 ]; then
        fetch_family "v6" "ipv6" "$url_v6" "IPv6"
    fi

    if ! [ -s "$paired_data_file" ]; then
        rm -f "$paired_data_file"
        echo -e "${RED}Failed to parse optimized IP addresses from all sources.${NC}"
        return 1
    fi

    declare -g -a ip_list isp_list
    local count_ipv4=0 count_ipv6=0 edge_ip edge_version group_limit
    group_limit=$(get_candidate_group_limit "$IP_VERSION_SCOPE")
    collect_ranked_optimized_pairs "$paired_data_file" "$group_limit" "$IP_VERSION_SCOPE"
    rm -f "$paired_data_file"
    for edge_ip in "${ip_list[@]}"; do
        edge_version="$(get_edge_ip_version "$edge_ip")"
        if [ "$edge_version" = "ipv6" ]; then
            count_ipv6=$((count_ipv6 + 1))
        else
            count_ipv4=$((count_ipv4 + 1))
        fi
    done
    if [ ${#ip_list[@]} -eq 0 ]; then
        echo -e "${RED}Parsed sources but found no valid IP addresses.${NC}"
        return 1
    fi
    if [ "$IP_VERSION_SCOPE" = both ] &&
       { [ "$count_ipv4" -eq 0 ] || [ "$count_ipv6" -eq 0 ]; }; then
        printf '未取得完整双栈候选（IPv4 %s 个，IPv6 %s 个），原结果未修改。可重新选择单一地址族，或稍后重试。\n' "$count_ipv4" "$count_ipv6" >&2
        return 1
    fi
    echo -e "${GREEN}取得 ${#ip_list[@]} 个候选（IPv4 ${count_ipv4} 个，IPv6 ${count_ipv6} 个）。${NC}"
    return 0
}
get_vless_ps() {
    local url="$1"
    local ps="${url##*#}"
    if [ "$ps" = "$url" ] || [ -z "$ps" ]; then
        ps="vless-ws-tls"
    fi
    url_decode "${ps//+/%2B}"
}

url_decode() {
    local value="${1//+/ }"
    value=${value//\\/\\\\}
    printf '%b' "${value//%/\\x}"
}

url_encode_fragment() {
    jq -nr --arg value "$1" '$value|@uri'
}

sanitize_remark() {
    local value="$1"
    value=$(printf '%s' "$value" | sed -E 's/[[:space:]]+/_/g; s/[^A-Za-z0-9._-]+/_/g; s/_+/_/g; s/^_//; s/_$//')
    printf '%s\n' "$value"
}

get_name_prefix() {
    local ps="$1"
    local prefix="$ps"

    prefix="${prefix%-vless-ws-tls-argo}"
    prefix="${prefix%-vless-reality-ipv4}"
    prefix="${prefix%-vless-reality-ipv6}"
    prefix=$(printf '%s' "$prefix" | sed -E 's/[[:space:]]+/_/g; s/_+/_/g; s/^-+//; s/-+$//')
    [ -n "$prefix" ] || prefix="PreNet"
    printf '%s\n' "$prefix"
}

normalize_isp_group() {
    local isp="$1"
    local normalized

    normalized=$(printf '%s' "$isp" | tr '[:upper:]' '[:lower:]')
    case "$normalized" in
        *电信*|*telecom*|*chinanet*|*ctcc*) printf '%s\n' "中国电信" ;;
        *联通*|*unicom*|*china169*|*cucc*) printf '%s\n' "中国联通" ;;
        *移动*|*mobile*|*cmcc*|*cmi*) printf '%s\n' "中国移动" ;;
        *) return 1 ;;
    esac
}

is_ipv6_edge() {
    local edge="$1"
    local host="${edge%%/*}"

    if [[ "$host" =~ ^\[([0-9A-Fa-f:.]+)\](:[0-9]+)?$ ]]; then
        return 0
    fi
    [[ "$host" =~ ^[0-9A-Fa-f:]+$ ]] && [[ "$host" == *:* ]]
}

get_edge_ip_version() {
    if is_ipv6_edge "$1"; then
        printf '%s\n' "ipv6"
    else
        printf '%s\n' "ipv4"
    fi
}

resolve_ip_version_scope() {
    local requested_scope="${1:-}"

    case "$requested_scope" in
        ipv4|IPv4|4) printf '%s\n' "ipv4"; return 0 ;;
        ipv6|IPv6|6) printf '%s\n' "ipv6"; return 0 ;;
        both|BOTH|all|ALL|dual|DUAL|46|ipv4+ipv6|IPv4+IPv6) printf '%s\n' "both"; return 0 ;;
        '') printf '%s\n' "ipv4"; return 0 ;;
    esac
    return 1
}

choose_ip_version_scope() {
    local choice
    # The client chooses the address family; the VPS cannot infer its access.
    if [ -n "${CFY_IP_VERSION_SCOPE:-}" ]; then
        IP_VERSION_SCOPE=$(resolve_ip_version_scope "$CFY_IP_VERSION_SCOPE") || {
            printf '入口地址范围无效，请使用 ipv4、ipv6 或 both。\n' >&2
            return 1
        }
    else
        echo '请选择客户端使用的入口地址：'
        echo '  1) IPv4（默认）'
        echo '  2) IPv4 + IPv6'
        echo '  3) IPv6'
        echo '  0) 取消'
        while true; do
            read -r -p '请输入编号 [0-3，默认 1]: ' choice || return 1
            case "${choice:-1}" in
                1) IP_VERSION_SCOPE=ipv4; break ;;
                2) IP_VERSION_SCOPE=both; break ;;
                3) IP_VERSION_SCOPE=ipv6; break ;;
                0) return 1 ;;
                *) echo '编号无效，请重新输入。' >&2 ;;
            esac
        done
    fi
    echo -e "${GREEN}入口地址范围：${IP_VERSION_SCOPE}。${NC}"
}

should_include_ip_version() {
    local ip_version="$1"

    case "$IP_VERSION_SCOPE" in
        both) return 0 ;;
        ipv6) [ "$ip_version" = "ipv6" ] ;;
        *)    [ "$ip_version" = "ipv4" ] ;;
    esac
}

get_vless_query_param() {
    local url="$1"
    local key="$2"
    local query pair param_name param_value

    [[ "$url" == *\?* ]] || return 1
    query="${url#*\?}"
    query="${query%%#*}"

    IFS='&' read -ra query_pairs <<< "$query"
    for pair in "${query_pairs[@]}"; do
        param_name="${pair%%=*}"
        param_value="${pair#*=}"
        if [ "$param_name" = "$key" ]; then
            url_decode "$param_value"
            return 0
        fi
    done

    return 1
}

valid_template_hostname() {
    local value="$1"
    [[ "$value" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] &&
        [[ "$value" == *.* && "$value" != *..* ]] &&
        ! is_valid_ipv4_literal "$value"
}

normalize_vless_template() {
    local url="$1" host sni server path flow core fragment authority userinfo port
    local query pair key rewritten='' seen_host=0 seen_sni=0
    local -a pairs=()
    [[ "$url" == vless://*'@'*'?'* ]] || return 1
    core=${url%%#*}
    [[ "$core" != *$'\r'* && "$core" != *$'\n'* && "$core" != *$'\t'* && "$core" != *' '* ]] || return 1
    userinfo=${url#vless://}; userinfo=${userinfo%%@*}
    [ -n "$userinfo" ] || return 1
    authority=${url#*@}; authority=${authority%%\?*}
    if [[ "$authority" == \[*\] ]]; then
        : # An omitted port defaults to 443.
    elif [[ "$authority" == *:* ]]; then
        port=${authority##*:}
        [[ "$port" =~ ^[0-9]{1,5}$ ]] && [ "$((10#$port))" -gt 0 ] && [ "$((10#$port))" -le 65535 ] || return 1
    fi
    [ "$(get_vless_query_param "$url" security)" = tls ] || return 1
    [ "$(get_vless_query_param "$url" type)" = ws ] || return 1
    flow=$(get_vless_query_param "$url" flow || true)
    [ -z "$flow" ] || return 1
    host=$(get_vless_query_param "$url" host || true)
    sni=$(get_vless_query_param "$url" sni || true)
    server=${url#*@}; server=${server%%\?*}; server=${server%%:*}
    if [ -z "$host" ]; then host=${sni:-$server}; fi
    if [ -z "$sni" ]; then sni=$host; fi
    valid_template_hostname "$host" && valid_template_hostname "$sni" || return 1
    path=$(get_vless_query_param "$url" path || true)
    [[ -z "$path" || "$path" == /* ]] || return 1
    [[ "$path" != *$'\r'* && "$path" != *$'\n'* ]] || return 1
    core=${url%%#*}; fragment=''
    [[ "$url" != *'#'* ]] || fragment="#${url#*#}"
    query=${core#*\?}
    IFS='&' read -r -a pairs <<< "$query"
    for pair in "${pairs[@]}"; do
        key=${pair%%=*}
        case "$key" in
            host)
                [ "$seen_host" = 0 ] || continue
                pair="host=$(url_encode_fragment "$host")"; seen_host=1 ;;
            sni)
                [ "$seen_sni" = 0 ] || continue
                pair="sni=$(url_encode_fragment "$sni")"; seen_sni=1 ;;
        esac
        [ -z "$rewritten" ] || rewritten+='&'
        rewritten+="$pair"
    done
    [ "$seen_host" = 1 ] || rewritten+="&host=$(url_encode_fragment "$host")"
    [ "$seen_sni" = 1 ] || rewritten+="&sni=$(url_encode_fragment "$sni")"
    printf '%s?%s%s\n' "${core%%\?*}" "$rewritten" "$fragment"
}

is_vless_ws_tls() {
    normalize_vless_template "$1" >/dev/null 2>&1
}

decode_vmess_template() {
    local data="${1#vmess://}" padding
    [[ "$1" == vmess://* ]] || return 1
    data=${data//-/+}; data=${data//_/\/}
    [[ "$data" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || return 1
    padding=$(( (4 - ${#data} % 4) % 4 ))
    while [ "$padding" -gt 0 ]; do data+='='; padding=$((padding-1)); done
    printf '%s' "$data" | base64 -d 2>/dev/null
}

normalize_vmess_template() {
    local json host sni
    json=$(decode_vmess_template "$1") || return 1
    json=$(printf '%s' "$json" | jq -ce '
      select(type=="object" and .net=="ws" and .tls=="tls" and
        (.id|type=="string" and length>0) and (.add|type=="string" and length>0)) |
      .host = (if (.host // "") != "" then .host elif (.sni // "") != "" then .sni else .add end) |
      .sni = (if (.sni // "") != "" then .sni else .host end) |
      .path = (if (.path // "") != "" then .path else "/" end) |
      .port = ((.port // "443")|tostring) |
      select((.host|type=="string") and (.sni|type=="string") and
        (.path|type=="string" and startswith("/") and (test("[\\r\\n]")|not)) and
        (.port|test("^[0-9]{1,5}$")) and (.port|tonumber)>0 and (.port|tonumber)<=65535)
    ') || return 1
    host=$(printf '%s' "$json" | jq -r .host); sni=$(printf '%s' "$json" | jq -r .sni)
    valid_template_hostname "$host" && valid_template_hostname "$sni" || return 1
    printf '%s\n' "$json"
}

read_manual_template() {
    local value normalized json
    while true; do
        read -r -s -p '粘贴 VLESS/VMess WS+TLS 链接（不回显）: ' value || return 1
        printf '\n' >&2
        value=$(normalize_url_candidate "$value") || value=''
        if [[ "$value" == vless://* ]] && normalized=$(normalize_vless_template "$value"); then
            MANUAL_TEMPLATE=$normalized; return 0
        elif [[ "$value" == vmess://* ]] && json=$(normalize_vmess_template "$value"); then
            MANUAL_TEMPLATE="vmess://$(printf '%s' "$json" | base64 | tr -d '\n')"; return 0
        fi
        echo '链接无效或不是 WS+TLS；请使用已接入 Cloudflare 的 VLESS/VMess 节点。' >&2
    done
}

configure_external_workspace() {
    local mode="$1" input="${2:-}" root="${CFY_EXTERNAL_ROOT:-/var/lib/pre-cfy}" key
    [[ "$root" == /* && "$root" != / && "$root" != *$'\n'* && "$root" != *$'\r'* ]] || return 1
    case "/${root#/}/" in *'//'*|*/../*|*/./*) return 1 ;; esac
    validate_transaction_path_components "$root" || return 1
    if [ -e "$root" ]; then
        validate_transaction_directory "$root" 700 "$(id -g)" || return 1
    else
        ensure_transaction_directory "$root" 700 "$(id -g)" || return 1
    fi
    # Independent outputs never replace the sb subscription or source files.
    if [ "$mode" = file ]; then
        [ -f "$input" ] && [ ! -L "$input" ] && [ -r "$input" ] || { echo '节点文件不存在、不可读或是符号链接。' >&2; return 1; }
        input=$(readlink -f -- "$input") || return 1
        key=$(printf '%s' "$input" | sha256sum) || return 1
        root="$root/file-${key:0:16}"
    elif [ "$mode" = manual ]; then
        root="$root/manual"
    else return 1; fi
    ensure_transaction_directory "$root" 700 "$(id -g)" || return 1
    BASE_SUB_FILE="$root/base-sub.txt"
    EXTERNAL_NORMALIZED_URL_FILE="$root/imported-url.txt"
    RESULT_FILE="$root/cfy-url.txt"; SUB_FILE="$root/cfy-sub.txt"
    COMBINED_URL_FILE="$root/all-url.txt"; COMBINED_SUB_FILE="$root/all-sub.txt"
    SERVED_SUB_FILE="$root/sub.txt"; RESULT_DIR="$root/history"
    SUBSCRIPTION_LOCK_FILE="$root/.subscription.lock"
    CFY_SOURCE_GENERATION_FILE="$root/cfy-source.generation"
    SING_BOX_TRANSACTION_ROOT="$root/transactions"
    CFY_EXTERNAL_SOURCE=1
    if [ "$mode" = manual ]; then
        URL_FILE="$root/source.txt"
        [ ! -L "$URL_FILE" ] || return 1
        if [ ! -f "$URL_FILE" ] || [ "$(cat "$URL_FILE")" != "$input" ]; then
            with_subscription_lock write_text_file "$URL_FILE" "$input" || return 1
        fi
    else URL_FILE="$input"; fi
}

show_source_templates() {
    local found=0 line

    load_source_urls || return 1
    [ ${#urls[@]} -gt 0 ] || return 1
    echo -e "${GREEN}=== 已有 WS+TLS 模板节点 ===${NC}"

    for line in "${urls[@]}"; do
        [ -z "$line" ] && continue
        if is_vless_ws_tls "$line" || normalize_vmess_template "$line" >/dev/null 2>&1; then
            echo "$line"
            found=1
        fi
    done

    [ "$found" -eq 1 ]
}

extract_vless_port() {
    local url="$1"
    local rest="${url#*@}"
    local endpoint="${rest%%\?*}"

    if [[ "$endpoint" =~ ^\[[^]]+\]:([0-9]+)$ ]]; then
        echo "${BASH_REMATCH[1]}"
    elif [[ "$endpoint" =~ :([0-9]+)$ ]]; then
        echo "${BASH_REMATCH[1]}"
    else
        echo "443"
    fi
}

format_host_port() {
    local host="$1"
    local port="$2"

    if [[ "$host" == \[*\] ]]; then
        echo "${host}:${port}"
    elif [[ "$host" == *:* ]]; then
        echo "[${host}]:${port}"
    else
        echo "${host}:${port}"
    fi
}

normalize_edge_input() {
    local edge="$1"
    local fallback_port="$2"
    EDGE_HOST="$edge"
    EDGE_PORT="$fallback_port"

    if [[ "$edge" =~ ^\[([^]]+)\]:([0-9]+)$ ]]; then
        EDGE_HOST="${BASH_REMATCH[1]}"
        EDGE_PORT="${BASH_REMATCH[2]}"
    elif [[ "$edge" =~ ^([^:]+):([0-9]+)$ ]]; then
        EDGE_HOST="${BASH_REMATCH[1]}"
        EDGE_PORT="${BASH_REMATCH[2]}"
    elif [[ "$edge" =~ ^\[([^]]+)\]$ ]]; then
        EDGE_HOST="${BASH_REMATCH[1]}"
    fi
}

validate_websocket_probe_headers() {
    local header_file="$1" expected_accept="$2"

    awk -v expected="$expected_accept" '
        {
            sub(/\r$/, "")
            if ($0 ~ /^HTTP\/[0-9.]+[ \t]+[0-9]+/) {
                status = $2; upgrade = ""; connection = ""; accept = ""
                accept_count = 0; unrequested = 0
                next
            }
            if (status != 101) next
            if ($0 == "") {
                valid = (tolower(upgrade) == "websocket" &&
                    tolower(connection) ~ /(^|,)[ \t]*upgrade[ \t]*(,|$)/ &&
                    accept_count == 1 && accept == expected && !unrequested)
                exit
            }
            separator = index($0, ":")
            if (!separator) next
            name = tolower(substr($0, 1, separator - 1))
            value = substr($0, separator + 1)
            sub(/^[ \t]+/, "", value); sub(/[ \t]+$/, "", value)
            if (name == "upgrade") upgrade = value
            if (name == "connection") connection = connection "," value
            if (name == "sec-websocket-accept") { accept = value; accept_count++ }
            if (name == "sec-websocket-protocol" || name == "sec-websocket-extensions") unrequested = 1
        }
        END { exit !valid }
    ' "$header_file"
}

websocket_probe_complete_status() {
    # Ignore interim responses; a complete header block is the decision boundary.
    awk '
      { sub(/\r$/, "") }
      /^HTTP\/[0-9.]+[ \t]+[0-9]+/ {
        code=$2; tunnel=(tolower($0) ~ /connection established/); next
      }
      /^$/ {
        if (code && !tunnel && (code==101 || code>=200)) { print code; exit }
        code=0
      }
    ' "$1"
}

cfy_probe_reason() {
    case "$1" in
        ok) printf '握手通过' ;;
        timeout) printf '本机检查超时' ;;
        tls) printf 'TLS 证书验证失败' ;;
        tls-handshake) printf 'TLS 握手未完成' ;;
        connect) printf '本机无法连接' ;;
        dns) printf '域名解析失败' ;;
        invalid-upgrade) printf 'WebSocket 响应无效' ;;
        http-*) printf 'HTTP %s' "${1#http-}" ;;
        *) printf '本机检查未通过' ;;
    esac
}

probe_vless_edge_candidate() {
    # A dedicated child owns its curl and staging files. Propagate cancellation
    # explicitly; killing an outer Bash alone does not stop its grandchildren.
    local probe_pid probe_rc=0 saved_signals
    saved_signals=$(trap -p INT TERM HUP)
    probe_vless_edge_attempts "$@" &
    probe_pid=$!
    trap 'kill "$probe_pid" 2>/dev/null || :; wait "$probe_pid" 2>/dev/null || :; exit 130' INT
    trap 'kill "$probe_pid" 2>/dev/null || :; wait "$probe_pid" 2>/dev/null || :; exit 143' TERM HUP
    wait "$probe_pid" || probe_rc=$?
    trap - INT TERM HUP
    [ -z "$saved_signals" ] || eval "$saved_signals"
    return "$probe_rc"
}

probe_vless_edge_attempts() {
        local original_url="$1" edge_address="$2" host sni path port tls_host request_host
        local resolve_address status header_file ws_key expected_accept curl_status pid='' stage=''
        local attempts="${CFY_HEALTH_PROBE_ATTEMPTS:-2}" minimum="${CFY_HEALTH_MIN_SUCCESS:-1}"
        local max_time="${CFY_HEALTH_MAX_TIME:-5}" connect_time="${CFY_HEALTH_CONNECT_TIMEOUT:-3}"
        local success_count=0 attempt reason=network stopped
        [[ "$attempts" =~ ^[1-4]$ ]] || attempts=2
        [[ "$minimum" =~ ^[1-4]$ ]] || minimum=1
        [ "$minimum" -le "$attempts" ] || minimum=$attempts
        [[ "$max_time" =~ ^([1-9]|1[0-5])$ ]] || max_time=5
        [[ "$connect_time" =~ ^([1-9]|1[0-5])$ ]] || connect_time=3
        [ "$connect_time" -le "$max_time" ] || connect_time=$max_time
        trap '[ -z "$pid" ] || { kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; }; [ -z "$stage" ] || rm -rf -- "$stage"' EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM HUP
        umask 077
        stage=$(mktemp -d) || exit 1
        header_file="$stage/headers"
        host=$(get_vless_query_param "$original_url" host || true)
        sni=$(get_vless_query_param "$original_url" sni || true)
        path=$(get_vless_query_param "$original_url" path || true)
        port=$(extract_vless_port "$original_url")
        tls_host="${sni:-$host}"; request_host="${host:-$tls_host}"
        [ -n "$tls_host" ] && [ -n "$request_host" ] || exit 1
        [ -n "$path" ] || path=/
        normalize_edge_input "$edge_address" "$port"
        resolve_address="$EDGE_HOST"
        if is_ipv6_edge "$EDGE_HOST"; then resolve_address="[$EDGE_HOST]"; fi
        for ((attempt=1; attempt<=attempts; attempt++)); do
            ws_key=$(openssl rand -base64 16 2>/dev/null) || exit 1
            [[ "$ws_key" =~ ^[A-Za-z0-9+/]{22}==$ ]] || exit 1
            expected_accept=$(set -o pipefail
                printf '%s' "${ws_key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11" |
                    openssl dgst -sha1 -binary | openssl base64 -A
            ) || exit 1
            : > "$header_file"
            # curl otherwise waits for the upgraded connection to close, even
            # though its complete 101 response is already enough for this test.
            curl -q --noproxy '*' --retry 0 --proto '=https' --http1.1 --globoff --path-as-is \
                --silent --output /dev/null --dump-header "$header_file" \
                --connect-timeout "$connect_time" --max-time "$max_time" \
                --resolve "${tls_host}:${EDGE_PORT}:${resolve_address}" \
                --header "Host: ${request_host}" --header 'Connection: Upgrade' \
                --header 'Upgrade: websocket' --header 'Sec-WebSocket-Version: 13' \
                --header "Sec-WebSocket-Key: ${ws_key}" \
                "https://${tls_host}:${EDGE_PORT}${path}" > "$stage/meta" 2> "$stage/error" &
            pid=$!; status=''; stopped=0
            while kill -0 "$pid" 2>/dev/null; do
                status=$(websocket_probe_complete_status "$header_file")
                if [ -n "$status" ]; then
                    # Only stop our own curl, never a service or other worker.
                    if kill "$pid" 2>/dev/null; then stopped=1; fi
                    break
                fi
                sleep 0.1
            done
            curl_status=0
            wait "$pid" || curl_status=$?
            pid=''
            [ -n "$status" ] || status=$(websocket_probe_complete_status "$header_file")
            reason=network
            # A later close/reset must not negate a fully verified handshake.
            # TLS errors still fail closed; -k/--insecure is never used.
            if [ "$curl_status" -eq 60 ] || [ "$curl_status" -eq 51 ]; then
                reason=tls
            elif [ "$curl_status" -eq 35 ]; then
                # A failed TLS handshake can be transient; it is distinct
                # from a completed certificate verification rejection.
                reason=tls-handshake
            elif [ "$status" = 101 ] && validate_websocket_probe_headers "$header_file" "$expected_accept" && \
                 { [ "$stopped" = 1 ] || [[ "$curl_status" =~ ^(0|18|23|28|52|56)$ ]]; }; then
                success_count=$((success_count + 1)); reason=ok
            elif [ "$status" = 101 ]; then reason=invalid-upgrade
            elif [[ "$status" =~ ^[2-5][0-9][0-9]$ ]]; then reason="http-$status"
            else
                case "$curl_status" in 28) reason=timeout ;; 6) reason=dns ;; 7) reason=connect ;; esac
            fi
            if [ "$success_count" -ge "$minimum" ]; then
                [ -z "${CFY_PROBE_RESULT_FILE:-}" ] || printf 'ok\n' > "$CFY_PROBE_RESULT_FILE"
                exit 0
            fi
            # Retry transient failures only, and stop as soon as success is known.
            case "$reason" in
                ok|timeout|connect|network|tls-handshake|http-429|http-500|http-502|http-503|http-504|http-52[0-6]|http-530) ;;
                *) break ;;
            esac
            [ $((success_count + attempts - attempt)) -ge "$minimum" ] || break
            [ "$attempt" -ge "$attempts" ] || sleep 0.2
        done
        [ -z "${CFY_PROBE_RESULT_FILE:-}" ] || printf '%s\n' "$reason" > "$CFY_PROBE_RESULT_FILE"
        exit 1
}

read_cfy_cgroup_budget() {
    local directory="$1" limit='' usage='' bytes kb available
    CFY_CGROUP_RECORD_VALID=0
    if [ -r "$directory/memory.max" ]; then
        IFS= read -r limit < "$directory/memory.max" || :
        [ ! -r "$directory/memory.current" ] || IFS= read -r usage < "$directory/memory.current" || :
    elif [ -r "$directory/memory.limit_in_bytes" ]; then
        IFS= read -r limit < "$directory/memory.limit_in_bytes" || :
        [ ! -r "$directory/memory.usage_in_bytes" ] || IFS= read -r usage < "$directory/memory.usage_in_bytes" || :
    fi
    # Distinguish valid unlimited accounting from unreadable/malformed data.
    if [ "$limit" = max ]; then CFY_CGROUP_RECORD_VALID=1; return 0; fi
    [[ "$limit" =~ ^[0-9]{1,19}$ ]] || return 0
    while [ "${#limit}" -gt 1 ] && [ "${limit:0:1}" = 0 ]; do limit=${limit:1}; done
    if [ "${#limit}" -gt 16 ]; then CFY_CGROUP_RECORD_VALID=1; return 0; fi
    bytes=$((10#$limit)); [ "$bytes" -gt 0 ] || return 0
    CFY_CGROUP_RECORD_VALID=1
    kb=$((bytes / 1024))
    if [ "$CFY_EFFECTIVE_TOTAL_KB" -eq 0 ] || [ "$kb" -lt "$CFY_EFFECTIVE_TOTAL_KB" ]; then
        CFY_EFFECTIVE_TOTAL_KB=$kb
    fi
    if [[ "$usage" =~ ^[0-9]{1,16}$ ]]; then
        available=$(( (bytes - 10#$usage) / 1024 )); [ "$available" -ge 1 ] || available=1
        if [ "$CFY_EFFECTIVE_AVAILABLE_KB" -eq 0 ] || [ "$available" -lt "$CFY_EFFECTIVE_AVAILABLE_KB" ]; then
            CFY_EFFECTIVE_AVAILABLE_KB=$available
        fi
    fi
}

scan_cfy_cgroup_path() {
    local directory="$1" base="$2" steps=0
    while [[ "$directory" == "$base" || "$directory" == "$base/"* ]]; do
        read_cfy_cgroup_budget "$directory"
        if [ "$steps" = 0 ] && [ "$CFY_CGROUP_RECORD_VALID" = 1 ]; then CFY_CGROUP_RESOLVED=1; fi
        [ "$directory" != "$base" ] || break
        directory=${directory%/*}; steps=$((steps+1))
        [ "$steps" -lt 64 ] || break
    done
}

get_cfy_memory_budget() {
    # Optional paths are fixture inputs; normal callers use kernel-provided data.
    local meminfo="${1:-/proc/meminfo}" root="${2:-/sys/fs/cgroup}" membership="${3:-/proc/self/cgroup}" mountinfo="${4:-/proc/self/mountinfo}"
    local key value units hierarchy controllers path base observed=0 is_v2 mount_root mountpoint fs options separator index relative
    local -a fields=()
    CFY_EFFECTIVE_TOTAL_KB=0; CFY_EFFECTIVE_AVAILABLE_KB=0; CFY_CGROUP_RESOLVED=0
    if [ -r "$meminfo" ]; then
        while read -r key value units; do
            [[ "$value" =~ ^[0-9]{1,12}$ ]] || continue
            case "$key" in
                MemTotal:) CFY_EFFECTIVE_TOTAL_KB=$((10#$value)) ;;
                MemAvailable:) CFY_EFFECTIVE_AVAILABLE_KB=$((10#$value)) ;;
            esac
        done < "$meminfo"
    fi
    read_cfy_cgroup_budget "$root"
    read_cfy_cgroup_budget "$root/memory"
    [ -r "$membership" ] || return 0
    while IFS=: read -r hierarchy controllers path; do
        [[ "$path" == /* && "$path" != *'/../'* && "$path" != */.. ]] || continue
        if [ -z "$controllers" ]; then base=$root; is_v2=1
        elif [[ ",$controllers," == *,memory,* ]]; then base="$root/memory"; is_v2=0
        else continue; fi
        observed=1
        scan_cfy_cgroup_path "${base}${path%/}" "$base"
        [ -r "$mountinfo" ] || continue
        while read -r -a fields; do
            separator=-1
            for index in "${!fields[@]}"; do
                [ "${fields[$index]}" != - ] || { separator=$index; break; }
            done
            [ "$separator" -ge 6 ] && [ "${#fields[@]}" -gt $((separator+3)) ] || continue
            fs=${fields[$((separator+1))]}; options=${fields[$((separator+3))]}
            if [ "$is_v2" = 1 ]; then [ "$fs" = cgroup2 ] || continue
            else [ "$fs" = cgroup ] && [[ ",$options," == *,memory,* ]] || continue; fi
            mount_root=${fields[3]//\\040/ }; mountpoint=${fields[4]//\\040/ }
            [[ "$root" == /sys/fs/cgroup || "$mountpoint" == "$root" || "$mountpoint" == "$root/"* ]] || continue
            if [ "$path" = "$mount_root" ]; then relative=''
            elif [ "$mount_root" = / ]; then relative=${path#/}
            elif [[ "$path" == "$mount_root/"* ]]; then relative=${path#"$mount_root"/}
            else relative=${path#/}; fi
            # The last case covers namespace-relative membership paths.
            scan_cfy_cgroup_path "${mountpoint}${relative:+/$relative}" "$mountpoint"
        done < "$mountinfo"
    done < "$membership"
    # A visible cgroup membership with hidden/unmapped accounting is not proof
    # of host-sized capacity. Prefer one worker rather than guessing or refusing.
    if [ "$observed" = 1 ] && [ "$CFY_CGROUP_RESOLVED" = 0 ]; then CFY_EFFECTIVE_TOTAL_KB=0; fi
}

get_cfy_probe_concurrency() {
    if [[ "${CFY_HEALTH_CONCURRENCY:-}" =~ ^[1-6]$ ]]; then
        printf '%s\n' "$CFY_HEALTH_CONCURRENCY"; return 0
    fi
    get_cfy_memory_budget
    if [ "$CFY_EFFECTIVE_TOTAL_KB" -eq 0 ] || [ "$CFY_EFFECTIVE_TOTAL_KB" -le 196608 ] ||
       { [ "$CFY_EFFECTIVE_AVAILABLE_KB" -gt 0 ] && [ "$CFY_EFFECTIVE_AVAILABLE_KB" -lt 98304 ]; }; then
        printf '1\n'
    elif [ "$CFY_EFFECTIVE_TOTAL_KB" -le 393216 ] ||
         { [ "$CFY_EFFECTIVE_AVAILABLE_KB" -gt 0 ] && [ "$CFY_EFFECTIVE_AVAILABLE_KB" -lt 163840 ]; }; then
        printf '2\n'
    else printf '3\n'; fi
}

screen_edge_candidates_impl() {
        local kind="$1" template="$2" json='' dir='' pid index next=0 slot reason
        local concurrency total=${#ip_list[@]}
        local time_budget="${CFY_HEALTH_TOTAL_TIME:-45}" deadline deadline_reached=0
        if [[ "$time_budget" =~ ^[0-9]{1,3}$ ]] &&
           [ "$((10#$time_budget))" -ge 5 ] && [ "$((10#$time_budget))" -le 300 ]; then
            time_budget=$((10#$time_budget))
        else
            time_budget=45
        fi
        deadline=$((SECONDS + time_budget))
        concurrency=$(get_cfy_probe_concurrency) || exit 1
        local -a pids=()
        [[ "$concurrency" =~ ^[1-6]$ ]] || concurrency=1
        umask 077
        dir=$(mktemp -d) || exit 1
        trap 'for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || :; done; for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null || :; done; rm -rf -- "$dir"' EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM HUP
        if [ "$kind" = vmess ]; then json=$(decode_vmess_template "$template") || exit 1; fi
        printf '正在检查 %s 个入口（本机握手，最多 %s 个并行，总预算 %s 秒）...\n' "$total" "$concurrency" "$time_budget" >&2
        # Refill any completed slot immediately; never wait for a whole batch.
        while [ "$next" -lt "$total" ] || [ "${#pids[@]}" -gt 0 ]; do
            if [ "$SECONDS" -ge "$deadline" ]; then
                deadline_reached=1
                break
            fi
            for slot in "${!pids[@]}"; do
                pid=${pids[$slot]}
                if ! kill -0 "$pid" 2>/dev/null; then
                    wait "$pid" || exit 1
                    unset 'pids[slot]'
                fi
            done
            while [ "$next" -lt "$total" ] && [ "${#pids[@]}" -lt "$concurrency" ] &&
                  [ "$SECONDS" -lt "$deadline" ]; do
                index=$next
                next=$((next + 1))
                (
                    local worker_pid='' worker_rc=0
                    trap '[ -z "$worker_pid" ] || { kill "$worker_pid" 2>/dev/null || :; wait "$worker_pid" 2>/dev/null || :; }' EXIT
                    trap 'exit 130' INT
                    trap 'exit 143' TERM HUP
                    CFY_PROBE_RESULT_FILE="$dir/$index.reason"
                    if [ "$kind" = vless ]; then
                        probe_vless_edge_candidate "$template" "${ip_list[$index]}" &
                    else probe_vmess_edge_candidate "$json" "${ip_list[$index]}" & fi
                    worker_pid=$!
                    wait "$worker_pid" || worker_rc=$?
                    worker_pid=''
                    if [ "$worker_rc" = 0 ]; then
                        : > "$dir/$index.ok"; reason=ok
                    else
                        reason=network
                        [ ! -s "$CFY_PROBE_RESULT_FILE" ] || read -r reason < "$CFY_PROBE_RESULT_FILE"
                    fi
                    printf '[%s/%s] %s：%s\n' "$((index+1))" "$total" "${ip_list[$index]}" "$(cfy_probe_reason "$reason")" >&2
                ) &
                pids[$index]=$!
            done
            [ "${#pids[@]}" -eq 0 ] || sleep 0.02
        done
        if [ "$deadline_reached" = 1 ]; then
            # Each owned worker propagates TERM to its own probe and curl.
            # Wait before inspecting .ok files so canceled work cannot appear
            # later as a successful check or outlive this run.
            for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || :; done
            for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null || :; done
            pids=()
            printf '本机握手检查已达到 %s 秒总预算；剩余入口未完成检查，未标记为通过。\n' "$time_budget" >&2
        fi
        for ((index=0; index<total; index++)); do
            if [ -f "$dir/$index.ok" ]; then printf '%s\n' "$index"; fi
        done
}

load_edge_candidates_from_file() {
    local file="$1" line host port
    [ -f "$file" ] && [ -r "$file" ] && [ ! -L "$file" ] || {
        printf '入口文件不存在、不可读或是符号链接。\n' >&2; return 1;
    }
    ip_list=(); isp_list=()
    local -A seen=()
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%%#*}; line=${line//$'\r'/}
        line=${line#"${line%%[![:space:]]*}"}; line=${line%"${line##*[![:space:]]}"}
        [ -n "$line" ] || continue
        normalize_edge_input "$line" 443
        host=$EDGE_HOST; port=$EDGE_PORT
        is_valid_optimized_ip_literal "$host" both &&
            [[ "$port" =~ ^[0-9]{1,5}$ ]] &&
            [ "$((10#$port))" -gt 0 ] && [ "$((10#$port))" -le 65535 ] || {
                printf '入口文件含无效 IP 或端口，请修正后重试。\n' >&2; return 1;
            }
        # Bare IPs keep the template's port; explicit ports remain explicit.
        [[ -z "${seen[$line]+x}" ]] || continue
        seen[$line]=1
        ip_list+=("$line"); isp_list+=(local)
    done < "$file"
    [ "${#ip_list[@]}" -gt 0 ] || { printf '入口文件没有有效候选。\n' >&2; return 1; }
    printf '已读取 %s 个本地入口。\n' "${#ip_list[@]}"
}

screen_edge_candidates() {
    [ "${CFY_HEALTH_PROBE:-1}" != 0 ] || return 0
    local indices index total=${#ip_list[@]} index_file screen_pid screen_rc=0 old_signals
    local edge family requested_ipv4=0 requested_ipv6=0 passed_ipv4=0 passed_ipv6=0
    local -a kept_ips=() kept_isps=()
    for edge in "${ip_list[@]}"; do
        family=$(get_edge_ip_version "$edge")
        case "$family" in ipv4) requested_ipv4=1 ;; ipv6) requested_ipv6=1 ;; esac
    done
    index_file=$(mktemp) || return 1
    old_signals=$(trap -p INT TERM HUP)
    screen_edge_candidates_impl "$@" > "$index_file" &
    screen_pid=$!
    trap 'kill "$screen_pid" 2>/dev/null || :; wait "$screen_pid" 2>/dev/null || :; rm -f -- "$index_file"; exit 130' INT
    trap 'kill "$screen_pid" 2>/dev/null || :; wait "$screen_pid" 2>/dev/null || :; rm -f -- "$index_file"; exit 143' TERM HUP
    wait "$screen_pid" || screen_rc=$?
    trap - INT TERM HUP
    [ -z "$old_signals" ] || eval "$old_signals"
    indices=$(cat "$index_file"); rm -f -- "$index_file"
    [ "$screen_rc" = 0 ] || return "$screen_rc"
    while IFS= read -r index; do
        [[ "$index" =~ ^[0-9]+$ ]] || continue
        [ "$index" -lt "$total" ] || continue
        kept_ips+=("${ip_list[$index]}"); kept_isps+=("${isp_list[$index]:-}")
        family=$(get_edge_ip_version "${ip_list[$index]}")
        case "$family" in ipv4) passed_ipv4=1 ;; ipv6) passed_ipv6=1 ;; esac
    done <<< "$indices"
    printf '检查完成：本机确认 %s/%s 个入口握手通过。\n' "${#kept_ips[@]}" "$total" >&2
    if [ "$requested_ipv4" = 1 ] && [ "$requested_ipv6" = 1 ] &&
       { [ "$passed_ipv4" = 0 ] || [ "$passed_ipv6" = 0 ]; }; then
        printf '双栈候选中有一个地址族未确认可用，无法区分本机网络限制与入口故障；本次不替换原结果。请按客户端需要明确选择 ipv4/ipv6，或稍后重试。\n' >&2
        return 1
    fi
    ip_list=("${kept_ips[@]}"); isp_list=("${kept_isps[@]}")
    if [ ${#ip_list[@]} -eq 0 ]; then
        printf '本机未确认可用入口，原订阅保持不变。请检查原节点与本机网络；慢网络可适当增加 CFY_HEALTH_MAX_TIME 或 CFY_HEALTH_TOTAL_TIME 后重试。\n' >&2
        return 1
    fi
}

update_vless_url() {
    local original_url="$1"
    local new_add="$2"
    local new_ps="$3"
    local port endpoint prefix rest suffix updated encoded_ps

    port=$(extract_vless_port "$original_url")
    encoded_ps=$(url_encode_fragment "$new_ps")
    normalize_edge_input "$new_add" "$port"
    endpoint=$(format_host_port "$EDGE_HOST" "$EDGE_PORT")
    prefix="${original_url%%@*}@"
    rest="${original_url#*@}"
    suffix="?${rest#*\?}"
    updated="${prefix}${endpoint}${suffix}"

    if [[ "$updated" == *"#"* ]]; then
        updated="${updated%%#*}#${encoded_ps}"
    else
        updated="${updated}#${encoded_ps}"
    fi

    echo "$updated"
}

update_vmess_url() {
    local original_json="$1"
    local new_add="$2"
    local new_ps="$3"
    local modified_json new_base64 port
    port=$(printf '%s' "$original_json" | jq -r '.port // "443"') || return 1
    normalize_edge_input "$new_add" "$port"
    modified_json=$(echo "$original_json" | jq --arg new_add "$EDGE_HOST" --arg new_port "$EDGE_PORT" --arg new_ps "$new_ps" '.add = $new_add | .port = $new_port | .ps = $new_ps') || return 1
    new_base64=$(echo -n "$modified_json" | base64 | tr -d '\n')
    echo "vmess://${new_base64}"
}

cidr_to_usable_ip() {
    local cidr="$1"
    local ip="${cidr%/*}"
    local prefix="${cidr#*/}"
    local a b c d address mask network offset random_value
    is_valid_ipv4_literal "$ip" || return 1
    if [[ "$cidr" != */* ]]; then
        printf '%s\n' "$ip"
        return 0
    fi
    [[ "$prefix" =~ ^[0-9]{1,2}$ ]] && [ "$((10#$prefix))" -le 32 ] || return 1
    prefix=$((10#$prefix))
    IFS=. read -r a b c d <<< "$ip"
    address=$(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))
    mask=$(( (1 << (32-prefix)) - 1 ))
    network=$(( address & (0xffffffff ^ mask) ))
    random_value=$(( ((RANDOM << 17) ^ (RANDOM << 2) ^ (RANDOM & 3)) & 0xffffffff ))
    if [ "$prefix" -lt 31 ]; then
        offset=$(( random_value % (mask-1) + 1 ))
    else
        offset=$(( random_value & mask ))
    fi
    address=$(( network + offset ))
    printf '%s.%s.%s.%s\n' "$(( (address >> 24) & 255 ))" "$(( (address >> 16) & 255 ))" "$(( (address >> 8) & 255 ))" "$(( address & 255 ))"
}

select_vless_template() {
    local url normalized ps
    for url in "${urls[@]}"; do
        normalized=$(normalize_vless_template "$url") || continue
        ps=$(get_vless_ps "$normalized")
        valid_urls+=("$normalized"); valid_ps_names+=("$ps"); valid_types+=("vless")
    done
}

select_vmess_template() {
    local url json normalized ps
    for url in "${urls[@]}"; do
        json=$(normalize_vmess_template "$url") || continue
        ps=$(printf '%s' "$json" | jq -r '.ps // "vmess-ws-tls"')
        normalized="vmess://$(printf '%s' "$json" | base64 | tr -d '\n')"
        valid_urls+=("$normalized"); valid_ps_names+=("$ps"); valid_types+=("vmess")
    done
}

probe_vmess_edge_candidate() {
    local json="$1" edge="$2" template host sni path port
    host=$(printf '%s' "$json" | jq -r .host); sni=$(printf '%s' "$json" | jq -r .sni)
    path=$(printf '%s' "$json" | jq -r .path); port=$(printf '%s' "$json" | jq -r .port)
    # WebSocket upgrade is independent of the proxy protocol's authentication.
    template="vless://probe@${sni}:${port}?security=tls&type=ws&host=$(url_encode_fragment "$host")&sni=$(url_encode_fragment "$sni")&path=$(url_encode_fragment "$path")"
    probe_vless_edge_candidate "$template" "$edge"
}

finalize_generated_urls() {
    local generated_count="${1:-0}"
    local publish_status

    save_generated_urls
    publish_status=$?
    if [ "$publish_status" -ne 0 ]; then
        echo -e "${RED}订阅发布失败；未更新成功结果。${NC}" >&2
        return "$publish_status"
    fi
    echo "---"
    echo -e "${GREEN}共 ${generated_count} 个链接已生成完毕.${NC}"
}

main() {
    local selected_from_manual=0 manual_ready=0 i
    local -a valid_urls=() valid_ps_names=() valid_types=()
    generated_urls=()

    echo -e "${GREEN}=================================================="
    echo -e " 节点优选生成器 (cfy)"
    echo -e " (支持 Cloudflare CDN / Tunnel / Workers 节点)"
    echo -e " "
    echo -e " 作者: byJoey (github.com/byJoey)"
    echo -e " 博客: joeyblog.net"
    echo -e " TG群: t.me/+ft-zI76oovgwNmRh"
    echo -e "==================================================${NC}"
    echo ""

    if [ -n "${CFY_TEMPLATE_FILE:-}" ]; then
        configure_external_workspace file "$CFY_TEMPLATE_FILE" || return 1
    elif [ "${CFY_FORCE_MANUAL:-0}" = 1 ] || [ ! -f "$URL_FILE" ]; then
        read_manual_template || return 1
        configure_external_workspace manual "$MANUAL_TEMPLATE" || return 1
        selected_from_manual=1; manual_ready=1
    fi
    load_source_urls
    local load_status=$?
    if [ "$load_status" -ne 0 ]; then
        echo -e "${RED}读取节点源失败：文件无效、读取期间变化或订阅锁不可用。${NC}" >&2
        return "$load_status"
    fi
    if [ ${#urls[@]} -gt 0 ]; then
        select_vless_template
        select_vmess_template
    fi

    local selected_url selected_type choice
    if [ ${#valid_urls[@]} -gt 0 ] && [ "$selected_from_manual" = 0 ]; then
        echo '请选择节点（回车使用第 1 项）：'
        echo '  0) 手动粘贴其他节点链接'
        for i in "${!valid_ps_names[@]}"; do printf '%3d) %s\n' "$((i+1))" "${valid_ps_names[$i]}"; done
        while true; do
            read -r -p "请输入编号 [0-${#valid_urls[@]}，默认 1]: " choice || return 1
            choice=${choice:-1}
            if [ "$choice" = 0 ]; then selected_from_manual=1; break; fi
            if [[ "$choice" =~ ^[1-9][0-9]{0,5}$ ]] && [ "$choice" -le ${#valid_urls[@]} ]; then
                selected_url=${valid_urls[$((choice-1))]}
                selected_type=${valid_types[$((choice-1))]}
                break
            fi
            echo '编号无效，请重新输入。' >&2
        done
    elif [ "$selected_from_manual" = 0 ]; then
        selected_from_manual=1
    fi
    if [ "$selected_from_manual" = 1 ]; then
        # --manual and the missing-file path have already obtained the link.
        if [ "$manual_ready" = 0 ]; then
            read_manual_template || return 1
            configure_external_workspace manual "$MANUAL_TEMPLATE" || return 1
        fi
        load_source_urls || return 1
        selected_url=$MANUAL_TEMPLATE
        case "$selected_url" in vless://*) selected_type=vless ;; vmess://*) selected_type=vmess ;; esac
    fi

    local base64_part original_json original_ps
    if [ "$selected_type" = "vless" ]; then
        original_ps=$(get_vless_ps "$selected_url")
    else
        base64_part=${selected_url#"vmess://"}
        original_json=$(echo "$base64_part" | base64 -d)
        original_ps=$(echo "$original_json" | jq -r .ps)
    fi
    echo -e "${GREEN}已选择: $original_ps${NC}"

    local ip_source_choice; local use_optimized_ips=false use_custom_edges=false
    local CFY_DEFER_CANDIDATE_LIMIT=1
    local IP_VERSION_SCOPE="both"
    declare -a ip_list isp_list; local num_to_generate=0
    if [ -n "${CFY_EDGE_FILE:-}" ]; then
        load_edge_candidates_from_file "$CFY_EDGE_FILE" || return 1
        use_custom_edges=true
    else
        while true; do
            echo '请选择入口来源（回车使用云优选）：'
            echo '  1) Cloudflare 官方网段（随机生成）'
            echo '  2) 云优选'
            echo '  3) 本地 IP 文件（无需等待云数据源）'
            echo '  0) 取消'
            read -r -p '请输入编号 [0-3，默认 2]: ' ip_source_choice || return 1
            ip_source_choice=${ip_source_choice:-2}
            case "$ip_source_choice" in
                0) return 1 ;;
                3)
                    local edge_file
                    read -r -p '本地入口文件路径: ' edge_file || return 1
                    if load_edge_candidates_from_file "$edge_file"; then
                        use_custom_edges=true; break
                    fi
                    ;;
                2)
                    choose_ip_version_scope || return 1
                    if get_all_optimized_ips; then use_optimized_ips=true; break; fi
                    echo '云数据源暂不可用。可选择 3 使用本地 IP 文件，或选择 1；原结果未修改。' >&2
                    ;;
                1)
                    echo '正在从 Cloudflare 官网获取 IPv4 地址列表...'
                    cloudflare_ips=$(curl -q -fsSL --retry 0 --connect-timeout 3 --max-time 6 https://www.cloudflare.com/ips-v4 2>/dev/null || true)
                    if [ -z "$cloudflare_ips" ]; then
                        echo '官方列表获取失败，可选择 3 使用本地 IP 文件。' >&2; continue
                    fi
                    mapfile -t ip_list <<< "$cloudflare_ips"
                    echo "取得 ${#ip_list[@]} 个 Cloudflare IPv4 地址段。"
                    while true; do
                        read -r -p '请输入生成数量（默认 10）: ' num_to_generate || return 1
                        num_to_generate=${num_to_generate:-10}
                        if [[ "$num_to_generate" =~ ^[1-9][0-9]{0,8}$ ]]; then break; fi
                        echo '请输入有效的正整数。' >&2
                    done
                    break
                    ;;
                *) echo '编号无效，请重新输入。' >&2 ;;
            esac
        done

    fi

    # Prepare candidates before checking the actual template's TLS/WS route.
    if ! $use_optimized_ips && ! $use_custom_edges; then
        local -A seen_candidates=()
        local -a ranges=("${ip_list[@]}") candidates=()
        local range candidate attempts=0 max_attempts=$((num_to_generate * 4 + 32))
        while [ "${#candidates[@]}" -lt "$num_to_generate" ] && [ "$attempts" -lt "$max_attempts" ]; do
            attempts=$((attempts + 1))
            range=${ranges[$((RANDOM % ${#ranges[@]}))]}
            candidate=$(cidr_to_usable_ip "$range") || { echo '官方列表包含无效网段，未更新结果。' >&2; return 1; }
            [[ -z "${seen_candidates[$candidate]+x}" ]] || continue
            seen_candidates[$candidate]=1
            candidates+=("$candidate")
        done
        ip_list=("${candidates[@]}"); isp_list=()
    fi
    screen_edge_candidates "$selected_type" "$selected_url" || return 1
    if $use_optimized_ips; then limit_cloud_candidate_groups; fi
    echo '---'; echo '生成的新节点链接如下：'
    local current_ip isp_group ip_version name_key new_ps generated_url name_prefix
    local -A name_counts=()
    name_prefix="${CFY_NAME_PREFIX:-$original_ps}"
    if $use_optimized_ips; then name_prefix="${CFY_NAME_PREFIX:-$(get_name_prefix "$original_ps")}"; fi
    for ((i=0; i<${#ip_list[@]}; i++)); do
        current_ip=${ip_list[$i]}
        if $use_optimized_ips; then
            ip_version=$(get_edge_ip_version "$current_ip")
            should_include_ip_version "$ip_version" || continue
            isp_group=$(normalize_isp_group "${isp_list[$i]:-}" || true)
            name_key="${isp_group:-generic}-${ip_version}"
            name_counts[$name_key]=$(( ${name_counts[$name_key]:-0} + 1 ))
            new_ps="${name_prefix}-${isp_group:+${isp_group}-}${ip_version}-${name_counts[$name_key]}"
        else new_ps="${name_prefix}-CF$((i+1))"; fi
        if [ "$selected_type" = vless ]; then
            generated_url=$(update_vless_url "$selected_url" "$current_ip" "$new_ps") || return 1
        else
            generated_url=$(update_vmess_url "$original_json" "$current_ip" "$new_ps") || return 1
        fi
        [ -n "$generated_url" ] || return 1
        printf '%s\n' "$generated_url"
        generated_urls+=("$generated_url")
    done
    num_to_generate=${#generated_urls[@]}
    if [ "$num_to_generate" -eq 0 ]; then
        echo -e "${RED}没有可生成的节点，保留原订阅。${NC}" >&2
        return 1
    fi
    finalize_generated_urls "$num_to_generate" || return $?
}

case "${1:-}" in
    -m|--manual)
        [ "$#" -eq 1 ] || { show_help; exit 1; }
        CFY_FORCE_MANUAL=1
        ;;
    -f|--file)
        [ "$#" -eq 2 ] && [ -n "$2" ] || { show_help; exit 1; }
        CFY_TEMPLATE_FILE=$2
        ;;
    -c|--check|--show)
        show_saved_results
        exit $?
        ;;
    -h|--help)
        show_help
        exit 0
        ;;
    --update|--upgrade)
        update_self
        exit $?
        ;;
    "") ;;
    *) show_help; exit 1 ;;
esac

check_deps
main
