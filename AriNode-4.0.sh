#!/usr/bin/env bash
# AriNode 4.0 安装与管理脚本
# 安装后管理命令：ari-node
# 适用：Debian / Ubuntu（systemd，Linux amd64 / arm64）

set -Eeuo pipefail
umask 077
# Python 使用隔离模式。避免环境变量意外影响解析及归档。
unset CDPATH TAR_OPTIONS PYTHONPATH PYTHONHOME ARI_TX_DIR ARI_CERT_CREATED_LIST

REPO="Foxtea267/AriNode"
RELEASE_API_URL="https://api.github.com/repos/${REPO}/releases/latest"
SERVICE="arinode.service"
CONFIG="/etc/arinode/config.json"
CONFIG_DIR="/etc/arinode"
BIN_DIR="/usr/local/bin"
ARINODE_BIN="${BIN_DIR}/arinode"
ANCTL_BIN="${BIN_DIR}/anctl"
MANAGER_BIN="${BIN_DIR}/ari-node"
LEGACY_MANAGER_BIN="${BIN_DIR}/airnode"
MANAGER_CONFIG="/etc/arinode-manager.conf"
BACKUP_DIR="/root/arinode-backups"
DNS_CONFIG="${CONFIG_DIR}/sing_origin.json"
XRAY_DNS_CONFIG="${CONFIG_DIR}/xray_dns.json"
DNS_META="${CONFIG_DIR}/.arinode-dns-manager.json"
CERT_DIR="${CONFIG_DIR}/certs"
SELF_PATH="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || realpath "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")"

# -------------------- 基础函数 --------------------
# 仅用于终端显示，输入提示不插入颜色控制符。
ui_tty() { [[ -t 1 && ${TERM:-} != dumb && -z ${NO_COLOR:-} ]]; }
ui_text() {
    if [[ -n "$1" ]] && ui_tty; then
        printf '\033[%sm%s\033[0m' "$1" "$2"
    else
        printf '%s' "$2"
    fi
}
green()  { ui_text 32 "$*"; printf '\n'; }
yellow() { ui_text 33 "$*"; printf '\n'; }
red()    { { ui_text 31 "$*"; printf '\n'; } >&2; }
blue()   { ui_text 36 "$*"; printf '\n'; }

ui_heading() {
    ui_text "1;${2:-36}" "  $1"
    printf '\n'
    ui_text "${2:-36}" '  ────────────────────────────────────'
    printf '\n'
}
ui_field() {
    printf '  %s  ' "$1"
    ui_text "${3:-}" "$2"
    printf '\n'
}
ui_item() {
    local number
    printf -v number '  %2s.' "$1"
    ui_text '1;97' "$number"
    printf '%s\n' "$2"
}
# 两个汉字或四个英文字符的标签，续行与正文对齐。
ui_note() {
    local tone="$1" line
    ui_text "1;$tone" "  $2"
    ui_text "$tone" "  $3"
    printf '\n'
    shift 3
    for line in "$@"; do
        ui_text "$tone" "        $line"
        printf '\n'
    done
}
ui_main_items() {
    echo
    ui_item 1 "安装 / 初始化节点"
    ui_item 2 "启动节点"
    ui_item 3 "停止节点"
    ui_item 4 "重启节点"
    ui_item 5 "查看运行状态"
    ui_item 6 "查看实时日志"
    ui_item 7 "查看节点配置"
    ui_item 8 "编辑节点配置"
    ui_item 9 "自定义 DNS 解锁 IP"
    ui_item 10 "高级功能"
    ui_item 11 "卸载 $1"
    ui_item 0 "退出"
    echo
}
pause()  { echo; read -e -r -p "  按回车键继续…" _ || true; }

require_root() {
    if [[ ${EUID} -ne 0 ]]; then
        red "请使用 root 用户运行：sudo bash ${0##*/}"
        return 1
    fi
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || {
        red "缺少命令：$1"
        return 1
    }
}

# 管理命令执行有界；日志跟随仍使用原有交互。
systemctl() {
    local limit=120s
    case "${1:-}" in show|is-active|is-enabled|status) limit=10s ;; esac
    command timeout --kill-after=5s "$limit" systemctl "$@"
}
service_active_flag() {
    local state
    state="$(systemctl show "$SERVICE" -p ActiveState --value)" || { red "无法查询 systemd 服务状态。" ; return 1; }
    case "$state" in
        active) printf '1\n' ;;
        inactive|failed) printf '0\n' ;;
        *) red "服务状态暂不可确认：$state"; return 1 ;;
    esac
}
service_stopped() {
    local state
    state="$(systemctl show "$SERVICE" -p ActiveState --value)" || return 1
    [[ "$state" == inactive || "$state" == failed ]]
}
# 拒绝链接、管道、设备及其他用户可写的受管文件。
safe_regular() {
    local owner mode links
    [[ -f "$1" && ! -L "$1" ]] || return 1
    read -r owner mode links < <(stat -c '%u %a %h' -- "$1") || return 1
    [[ "$owner" == 0 && "$links" == 1 && "$mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 0022) == 0 ))
}

check_no_submounts() {
    python3 -I - "$1" <<'PY_MOUNTS'
import sys, re
root=sys.argv[1].rstrip('/')
with open('/proc/self/mountinfo') as f:
    for line in f:
        target=re.sub(r"\\([0-7]{3})", lambda m:chr(int(m[1],8)),line.split()[4])
        if target==root or target.startswith(root+'/'):
            raise SystemExit('拒绝递归处理独立挂载：'+target)
PY_MOUNTS
}
ensure_safe_directory() {
    local dir="$1" canonical
    [[ "$dir" == /* && "$dir" != / ]] || return 1
    canonical="$(realpath -m -- "$dir")" || return 1
    [[ "$canonical" == "$dir" && ( ! -e "$dir" || -d "$dir" ) && ! -L "$dir" ]] || { red "不安全目录：$dir"; return 1; }
    local path="$dir" owner mode
    while [[ "$path" != / ]]; do
        if [[ -e "$path" ]]; then
            read -r owner mode < <(stat -c '%u %a' -- "$path") || return 1
            [[ "$owner" == 0 && "$mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 0022)==0 )) || { red "目录必须由 root 控制且不可被其他用户写入：$path"; return 1; }
        fi
        path="${path%/*}"; path="${path:-/}"
    done
}
check_config_paths() {
    ensure_safe_directory "$CONFIG_DIR" || return 1
    local path
    for path in "$CONFIG" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" "$DNS_META"; do
        [[ ! -L "$path" && ( ! -e "$path" || -f "$path" ) ]] || { red "配置路径异常：$path"; return 1; }
        if [[ -f "$path" ]]; then
            local owner mode links
            read -r owner mode links < <(stat -c '%u %a %h' -- "$path") || return 1
            [[ "$owner" == 0 && "$links" == 1 && "$mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 0022)==0 )) || { red "配置文件归属、链接或权限异常：$path"; return 1; }
        fi
    done
    ensure_safe_directory "$CERT_DIR" && check_no_submounts "$CONFIG_DIR"
}
check_platform() {
    [[ $(uname -s) == Linux ]] || { red "AriNode 管理脚本仅支持 Linux。"; return 1; }
    type -P systemctl >/dev/null 2>&1 || { red "未检测到 systemd/systemctl。"; return 1; }
    require_command timeout || return 1
    systemctl show -p Version --value >/dev/null || { red "无法连接 systemd。"; return 1; }
    case "$(uname -m)" in
        x86_64|amd64|aarch64|arm64) ;;
        *) red "暂不支持当前架构：$(uname -m)"; return 1 ;;
    esac
}

# 记录路径本身，区分原本不存在、被替换和原地修改。不要跟随管理入口的符号链接。
managed_paths_stamp() {
    local path
    for path in "$@"; do
        if [[ -e "$path" || -L "$path" ]]; then
            stat -c '%d:%i:%f:%s:%y:%z' -- "$path" || return 1
        else
            printf '%s\n' absent
        fi
    done
}
paths_unchanged() {
    local baseline="$1" current
    shift
    current="$(managed_paths_stamp "$@")" || return 1
    [[ "$current" == "$baseline" ]] || { red "操作期间受管文件发生变化，已停止写入或删除：$*"; return 1; }
}

check_manager_config_file() {
    local file="$1" owner mode
    [[ -e "$file" || -L "$file" ]] || return 0
    if [[ -L "$file" || ! -f "$file" ]]; then
        red "管理器配置不是普通文件或为符号链接：$file"
        return 1
    fi
    owner="$(stat -c '%u' -- "$file" 2>/dev/null)" || return 1
    mode="$(stat -c '%a' -- "$file" 2>/dev/null)" || return 1
    if [[ "$owner" != 0 || ! "$mode" =~ ^[0-7]{3,4}$ || "$(stat -c '%h' -- "$file")" != 1 ]] || (( (8#$mode & 07177) != 0 )); then
        red "管理器配置必须由 root 所有且权限不宽于 600：$file"
        return 1
    fi
}

load_manager_config() {
    # 旧管理器配置只记录备份目录；固定路径无需执行文件内容。
    if [[ -e "$MANAGER_CONFIG" || -L "$MANAGER_CONFIG" ]]; then
        check_manager_config_file "$MANAGER_CONFIG" || return 1
    fi
}

save_manager_config() {
    local dir tmp
    dir="$(dirname "$MANAGER_CONFIG")"
    mkdir -p "$dir" || return 1
    [[ ! -L "$dir" && ! -L "$MANAGER_CONFIG" ]] || { red "拒绝写入符号链接管理器配置路径。"; return 1; }
    tmp="$(mktemp "$dir/.arinode-manager.XXXXXXXX")" || return 1
    if ! printf 'BACKUP_DIR=%q\n' "$BACKUP_DIR" > "$tmp" || ! chmod 600 "$tmp" ||
       ! paths_unchanged "$1" "$MANAGER_CONFIG" || ! mv -fT -- "$tmp" "$MANAGER_CONFIG"; then
        rm -f -- "$tmp"
        red "保存管理器配置失败。"
        return 1
    fi
}

check_managed_unit() {
    local state fragment dropins execstart user
    state="$(systemctl show "$SERVICE" -p LoadState --value)" || return 1
    # 安装前允许服务尚不存在，菜单中的服务操作必须有可用的单元。
    if [[ ${1:-} == required ]]; then
        case "$state" in
            loaded) ;;
            not-found) red "失败原因：未找到 AriNode 服务"; return 1 ;;
            masked) red "失败原因：AriNode 服务已被屏蔽"; return 1 ;;
            *) red "失败原因：systemd 无法加载 AriNode 服务定义"; return 1 ;;
        esac
    fi
    [[ "$state" == not-found ]] && return 0
    fragment="$(systemctl show "$SERVICE" -p FragmentPath --value)" || return 1
    dropins="$(systemctl show "$SERVICE" -p DropInPaths --value)" || return 1
    execstart="$(systemctl show "$SERVICE" -p ExecStart --value)" || return 1
    user="$(systemctl show "$SERVICE" -p User --value)" || return 1
    [[ "$state" == loaded && "$fragment" == "/etc/systemd/system/$SERVICE" && -z "$dropins" && ( -z "$user" || "$user" == root ) && "$execstart" == *"argv[]=/usr/local/bin/arinode server --config /etc/arinode/config.json ;"* ]] ||
        { red "有效 systemd 服务定义与管理脚本不匹配，拒绝覆盖或卸载。"; return 1; }
}
official_upgrade_lock() {
    local lock="$BIN_DIR/.arinode-upgrade.lock"
    [[ ! -L "$lock" && ( ! -e "$lock" || -f "$lock" ) ]] || return 1
    [[ ! -e "$lock" ]] || safe_regular "$lock" || { red "升级锁文件不安全。"; return 1; }
    exec 8>>"$lock" || return 1
    flock -n 8 || { red "官方升级正在运行，请稍后重试。"; return 1; }
}

check_existing_programs() {
    local file version
    for file in "$ARINODE_BIN" "$ANCTL_BIN"; do
        [[ -e "$file" || -L "$file" ]] || continue
        safe_regular "$file" && [[ -x "$file" ]] &&
            version="$(timeout --kill-after=2s 10s "$file" version 2>/dev/null)" &&
            [[ "$version" =~ ^AriNode[[:space:]][^[:space:]]+ ]] ||
            { red "无法确认程序归属或权限：$file"; return 1; }
    done
}

require_arinode() {
    if [[ ! -x "$ANCTL_BIN" ]] || ! safe_regular "$ANCTL_BIN"; then
        red "尚未安装 AriNode，请先选择菜单 1。"
        return 1
    fi
}

check_backend_version() {
    safe_regular "$ARINODE_BIN" && safe_regular "$ANCTL_BIN" || { red "程序路径或权限异常。"; return 1; }
    [[ -x "$ARINODE_BIN" ]] || { red "找不到 AriNode 主程序：$ARINODE_BIN"; return 1; }
    [[ -x "$ANCTL_BIN" ]] || { red "找不到 AriNode 管理程序：$ANCTL_BIN"; return 1; }
    local version_line anctl_version
    version_line="$(timeout --kill-after=3s 15s "$ARINODE_BIN" version 2>/dev/null)" || return 1
    anctl_version="$(timeout --kill-after=3s 15s "$ANCTL_BIN" version 2>/dev/null)" || return 1
    if [[ ! "$version_line" =~ ^AriNode[[:space:]][^[:space:]]+([[:space:]]|$) ]]; then
        red "无法识别 AriNode 主程序版本。"
        echo "AriNode：${version_line:-无法读取版本}"
        echo "anctl：${anctl_version:-无法读取版本}"
        return 1
    fi
    if [[ "$anctl_version" != "$version_line" ]]; then
        red "AriNode 主程序与 anctl 版本不一致。"
        echo "AriNode：${version_line:-无法读取版本}"
        echo "anctl：${anctl_version:-无法读取版本}"
        echo "请通过官方升级命令修复二进制版本不一致后再使用证书和 DNS 管理。"
        return 1
    fi
    return 0
}

require_interactive_tty() {
    if [[ ! -t 0 ]] || ! ( : </dev/tty >/dev/tty ) 2>/dev/null; then
        red "此操作需要交互式终端（/dev/tty）；请直接在 SSH/终端会话中运行，不要使用无终端管道、CI 或 nohup。"
        return 1
    fi
}

confirm_yes() {
    local prompt="$1" answer
    read -e -r -p "  $prompt [y/N]： " answer || return 1
    [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]
}

confirm_yes_default_yes() {
    local prompt="$1" answer
    read -e -r -p "  $prompt [Y/n]： " answer || return 2
    case "$answer" in
        ""|[Yy]|[Yy][Ee][Ss]) return 0 ;;
        [Nn]|[Nn][Oo]) return 1 ;;
        *) return 2 ;;
    esac
}

# -------------------- 管理命令安装 --------------------
# 只认脚本开头的解释器和标题，不在无关程序的正文中查找标记。
is_manager_script() {
    local first line file="$1" parent owner mode
    # 用户用 ln -sfn 安装的管理入口只做身份核验。卸载始终只移除入口。
    if [[ "$file" == "$MANAGER_BIN" && -L "$file" ]]; then
        [[ "$(stat -c '%u' -- "$file")" == 0 ]] || return 1
        file="$(readlink -e -- "$file")" || return 1
        parent="${file%/*}"
        while [[ -n "$parent" ]]; do
            read -r owner mode < <(stat -c '%u %a' -- "$parent") || return 1
            [[ "$owner" == 0 && "$mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 0022) == 0 )) || return 1
            parent="${parent%/*}"
        done
    fi
    safe_regular "$file" || return 1
    {
        IFS= read -r first || return 1
        IFS= read -r line || return 1
    } < "$file" || return 1
    [[ "$first" == '#!/usr/bin/env bash' || "$first" == '#!/bin/bash' ]] || return 1
    [[ "$line" =~ ^#\ AriNode(\ [0-9]+\.[0-9]+(\.[0-9]+)?)?\ 安装与管理脚本$ ]]
}

install_manager_command() {
    local command_before config_before installed_command
    command_before="$(managed_paths_stamp "$MANAGER_BIN")" || return 1
    config_before="$(managed_paths_stamp "$MANAGER_CONFIG")" || return 1
    check_manager_config_file "$MANAGER_CONFIG" || return 1
    local source_path="$SELF_PATH"
    local draft saved
    if [[ -e "$MANAGER_BIN" || -L "$MANAGER_BIN" ]]; then
        is_manager_script "$MANAGER_BIN" || { red "管理命令路径已被其他程序占用。"; return 1; }
    fi
    if [[ "$source_path" -ef "$MANAGER_BIN" ]]; then
        [[ -x "$source_path" ]] || chmod u+x "$source_path" || return 1
        save_manager_config "$config_before" || return 1
    elif [[ -f "$source_path" && ! -L "$source_path" ]]; then
        draft="$(mktemp "${MANAGER_BIN}.new.XXXXXXXX")" || return 1
        saved="$(mktemp -d /run/arinode-manager.XXXXXX)" || { rm -f -- "$draft"; return 1; }
        if [[ -e "$MANAGER_BIN" ]]; then cp -a -- "$MANAGER_BIN" "$saved/old" || { rm -rf -- "$saved"; rm -f -- "$draft"; return 1; }; fi
        if ! install -m 755 "$source_path" "$draft" || ! bash -n "$draft" || ! paths_unchanged "$command_before" "$MANAGER_BIN" ||
           ! mv -fT -- "$draft" "$MANAGER_BIN"; then rm -f -- "$draft"; rm -rf -- "$saved"; return 1; fi
        installed_command="$(managed_paths_stamp "$MANAGER_BIN")" || { red "无法确认管理命令，恢复材料保留：$saved"; return 1; }
        if ! save_manager_config "$config_before"; then
            if ! paths_unchanged "$installed_command" "$MANAGER_BIN" || ! safe_regular "$MANAGER_BIN" ||
               ! cmp -s -- "$SELF_PATH" "$MANAGER_BIN"; then
                red "无法核实刚安装的管理命令，恢复材料保留：$saved"; return 1
            fi
            if [[ -f "$saved/old" || -L "$saved/old" ]]; then
                if ! cp -a -- "$saved/old" "$draft" || ! paths_unchanged "$installed_command" "$MANAGER_BIN" ||
                   ! mv -fT -- "$draft" "$MANAGER_BIN"; then
                    rm -f -- "$draft"; red "管理命令恢复失败：$saved"; return 1
                fi
            else rm -f -- "$MANAGER_BIN" || { red "管理命令清理失败：$saved"; return 1; }; fi
            rm -rf -- "$saved"; return 1
        fi
        rm -rf -- "$saved"
    else
        red "无法从当前执行方式复制管理脚本。请先将脚本保存到本地，再运行 bash AriNode-4.0.sh"
        return 1
    fi
    # 仅清理可明确识别的旧版 AriNode 管理脚本，避免全文 grep 误删其他程序。
    if is_manager_script "$LEGACY_MANAGER_BIN"; then
        yellow "检测到旧版 AriNode 管理脚本：$LEGACY_MANAGER_BIN；正在清理旧别名。"
        rm -f -- "$LEGACY_MANAGER_BIN" || yellow "旧管理别名删除失败，请核对文件权限。"
    fi
    green "管理命令安装成功，以后输入 ari-node 即可打开自定义菜单；官方 arinode 命令保持不变。"
}

# -------------------- Xboard 协议 / TLS / 证书配置 --------------------
# 依据 Xboard 普通节点 UniProxy v1 返回的协议/TLS 字段，并在运行时核对当前 AriNode 二进制版本；
# 先判定 Security（None/TLS/REALITY），再按实际内核、协议版本和传输组合决定普通证书需求。
configure_tls_certificates() {
    local config_file="$1" panel_url="${2:-}" mode="${3:-initial}" binary_path="${4:-$ARINODE_BIN}"
    local version_line backend_version
    version_line="$(timeout --kill-after=3s 15s "$binary_path" version 2>/dev/null)" || { red "无法读取 AriNode 版本，不能安全执行 TLS / 证书配置。"; return 1; }
    if [[ "$version_line" =~ ^AriNode[[:space:]]([^[:space:]]+)([[:space:]]|$) ]]; then
        backend_version="${BASH_REMATCH[1]}"
    else
        red "AriNode 版本输出格式无法识别：${version_line}"
        return 1
    fi
    ARINODE_PANEL_TOKEN="${ARINODE_PANEL_TOKEN:-}" python3 -I - "$config_file" "$panel_url" "$mode" "$binary_path" "$backend_version" "${5:-}" <<'PY_TLS_SETUP'
import hashlib, ipaddress, json, os, pathlib, re, shutil, ssl, subprocess, sys, tempfile, time, urllib.error, urllib.parse, urllib.request
def ui_tint(text, code):
    if code and sys.stdout.isatty() and os.environ.get("TERM") != "dumb" and not os.environ.get("NO_COLOR"):
        return f"\033[{code}m{text}\033[0m"
    return str(text)

def ui_item(number, label):
    print("  " + ui_tint(f"{number:>2}.", "1;97") + label)

def ui_heading(label):
    print(ui_tint("  " + label, "1;36"))
    print(ui_tint("  ────────────────────────────────────", "36"))
class SameOriginRedirect(urllib.request.HTTPRedirectHandler):
 def redirect_request(self,req,fp,code,msg,headers,newurl):
  a,b=urllib.parse.urlsplit(req.full_url),urllib.parse.urlsplit(newurl)
  if (a.scheme,a.hostname,a.port)!=(b.scheme,b.hostname,b.port): raise ValueError('面板跳转到不同来源，拒绝请求')
  return super().redirect_request(req,fp,code,msg,headers,newurl)
config_path = pathlib.Path(sys.argv[1])
panel_url = (sys.argv[2] or '').rstrip('/')
run_mode = sys.argv[3]
env_token = os.environ.get('ARINODE_PANEL_TOKEN', '')
cert_root = pathlib.Path('/etc/arinode/certs')


def node_options(node):
    if 'Options' in node:
        if not isinstance(node['Options'], dict):
            raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")} 的 Options 不是对象。')
        return node['Options']
    return node


def node_api(node):
    api = node.get('ApiConfig')
    if api is not None:
        if not isinstance(api, dict):
            raise RuntimeError(f'节点 {node.get("NodeID", "?")} 的 ApiConfig 不是对象。')
        return api
    return node


def node_field(node, key, default=None):
    return node.get(key,default) if key == 'Panel' else node_api(node).get(key,default)


def ask(prompt, default=None):
    # Python 程序通过 Bash heredoc 传入，STDIN 已被 Python 源码占用。
    # 所有交互输入必须从真实终端 /dev/tty 读取。
    try:
        with open('/dev/tty', 'r', encoding='utf-8', buffering=1) as tty:
            sys.stdout.write(prompt)
            sys.stdout.flush()
            value = tty.readline()
    except OSError as exc:
        raise RuntimeError(f'无法打开控制终端 /dev/tty：{exc}。此操作必须在交互式终端运行，不能通过无终端管道、CI 或 nohup 执行。')

    if value == '':
        raise RuntimeError('终端输入已结束，无法读取用户选择')

    value = value.strip()
    return value if value else default


# 证书名只在当前节点的 TLS / 协议字段和节点地址内查找。
# 不搜索 HTTP Host、插件、路由、面板地址及 REALITY 的伪装目标。
SNI_KEYS = ("server_name", "serverName", "sni", "SNI", "servername",
            "server_name_indication", "serverNameIndication")
TLS_KEYS = ("tls_settings", "tlsSettings", "tls")


def name_metadata(key, value):
    # 嵌套名称只是证书提示，不能代替顶层 tls 开关或 REALITY 参数。
    if key not in TLS_KEYS or not isinstance(value, dict):
        return False
    for k, v in value.items():
        if k in SNI_KEYS and (v is None or isinstance(v, str)):
            continue
        if k in ("allow_insecure", "allowInsecure") and type(v) is bool:
            continue  # 嵌套的宽松验证标志不改变后端的顶层校验策略。
        if k == "alpn" and (isinstance(v, str) or (isinstance(v, list) and all(isinstance(x, str) for x in v))):
            continue
        return False
    return True


def nested_tls(data):
    return any(isinstance(data.get(key), dict) and any(data[key].get(k) for k in TLS_KEYS)
               for key in ("protocol_settings", "protocolSettings"))


def node_hostname(value):
    import re
    if not isinstance(value, str) or not value or len(value) > 320:
        return ""
    name = value.strip().lower()
    if not name or not name.isascii() or any(ord(c) < 33 or ord(c) == 127 for c in name):
        return ""
    if any(c in name for c in "/\\?#@%"):
        return ""
    try:
        return str(ipaddress.ip_address(name))
    except ValueError:
        pass
    if ":" in name:
        try:
            addr = urllib.parse.urlsplit("//" + name)
            if not addr.hostname or name.endswith(":") or addr.port == 0:
                return ""
            name = addr.hostname
        except ValueError:
            return ""
    if name.endswith("."):
        name = name[:-1]
    try:
        return str(ipaddress.ip_address(name))
    except ValueError:
        pass
    if len(name) > 253 or "." not in name or name.rsplit(".", 1)[-1].isdigit():
        return ""
    if all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", x) for x in name.split(".")):
        return name
    return ""


def is_ip_name(name):
    try:
        ipaddress.ip_address(name)
        return True
    except ValueError:
        return False


def panel_names(data):
    proto = str(data.get("protocol") or data.get("node_type") or "").lower()
    keys = ("protocol_settings", "protocolSettings", proto + "_settings", proto + "Settings")
    roots = [data] + [data[k] for k in keys if isinstance(data.get(k), dict)]

    def find_name(obj, depth=0):
        if not isinstance(obj, dict) or depth > 4:
            return ""
        for key in SNI_KEYS:
            name = node_hostname(obj.get(key))
            if name:
                return name
        for key in TLS_KEYS:
            name = find_name(obj.get(key), depth + 1)
            if name:
                return name
        return ""

    for root in roots:
        for key in TLS_KEYS:
            name = find_name(root.get(key))
            if name:
                return name, name
        for key in SNI_KEYS:
            name = node_hostname(root.get(key))
            if name:
                return name, name
    # 地址是 IP 时仍保留文件证书的 IP SAN 检查，但优先使用明确给出的域名。
    address = ""
    for root in roots:
        for key in ("host", "address", "domain", "server", "cert_domain", "certDomain"):
            name = node_hostname(root.get(key))
            if name and not is_ip_name(name):
                return "", name
            address = address or name
    cert = data.get("cert_config")
    if isinstance(cert, dict):
        name = node_hostname(cert.get("domain"))
        if name and not is_ip_name(name):
            return "", name
    return "", address


def same_endpoint(primary, extra):
    return (primary.get("protocol") and all(primary.get(k) == extra.get(k)
            for k in ("protocol", "server_port", "version", "tls", "network")))


def reserve_listener(used, node_id, protocol, data, listen="::"):
    """只比较同批节点的入站监听，不比较转发目标、跳跃端口或 ACME 验证端口。"""
    port = data["server_port"]
    if protocol == "shadowsocks":
        nets = ("TCP", "UDP")
    elif protocol in ("hysteria", "hysteria2", "hy2", "tuic"):
        nets = ("UDP",)
    elif protocol == "mieru":
        nets = (str(data.get("transport") or "tcp").strip().upper(),)
    else:
        nets = ("TCP",)
    try:
        bind = ipaddress.ip_address(str(listen or "::").strip("[]"))
    except ValueError:
        raise ValueError(f"节点 {node_id} 的监听地址不是有效的 IP 地址。") from None
    bind = getattr(bind, "ipv4_mapped", None) or bind
    label = {"shadowsocks": "Shadowsocks", "tuic": "TUIC", "hysteria": "Hysteria"}.get(protocol, protocol)
    for old_port, old_nets, old_ip, old_id, old_label in used:
        if port != old_port:
            continue
        other = ipaddress.ip_address(old_ip)
        if bind != other and not (bind.is_unspecified or other.is_unspecified):
            continue
        if bind.version != other.version and "::" not in (str(bind), str(other)):
            continue
        shared = [n for n in nets if n in old_nets]
        if shared:
            raise ValueError(f"端口冲突：节点 {old_id}（{old_label}，{old_ip}）与节点 {node_id}（{label}，{bind}）"
                             f"同时监听 {'/'.join(shared)} {port}。请在 Xboard 更改其中一个节点的服务端口"
                             "（server_port）后重试。正式配置未修改。")
    used.append([port, nets, str(bind), node_id, label])


def check_payload(obj,nid):
    if obj.get("node_id") is not None and (type(obj["node_id"]) is not int or obj["node_id"]!=int(nid)):
        raise ValueError("面板响应节点 ID 不匹配或类型错误")
    port=obj.get("server_port")
    if type(port) is not int or not 1<=port<=65535:
        raise ValueError("面板 server_port 必须为 1–65535 的整数")
    for k in ("tls","version","up_mbps","down_mbps"):
        if obj.get(k) is not None and type(obj[k]) is not int:
            raise ValueError("面板 "+k+" 必须为 JSON 整数")
    for k in ("protocol","network","server_name","host","cipher","server_key","transport"):
        if obj.get(k) is not None and not isinstance(obj[k],str):
            raise ValueError("面板 "+k+" 必须为字符串")
    if obj.get("network") and (obj["network"]!=obj["network"].strip() or not obj["network"].strip()):
        raise ValueError("面板 network 包含额外空格")
    if obj.get("tls") not in (None,0,1,2):
        raise ValueError("面板 tls 只能是 0、1 或 2")
    if obj.get("protocol") in ("shadowsocks","ss"):
        cipher=(obj.get("cipher") or "").strip()
        if not cipher: raise ValueError("Shadowsocks 缺少 cipher")
        if cipher.startswith("2022-") and not (obj.get("server_key") or "").strip():
            raise ValueError("Shadowsocks 2022 缺少 server_key")
    cert=obj.get("cert_config")
    if cert is None: return
    if not isinstance(cert,dict): raise ValueError("cert_config 必须是对象")
    for key in ("cert_mode","mode","domain","cert_file","key_file","cert_content","key_content","dns_provider","email"):
        if cert.get(key) is not None and not isinstance(cert[key],str):
            raise ValueError("cert_config."+key+" 必须为字符串")
    env=cert.get("dns_env")
    if env is not None and (not isinstance(env,dict) or any(not isinstance(v,str) or "\x00" in v or not k or "=" in k or "\x00" in k for k,v in env.items())):
        raise ValueError("cert_config.dns_env 必须为有效的字符串映射")

def fetch_node_config(base, token, node_id, node_type):
    # 普通服务器 Token 必须使用 UniProxy v1，并携带 node_type；机器模式 v2 不在本脚本支持范围。
    parsed=urllib.parse.urlsplit(base)
    if parsed.scheme not in ('http','https') or not parsed.hostname or parsed.username is not None or parsed.password is not None or '?' in base or '#' in base or any(c.isspace() or ord(c)<32 or ord(c)==127 for c in base):
        raise RuntimeError('面板地址无效')
    query = urllib.parse.urlencode({'token': token, 'node_id': str(node_id), 'node_type': node_type})
    url = base.rstrip('/') + '/api/v1/server/UniProxy/config?' + query
    req = urllib.request.Request(url, headers={'Accept': 'application/json', 'User-Agent': 'AriNode-Manager/4.0'})
    import signal
    def expire(*_): raise TimeoutError('面板查询超时')
    previous=signal.signal(signal.SIGALRM,expire)
    signal.setitimer(signal.ITIMER_REAL,40)
    try:
        with urllib.request.build_opener(SameOriginRedirect()).open(req, timeout=25) as response:
            raw = response.read(4 * 1024 * 1024 + 1)
            if response.length and len(raw)<=4*1024*1024: raise ValueError("HTTP 响应提前结束")
        if len(raw) > 4 * 1024 * 1024:
            raise RuntimeError('Xboard 节点配置响应超过 4 MiB')
        obj = json.loads(raw.decode('utf-8'))
    except urllib.error.HTTPError as e:
        raise RuntimeError(f'Xboard UniProxy API 返回 HTTP {e.code}')
    except urllib.error.URLError:
        raise RuntimeError('无法连接 Xboard UniProxy API') from None
    except Exception as e:
        raise RuntimeError(f'读取 Xboard 节点配置失败或超时（{type(e).__name__}）') from None
    finally:
        signal.setitimer(signal.ITIMER_REAL,0)
        signal.signal(signal.SIGALRM,previous)
    if isinstance(obj,dict) and isinstance(obj.get('data'),(dict,str)) and not obj.get('protocol'):
        raise RuntimeError('普通节点后端要求顶层返回协议配置，不支持仅返回 data 包装。')
    data = obj
    if not isinstance(data, dict):
        raise RuntimeError('Xboard UniProxy API 返回内容不是 JSON 对象')
    if str(data.get('status', '')).lower() == 'fail':
        raise RuntimeError('Xboard 拒绝读取节点配置')
    # 至少应包含一个协议参数；空对象不作为“无 TLS”处理。
    known = {'tls', 'tls_settings', 'tlsSettings', 'reality_settings', 'realitySettings', 'protocol_settings', 'protocolSettings', 'version', 'server_name', 'cert_config', 'network', 'cipher', 'transport', 'up_mbps', 'down_mbps', 'host', 'server_port', 'routes', 'base_config', 'congestion_control', 'zero_rtt_handshake', 'padding_scheme'}
    has_protocol_identity = any(str(data.get(k) or '').strip() for k in ('protocol', 'node_type', 'type'))
    if not any(k in data for k in known) and not has_protocol_identity:
        raise RuntimeError('Xboard 返回的节点配置缺少 TLS/协议字段及 protocol/node_type 标识，拒绝猜测')
    check_payload(data,node_id)
    return data


def environment_value(name):
    if not name:
        return ''
    value = os.environ.get(name, '')
    # ApiKeyEnv may be exported only to the running AriNode systemd process.
    try:
        result = subprocess.run(['systemctl', 'show', 'arinode', '--property=MainPID', '--value'], capture_output=True, text=True, timeout=5, check=True)
        pid = int(result.stdout.strip())
        raw = pathlib.Path(f'/proc/{pid}/environ').read_bytes()
        prefix = name.encode() + b'='
        for item in raw.split(b'\0'):
            if item.startswith(prefix):
                actual=item[len(prefix):].decode('utf-8', errors='strict')
                if value and value!=actual: raise RuntimeError("当前终端与 systemd 凭据不一致")
                return actual
    except PermissionError as exc:
        print(f'警告：无权读取 AriNode systemd 进程环境变量 {name!r}：{exc}', file=sys.stderr)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired, ValueError, FileNotFoundError):
        pass
    except Exception as exc:
        print(f'警告：读取 AriNode systemd 进程环境变量 {name!r} 失败：{exc}', file=sys.stderr)
    return ''


def panel_binding(cfg, node):
    panel_name = str(node.get('Panel') or '').strip()
    if panel_name:
        matches = [p for p in (cfg.get('Panels') or []) if isinstance(p, dict) and p.get('Name') == panel_name]
        if len(matches) != 1:
            raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")} 引用的 Panel={panel_name!r} 无法唯一匹配 Panels。')
        panel = matches[0]
        base = str(panel.get('ApiHost') or '').rstrip('/')
        token = str(panel.get('ApiKey') or '')
        env_name = str(panel.get('ApiKeyEnv') or '').strip()
        if not token and env_name:
            token = environment_value(env_name)
        if not base or not token:
            raise RuntimeError(f'Panel {panel_name!r} 缺少有效 ApiHost 或 ApiKey/ApiKeyEnv；AriNode 后端不会回退使用 Nodes[].ApiKey。')
        return base, token
    api = node_api(node)
    base = str(api.get('ApiHost') or api.get('APIHost') or '').rstrip('/')
    token = str(api.get('ApiKey') or api.get('APIKey') or '')
    if not token and panel_url and base==panel_url.rstrip('/'): token=env_token
    if not base or not token:
        raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")} 缺少 ApiHost 或 ApiKey。')
    return base, token


def _ss_plugin_certificate_info(data, settings):
    """AriNode 的 Shadowsocks 入站不实现 Xboard plugin/plugin_opts。"""
    plugin = settings.get('plugin', data.get('plugin'))
    disabled=('', 'none', 'null', 'off', 'false', '0')
    options=settings.get('plugin_opts',data.get('plugin_opts'))
    if str(plugin or '').strip().lower() not in disabled or str(options or '').strip() not in ('','{}','[]'):
        raise RuntimeError(
            'Shadowsocks 含插件或插件参数；本管理脚本尚不支持将 Xboard Shadowsocks plugin '
            '转换为 AriNode 入站配置，拒绝生成无法运行的节点。'
        )
    return False, 'Shadowsocks 原生模式（无需普通 TLS 证书）'


def _core_type(value):
    value = str(value or '').strip().lower()
    if value in ('', 'sing', 'singbox', 'sing-box'):
        return 'sing'
    if value == 'xray':
        return 'xray'
    return value


def _resolve_node_core(node, cfg):
    cores = cfg.get('Cores') or []
    options = node_options(node)
    core_name = str(options.get('CoreName') or '').strip()
    if core_name:
        matches = [c for c in cores if isinstance(c, dict) and str(c.get('Name') or '').strip() == core_name]
        if len(matches) != 1:
            raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")} 的 CoreName={core_name!r} 无法唯一匹配 Cores。')
        matched_type = _core_type(matches[0].get('Type'))
        explicit_type = _core_type(options.get('Core')) if options.get('Core') else ''
        if explicit_type and explicit_type != matched_type:
            raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")} 的 Core={explicit_type} 与 CoreName={core_name} 对应的 {matched_type} 冲突。')
        return matched_type
    return _core_type(options.get('Core') or 'sing')


def tls_info(node, data, cfg):
    """按本管理脚本当前实现的 Xboard/AriNode API 与 Core 兼容规则判断。"""
    # UniProxy 普通节点的 Go 解码器直接读取顶层字段。
    for key in ('protocol_settings','protocolSettings'):
        nested=data.get(key)
        if isinstance(nested,dict):
            for field in ('tls','version','tls_settings','tlsSettings','network','cert_config','plugin','plugin_opts'):
                if name_metadata(field, nested.get(field)):
                    continue
                if field in nested and nested[field] is not None and data.get(field)!=nested[field]:
                    raise RuntimeError(f'请将 {key}.{field} 按后端要求返回到顶层，并保持值一致。')
    if data.get('certConfig') and not data.get('cert_config'):
        raise RuntimeError('请使用顶层 cert_config，AriNode 不读取 certConfig。')
    if (data.get('tlsSettings') is not None and data.get('tls_settings') is not None
            and data['tlsSettings'] != data['tls_settings']
            and not (data.get('tls') != 2 and data['tls_settings'] == {}
                     and name_metadata('tlsSettings', data['tlsSettings']))):
        raise RuntimeError('tlsSettings 和 tls_settings 冲突。')
    settings=data

    aliases = {'ss': 'shadowsocks', 'hy2': 'hysteria', 'hysteria2': 'hysteria', 'v2ray': 'vmess'}
    protocol = aliases.get(str(node_field(node, 'NodeType') or '').strip().lower(), str(node_field(node, 'NodeType') or '').strip().lower())
    api_protocol_raw = str(data.get('protocol') or data.get('node_type') or data.get('type') or '').strip().lower()
    api_protocol = aliases.get(api_protocol_raw, api_protocol_raw)
    if not protocol:
        protocol = api_protocol
    elif api_protocol and api_protocol != protocol:
        raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")} 配置协议 {protocol!r} 与 Xboard API 返回 {api_protocol!r} 不一致。')
    if not protocol:
        raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")} 无法确认 Xboard 协议类型。')

    configured_core = _resolve_node_core(node, cfg)
    if configured_core not in ('sing', 'xray'):
        raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")} 使用的 Core={configured_core!r} 不属于本脚本管理的 Sing-box/Xray 双内核。')
    if protocol in ('shadowsocks','mieru') and data.get('tls'):
        raise ValueError(protocol+' 入站不支持普通 TLS')
    if protocol=='hysteria' and str(node_field(node,'NodeType')).lower()=='hysteria2' and data.get('version')!=2:
        raise ValueError('节点配置为 Hysteria 2，但面板版本不匹配')
    tls_value = data.get('tls')
    if protocol in ('vmess','vless') and tls_value is None and (data.get('tls_settings') or data.get('tlsSettings') or data.get('cert_config') or nested_tls(data)):
        raise RuntimeError('面板返回了 TLS 或证书参数但缺少 tls 开关，请明确返回 0、1 或 2。')
    for field in ('tls_settings','tlsSettings'):
        t=data.get(field)
        if t is None: continue
        if not isinstance(t,dict): raise RuntimeError(f'{field} 必须为对象。')
        for key in ('server_name','private_key','short_id','dest'):
            if t.get(key) is not None and not isinstance(t[key],str): raise ValueError(field+'.'+key+' 须为字符串')
        if t.get('allow_insecure') is not None and type(t['allow_insecure']) is not bool:
            raise RuntimeError(f'{field}.allow_insecure 必须为 JSON 布尔值。')
    tls_settings = data['tlsSettings'] if data.get('tlsSettings') is not None else (data.get('tls_settings') or {})

    # Xboard VMess/VLESS 的 tls 缺省在 AriNode Go 结构体中为 0；
    # Trojan 的 Go 解析器明确默认 TLS，只有显式 tls 字段才覆盖。
    security = None
    if protocol in ('vmess', 'vless', 'trojan'):
        security = tls_value
        if security is None:
            security = 1 if protocol == 'trojan' else 0
        if security not in (0, 1, 2):
            raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")} 的 {protocol.upper()} TLS 模式无效：{security}')
        if protocol == 'vmess' and security == 2:
            raise RuntimeError(
                f'节点 {node_field(node, "NodeID", "?")}：Xboard 官方 VMess 订阅生成不提供 Reality；'
                'AriNode 即使能解析部分 Reality 字段，也不能保证客户端配置一致。请将 VMess 改为 TLS 或关闭 TLS。'
            )
        if protocol == 'trojan' and security == 2:
            raise RuntimeError('Xboard Trojan 不支持本脚本管理的 REALITY 组合，请使用标准 TLS。')
        if protocol == 'trojan' and security == 0:
            raise RuntimeError(
                f'节点 {node_field(node, "NodeID", "?")}：Xboard 官方 Trojan 订阅按标准 TLS 生成客户端配置，'
                '但 AriNode 后端会按 tls=0 关闭服务端 TLS；前后端不一致，拒绝继续。'
            )

    server_name, verify_name = panel_names(data)
    allow_insecure = tls_settings.get('allow_insecure') is True
    if protocol == 'vmess' and allow_insecure:
        # Xboard General::buildVmess() emits tls + SNI, but not allowInsecure.
        # Do not let AriNode auto-select a self-signed certificate for this subscription.
        print('  注意：Xboard 官方 VMess 订阅不下发 allowInsecure；将按严格证书校验处理，要求受信任证书。')
        allow_insecure = False
    version = settings.get('version', data.get('version'))
    if version in ('', None): version = None
    transport = str(data.get('network') or (data.get('transport') if protocol=='mieru' else None) or 'tcp').strip().lower() or 'tcp'
    if not data.get('network') and str(data.get('transport') or '').lower() in ('xhttp','splithttp'):
        raise RuntimeError('AriNode 需要顶层 network 字段才能识别 XHTTP。')

    # XHTTP/splithttp 在 AriNode Selector 中会从未命名 Sing-box 自动回退到 Xray。
    # 显式 CoreName 的命名 Sing-box 不允许该自动回退，按后端规则报错。
    effective_core = configured_core
    if configured_core == 'sing' and protocol in ('vmess', 'vless') and transport in ('xhttp', 'splithttp'):
        if str(node_options(node).get('CoreName') or '').strip():
            raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")} 使用命名 Sing-box Core，AriNode 不会为该 Core 自动回退 Xray；XHTTP 不受此配置支持。')
        effective_core = 'xray'

    # 按本管理脚本当前支持的 AriNode Xray/Sing-box 协议与传输组合进行校验。
    if effective_core == 'xray':
        if protocol not in ('vmess', 'vless', 'trojan', 'shadowsocks'):
            raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")}：AriNode Xray 不支持 {protocol} 入站。')
        if protocol in ('vmess', 'vless') and transport not in ('tcp', 'ws', 'grpc', 'httpupgrade', 'xhttp', 'splithttp'):
            raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")}：AriNode Xray {protocol.upper()} 不支持 {transport} 传输。')
        if protocol == 'trojan' and transport not in ('tcp', 'ws', 'grpc'):
            raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")}：AriNode Xray Trojan 仅支持 TCP / WebSocket / gRPC，当前为 {transport}。')
    else:
        if protocol in ('vmess', 'vless') and transport not in ('tcp', 'ws', 'grpc', 'httpupgrade', 'http', 'h2'):
            raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")}：Sing-box {protocol.upper()} 不支持 {transport}；XHTTP 已按 AriNode 规则自动转交 Xray。')
        if protocol == 'trojan' and transport not in ('tcp', 'ws', 'grpc', 'httpupgrade', 'http', 'h2'):
            raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")}：Sing-box Trojan 不支持 {transport} 传输。')

    if protocol == 'shadowsocks':
        need, label = _ss_plugin_certificate_info(data, settings)
    elif protocol in ('vmess', 'vless', 'trojan'):
        if security == 2:
            private_key = tls_settings.get('private_key')
            short_id = tls_settings.get('short_id') or ''
            reality_sni = tls_settings.get('server_name') or ''
            if reality_sni!=reality_sni.strip(): raise ValueError("REALITY server_name 包含空白")
            server_port = tls_settings.get('server_port')
            if not isinstance(private_key,str) or not re.fullmatch(r'[A-Za-z0-9_-]{43}',private_key):
                raise RuntimeError('REALITY 需要有效的 32 字节 base64url private_key。')
            port = int(server_port) if re.fullmatch(r'[0-9]{1,5}',str(server_port)) else 0
            if 'xver' in tls_settings and not re.fullmatch(r'[012]',str(tls_settings['xver'])):
                raise ValueError("REALITY xver 无效")
            # Xray Reality permits an empty shortId; a non-empty value must be
            # hexadecimal and no longer than 16 characters.
            short_id_valid = len(short_id) <= 16 and len(short_id) % 2 == 0 and re.fullmatch(r'[0-9a-fA-F]*', short_id) is not None
            if not private_key or not short_id_valid or not valid_domain(reality_sni) or not 1 <= port <= 65535:
                raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")} 的 {protocol.upper()} REALITY 参数无效：需要 private_key、server_name、有效 server_port；short_id 可为空，否则须为 0–16 位偶数长度十六进制。')
            need, label = False, f'{protocol.upper()} REALITY（无需普通证书）'
        elif security == 1:
            need, label = True, f'{protocol.upper()} + TLS'
        else:
            need, label = False, f'{protocol.upper()}（面板关闭 TLS）'
    elif protocol == 'hysteria':
        if version not in (1, '1', 2, '2'):
            raise RuntimeError(
                f'节点 {node_field(node, "NodeID", "?")} 的 Xboard Hysteria version 缺失或无效：{version!r}。'
                'Xboard 订阅在 version 缺失时默认按 HY2 生成，而 AriNode API 会把 0 按 HY1 解析；'
                '为避免服务端/客户端协议不一致，必须在面板明确选择 HY1 或 HY2。'
            )
        if version in (1, '1'):
            up = settings.get('up_mbps', data.get('up_mbps'))
            down = settings.get('down_mbps', data.get('down_mbps'))
            if type(up) is not int or type(down) is not int or up<=0 or down<=0:
                raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")} 按 HY1 处理，但缺少有效的正数 up_mbps / down_mbps。')
            label = 'Hysteria 1（HY1）'
        else:
            label = 'Hysteria 2（HY2）'
        need = True
    elif protocol == 'tuic':
        if version not in (None, 0, '0', 5, '5'):
            raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")} TUIC 版本不支持：{version!r}；AriNode 仅支持 TUIC v5。')
        need, label = True, 'TUIC v5'
    elif protocol == 'anytls':
        need, label = True, 'AnyTLS'
    elif protocol == 'mieru':
        if transport not in ('tcp', 'udp'):
            raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")} 的 Mieru transport={transport!r} 无效；AriNode 仅支持 TCP / UDP。')
        need, label = False, 'Mieru（无需普通证书）'
    else:
        raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")} 的协议 {protocol!r} 不在当前 AriNode 支持列表中。')

    # If allow_insecure is enabled, AriNode's persistent auto self-signed
    # certificate is valid for this panel policy even when SNI is omitted.
    # Do not silently turn allow_insecure off merely because server_name is empty.

    cert = data.get('cert_config')
    if cert is None: cert={}
    if not isinstance(cert, dict):
        raise RuntimeError('面板 cert_config 不是对象。')
    for field in ('cert_mode','mode'):
        if cert.get(field) is not None and not isinstance(cert[field],str):
            raise RuntimeError(f'cert_config.{field} 须为字符串。')
    panel_mode = str(cert.get('cert_mode') or cert.get('mode') or '').strip().lower()
    raw_port=cert.get('http_port')
    if raw_port is not None:
        p=str(raw_port).strip()
        if p and (not re.fullmatch(r'[0-9]+',p) or int(p)>65535):
            raise ValueError("面板 http_port 无效")
    return (protocol, label, need, server_name, verify_name, allow_insecure, cert, panel_mode, transport, effective_core)


def valid_domain(value, allow_wildcard=False, allow_ip=False):
    value = (value or '').strip().lower().rstrip('.')
    if '://' in value or '/' in value or ' ' in value:
        return False
    wildcard = value.startswith('*.')
    if wildcard:
        if not allow_wildcard:
            return False
        value = value[2:]
    try:
        ipaddress.ip_address(value.strip('[]'))
        return allow_ip and not wildcard
    except ValueError:
        pass
    if ':' in value or len(value) > 253 or '.' not in value:
        return False
    labels = value.split('.')
    return all(1 <= len(x) <= 63 and re.fullmatch(r'[a-z0-9](?:[a-z0-9-]*[a-z0-9])?', x) for x in labels)


def resolve_arinode_path(value):
    path = pathlib.Path(str(value))
    return path if path.is_absolute() else (pathlib.Path('/etc/arinode') / path)


def _dns_name_matches(pattern, hostname):
    pattern = str(pattern or '').strip().lower().rstrip('.')
    hostname = str(hostname or '').strip().lower().rstrip('.')
    try:
        pattern = pattern.encode('idna').decode('ascii')
        hostname = hostname.encode('idna').decode('ascii')
    except UnicodeError:
        return False
    if pattern.startswith('*.'):
        suffix = pattern[2:]
        return hostname.endswith('.' + suffix) and hostname.count('.') == suffix.count('.') + 1
    return pattern == hostname


def certificate_covers(decoded, server_name):
    name = str(server_name or '').strip().strip('[]').rstrip('.')
    if not name:
        return True
    try:
        target_ip = ipaddress.ip_address(name)
    except ValueError:
        target_ip = None
    san = decoded.get('subjectAltName', ()) or ()
    if target_ip is not None:
        for kind, value in san:
            if kind == 'IP Address':
                try:
                    if ipaddress.ip_address(value) == target_ip:
                        return True
                except ValueError:
                    pass
        return False
    dns_sans = [value for kind, value in san if kind == 'DNS']
    return any(_dns_name_matches(value, name) for value in dns_sans)


def decode_certificate_public(cert_path):
    # Parse typed GeneralName values, not the ambiguous human-readable openssl output.
    try:
        decoded=ssl._ssl._test_decode_cert(str(cert_path))
    except (AttributeError, OSError, ValueError, ssl.SSLError) as exc:
        raise ValueError("无法解析证书的结构化 SAN") from exc
    decoded['subjectAltName']=tuple((kind,value) for kind,value in decoded.get('subjectAltName',()) if kind in ('DNS','IP Address') and '\x00' not in value)
    return decoded


def validate_pair(cert_path, key_path, server_name=''):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(str(cert_path), str(key_path), password="")
    # AriNode rejects expired/not-yet-valid panel content certificates when
    # publishing them; check the same validity window before completing setup.
    decoded = decode_certificate_public(cert_path)
    now = time.time()
    not_before = ssl.cert_time_to_seconds(decoded['notBefore'])
    not_after = ssl.cert_time_to_seconds(decoded['notAfter'])
    if now < not_before or now >= not_after:
        raise ValueError('证书当前不在有效期内')
    if server_name and not certificate_covers(decoded, server_name):
        raise ValueError(f'证书 SAN 不覆盖客户端校验名称 {server_name!r}')


def domain_covers(cert_domain, server_name):
    cert_domain = str(cert_domain or '').strip().lower().rstrip('.')
    server_name = str(server_name or '').strip().lower().rstrip('.')
    if not cert_domain or not server_name:
        return True
    if cert_domain == server_name:
        return True
    if cert_domain.startswith('*.'):
        suffix = cert_domain[1:]
        return server_name.endswith(suffix) and server_name.count('.') == cert_domain.count('.')
    return False


def panel_cert_status(node_id, cert, mode, allow_insecure, server_name='', verify_name='', protocol=''):
    mode = str(mode or '').strip().lower()

    if mode in ('self-signed', 'selfsigned'):
        raise RuntimeError(
            f'节点 {node_id} 的面板 cert_mode={mode} 不符合 AriNode 源码要求；'
            'AriNode 接受 self，不接受 self-signed。请在 Xboard 中修正后再部署。'
        )

    if mode == 'none':
        print('  Xboard 明确未提供面板证书；按 AriNode 源码行为保留本地 CertConfig，接下来由管理脚本配置本地证书。')
        return False

    if mode not in ('http', 'dns', 'self', 'file', 'content', 'auto'):
        raise RuntimeError(
            f'节点 {node_id} 的面板 cert_mode={mode!r} 暂不支持；拒绝静默忽略。'
        )

    if mode == 'auto':
        # AriNode node.prepareNodeOptions ignores panel cert_mode=auto and keeps
        # the local Options.CertConfig. Therefore continue to validate the local
        # CertConfig; allow_insecure alone does not prove a certificate exists.
        print('  Xboard cert_mode=auto：AriNode 保留本地 CertConfig；继续检查本地证书模式，不能仅凭 allow_insecure 推断已配置证书。')
        return False

    domain = str(
        cert.get('domain') or server_name or ''
    ).strip()
    cert_file = str(cert.get('cert_file') or '').strip()
    key_file = str(cert.get('key_file') or '').strip()

    if mode == 'self' and protocol == 'vmess':
        raise RuntimeError(
            f'节点 {node_id} 使用 VMess；Xboard 官方 VMess 订阅不下发 allowInsecure，'
            '不能依赖自签证书。请改用受信任的 HTTP-01/DNS-01 证书或已有证书。'
        )

    if mode in ('http', 'dns', 'self'):
        if not domain:
            raise RuntimeError(
                f'节点 {node_id} 的面板证书模式为 {mode}，但 domain 和 TLS SNI 均为空；'
                '请在 Xboard 填写证书域名或 TLS server_name。'
            )
        if not valid_domain(domain, allow_wildcard=(mode in ('dns', 'self')), allow_ip=(mode == 'self')):
            raise RuntimeError(
                f'节点 {node_id} 的证书域名无效：{domain!r}；'
                'HTTP-01 不接受 IP/通配符；DNS-01 不接受 IP；self 模式可使用 IP 或 *.example.com。'
            )
        expected_name = verify_name or server_name
        if expected_name and not domain_covers(domain, expected_name):
            raise RuntimeError(
                f'节点 {node_id} 的证书域名 {domain!r} 不覆盖客户端校验名称 {expected_name!r}；'
                '请让 cert_config.domain 与 SNI/节点地址一致，或使用能覆盖该名称的通配符域名。'
            )

    # AriNode itself derives ACME paths for http/dns and creates a persistent
    # self-signed pair for self when both paths are omitted. Requiring paths
    # here would reject valid panel configurations accepted by the Go backend.
        if mode in ("http","dns") and any(c in str(cert.get("email") or "") for c in ("/","\\","\x00","\r","\n")):
            raise ValueError("ACME 邮箱包含非法路径字符")
    if bool(cert_file) != bool(key_file):
        raise RuntimeError(
            f'节点 {node_id} 的面板证书只填写了 cert_file 或 key_file 其中一个；'
            '两者必须同时填写，或同时留空交由 AriNode 自动生成路径。'
        )

    if cert_file and key_file and mode in ("http","dns","self","file"):
        cp,kp=map(resolve_arinode_path,(cert_file,key_file))
        if cp.resolve()==kp.resolve() or (cp.exists() and kp.exists() and cp.samefile(kp)):
            raise ValueError("证书与私钥不能指向同一个文件")
        if any((mode!="file" and q.is_symlink()) or (q.exists() and not q.is_file()) for q in (cp,kp)):
            raise ValueError("证书或私钥路径不是独立普通文件")
        if mode!="file" and any(q.resolve()!=q or cert_root.resolve() not in q.resolve().parents or
                (q.exists() and q.stat().st_nlink!=1) for q in (cp,kp)):
            raise ValueError("面板自动写入的证书路径须位于受管证书目录内，或留空使用后端默认路径")
    if mode == 'file':
        if not cert_file or not key_file:
            raise RuntimeError(
                f'节点 {node_id} 的面板 file 证书模式缺少 cert_file/key_file。'
            )
        cp, kp = resolve_arinode_path(cert_file), resolve_arinode_path(key_file)
        if not cp.is_file() or not kp.is_file():
            raise RuntimeError(
                f'节点 {node_id} 的面板 file 证书路径在本机不存在：'
                f'{cert_file} / {key_file}'
            )
        try:
            validate_pair(cp, kp, (verify_name or server_name or domain) if not allow_insecure else '')
        except Exception as exc:
            raise RuntimeError(
                f'节点 {node_id} 的面板 file 证书/私钥无法配对：{exc}'
            )

    elif mode == 'content':
        cert_pem = cert.get('cert_content')
        key_pem = cert.get('key_content')
        if not cert_pem or not key_pem:
            raise RuntimeError(
                f'节点 {node_id} 的面板 content 证书缺少 cert_content 或 key_content。'
            )
        with tempfile.TemporaryDirectory(prefix='arinode-panel-cert-check-') as td:
            cp = pathlib.Path(td) / 'cert.pem'
            kp = pathlib.Path(td) / 'key.pem'
            cp.write_text(str(cert_pem), encoding='utf-8')
            kp.write_text(str(key_pem), encoding='utf-8')
            try:
                validate_pair(cp, kp, (verify_name or server_name or domain) if not allow_insecure else '')
            except Exception as exc:
                raise RuntimeError(
                    f'节点 {node_id} 的面板 content 证书/私钥无法配对：{exc}'
                )

    elif mode == 'self':
        if not allow_insecure:
            print('  警告：面板 self 模式生成自签证书；严格校验客户端必须预先信任该证书，否则 TLS 连接会失败。')
        if cert_file and key_file:
            cp, kp = resolve_arinode_path(cert_file), resolve_arinode_path(key_file)
            if cp.exists() != kp.exists():
                raise RuntimeError(f'节点 {node_id} 的面板 self 证书和私钥只存在一个文件，拒绝覆盖。')
            if cp.is_file() and kp.is_file():
                try:
                    validate_pair(cp, kp, (verify_name or server_name or domain) if not allow_insecure else '')
                except Exception as exc:
                    raise RuntimeError(
                        f'节点 {node_id} 的面板 self 证书/私钥无法配对：{exc}'
                    )

    elif mode in ('http', 'dns'):
        if cert_file and key_file:
            # If one path exists without its pair, ACME would overwrite it.
            cp, kp = resolve_arinode_path(cert_file), resolve_arinode_path(key_file)
            if cp.exists() != kp.exists():
                raise RuntimeError(f'节点 {node_id} 的面板 {mode} 证书和私钥只存在一个文件，拒绝覆盖。')
            if cp.is_file() and kp.is_file():
                try:
                    validate_pair(cp, kp, (verify_name or server_name or domain) if not allow_insecure else '')
                except Exception as exc:
                    raise RuntimeError(
                        f'节点 {node_id} 的面板 {mode} 证书/私钥无法配对：{exc}'
                    )
        if mode == 'http':
            if not int(str(cert.get("http_port") or "").strip() or "0"):
                print('  HTTP-01 未指定端口，AriNode 将使用默认 TCP 80。')
        else:
            provider = (
                cert.get('dns_provider') or ''
            )
            dns_env = cert.get('dns_env') or {}
            if not provider or not isinstance(dns_env, dict) or not dns_env:
                raise RuntimeError(
                    f'节点 {node_id} 的面板 DNS-01 配置缺少 dns_provider 或 dns_env。'
                )
            if any(not isinstance(k,str) or not isinstance(v,str) or not k.strip() or not v.strip() for k, v in dns_env.items()):
                raise RuntimeError(f'节点 {node_id} 的 DNS-01 环境变量包含空 KEY/VALUE。')
            check_lego_dns(provider,dns_env)

    print(
        f'  面板证书配置已通过 AriNode 兼容性检查：{mode}'
        + (f'，域名：{domain}' if domain else '')
        + ('（证书路径由 AriNode 自动生成）' if mode in ('http', 'dns', 'self') and not cert_file else '')
    )
    return True

def check_lego_dns(provider,values):
    if not isinstance(provider,str) or not re.fullmatch(r'[a-z0-9_-]+',provider):
        raise ValueError("DNS 服务商名称无效")
    if not isinstance(values,dict) or not values or any(not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*',k) or not isinstance(v,str) or not v.strip() or '\0' in v for k,v in values.items()):
        raise ValueError("DNS 凭据为空或格式错误")
    if provider=='cloudflare':
        has_token=any(values.get(k) for k in ('CF_DNS_API_TOKEN','CLOUDFLARE_DNS_API_TOKEN','CF_DNS_API_TOKEN_FILE','CLOUDFLARE_DNS_API_TOKEN_FILE'))
        if not has_token and not (any(k in values for k in ('CF_API_KEY','CLOUDFLARE_API_KEY','CF_API_KEY_FILE','CLOUDFLARE_API_KEY_FILE')) and any(k in values for k in ('CF_API_EMAIL','CLOUDFLARE_EMAIL','CF_API_EMAIL_FILE','CLOUDFLARE_EMAIL_FILE'))):
            raise ValueError("Cloudflare 缺少 DNS API Token 或完整的全局密钥与邮箱")
    if provider=='alidns' and any(k not in values and k+'_FILE' not in values for k in ('ALICLOUD_ACCESS_KEY_ID','ALICLOUD_ACCESS_KEY_SECRET')):
        raise ValueError("AliDNS 缺少 AccessKey ID 或 Secret")

def ui_transport(protocol, data, transport):
    # 仅格式化向导文案。原生 UDP 协议不依赖面板的 network 字段。
    if protocol in ("tuic", "hysteria"):
        return "UDP"
    if protocol == "shadowsocks":
        return "TCP / UDP"
    if protocol == "mieru":
        name = (data.get("transport") or "tcp").lower()
        return {"tcp": "TCP", "udp": "UDP"}.get(name, "未知")
    if protocol == "anytls" or transport == "tcp":
        return "TCP"
    return transport or "面板默认"


def configure_one(node, data, info, cfg):
    node_id = int(node_field(node, 'NodeID', '?') or 0)
    protocol, label, need, server_name, verify_name, allow_insecure, panel_cert, panel_mode, transport, effective_core = info
    options = node_options(node)
    print(ui_tint(f'\n  节点 {node_id}  {label}', '1;36'))
    print(f'  传输方式  {ui_transport(protocol, data, transport)}')
    print('  TLS 证书  ' + ('需要' if need else '无需普通证书'))
    core_changed = False
    if effective_core != _resolve_node_core(node, cfg):
        print(ui_tint('  提示  AriNode 将按 Selector 规则为 XHTTP/splithttp 使用 Xray。','36'))
        options['Core'] = effective_core
        cores = cfg.setdefault('Cores', [])
        if not any(isinstance(c, dict) and _core_type(c.get('Type')) == 'xray' for c in cores):
            cores.append({'Type': 'xray'})
        core_changed = True
    if not need:
        if panel_mode not in ('','none','auto') or panel_cert.get('cert_content') or panel_cert.get('cert_file'):
            print('警告：该入站无需普通证书，AriNode 会忽略面板证书字段。请核对面板。',file=sys.stderr)
        print('  跳过证书配置。')
        return core_changed

    if panel_mode:
        if panel_cert_status(node_id, panel_cert, panel_mode, allow_insecure, server_name, verify_name, protocol):
            print('  证书由 Xboard 面板管理，本脚本不覆盖。')
            return core_changed

    existing = options.get('CertConfig') or {}
    if not isinstance(existing, dict):
        existing = {}
    existing_mode = str(existing.get('CertMode') or existing.get('cert_mode') or 'auto').strip().lower()
    force_reconfigure = False
    if protocol == 'vmess' and existing_mode == 'self':
        answer = ask(f'  节点 {node_id} 使用 VMess。现有自签证书（CertConfig=self）\n  无法通过 Xboard 官方订阅的严格校验。\n  是否改为受信任证书配置？[Y/n]： ', 'y')
        if answer.lower() not in ('y', 'yes'):
            raise RuntimeError(f'节点 {node_id} 保留 CertConfig=self 会导致 VMess 客户端证书校验失败；已停止。')
        print('  已选择替换不兼容的 VMess self 证书配置。')
        force_reconfigure = True
    if not force_reconfigure and existing_mode in ('file', 'http', 'dns', 'self'):
        prompt = (f'  已有本地证书模式 {existing_mode}，首次初始化可保留。\n  是否重新配置？[y/N]： '
                  if run_mode == 'initial' else f'  已有本地证书模式 {existing_mode}，是否重新配置？[y/N]： ')
        if ask(prompt, 'n').lower() not in ('y', 'yes'):
            existing_domain = str(existing.get('CertDomain') or existing.get('cert_domain') or '').strip()
            expected_name = verify_name or server_name
            if existing_mode in ('http', 'dns', 'self'):
                if not existing_domain:
                    if not expected_name:
                        raise RuntimeError(f'节点 {node_id} 本地 CertConfig={existing_mode} 缺少 CertDomain，且面板未提供 SNI/节点校验名称。')
                    existing_domain = expected_name
                    existing['CertDomain'] = existing_domain
                    options['CertConfig'] = existing
                    core_changed = True
                if not valid_domain(existing_domain, allow_wildcard=(existing_mode in ('dns','self')), allow_ip=(existing_mode=='self' and allow_insecure)):
                    raise RuntimeError(f'节点 {node_id} 本地 CertConfig={existing_mode} 的 CertDomain 无效：{existing_domain!r}。')
                if expected_name and not domain_covers(existing_domain, expected_name):
                    raise RuntimeError(f'节点 {node_id} 现有证书域名 {existing_domain!r} 不覆盖客户端校验名称 {expected_name!r}。')
                if existing_mode == 'dns':
                    provider = str(existing.get('Provider') or '').strip()
                    dns_env = existing.get('DNSEnv') or {}
                    if not provider or not isinstance(dns_env,dict) or not dns_env or any(not str(k).strip() or not str(v).strip() for k,v in dns_env.items()):
                        raise RuntimeError(f'节点 {node_id} 本地 CertConfig=dns 缺少有效 Provider 或 DNSEnv。')
                    check_lego_dns(provider,dns_env)
                if existing_mode == 'http':
                    try: http_port=int(existing.get('HTTPPort') or 0)
                    except (TypeError,ValueError): raise RuntimeError(f'节点 {node_id} 本地 CertConfig=http 的 HTTPPort 无效。')
                    if not 0 <= http_port <= 65535: raise RuntimeError(f'节点 {node_id} 本地 CertConfig=http 的 HTTPPort 超出 0–65535。')
                if existing_mode == 'self' and not allow_insecure:
                    try:
                        ipaddress.ip_address(existing_domain.strip('[]'))
                        raise RuntimeError(f'节点 {node_id} 本地 CertMode=self 使用 IP，但 AriNode 本地自签生成器写入 DNS SAN；严格校验客户端无法按 IP SAN 验证。')
                    except ValueError:
                        pass
            cert_file = str(existing.get('CertFile') or '')
            key_file = str(existing.get('KeyFile') or '')
            if not cert_file or not key_file:
                raise RuntimeError(f'节点 {node_id} 本地 CertConfig={existing_mode}，但 CertFile/KeyFile 不完整。')
            existing_cert_path = resolve_arinode_path(cert_file)
            existing_key_path = resolve_arinode_path(key_file)
            if existing_cert_path.exists() != existing_key_path.exists():
                raise RuntimeError(f'节点 {node_id} 本地证书与私钥只存在一个文件；拒绝覆盖。')
            if existing_mode == 'file' or (existing_cert_path.exists() and existing_key_path.exists()):
                if not existing_cert_path.is_file() or not existing_key_path.is_file():
                    raise RuntimeError(f'节点 {node_id} 本地证书路径不存在：{cert_file} / {key_file}')
                validate_pair(existing_cert_path, existing_key_path, (expected_name or existing_domain or '') if not allow_insecure else '')
            print(f'  已明确选择保留现有本地证书配置（{existing_mode}）。')
            return core_changed
        print(f'  已选择重新配置；旧的 CertConfig={existing_mode} 将由本次新配置替换。')
    elif existing_mode == 'auto' and allow_insecure:
        if run_mode == 'initial':
            print('  首次初始化检测到 CertConfig=auto 且面板允许自签；保留 AriNode auto 模式。')
            return core_changed
        if ask('  当前为 auto 模式，面板允许自签。\n  是否改为显式证书？[y/N]： ', 'n').lower() not in ('y', 'yes'):
            print('  保留 AriNode auto 自签模式。')
            return core_changed

    default_domain = verify_name or server_name
    if server_name:
        print('  面板 SNI  ' + server_name)
    elif default_domain:
        print('  面板未设置 SNI，当前节点提供的校验名称为 ' + default_domain)
    if not allow_insecure:
        print(ui_tint('  注意  面板要求验证证书。请使用受信任的证书，\n        否则节点可能无法启动。','33'))
        choices = '1-4'
    else:
        print(ui_tint('  提示  面板允许跳过校验，可选 0 保留 auto 自签模式。','36'))
        choices = '0-4'
    ui_heading("证书方式")
    ui_item(1, "HTTP-01 自动申请")
    print(ui_tint("     域名须指向本机，公网 TCP 80 须能访问验证服务。", "36"))
    ui_item(2, "DNS-01 自动申请（Cloudflare / AliDNS 等）")
    print(ui_tint("     需提供 DNS 服务商的 API 凭据，无需开放 80 端口。", "36"))
    ui_item(3, "自签名证书")
    print(ui_tint("     Xboard 的 VMess 订阅需受信任证书，请选 1、2 或 4。" if protocol == "vmess" else
                  "     严格校验时，客户端须事先信任该证书。", "36"))
    ui_item(4, "使用已有证书和私钥文件")
    print(ui_tint("     请填写配套证书和私钥的绝对路径。", "36"))
    if allow_insecure:
        ui_item(0, "保留 auto，由 AriNode 自动自签")
    while True:
        choice = ask('  请选择 [1]：', '1')
        if choice in ('1', '2') and server_name and is_ip_name(default_domain):
            print('  面板 SNI 为 IP，自动申请需要域名。请选用已有 IP 证书，或先在 Xboard 设置 TLS 的 server_name。')
            continue
        break
    if choice == '0':
        if not allow_insecure:
            raise RuntimeError(f'节点 {node_id} 不允许跳过证书校验，不能使用 auto 自签模式')
        options.pop('CertConfig', None)
        print('  保留 auto 模式。')
        return True
    if choice not in ('1', '2', '3', '4'):
        raise RuntimeError(f'节点 {node_id} 的证书方式选择无效（允许：{choices}）')

    expected_name = default_domain
    if choice in ('1', '2') and is_ip_name(default_domain):
        print('  面板只返回了 IP。请手动填写域名，并确认客户端使用该域名作为 SNI。')
        expected_name = default_domain = ''
    if not default_domain:
        print('  面板未返回可用的证书域名，请填写当前节点的域名，或在 Xboard 设置 TLS 的 server_name。')
    while True:
        domain = ask(f'  请输入节点 {node_id} 的证书域名 [{default_domain or "必填"}]：', default_domain)
        if not domain:
            print('  证书域名不能为空，请重新输入。按 Ctrl+C 可取消。')
            continue
        if not valid_domain(domain, allow_wildcard=(choice in ('2', '3', '4')), allow_ip=(choice in ('3', '4'))):
            print('  域名无效。HTTP-01 不支持 IP 或通配符，DNS-01 不支持 IP。请重新输入。')
            continue
        if expected_name and not domain_covers(domain, expected_name):
            print(f'  证书域名未覆盖客户端校验名称 {expected_name}，请重新输入。')
            continue
        break
    if choice == '3' and not allow_insecure:
        try:
            ipaddress.ip_address(domain.strip('[]'))
            raise RuntimeError('当前 AriNode 本地 CertMode=self 生成器将 IP 写入 DNS SAN；严格校验客户端无法按 IP SAN 验证。请改用已有证书（file）或受信任的域名证书。')
        except ValueError:
            pass
        print('  注意：客户端严格校验自签证书；请确保客户端预先信任该自签证书及其 SAN。')

    # Build a clean CertConfig for the selected mode. Preserve only the
    # explicit SNI policy flag; do not carry stale HTTP/DNS/email fields
    # from an incompatible previous mode into the new configuration.
    cert_cfg = {'CertDomain': domain}
    if 'RejectUnknownSni' in existing:
        cert_cfg['RejectUnknownSni'] = bool(existing.get('RejectUnknownSni'))

    # AriNode 的 http/dns/self/file 模式都要求 CertFile 和 KeyFile；仅写 CertMode 会启动失败。
    panel_identity = (panel_url or str(node.get('Panel') or node.get('ApiHost') or 'local')).rstrip('/')
    identity_hash = hashlib.sha256(panel_identity.encode('utf-8')).hexdigest()[:12]
    generation = str(time.time_ns())
    target = cert_root / str(node_id) / identity_hash / generation
    if any(p.is_symlink() for p in (cert_root, cert_root / str(node_id), target.parent)): raise RuntimeError("证书目录存在符号链接")
    target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(target.parent, 0o700)
    journal=os.environ.get("ARI_CERT_CREATED_LIST")
    if not journal:
        raise RuntimeError("缺少证书目录事务记录")
    target.mkdir(mode=0o700)
    try:
        info=target.lstat()
        with open(journal,"a",encoding="utf-8") as stream:
            stream.write(f"{target}|{info.st_dev}:{info.st_ino}\n")
            stream.flush()
            os.fsync(stream.fileno())
    except BaseException:
        try: target.rmdir()
        except OSError: pass
        raise
    cert_path = target / 'fullchain.pem'
    key_path = target / 'privkey.pem'
    cert_cfg['CertFile'] = str(cert_path)
    cert_cfg['KeyFile'] = str(key_path)

    if choice == '1':
        port = ask('  HTTP-01 验证端口 [80]：', '80')
        if not port.isdigit() or not 1 <= int(port) <= 65535:
            raise RuntimeError('HTTP-01 端口必须是 1–65535')
        email = ask('  ACME 通知邮箱（可留空）：', '')
        cert_cfg.update({'CertMode': 'http', 'HTTPPort': int(port)})
        if email:
            cert_cfg['Email'] = email
        # 域名和端口预检仅用于提示，限制外部命令等待时间。
        try:
            if shutil.which("getent") and subprocess.run(["getent","ahosts","--",domain],timeout=5,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL).returncode:
                print("  警告：暂时无法解析证书域名，请核对 A/AAAA 记录。")
            if shutil.which("ss"):
                result=subprocess.run(["ss","-ltn"],capture_output=True,text=True,timeout=5)
                if re.search(r'[:.]'+re.escape(port)+r'\s',result.stdout):
                    print(f"  警告：当前 TCP {port} 已被监听，HTTP-01 可能发生冲突。")
        except (OSError,subprocess.TimeoutExpired):
            print("  域名或端口预检未完成，请在申请前核对。",file=sys.stderr)
    elif choice == '2':
        email = ask('  证书通知邮箱（可留空）：', '')
        ui_heading("DNS 服务商")
        ui_item(1, "Cloudflare")
        ui_item(2, "AliDNS")
        ui_item(3, "其他服务商（手动输入环境变量）")
        provider_choice = ask('  请选择 [1]：', '1')
        if provider_choice == '1':
            provider = 'cloudflare'
            dns_env = {'CLOUDFLARE_DNS_API_TOKEN': ask('  Cloudflare API Token：', '')}
        elif provider_choice == '2':
            provider = 'alidns'
            dns_env = {
                'ALICLOUD_ACCESS_KEY_ID': ask('  AliDNS AccessKey ID：', ''),
                'ALICLOUD_ACCESS_KEY_SECRET': ask('  AliDNS AccessKey Secret：', '')
            }
        elif provider_choice == '3':
            provider = ask('  DNS Provider 名称：', '').strip().lower()
            if not provider or not re.fullmatch(r'[A-Za-z0-9_-]+', provider):
                raise RuntimeError('DNS Provider 名称无效')
            dns_env = {}
            print('  每行输入 KEY=VALUE（明文显示），空行结束。')
            while True:
                line = ask('  DNS 环境变量：', '')
                if not line:
                    break
                if '=' not in line:
                    print('  格式错误，应为 KEY=VALUE')
                    continue
                key, value = line.split('=', 1)
                key = key.strip()
                if not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', key) or not value:
                    print('  KEY 或 VALUE 无效，请重新输入。')
                    continue
                dns_env[key] = value
        else:
            raise RuntimeError('不支持的 DNS 服务商选项')
        if not dns_env or any(not value for value in dns_env.values()):
            raise RuntimeError('DNS-01 至少需要有效的 DNS API 凭据')
        check_lego_dns(provider,dns_env)
        cert_cfg.update({'CertMode': 'dns', 'Provider': provider, 'DNSEnv': dns_env})
        if email:
            cert_cfg['Email'] = email
    elif choice == '3':
        if protocol == 'vmess':
            raise RuntimeError('Xboard 官方 VMess 订阅不下发 allowInsecure；不能为 VMess 选择自签证书，请使用受信任证书。')
        if not allow_insecure:
            print('  警告：自签证书不受公共 CA 信任；除非客户端已手动信任该证书，否则严格校验会失败。')
        cert_cfg['CertMode'] = 'self'
    elif choice == '4':
        source_cert = pathlib.Path(ask('  已有证书 fullchain.pem 路径：', ''))
        source_key = pathlib.Path(ask('  已有私钥 privkey.pem 路径：', ''))
        if not source_cert.is_absolute() or not source_key.is_absolute() or not source_cert.is_file() or not source_key.is_file():
            raise RuntimeError('请填写存在的证书和私钥绝对路径')
        temp_cert = target / '.fullchain.pending'
        temp_key = target / '.privkey.pending'
        try:
            shutil.copyfile(source_cert, temp_cert)
            shutil.copyfile(source_key, temp_key)
            os.chmod(temp_cert, 0o600); os.chmod(temp_key, 0o600)
            validate_pair(temp_cert, temp_key, (expected_name or domain) if not allow_insecure else '')
            os.replace(temp_cert, cert_path)
            os.replace(temp_key, key_path)
        except Exception:
            for pending in (temp_cert, temp_key, cert_path, key_path):
                try: pending.unlink()
                except FileNotFoundError: pass
            try: target.rmdir()
            except OSError: pass
            raise
        cert_cfg.update({'CertMode': 'file', 'CertFile': str(cert_path), 'KeyFile': str(key_path)})

    if any(c in cert_cfg.get("Email","") for c in ("/","\\","\0","\n","\r")):
        raise ValueError("ACME 邮箱包含非法路径字符")
    options['CertConfig'] = cert_cfg
    print(f'  已为节点 {node_id} 写入本地 CertConfig：{cert_cfg.get("CertMode")} / {domain}')
    return True


def guarded_replace(temp,path):
 tx=os.environ.get('ARI_TX_DIR')
 path=pathlib.Path(path)
 if tx:
  import hashlib
  directory=pathlib.Path(tx);base=path.name
  previous=directory/base
  if (directory/(base+'.present')).is_file():
   if path.is_symlink() or not path.is_file() or path.read_bytes()!=previous.read_bytes(): raise ValueError('原文件已发生外部修改：'+base)
  elif (directory/(base+'.absent')).is_file():
   if path.exists() or path.is_symlink(): raise ValueError('原文件已发生外部修改：'+base)
  else: raise ValueError('事务缺少原文件快照：'+base)
  digest=hashlib.sha256(pathlib.Path(temp).read_bytes()).hexdigest()
  fd,mark=tempfile.mkstemp(dir=directory,prefix='.expected.')
  with os.fdopen(fd,'w') as f:f.write(digest+'\n');f.flush();os.fsync(f.fileno())
  os.replace(mark,directory/(base+'.expected'))
 os.replace(temp,path)

def save_config(data):
    fd, temp_name = tempfile.mkstemp(prefix='.arinode-config-', dir=str(config_path.parent))
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as f:
            json.dump(data, f,allow_nan=False, ensure_ascii=False, indent=2)
            f.write('\n')
            f.flush()
            os.fsync(f.fileno())
        os.chmod(temp_name, 0o600)
        guarded_replace(temp_name, config_path)
    finally:
        if os.path.exists(temp_name):
            os.unlink(temp_name)


def main():
    binary_path = pathlib.Path(sys.argv[4])
    expected_backend_version = sys.argv[5]
    if not binary_path.is_file() or not os.access(binary_path, os.X_OK):
        raise RuntimeError(f'找不到可执行的 AriNode 主程序：{binary_path}')
    version_result = subprocess.run([str(binary_path), 'version'], capture_output=True, text=True, timeout=15)
    version_match = re.match(r'AriNode\s+(\S+)', (version_result.stdout or '').strip())
    if version_result.returncode != 0 or not version_match or version_match.group(1) != expected_backend_version:
        raise RuntimeError(f'无法确认 AriNode 二进制版本，或其版本在 TLS 配置启动前发生变化；预期 {expected_backend_version}，实际 {(version_result.stdout or version_result.stderr).strip()!r}')
    if not config_path.is_file():
        raise RuntimeError(f'找不到配置文件：{config_path}')
    cfg = json.loads(config_path.read_text(encoding='utf-8'))
    nodes = cfg.get('Nodes') or []
    if not isinstance(nodes, list) or not nodes:
        raise RuntimeError('配置文件中没有 Nodes 节点列表')

    registry = pathlib.Path(sys.argv[6]) if len(sys.argv) > 6 and sys.argv[6] else None
    listeners = json.loads(registry.read_text()) if registry and registry.exists() else []
    changed = False
    checked = 0
    for node in nodes:
        node_id = int(node_field(node, 'NodeID') or 0)
        node_type = str(node_field(node, 'NodeType') or '').strip().lower()
        if not node_id or not node_type:
            raise RuntimeError('节点配置缺少 NodeID 或 NodeType')
        if node_api(node).get("MachineID") or any(p.get("Name")==node.get("Panel") and p.get("MachineID") for p in cfg.get("Panels",[])):
            raise ValueError("不能使用普通节点接口核对机器凭据，原配置未修改。")
        base, token = panel_binding(cfg, node)
        if not base or not token:
            raise RuntimeError(f'节点 {node_id} 缺少面板地址或 Token，无法安全识别 TLS')
        print(f'正在查询节点 {node_id} 的 UniProxy 协议/TLS 配置（不显示 Token）……')
        api_node_type = {'hysteria2': 'hysteria', 'hy2': 'hysteria', 'ss': 'shadowsocks', 'v2ray': 'vmess'}.get(node_type, node_type)
        data = fetch_node_config(base, token, node_id, api_node_type)
        info = tls_info(node, data, cfg)
        reserve_listener(listeners, node_id, info[0], data, node_options(node).get("ListenIP"))
        if registry:
            registry.write_text(json.dumps(listeners))
            # 仅在当前节点缺少名称时，采用本轮首次协议查询的提示。
            previous = registry.with_name("panel-hint.json")
            if previous.is_file():
                hint = json.loads(previous.read_text())
                previous.unlink()
                if (info[2] and not info[3] and (not info[4] or is_ip_name(info[4]))
                        and hint.get("id") == node_id and same_endpoint(data, hint)):
                    explicit, fallback = panel_names(hint)
                    if fallback and not is_ip_name(fallback):
                        info = info[:3] + (explicit, fallback) + info[5:]
        checked += 1
        changed = configure_one(node, data, info, cfg) or changed

    if changed:
        save_config(cfg)
        print(ui_tint('\n  TLS 与证书配置已保存。','32'))
        print('  如选择 HTTP-01 或 DNS-01，AriNode 将在启动时申请证书并管理续期。')
    else:
        print('\n所有节点的证书配置均已保留或无需普通 TLS 证书。')
    print(f'已检查节点：{checked}')

try:
    main()
except KeyboardInterrupt:
    print('\n用户取消。', file=sys.stderr)
    sys.exit(130)
except Exception as exc:
    print('证书配置失败：' + str(exc), file=sys.stderr)
    sys.exit(1)
PY_TLS_SETUP
}

# 只把包含有效 Nodes 节点定义的 JSON 视为已初始化配置。
# 空文件/空对象/空 Nodes 视为未配置；非空损坏配置不自动覆盖。
arinode_config_state() {
    local config_result=0
    python3 -I - "${1:-$CONFIG}" <<'PY_ARINODE_CONFIG_STATE' || config_result=$?
import json, pathlib, sys, urllib.parse, math, re, ipaddress
def finite_float(v):
    n=float(v)
    if not math.isfinite(n): raise ValueError("非有限 JSON 数值")
    return n
def unique_pairs(pairs):
    result={}
    for key,value in pairs:
        if key in result: raise ValueError("重复配置字段："+key)
        result[key]=value
    return result
def invalid_constant(value):
    raise ValueError("无效数值："+value)
p=pathlib.Path(sys.argv[1])
if p.is_symlink() or (p.exists() and not p.is_file()):
    print("配置路径不是普通文件。", file=sys.stderr)
    raise SystemExit(2)
if not p.exists() or p.stat().st_size == 0:
    raise SystemExit(10)
try:
    raw=p.read_text(encoding="utf-8")
    if not raw.strip(" \t\r\n"): raise SystemExit(10)
    cfg=json.loads(raw,object_pairs_hook=unique_pairs,parse_constant=invalid_constant,parse_float=finite_float)
except Exception as exc:
    print("config.json 解析失败："+str(exc), file=sys.stderr)
    raise SystemExit(2)
if cfg is None or cfg == {}:
    raise SystemExit(10)
if not isinstance(cfg,dict):
    print("config.json 根节点必须是对象。", file=sys.stderr)
    raise SystemExit(2)
nodes=cfg.get("Nodes",[])
if not isinstance(nodes,list):
    print("Nodes 必须是数组。", file=sys.stderr)
    raise SystemExit(2)
machines=cfg.get("Machines",[])
if not isinstance(machines,list): raise SystemExit(2)
if "AllowEmpty" in cfg and type(cfg["AllowEmpty"]) is not bool: raise SystemExit(2)

PLACEHOLDER_HOSTS={"example.com", "example.net", "example.org", "example.invalid"}
PLACEHOLDER_KEYS={
    "token", "your-token", "your-api-key", "your-server-token",
    "replace_with_xboard_server_token", "replace-with-xboard-server-token",
    "replace_with_token", "replace-with-token", "changeme", "change-me",
    "xxxxxxxx", "xxxx", "<token>", "<your-token>",
}

def host_is_placeholder(host):
    host=(host or "").lower().rstrip(".")
    return host in PLACEHOLDER_HOSTS or any(host.endswith("."+d) for d in PLACEHOLDER_HOSTS)

def valid_panel_url(value):
    try:
        u=urllib.parse.urlsplit(str(value or "").strip())
        return u.scheme.lower() in ("http","https") and bool(u.hostname) and not u.netloc.endswith(":") and chr(92) not in value and not (u.username is not None or u.password is not None or "?" in value or "#" in value or any(c.isspace() or ord(c)<32 or ord(c)==127 for c in value)) and (u.port is None or 1<=u.port<=65535), (u.hostname or "")
    except Exception:
        return False, ""

def placeholder_key(value):
    key=(value or "").strip().lower()
    return key in PLACEHOLDER_KEYS or key.startswith(("replace_with_","replace-with-","your_","your-"))

def machine_key(host,mid):
    u=urllib.parse.urlsplit(host)
    return (u.scheme.lower(),u.netloc.lower(),u.path.rstrip("/"),mid)

def check_cluster(cluster):
    if cluster is None: return
    typed(cluster,{"domain":str,"memberid":str},"Cluster")
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}",cluster.get("MemberID") or ""):
        raise SystemExit("Cluster.MemberID 格式无效")
    domain=(cluster.get("Domain") or "").strip().lower()
    if domain.endswith("."): domain=domain[:-1]
    if len(domain)>253 or "." not in domain or any(not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?",v) for v in domain.split(".")):
        raise SystemExit("Cluster.Domain 必须为有效域名")
    try: ipaddress.ip_address(domain)
    except ValueError: return
    raise SystemExit("Cluster.Domain 不能是 IP 地址")

def positive_id(value):
    return type(value) is int and 0 < value <= 9223372036854775807

def norm_core(value):
    v=value.strip().lower()
    return "sing" if v in ("","sing","singbox","sing-box") else v
# 只检查 Go 结构体中的受管字段，保留 DNS 环境变量等自由映射的大小写。
def distinct_fields(obj,known):
    seen=set()
    for key in obj:
        lower=key.lower()
        if lower not in known: continue
        if lower in seen:
            print("配置中存在大小写重复的受管字段。",file=sys.stderr)
            raise SystemExit(2)
        seen.add(lower)
def typed(obj,fields,where):
    if not isinstance(obj,dict): raise SystemExit(2)
    if where in ("ApiConfig","Options","XrayOptions","CertConfig","Cluster","Cores"): distinct_fields(obj,fields)
    for key,value in obj.items():
        expected=fields.get(key.lower())
        if expected is not None and value is not None and type(value) is not expected:
            print(where+"."+key+" 类型错误",file=sys.stderr);raise SystemExit(2)
def cert_fields(obj):
    if obj is None:return
    typed(obj,{**{k.lower():str for k in ("CertMode","CertDomain","CertFile","KeyFile","Provider","Email")},"rejectunknownsni":bool,"dnsenv":dict,"httpport":int},"CertConfig")
    if "DNSEnv" in obj and obj["DNSEnv"] is not None and any(type(v) is not str for v in obj["DNSEnv"].values()): raise SystemExit(2)
    if "HTTPPort" in obj and obj["HTTPPort"] is not None and not 0<=obj["HTTPPort"]<=65535: raise SystemExit(2)
    if "CertMode" in obj and obj["CertMode"] not in (None,"","auto","none","file","http","dns","self"): raise SystemExit(2)


if cfg.get("Log") is not None:
    typed(cfg["Log"],{"level":str,"output":str},"Log")
panels=cfg.get("Panels",[])
if not isinstance(panels,list):
    print("Panels 必须是数组。", file=sys.stderr)
    raise SystemExit(2)
panel_map={}
for item in panels:
    if not isinstance(item,dict):
        print("Panels 中存在无效对象。", file=sys.stderr)
        raise SystemExit(2)
    typed(item,{"name":str,"apihost":str,"apikey":str,"apikeyenv":str,"timeout":int,"machineid":int},"Panels")
    if any(item.get(k) is not None and not 0<=item[k]<=2**63-1 for k in ("MachineID","Timeout")): raise SystemExit(2)
    name=item.get("Name")
    if not isinstance(name,str) or not name.strip() or "|" in name or name in panel_map: raise SystemExit(2)
    valid,host=valid_panel_url(item.get("ApiHost"))
    key,env=item.get("ApiKey"),item.get("ApiKeyEnv")
    if not valid or host_is_placeholder(host) or any(v is not None and not isinstance(v,str) for v in (key,env)) or not (key or env): raise SystemExit(2)
    if key:
        if not key.strip() or placeholder_key(key): raise SystemExit("命名面板凭据未填写或为占位符")
    elif not (env or "").strip(): raise SystemExit("命名面板缺少有效凭据")
    panel_map[name]=item

states=[]
cores=cfg.get("Cores",[])
if not isinstance(cores,list) or any(not isinstance(c,dict) for c in cores): raise SystemExit(2)
for c in cores:
    if not isinstance(c.get("Type",""),str) or c.get("Type","").strip().lower() not in ("","sing","singbox","sing-box","xray","hysteria2"): raise SystemExit(2)
    if "Name" in c and (not isinstance(c["Name"],str) or "|" in c["Name"]): raise SystemExit(2)
    typed(c,{"originalpath":str,"dnsconfigpath":str,"name":str,"type":str},"Cores")
core_names=[c.get("Name") for c in cores if c.get("Name")]
unnamed=[norm_core(c.get("Type","")) for c in cores if not c.get("Name")]
if len(unnamed)!=len(set(unnamed)): raise SystemExit(2)
if any(not isinstance(n,str) for n in core_names) or len(core_names)!=len(set(core_names)): raise SystemExit(2)
if set(core_names).intersection(unnamed): print("命名 Core 与默认 Core 名称冲突",file=sys.stderr); raise SystemExit(2)
machine_ids=set()
machine_modes={}
for machine in machines:
    typed(machine,{"core":str,"singlenode":bool,"apihost":str,"apikey":str},"Machines")
    if norm_core(machine.get("Core") or "") not in ("sing","xray"): raise SystemExit("机器内核类型无效")
    if not isinstance(machine,dict) or not positive_id(machine.get("MachineID")): raise SystemExit(2)
    valid,host=valid_panel_url(machine.get("ApiHost"))
    key=machine.get("ApiKey")
    if not valid or not isinstance(key,str) or not key.strip() or host_is_placeholder(host): raise SystemExit(2)
    if placeholder_key(key): raise SystemExit("机器凭据仍为占位符")
    mid=machine_key(machine["ApiHost"],machine["MachineID"])
    if mid in machine_ids: raise SystemExit("机器绑定重复")
    machine_ids.add(mid)
    states.append(0)
seen_nodes=set()
for index,node in enumerate(nodes,1):
    if not isinstance(node,dict):
        print(f"Nodes[{index-1}] 不是对象。", file=sys.stderr)
        raise SystemExit(2)
    distinct_fields(node,{"apiconfig","options","panel","include"})
    if any(k.lower() in ("apiconfig","options","panel","include") and
           k not in ("ApiConfig","Options","Panel","Include") for k in node):
        print("节点结构字段大小写不明确，请核对 ApiConfig、Options、Panel、Include。",file=sys.stderr)
        raise SystemExit(2)
    if node.get("Include"):
        print("节点使用 Include，无法仅凭当前 JSON 确认后端实际绑定，已停止。",file=sys.stderr)
        raise SystemExit(2)
    if "ApiConfig" in node and not isinstance(node["ApiConfig"],dict): raise SystemExit(2)
    api=node.get("ApiConfig",node)
    typed(api,{"apihost":str,"apikey":str,"nodeid":int,"nodetype":str,"machineid":int,"timeout":int,"apisendip":str,"rulelistpath":str,"machineautodiscover":bool,"cluster":dict},"ApiConfig")
    if type(api.get("Timeout",0)) is int and api.get("Timeout",0)<0: raise SystemExit(2)
    check_cluster(api.get("Cluster"))
    node_id=api.get("NodeID")
    raw_type=api.get("NodeType","")
    if not isinstance(raw_type,str) or "|" in raw_type: raise SystemExit(2)
    node_type=raw_type.strip().lower()
    if type(node_id) is not int or not 0<=node_id<=9223372036854775807:
        # Machine discovery is allowed to omit NodeID altogether.
        if node_id is None: node_id=0
        else: raise SystemExit(2)
    opts=node.get("Options",node)
    if not isinstance(opts,dict) or (opts.get("CoreName") and opts["CoreName"] not in core_names): raise SystemExit(2)
    typed(opts,{**{k.lower():str for k in ("Name","Core","CoreName","ListenIP","SendIP","Hysteria2ConfigPath","CertStorePath","PanelConfigPath")},"certconfig":dict,"limitconfig":dict,"xrayoptions":dict,"singoptions":dict,"dynamicroutes":list,"deviceonlinemintraffic":int,"reportmintraffic":int},"Options")
    typed(opts,{"enabledns":bool,"dnstype":str},"Options")
    if opts.get("XrayOptions") is not None: typed(opts["XrayOptions"],{"enabledns":bool,"dnstype":str},"XrayOptions")
    cert_fields(opts.get("CertConfig"))
    if opts.get("CoreName") and opts.get("Core"):
        match=next(c for c in cores if c.get("Name")==opts["CoreName"])
        if norm_core(match.get("Type",""))!=norm_core(opts["Core"]): raise SystemExit(2)

    panel_name=node.get("Panel") or ""
    if not isinstance(panel_name,str) or "|" in panel_name: raise SystemExit(2)
    if opts.get("Core") and (not isinstance(opts["Core"],str) or opts["Core"].strip().lower() not in ("sing","singbox","sing-box","xray","hysteria2")): raise SystemExit(2)
    machine_id=api.get("MachineID",0)
    if panel_name:
        panel=panel_map.get(panel_name)
        if panel is None:
            print(f"节点 {index} 引用的 Panel={panel_name!r} 不存在。", file=sys.stderr)
            raise SystemExit(2)
        machine_id=machine_id or panel.get("MachineID",0)
        host=panel.get("ApiHost")
        key=panel.get("ApiKey")
        key_env=panel.get("ApiKeyEnv")
    else:
        host=api.get("ApiHost",api.get("APIHost"))
        key=api.get("ApiKey",api.get("APIKey"))
        key_env=None

    if type(machine_id) is not int or machine_id < 0 or machine_id > 9223372036854775807: raise SystemExit(2)
    if not machine_id and not (positive_id(node_id) and node_type): raise SystemExit(2)
    if machine_id and (api.get("MachineAutoDiscover") is False or api.get("Cluster") is not None):
        if not positive_id(node_id) or not node_type: raise SystemExit("手动绑定的机器节点缺少有效的 NodeID 或 NodeType")
    if node_type and (node_type not in ("vmess","v2ray","vless","trojan","shadowsocks","hysteria","hysteria2","tuic","anytls","mieru") or raw_type!=raw_type.strip()):
        print("节点类型不符合 AriNode API 要求。",file=sys.stderr)
        raise SystemExit(2)
    if any(v is not None and not isinstance(v,str) for v in (host,key,key_env)): raise SystemExit(2)
    identity=(str(host or "").rstrip("/"),machine_id,node_id,node_type)
    if identity in seen_nodes: raise SystemExit(2)
    seen_nodes.add(identity)
    host_present=bool(str(host or "").strip())
    key_present=bool(str(key or "").strip()) or bool(str(key_env or "").strip())
    if any(c=="|" or ord(c)<32 or ord(c)==127 for c in str(host or "")): raise SystemExit(2)
    if not host_present and not key_present:
        states.append(2)
        continue
    if not host_present or not key_present:
        states.append(2)
        continue
    valid_url, hostname=valid_panel_url(host)
    if not valid_url: raise SystemExit("面板地址格式异常")
    placeholder=placeholder_key(key)
    if host_is_placeholder(hostname) and placeholder and not key_env:
        states.append(1)
        continue
    if host_is_placeholder(hostname) or (placeholder and not key_env):
        states.append(2)
        continue
    if machine_id:
        mid=machine_key(host,machine_id)
        auto=api.get("MachineAutoDiscover") is not False
        if mid in machine_ids and (not auto or api.get("Cluster") is not None or (node_id==0 and not node_type)):
            raise SystemExit("机器声明与本地节点绑定冲突")
        if api.get("Cluster") is None:
            binding=(mid,key or "",key_env if not key else None)
            if machine_modes.setdefault(binding,auto)!=auto:
                raise SystemExit("同一机器的自动发现开关不一致")
    states.append(0)

if not nodes and not machines:
    raise SystemExit(0 if cfg.get("AllowEmpty") is True else 10 if set(cfg)=={"Nodes"} else 2)
if all(state==0 for state in states):
    raise SystemExit(0)
if all(state==1 for state in states):
    # 只识别初始单节点样例。用户改动的路径、日志、绑定需要保留。
    defaults={"Core":"sing","NodeID":1,"NodeType":"vless","Timeout":30}
    if (len(nodes)==1 and set(cfg)<={"Log","Cores","Nodes"} and
        cfg.get("Log",{}) in ({},{"Level":"info"}) and cores in ([],[{"Type":"sing"}]) and
        nodes[0].get("ApiHost","").rstrip("/")=="https://panel.example.com" and
        (nodes[0].get("ApiKey") or "").lower() in PLACEHOLDER_KEYS and
        all(k in ("ApiHost","ApiKey") or (k in defaults and v==defaults[k]) for k,v in nodes[0].items())):
        raise SystemExit(10)
    raise SystemExit("示例凭据仍在使用，但配置含其他改动，已保护原文件。")
print("Nodes 中存在尚未填写面板凭据或结构不完整的节点。", file=sys.stderr)
raise SystemExit(2)
PY_ARINODE_CONFIG_STATE
    case "$config_result" in
        0) return 0 ;;
        10) return 1 ;;
        *) return 2 ;;
    esac
}

# 安装失败时仅清理本次明确记录的新证书目录，不触碰已有证书。
cleanup_install_certs() {
    local journal="$1" path identity current
    [[ -f "$journal" ]] || return 0
    # 只按本次创建成功的路径和目录身份清理，拒绝后来替换的目录。
    while IFS='|' read -r path identity || [[ -n "$path$identity" ]]; do
        if [[ ! "$path" =~ ^/etc/arinode/certs/[0-9]+/[0-9a-f]{12}/[0-9]+$ ||
              ! "$identity" =~ ^[0-9]+:[0-9]+$ || -L "$path" || "$(realpath -m -- "$path")" != "$path" ]]; then
            red "证书清理记录或路径异常，未删除：$path"; return 1
        fi
        [[ -e "$path" ]] || continue
        check_no_submounts "$path" || return 1
        current="$(stat -c '%d:%i' -- "$path")" || return 1
        [[ -d "$path" && "$current" == "$identity" ]] || { red "证书目录已变化，未删除：$path"; return 1; }
        rm -rf --one-file-system -- "$path" || return 1
    done < "$journal"
}

# -------------------- 安装 / 初始化 --------------------
# 本管理脚本直接下载并校验 AriNode Release 二进制，不调用官方 install.sh，
# 也不调用 anctl bash 官方交互向导。配置由本脚本收集参数，再调用 anctl init 生成。
prepare_install_config() (
    local stage="$1" prior="$1/before" next="$1/prepared" file
    mkdir -m 700 "$next" || return 1
    for file in sing_origin.json xray_dns.json .arinode-dns-manager.json; do
        [[ ! -f "$prior/$file" ]] || cp -p -- "$prior/$file" "$next/$file" || return 1
    done
    local CONFIG="$next/config.json" DNS_CONFIG="$next/sing_origin.json"
    local XRAY_DNS_CONFIG="$next/xray_dns.json" DNS_META="$next/.arinode-dns-manager.json"
    local ARINODE_BIN="$stage/arinode" ANCTL_BIN="$stage/anctl"
    cp -p -- "$stage/config.json" "$CONFIG" || return 1
    reset_managed_dns "$prior/config.json" || return 1
    if [[ "$dns_choice" == y ]]; then _dns_apply "$dns_ip" defer || return 1; fi
    arinode_config_state "$CONFIG" || return 1
)

install_config_tx() {
    python3 -I - "$staging" "$CONFIG_DIR" "$1" <<'PY_INSTALL_CONFIG'
import os, pathlib, stat, sys, tempfile, hashlib, shutil
stage,root=map(pathlib.Path,sys.argv[1:3])
step=sys.argv[3]
prior,prepared=stage/'before',stage/'prepared'
def stamp(path):
    try: s=path.lstat()
    except FileNotFoundError: return None
    if not stat.S_ISREG(s.st_mode) or s.st_nlink!=1 or s.st_uid or s.st_mode&0o022:
        raise ValueError("非独立受管文件："+str(path))
    return hashlib.sha256(path.read_bytes()).digest(),stat.S_IMODE(s.st_mode),s.st_gid
def publish(src,dst,expected):
    if not src.exists():
        if stamp(dst)!=expected: raise ValueError("删除前配置变化："+str(dst))
        dst.unlink()
        return
    fd,tmp=tempfile.mkstemp(dir=root,prefix=".ari-install-")
    try:
        with os.fdopen(fd,"wb") as f,src.open("rb") as source:
            shutil.copyfileobj(source,f)
            f.flush()
            os.fchown(f.fileno(),0,src.stat().st_gid)
            os.fchmod(f.fileno(),stat.S_IMODE(src.stat().st_mode))
            os.fsync(f.fileno())
        if stamp(dst)!=expected or stamp(pathlib.Path(tmp))!=stamp(src):
            raise ValueError("提交前配置变化："+str(dst))
        os.replace(tmp,dst)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)
try:
    tasks=[]
    for name in ('sing_origin.json','xray_dns.json','.arinode-dns-manager.json','config.json'):
        p=root/name
        before=stamp(prior/name)
        after=stamp(prepared/name)
        current=stamp(p)
        mark=stage/(name+".writing")
        if step=='rollback':
            if not mark.exists() or current==before: continue
            if current!=after: raise ValueError("回滚时检测到外部修改："+name)
            tasks.append((prior/name,p,current,mark))
        elif step in ('verify','commit'):
            if current!=before: raise ValueError("配置已被外部修改："+name)
            if before!=after: tasks.append((prepared/name,p,current,mark))
        elif step=='check':
            if current!=after: raise ValueError("提交后文件不一致："+name)
        else: raise ValueError('未知事务阶段')
    if step in ('commit','rollback'):
        for src,dst,expected,mark in tasks:
            if step=="commit": mark.touch(exist_ok=False)
            publish(src,dst,expected)
except Exception as exc: sys.exit("安装配置事务失败："+str(exc))
PY_INSTALL_CONFIG
}

# 19 位输入可能超出 int64。先校验十进制格式，再分开比较前 18 位和末位。
valid_node_id() {
    local LC_ALL=C maximum=9223372036854775807
    [[ "$1" =~ ^[1-9][0-9]{0,18}$ ]] || return 1
    (( ${#1} < ${#maximum} )) && return 0
    local prefix="${1%?}" limit="${maximum%?}"
    (( prefix < limit || (prefix == limit && ${1: -1} <= ${maximum: -1}) ))
}
_install_arinode_impl() {
    require_command curl || return 1
    require_command tar || return 1
    require_command sha256sum || return 1
    require_command awk || return 1
    require_command install || return 1
    require_command python3 || return 1
    local tool
    for tool in cmp timeout df mktemp chmod; do require_command "$tool" || return 1; done
    check_platform || return 1

    local arch asset staging expected actual version_line release_version latest_release_tag release_api_json sha256_download_url archive_download_url
    local panel_url panel_token node_count node_id node_protocol node_result node_display config_mode="new"
    local config_stage config_choice binary node_index
    local dns_choice="" dns_ip="1.1.1.1"
    local core_choice="1" core_type=""
    local -a init_args=() release_info=()

    case "$(uname -m)" in
        x86_64|amd64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        *) red "暂不支持当前架构：$(uname -m)"; return 1 ;;
    esac
    asset="arinode-linux-${arch}.tar.gz"

    echo
    ui_heading "AriNode 安装 / 初始化"
    ui_note 36 "来源" "从官方 Release 下载程序并校验 SHA256。" \
                     "不运行 install.sh，也不进入 anctl 交互菜单。"
    echo

    ensure_safe_directory "$BACKUP_DIR" || return 1
    mkdir -p "$CONFIG_DIR" "$BACKUP_DIR" && chmod 700 "$CONFIG_DIR" "$BACKUP_DIR" || return 1

    if [[ -L "$CONFIG" ]]; then
        red "检测到 config.json 是符号链接，为避免覆盖外部文件，已停止安装。"
        return 1
    fi
    staging="$(mktemp -d /var/tmp/arinode-release.XXXXXX)" || return 1
    # This implementation runs in a dedicated subshell; EXIT cleanup cannot
    # overwrite or eval a caller's RETURN trap.
    local cleanup_command
    printf -v cleanup_command 'if [[ ! -f %q ]]; then cleanup_install_certs %q || { red "证书清理失败，保留恢复材料：%s"; exit 1; }; fi; rm -rf -- %q' "$staging/committed" "$staging/cert-created" "$staging" "$staging"
    trap "$cleanup_command" EXIT
    trap 'exit 130' INT TERM HUP
    snapshot_arinode_transaction "$staging/before" "$CONFIG" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" "$DNS_META" || return 1
    local config_state_rc=0
    # 与提交、回滚使用同一份初始快照，避免交互期间两次读取结果不一致。
    arinode_config_state "$staging/before/config.json" || config_state_rc=$?
    case "$config_state_rc" in
        0)
            echo
            ui_heading "检测到有效的节点配置"
            ui_item 1 "保留现有配置，仅安装或更新 AriNode"
            ui_item 2 "重新生成节点配置"
            echo
            read -e -r -p "  请选择 [1]： " config_choice || return 1
            config_choice="${config_choice:-1}"
            case "$config_choice" in
                1)
                    config_mode="keep"
                    yellow "已选择保留现有 config.json。"
                    ;;
                2)
                    config_mode="new"
                    yellow "已选择重新生成节点配置。"
                    ;;
                *)
                    red "无效选择，请输入 1 或 2。"
                    return 1
                    ;;
            esac
            ;;
        1)
            config_mode="new"
            green "当前没有有效节点配置，将进入新配置向导。"
            ;;
        *)
            red "现有 config.json 含未完成设置或格式异常。为避免覆盖现有数据，已停止初始化。"
            red "请先检查配置文件，或确认后手动移走该文件再重新初始化。"
            return 1
            ;;
    esac


    blue "  正在查询 AriNode 最新正式版……"
    release_api_json="${staging}/latest-release.json"
    curl -q --fail --silent --show-error --location --retry 3 --connect-timeout 15 --max-time 45 --max-filesize 4194304 \
        --proto '=https' --proto-redir '=https' \
        -H 'Accept: application/vnd.github+json' \
        -H 'X-GitHub-Api-Version: 2022-11-28' \
        -H 'User-Agent: AriNode-Manager/4.0' \
        "$RELEASE_API_URL" -o "$release_api_json" || {
        red "无法获取 GitHub 最新正式 Release 信息；未安装任何文件。"; return 1;
    }
    if ! python3 -I - "$release_api_json" "$REPO" "$asset" <<'PY_LATEST_RELEASE' > "${staging}/release-info"
import json, sys, urllib.parse
path, repo, archive_name = sys.argv[1:]

def checked_asset_url(item, expected_name):
    if not isinstance(item, dict) or str(item.get('name') or '') != expected_name:
        raise ValueError('Release 附件条目无效：' + expected_name)
    url = item.get('browser_download_url')
    if not isinstance(url, str) or not url or any(ord(ch) <= 32 or ord(ch) == 127 for ch in url):
        raise ValueError('Release 附件下载地址为空或包含空白/控制字符：' + expected_name)
    parsed = urllib.parse.urlsplit(url)
    if (parsed.scheme != 'https' or parsed.hostname != 'github.com' or
            parsed.username is not None or parsed.password is not None or
            parsed.port is not None or parsed.query or parsed.fragment):
        raise ValueError('Release 附件下载地址不是受信任的 GitHub HTTPS 地址：' + expected_name)
    prefix = '/' + repo + '/releases/download/'
    if not parsed.path.startswith(prefix) or not parsed.path.endswith('/' + expected_name):
        raise ValueError('Release 附件下载地址不属于指定仓库或附件名称不匹配：' + expected_name)
    tag_path = parsed.path[len(prefix):-(len(expected_name) + 1)]
    try:
        decoded_tag_path = urllib.parse.unquote(tag_path, errors='strict')
    except UnicodeDecodeError:
        raise ValueError('Release 附件 URL 中的 tag 路径不是有效 UTF-8：' + expected_name)
    if (not tag_path or
            any(ord(ch) <= 32 or ord(ch) == 127 for ch in decoded_tag_path) or
            '\\' in decoded_tag_path or
            any(segment in ('.', '..') for segment in decoded_tag_path.split('/'))):
        raise ValueError('Release 附件 URL 中的 tag 路径无效：' + expected_name)
    if decoded_tag_path != tag: raise ValueError('附件 URL tag 与 Release tag 不一致：'+expected_name)
    return url

try:
    with open(path, encoding='utf-8') as stream:
        obj = json.load(stream)
    if not isinstance(obj, dict):
        raise ValueError('Release 响应不是对象')
    if obj.get('draft') or obj.get('prerelease'):
        raise ValueError('最新 Release 不是正式稳定版')
    tag = obj.get('tag_name')
    if not isinstance(tag, str) or not tag or len(tag) > 255 or any(ord(ch) < 32 or ord(ch) == 127 for ch in tag):
        raise ValueError('Release tag 为空、过长或包含控制字符')
    # target_commitish is metadata only: GitHub documents it as unused when
    # the tag already exists. Validate its shape, but do not treat it as proof
    # that an existing tag points to a particular branch.
    target_commitish = obj.get('target_commitish')
    if target_commitish is not None and (
            not isinstance(target_commitish, str) or not target_commitish or
            len(target_commitish) > 255 or
            any(ord(ch) < 32 or ord(ch) == 127 for ch in target_commitish)):
        raise ValueError('Release target_commitish 为空、过长或包含控制字符')
    assets = obj.get('assets')
    if not isinstance(assets, list):
        raise ValueError('Release assets 不是数组')
    wanted = {'SHA256SUMS': [], archive_name: []}
    for entry in assets:
        if isinstance(entry, dict):
            name = str(entry.get('name') or '')
            if name in wanted:
                wanted[name].append(entry)
    for name, matches in wanted.items():
        if len(matches) != 1:
            raise ValueError('Release 附件缺失或重名：' + name)
    sums_url = checked_asset_url(wanted['SHA256SUMS'][0], 'SHA256SUMS')
    archive_url = checked_asset_url(wanted[archive_name][0], archive_name)
    # Three newline-delimited fields; values are checked to contain no control chars.
    print(tag)
    print(sums_url)
    print(archive_url)
except Exception as exc:
    print('最新 Release 检查失败：' + str(exc), file=sys.stderr)
    sys.exit(1)
PY_LATEST_RELEASE
    then
        red "GitHub 最新 Release 信息无效，未安装任何文件。"
        return 1
    fi
    mapfile -t release_info < "${staging}/release-info" || return 1
    [[ ${#release_info[@]} -eq 3 && -n "${release_info[0]}" && -n "${release_info[1]}" && -n "${release_info[2]}" ]] || {
        red "GitHub 最新 Release 信息字段不完整。"; return 1;
    }
    latest_release_tag="${release_info[0]}"
    sha256_download_url="${release_info[1]}"
    archive_download_url="${release_info[2]}"
    green "已获取最新正式版 Release：${latest_release_tag}"

    blue "正在下载 AriNode ${arch} 正式版及 SHA256 校验文件……"
    curl -q --fail --silent --show-error --location --retry 3 --connect-timeout 15 --max-time 600 --retry-max-time 900 --max-filesize 4194304 \
        --proto '=https' --proto-redir '=https' \
        "$sha256_download_url" -o "${staging}/SHA256SUMS" || {
        red "SHA256SUMS 下载失败。"; return 1;
    }
    curl -q --fail --silent --show-error --location --retry 3 --connect-timeout 15 --max-time 600 --retry-max-time 900 --max-filesize 536870912 \
        --proto '=https' --proto-redir '=https' \
        "$archive_download_url" -o "${staging}/${asset}" || {
        red "AriNode Release 下载失败。"; return 1;
    }

    expected="$(awk -v name="$asset" '{ file=$2; sub(/^\*/, "", file); if (file == name) { print tolower($1) } }' "${staging}/SHA256SUMS")" || { red "无法读取 Release 校验文件。"; return 1; }
    [[ "$expected" =~ ^[[:xdigit:]]{64}$ ]] || {
        red "Release 中没有有效的 ${asset} SHA256。"; return 1;
    }
    actual="$(sha256sum "${staging}/${asset}")" || return 1
    [[ "${actual%% *}" == "$expected" ]] || {
        red "AriNode Release SHA256 校验失败，未安装任何文件。"; return 1;
    }
    green "SHA256 校验通过。"

    timeout --kill-after=10s 600s python3 -I - "${staging}/${asset}" "$staging" <<'PY_ARCHIVE_EXTRACT' || return 1
import pathlib, sys, tarfile, os, shutil
archive=pathlib.Path(sys.argv[1]); dest=pathlib.Path(sys.argv[2])
required={'arinode','anctl'}; found={}
try:
    with tarfile.open(archive,'r:gz') as tf:
        total=0
        for index,member in enumerate(tf):
            total+=member.size
            if member.size<0 or index>=10000 or total>1073741824: raise ValueError('Release 解压规模超限')
            name=pathlib.PurePosixPath(member.name)
            if name.is_absolute() or '..' in name.parts:
                raise ValueError('压缩包含有不安全路径：'+member.name)
            base=name.name
            if base in required:
                if base in found:
                    raise ValueError('压缩包中存在重复的 '+base+' 文件')
                if not member.isfile():
                    raise ValueError(base+' 不是普通文件')
                found[base]=member
        if set(found)!=required:
            raise ValueError('Release 压缩包缺少 arinode 或 anctl 主程序')
        if sum(m.size for m in found.values()) > shutil.disk_usage(dest).free: raise ValueError('临时目录磁盘空间不足')
        for base,member in found.items():
            src=tf.extractfile(member)
            if src is None: raise ValueError('无法读取 '+base)
            out=dest/base
            with src, out.open('wb') as dst:
                while True:
                    chunk=src.read(1024*1024)
                    if not chunk: break
                    dst.write(chunk)
            os.chmod(out,0o755)
except Exception as e:
    raise SystemExit('Release 压缩包校验/解压失败：'+str(e))
print('已安全提取 arinode 和 anctl；其他 Release 附件不会执行或安装。')
PY_ARCHIVE_EXTRACT
    for binary in arinode anctl; do
        [[ -f "${staging}/${binary}" && ! -L "${staging}/${binary}" ]] || {
            red "Release 中缺少有效的 ${binary} 文件。"; return 1;
        }
        chmod 755 "${staging}/${binary}" || return 1
    done
    version_line="$(timeout --kill-after=3s 15s "${staging}/arinode" version 2>/dev/null)" || { red "无法读取新版本 arinode 版本号。"; return 1; }
    [[ "$version_line" =~ ^AriNode[[:space:]]([^[:space:]]+)([[:space:]]|$) ]] || {
        red "Release 版本号格式异常：${version_line}"; return 1;
    }
    release_version="${BASH_REMATCH[1]}"
    [[ "$release_version" == "$latest_release_tag" ]] || { red "二进制版本与 Release tag 不匹配。"; return 1; }
    local new_anctl_version
    new_anctl_version="$(timeout --kill-after=3s 15s "${staging}/anctl" version 2>/dev/null)" || return 1
    [[ "$new_anctl_version" == "$version_line" ]] || {
        red "arinode 与 anctl 版本不一致，已停止安装。"; return 1;
    }
    green "已验证 GitHub 最新正式版资产：Release ${latest_release_tag}；后端版本 ${release_version}（linux/${arch}）"

    # 如需重新生成配置，全部先写入临时文件；验证成功后才替换正式配置。
    if [[ "$config_mode" == "new" ]]; then

        echo
        ui_heading "选择运行内核"
        ui_item 1 "Sing-box"
        ui_item 2 "Xray"
        echo
        read -e -r -p "  请选择运行内核 [1]： " core_choice || return 1
        core_choice="${core_choice:-1}"
        case "$core_choice" in
            1) core_type="sing"; green "已选择 Sing-box 内核。" ;;
            2) core_type="xray"; yellow "已选择 Xray 内核；稍后会检查所有节点协议兼容性。" ;;
            *) red "无效内核选择，请输入 1 或 2。"; return 1 ;;
        esac

        echo
        ui_heading "自定义 DNS 解锁 IP"
        ui_note 36 "默认" "新装默认启用自定义 DNS，地址为 1.1.1.1。" \
                         "回车后可修改地址，输入 n 使用系统 DNS。"
        echo
        read -e -r -p "  是否启用自定义 DNS？[Y/n]： " dns_choice || return 1
        dns_choice="${dns_choice:-y}"
        case "$dns_choice" in
            [Yy]|[Yy][Ee][Ss])
                dns_choice="y"
                read -e -r -p "  请输入 DNS 解锁 IP [1.1.1.1]： " dns_ip || return 1
                dns_ip="${dns_ip:-1.1.1.1}"
                python3 -I - "$dns_ip" <<'PY_DNS_IP_CHECK' || return 1
import ipaddress,sys
try:
 if "%" in sys.argv[1]: raise ValueError
 ipaddress.ip_address(sys.argv[1])
except ValueError: raise SystemExit('DNS IP 无效，请输入 IPv4 或 IPv6 地址。')
PY_DNS_IP_CHECK
                ;;
            [Nn]|[Nn][Oo])
                dns_choice="n"
                yellow "已选择系统 DNS，可在主菜单第 9 项修改。"
                ;;
            *) red "请输入 y 或 n，直接回车默认启用自定义 DNS。"; return 1 ;;
        esac

        echo
        ui_heading "Xboard 面板及节点配置"
        read -e -r -p "  请输入面板地址：" panel_url || return 1
        [[ -n "$panel_url" ]] || { red "面板地址不能为空。"; return 1; }
        [[ "$panel_url" =~ ^https?://[^[:space:]]+$ ]] || {
            red "面板地址格式无效，必须以 http:// 或 https:// 开头。"; return 1;
        }
        python3 -I - "$panel_url" <<'PY_PANEL_URL' || return 1
import sys,urllib.parse
try:
    v=sys.argv[1]; u=urllib.parse.urlsplit(v)
    if any(ord(c)<33 or ord(c)==127 for c in v) or u.scheme not in ("http","https") or not u.hostname or u.netloc.endswith(":") or chr(92) in v or u.username is not None or u.password is not None or "?" in v or "#" in v or (u.port is not None and not 1<=u.port<=65535): raise ValueError()
except ValueError: sys.exit("面板地址无效")
PY_PANEL_URL
        while [[ "$panel_url" == */ ]]; do panel_url="${panel_url%/}"; done
        read -e -r -p "  请输入面板 Token：" panel_token || return 1
        echo
        [[ -n "$panel_token" ]] || { red "面板 Token 不能为空，已取消配置生成。"; return 1; }
        read -e -r -p "  请输入节点数量 [1]： " node_count || return 1
        node_count="${node_count:-1}"
        [[ "$node_count" =~ ^[1-9][0-9]?$ ]] && ((node_count <= 30)) || {
            red "节点数量必须是 1–30 之间的整数。"; return 1;
        }

        local -A seen_node_ids=()
        for ((node_index=1; node_index<=node_count; node_index++)); do
            read -e -r -p "  请输入第 ${node_index} 个节点 ID：" node_id || return 1
            valid_node_id "$node_id" || { red "节点 ID 必须是正整数。"; return 1; }
            [[ -z "${seen_node_ids[$node_id]+x}" ]] || { red "节点 ID ${node_id} 重复，请重新执行配置。"; return 1; }
            seen_node_ids[$node_id]=1

            blue "正在从 Xboard 查询节点 ${node_id} 配置……"
            node_result="$(ARINODE_PANEL_TOKEN="$panel_token" timeout --foreground --kill-after=5s 60s python3 -I - "$panel_url" "$node_id" "$staging/panel-hint.json" <<'PY_NODE_QUERY'
import http.client,json,os,sys,urllib.parse,urllib.request,urllib.error
base,node_id,hint_path=sys.argv[1:]
token=os.environ.get('ARINODE_PANEL_TOKEN','')
# AriNode legacy UniProxy inbound bindings; Xboard-only socks/http/naive are intentionally excluded.
class SameOriginRedirect(urllib.request.HTTPRedirectHandler):
 def redirect_request(self,req,fp,code,msg,headers,newurl):
  a,b=urllib.parse.urlsplit(req.full_url),urllib.parse.urlsplit(newurl)
  if (a.scheme,a.hostname,a.port)!=(b.scheme,b.hostname,b.port): raise ValueError('面板跳转到不同来源，拒绝请求')
  return super().redirect_request(req,fp,code,msg,headers,newurl)
alias={'hysteria2':'hysteria','hy2':'hysteria','ss':'shadowsocks','v2ray':'vmess'}
headers={'Accept':'application/json','User-Agent':'AriNode-Manager/4.0'}

def get_json(path, params):
    url=base.rstrip('/')+path+'?'+urllib.parse.urlencode(params)
    req=urllib.request.Request(url,headers=headers)
    try:
        with urllib.request.build_opener(SameOriginRedirect()).open(req,timeout=12) as r:
            raw=r.read(4*1024*1024+1)
            if r.length and len(raw)<=4*1024*1024: raise ValueError("HTTP 响应提前结束")
        if len(raw)>4*1024*1024:
            raise RuntimeError('面板响应超过 4 MiB')
        obj=json.loads(raw.decode('utf-8'))
        if not isinstance(obj,dict):
            raise RuntimeError('响应不是 JSON 对象')
        if str(obj.get('status','')).lower()=='fail':
            raise RuntimeError('面板拒绝查询')
        if obj.get("node_id") not in (None,"") and str(obj["node_id"])!=node_id:
            raise SystemExit("面板响应节点 ID 不匹配。")
        if "data" in obj and not obj.get("protocol"):
            raise SystemExit("后端要求顶层节点配置，拒绝 data 包装。")
        return obj
    except urllib.error.HTTPError as e:
        if e.code in (401,403,429) or e.code>=500: raise SystemExit(f'面板认证/服务异常：HTTP {e.code}')
        raise RuntimeError(f'HTTP {e.code}')
    except urllib.error.URLError:
        raise SystemExit('面板连接失败')
    except (OSError,ValueError,http.client.HTTPException) as exc:
        raise SystemExit("面板响应无效或超时："+type(exc).__name__)

# 优先使用面板直接返回的协议；需要 node_type 时沿用原有逐项核对。
xboard_candidates=('', 'vmess','vless','trojan','shadowsocks','hysteria','tuic','anytls','socks','naive','http','mieru')
arinode_supported={'vmess','vless','trojan','shadowsocks','hysteria','tuic','anytls','mieru'}
errors=[]
for candidate in xboard_candidates:
    try:
        params={'node_id':node_id,'token':token}
        if candidate: params['node_type']=candidate
        data=get_json('/api/v1/server/UniProxy/config',params)
        returned=data.get('protocol') or data.get('node_type') or data.get('type')
        if isinstance(returned,dict):
            returned=returned.get('protocol') or returned.get('type')
        returned=alias.get(str(returned or '').strip().lower(),str(returned or '').strip().lower())
        if returned and (not candidate or returned==candidate):
            if returned not in arinode_supported:
                raise SystemExit(
                    '已识别 Xboard 节点协议：'+returned+'。但 AriNode 当前 UniProxy 服务端不支持该类型作为入站节点；'
                    'Xboard 支持不等于 AriNode 后端支持。请改用 AriNode 支持的 VMess/VLESS/Trojan/SS/Hysteria/TUIC/AnyTLS/Mieru。'
                )
            version=data.get('version')
            tls=data.get('tls')
            if returned=='hysteria':
                display='Hysteria 2（HY2）' if str(version)=='2' else 'Hysteria 1（HY1）'
            elif returned in ('vless','vmess'):
                if str(tls)=='2': display=returned.upper()+' REALITY'
                elif str(tls)=='1': display=returned.upper()+' + TLS'
                else: display=returned.upper()
            elif returned=='trojan':
                if str(tls)=='2': raise SystemExit('Trojan tls=2 不受本脚本支持。')
                display='Trojan + TLS'
            elif returned=='tuic': display='TUIC v5'
            elif returned=='anytls': display='AnyTLS'
            elif returned=='shadowsocks': display='Shadowsocks'
            elif returned=='mieru': display='Mieru'
            else: display=returned.upper()
            # 临时提示只含协议、监听参数和名称，不保存 Token、私钥或 DNS 凭据。
            def name_fields(obj, depth=0):
                fields = {}
                if not isinstance(obj,dict) or depth > 5:
                    return fields
                for k in ('server_name','serverName','sni','SNI','servername','server_name_indication',
                          'serverNameIndication','host','address','domain','server','cert_domain','certDomain'):
                    if isinstance(obj.get(k), str):
                        fields[k] = obj[k]
                for k in ('tls','tls_settings','tlsSettings','protocol_settings','protocolSettings',
                          returned+'_settings',returned+'Settings'):
                    if isinstance(obj.get(k),dict):
                        fields[k] = name_fields(obj[k], depth+1)
                return fields
            hint = name_fields(data)
            hint.update({k:data.get(k) for k in ('protocol','server_port','version','tls','network')
                         if type(data.get(k)) in (int,str)})
            hint['id'] = int(node_id)
            with open(hint_path,'x',encoding='utf-8') as out:
                json.dump(hint,out)
            print(returned+'|'+display)
            raise SystemExit(0)
    except SystemExit:
        raise
    except RuntimeError as exc:
        errors.append((candidate or '自动')+': '+str(exc))
    except Exception as exc:
        raise SystemExit('节点查询异常：'+type(exc).__name__)
summary='；'.join(errors[:3])
raise SystemExit('无法自动识别节点协议。仅使用普通节点 UniProxy v1 接口查询；没有根据节点 ID 猜测协议。请检查 server token、节点 ID 和 Xboard API。'+((' 接口错误摘要：'+summary) if summary else ''))
PY_NODE_QUERY
)" || { red "节点 ${node_id} 查询失败或超时，已停止生成配置。"; return 1; }
            node_protocol="${node_result%%|*}"
            node_display="${node_result#*|}"
            [[ -n "$node_protocol" && -n "$node_display" ]] || { red "节点 ${node_id} 协议查询结果格式异常。"; return 1; }
            init_args+=(--node "${node_protocol}:${node_id}")
            green "节点 ${node_id}：${node_display}（NodeType：${node_protocol}）"

            # 当前节点立即生成临时单节点配置，并完成该节点的 TLS / 证书设置；
            # 完成后才会进入下一轮，提示输入下一个节点 ID。
            local node_config_stage="${staging}/node-${node_id}.json"
            local -a node_init_args=(--node "${node_protocol}:${node_id}")
            blue "  正在生成节点 ${node_id} 的临时配置……"
            if ! ARINODE_PANEL_TOKEN="$panel_token" timeout --foreground --kill-after=5s 180s "${staging}/anctl" init \
                --core "$core_type" --panel "$panel_url" "${node_init_args[@]}" --output "$node_config_stage"; then
                red "节点 ${node_id} 的临时配置生成失败，已停止；正式配置和服务未修改。"
                return 1
            fi
            [[ -s "$node_config_stage" ]] || { red "节点 ${node_id} 没有生成临时配置。"; return 1; }
            arinode_config_state "$node_config_stage" || { red "节点临时配置结构异常。"; return 1; }
            echo
            ui_heading "节点 ${node_id} 的 TLS 与证书"
            if ! ARI_CERT_CREATED_LIST="$staging/cert-created" ARINODE_PANEL_TOKEN="$panel_token" configure_tls_certificates "$node_config_stage" "$panel_url" initial "${staging}/arinode" "$staging/listeners.json"; then
                red "节点 ${node_id} 的 TLS / 证书配置未完成；已停止，不会进入下一个节点。"
                return 1
            fi
        done


        config_stage="${staging}/config.json"
        blue "  正在通过 AriNode CLI 生成 config.json……"
        if ! ARINODE_PANEL_TOKEN="$panel_token" timeout --foreground --kill-after=5s 180s "${staging}/anctl" init \
            --core "$core_type" --panel "$panel_url" "${init_args[@]}" --output "$config_stage"; then
            red "anctl init 配置生成失败。旧配置未修改，服务未重启。"
            return 1
        fi
        [[ -s "$config_stage" ]] || { red "没有生成 config.json。"; return 1; }
        arinode_config_state "$config_stage" || {
            red "生成的 config.json JSON 校验失败。"; return 1;
        }
        # 将逐个节点临时配置中已完成的 CertConfig 合并回最终完整配置。
        # TLS 判断与证书交互已在上面的节点循环内逐个完成，此处不再重复询问。
        python3 -I - "$config_stage" "${staging}"/node-*.json <<'PY_MERGE_NODE_CERTS' || return 1
import json, pathlib, sys, tempfile, os, urllib.parse
final_path=pathlib.Path(sys.argv[1])
final_cfg=json.loads(final_path.read_text(encoding='utf-8'))
final_nodes=final_cfg.get('Nodes')
if not isinstance(final_nodes,list) or not final_nodes:
    raise SystemExit('最终配置缺少 Nodes 列表。')
def node_options(n):
    if 'Options' in n:
        if not isinstance(n['Options'],dict): raise SystemExit('节点 Options 必须是对象。')
        return n['Options']
    return n
def node_api(n):
    api=n.get('ApiConfig')
    if api is not None:
        if not isinstance(api,dict): raise SystemExit('节点 ApiConfig 必须是对象。')
        return api
    return n
def field(n,k,default=None):
    return n.get(k,default) if k=='Panel' else node_api(n).get(k,default)
def normalize_api_host(value):
    raw=str(value or '').strip()
    if not raw: return ''
    try:
        u=urllib.parse.urlsplit(raw)
    except ValueError as exc:
        raise SystemExit('节点 ApiHost 不是有效 URL：'+raw+'；'+str(exc))
    if u.scheme and u.netloc:
        return urllib.parse.urlunsplit((u.scheme.lower(),u.netloc.lower(),u.path.rstrip('/'),u.query,u.fragment))
    return raw.rstrip('/')
def identity_parts(n):
    return (
        normalize_api_host(field(n,'ApiHost')),
        str(field(n,'NodeType') or '').strip().lower(),
        str(field(n,'NodeID') or '').strip(),
        str(n.get('Panel') or '').strip()
    )
def identity(n):
    return identity_parts(n)
def norm_core(v):
    v=str(v or '').strip().lower()
    return 'sing' if v in ('','sing','singbox','sing-box') else v
per_node={}
extra_cores=[]
for name in sys.argv[2:]:
    p=pathlib.Path(name)
    if not p.is_file(): continue
    cfg=json.loads(p.read_text(encoding='utf-8'))
    nodes=cfg.get('Nodes') or []
    if len(nodes)!=1 or not isinstance(nodes[0],dict):
        raise SystemExit('单节点临时配置结构异常：'+str(p))
    node=nodes[0]; opts=node_options(node); key=identity(node)
    if key in per_node: raise SystemExit('临时节点配置重复：'+repr(key))
    fields={k:opts[k] for k in ('CertConfig','Core','CoreName') if k in opts}
    per_node[key]=fields
    for core in cfg.get('Cores') or []:
        if isinstance(core,dict): extra_cores.append(dict(core))
# A shared named/default Core appears once in every temporary single-node config;
# deduplicate identical definitions before resolving references.
try:
    extra_cores=list({json.dumps(c,sort_keys=True,separators=(',',':')):c for c in extra_cores}.values())
except (TypeError, ValueError) as exc:
    raise SystemExit('anctl init 返回的 Core 配置无法安全去重：'+str(exc))
matched_temp_keys=set()
for node in final_nodes:
    if not isinstance(node,dict): raise SystemExit('最终 Nodes 中存在无效节点对象。')
    key=identity(node)
    if key not in per_node:
        raise SystemExit('最终节点未找到身份完全匹配的单节点证书配置；已规范化 ApiHost 大小写及末尾斜杠，拒绝仅凭 NodeID 猜测：'+repr(key))
    if key in matched_temp_keys:
        raise SystemExit('多个最终节点匹配到同一个单节点临时配置：'+repr(key))
    matched_temp_keys.add(key)
    target_opts=node_options(node)
    target_opts.update(per_node[key])
if matched_temp_keys != set(per_node): raise SystemExit('临时节点与最终配置集合不完全一致。')
cores=final_cfg.get('Cores')
if not isinstance(cores,list): cores=[]; final_cfg['Cores']=cores
# Add missing named/default core objects from the per-node configs. Never substitute
# a bare Type-only core for a node that explicitly references a named CoreName.
for node in final_nodes:
    opts=node_options(node); core_name=str(opts.get('CoreName') or '').strip()
    if core_name:
        matches=[c for c in cores if isinstance(c,dict) and str(c.get('Name') or '').strip()==core_name]
        if not matches:
            candidates=[c for c in extra_cores if str(c.get('Name') or '').strip()==core_name]
            if len(candidates)!=1: raise SystemExit(f'节点引用的命名 Core {core_name!r} 未在最终配置或临时配置中唯一找到。')
            cores.append(candidates[0]); matches=[candidates[0]]
        if len(matches)!=1: raise SystemExit(f'命名 Core {core_name!r} 在最终配置中重复。')
        kind=norm_core(matches[0].get('Type'))
        explicit=norm_core(opts.get('Core')) if opts.get('Core') else ''
        if explicit and explicit!=kind: raise SystemExit(f'节点 Core={explicit} 与 CoreName={core_name!r} 的类型 {kind} 冲突。')
        opts['Core']=kind
    else:
        kind=norm_core(opts.get('Core') or 'sing')
        unnamed=[c for c in cores if isinstance(c,dict) and norm_core(c.get('Type'))==kind and not str(c.get('Name') or '').strip()]
        if len(unnamed)>1: raise SystemExit(f'存在多个未命名 {kind} Core，无法确定默认内核。')
        if not unnamed:
            candidates=[c for c in extra_cores if norm_core(c.get('Type'))==kind and not str(c.get('Name') or '').strip()]
            if len(candidates)>1: raise SystemExit(f'临时配置中存在多个未命名 {kind} Core。')
            if candidates: cores.append(candidates[0])
            else:
                named=[c for c in cores if isinstance(c,dict) and norm_core(c.get('Type'))==kind]
                if not named:
                    if kind not in ('sing','xray'): raise SystemExit(f'没有可用的 {kind} Core 配置。')
                    cores.append({'Type':kind})
# Keep only the exact core selected by each binding, matching Selector's resolution:
# explicit CoreName; otherwise unnamed Type entry, then lexically first named entry.
selected=set()
for node in final_nodes:
    opts=node_options(node); name=str(opts.get('CoreName') or '').strip(); kind=norm_core(opts.get('Core') or 'sing')
    if name:
        idxs=[i for i,c in enumerate(cores) if isinstance(c,dict) and str(c.get('Name') or '').strip()==name]
    else:
        idxs=[i for i,c in enumerate(cores) if isinstance(c,dict) and norm_core(c.get('Type'))==kind and not str(c.get('Name') or '').strip()]
        if not idxs:
            named=sorted((i for i,c in enumerate(cores) if isinstance(c,dict) and norm_core(c.get('Type'))==kind),key=lambda i:str(cores[i].get('Name') or ''))
            idxs=named[:1]
    if len(idxs)!=1: raise SystemExit(f'节点 {field(node,"NodeID","?")} 无法唯一解析实际 Core。')
    selected.add(idxs[0])
final_cfg['Cores']=[c for i,c in enumerate(cores) if i in selected]
fd,tmp=tempfile.mkstemp(prefix='.config-certs-',dir=str(final_path.parent))
try:
    with os.fdopen(fd,'w',encoding='utf-8') as f:
        json.dump(final_cfg,f,allow_nan=False,ensure_ascii=False,indent=2); f.write('\n'); f.flush(); os.fsync(f.fileno())
    os.chmod(tmp,0o600); os.replace(tmp,final_path)
finally:
    if os.path.exists(tmp): os.unlink(tmp)
print('已将逐个节点的 CertConfig/Core 合并到正确的节点配置层，并保留实际引用的 Core 配置。')
PY_MERGE_NODE_CERTS
        unset panel_token
        arinode_config_state "$config_stage" || { red "最终配置未通过结构校验。"; return 1; }
        chmod 600 "$config_stage" || return 1
    fi


    if [[ "$config_mode" == new ]]; then
        prepare_install_config "$staging" || { red "新配置或 DNS 预检失败，服务未停止。"; return 1; }
    else
        check_local_references "$CONFIG" "$CONFIG_DIR" || return 1
    fi
    echo
    ui_heading "初始化完成，正在启动节点"
    ui_field "配置文件" "${CONFIG}"
    ui_field "运行方式" "systemd"
    # 初始化完成后自动启动并执行健康检查；不再让用户重复确认。

    # ---------------- 安全安装事务 ----------------
    check_managed_unit && official_upgrade_lock && check_existing_programs || return 1
    local unit_file="/etc/systemd/system/${SERVICE}"
    local target
    for target in "$unit_file" "$ARINODE_BIN" "$ANCTL_BIN" "$CONFIG"; do
        [[ ! -L "$target" ]] && { [[ ! -e "$target" ]] || safe_regular "$target"; } || { red "安装目标异常：$target"; return 1; }
    done
    local unit_tmp arinode_tmp anctl_tmp unit_stamp
    unit_stamp="$(managed_paths_stamp "$unit_file")" || return 1
    unit_tmp="$(mktemp "${unit_file}.new.XXXXXXXX")" || return 1
    arinode_tmp="$(mktemp "${ARINODE_BIN}.new.XXXXXXXX")" || { rm -f -- "$unit_tmp"; return 1; }
    anctl_tmp="$(mktemp "${ANCTL_BIN}.new.XXXXXXXX")" || { rm -f -- "$unit_tmp" "$arinode_tmp"; return 1; }
    printf -v cleanup_command 'rm -f -- %q %q %q; %s' "$unit_tmp" "$arinode_tmp" "$anctl_tmp" "$cleanup_command"
    trap "$cleanup_command" EXIT
    local was_enabled=0
    local was_active=0
    local replaced_arinode=0
    local replaced_anctl=0
    local enabled_by_transaction=0
    local tx_failed=0
    local rollback_errors=0
    local unit_state available_kb required_kb new_bytes old_bytes
    local service_created=0 dns_changed=0

    # 拒绝被屏蔽的服务。
    unit_state="$(systemctl is-enabled "$SERVICE" 2>/dev/null)" || {
        if [[ -z "$unit_state" && "$(systemctl show "$SERVICE" -p LoadState --value)" == not-found ]]; then unit_state=not-found; fi
    }
    case "$unit_state" in
        enabled) was_enabled=1 ;;
        disabled|not-found) ;;
        *) red "无法安全确认 systemd 启用状态：$unit_state"; return 1 ;;
    esac
    if [[ "$unit_state" == "masked" ]] ||
       { [[ -L "$unit_file" ]] &&
         [[ "$(readlink -f "$unit_file" 2>/dev/null || true)" == "/dev/null" ]]; }; then
        red "服务 ${SERVICE} 已被屏蔽，停止安装。"
        return 1
    fi

    if [[ -f "$unit_file" ]] && ! grep -Eq '^ExecStart=/usr/local/bin/arinode[[:space:]]+server[[:space:]]+--config[[:space:]]+/etc/arinode/config.json([[:space:]]|$)' "$unit_file"; then red "现有服务启动路径不匹配，拒绝替换二进制。"; return 1; fi
    was_active="$(service_active_flag)" || return 1

    # 按实际新旧二进制大小检查剩余空间。
    local sz1 sz2 path length
    sz1="$(stat -c %s "${staging}/arinode")" && sz2="$(stat -c %s "${staging}/anctl")" || return 1
    [[ "$sz1" =~ ^[0-9]+$ && "$sz2" =~ ^[0-9]+$ ]] || return 1
    new_bytes=$((sz1+sz2))
    old_bytes=0
    for path in "$ARINODE_BIN" "$ANCTL_BIN"; do
        if [[ -f "$path" ]]; then
            length="$(stat -c %s "$path")" || return 1
            [[ "$length" =~ ^[0-9]+$ ]] || return 1
            old_bytes=$((old_bytes+length))
        fi
    done
    # 旧文件写入暂存区，新文件写入程序目录。不同分区分别核算。
    local bin_dev staging_dev
    bin_dev="$(stat -c %d -- "$BIN_DIR")" && staging_dev="$(stat -c %d -- "$staging")" || return 1
    if [[ "$bin_dev" != "$staging_dev" && "$old_bytes" -gt 0 ]]; then
        required_kb=$(( (old_bytes + 1023) / 1024 ))
        available_kb="$(df -Pk -- "$staging" | awk 'NR==2 {print $4}')" || return 1
        if [[ ! "$available_kb" =~ ^[0-9]+$ ]] || ((available_kb < required_kb)); then
            red "暂存区空间不足，无法保存原程序。"; return 1
        fi
        old_bytes=0
    fi
    required_kb=$(( (new_bytes + old_bytes + 1023) / 1024 + 32768 ))
    available_kb="$(df -Pk -- "$BIN_DIR" | awk 'NR==2 {print $4}')" || return 1
    if [[ ! "$available_kb" =~ ^[0-9]+$ ]] || (( available_kb < required_kb )); then
        red "磁盘空间不足，可用 ${available_kb:-未知} KB，需要约 ${required_kb} KB。"
        return 1
    fi

    # 备份所有现有文件；备份不完整则禁止替换。
    if [[ -f "$ARINODE_BIN" ]]; then
        if ! cp -p -- "$ARINODE_BIN" "${staging}/previous-arinode" ||
           ! cmp -s -- "$ARINODE_BIN" "${staging}/previous-arinode"; then
            red "旧 arinode 备份失败，停止安装。"
            return 1
        fi
    fi

    if [[ -f "$ANCTL_BIN" ]]; then
        if ! cp -p -- "$ANCTL_BIN" "${staging}/previous-anctl" ||
           ! cmp -s -- "$ANCTL_BIN" "${staging}/previous-anctl"; then
            red "旧 anctl 备份失败，停止安装。"
            return 1
        fi
    fi

    install_config_tx verify || return 1
    # 在正式路径所在文件系统中准备二进制临时文件。
    if ! install -m 755 "${staging}/arinode" "$arinode_tmp" ||
       [[ ! -s "$arinode_tmp" ]] ||
       ! cmp -s -- "${staging}/arinode" "$arinode_tmp" ||
       ! install -m 755 "${staging}/anctl" "$anctl_tmp" ||
       [[ ! -s "$anctl_tmp" ]] ||
       ! cmp -s -- "${staging}/anctl" "$anctl_tmp"; then
        rm -f -- "$arinode_tmp" "$anctl_tmp"
        red "新二进制准备或校验失败，旧文件未替换。"
        return 1
    fi

    # 统一原子恢复函数。没有旧文件时删除本次新建文件。
    ari_tx_restore() {
        local saved="$1" target="$2"
        local tmp previous_stamp
        previous_stamp="$(managed_paths_stamp "$target")" || return 1
        if [[ -e "$target" || -L "$target" ]]; then
            safe_regular "$target" || return 1
            if [[ -f "$saved" ]] && cmp -s -- "$target" "$saved"; then return 0; fi
            cmp -s -- "$target" "$staging/${target##*/}" || { red "程序发生外部修改，拒绝覆盖：$target"; return 1; }
        elif [[ -f "$saved" ]]; then
            red "程序被外部删除，保留恢复材料：$target"; return 1
        fi
        tmp="$(mktemp "${target}.rollback.XXXXXXXX")" || return 1
        if [[ -f "$saved" ]]; then
            if ! cp -a -- "$saved" "$tmp" ||
               ! cmp -s -- "$saved" "$tmp" ||
               ! paths_unchanged "$previous_stamp" "$target" || ! mv -fT -- "$tmp" "$target"; then
                rm -f -- "$tmp"
                return 1
            fi
        else
            rm -f -- "$tmp" || return 1
            paths_unchanged "$previous_stamp" "$target" && rm -f -- "$target" || return 1
        fi
        return 0
    }

    install_rollback() {
        trap '' INT TERM HUP
        red "安装事务失败，开始回滚。"
        local load_state
        # 避免在回滚中停用或重新加载外部新建的同名单元。
        if ((service_created)); then
            safe_regular "$unit_file" && cmp -s -- "$unit_file" "$staging/new-unit" ||
                { trap - EXIT; red "服务文件变化，停止自动回滚，恢复材料：$staging"; return 1; }
        elif ! paths_unchanged "$unit_stamp" "$unit_file"; then
            trap - EXIT; red "服务文件变化，停止自动回滚，恢复材料：$staging"; return 1
        fi
        load_state="$(systemctl show "$SERVICE" -p LoadState --value)" || { trap - EXIT; red "服务状态不可确认，材料：$staging"; return 1; }
        if [[ "$load_state" != not-found ]] && { ! systemctl stop "$SERVICE" || ! service_stopped; }; then trap - EXIT; red "服务无法停止，恢复材料保留在：$staging"; return 1; fi

        if ((dns_changed)); then install_config_tx rollback || rollback_errors=1; fi
        if ((replaced_anctl)); then
            ari_tx_restore "${staging}/previous-anctl" "$ANCTL_BIN" || rollback_errors=1
        fi
        if ((replaced_arinode)); then
            ari_tx_restore "${staging}/previous-arinode" "$ARINODE_BIN" || rollback_errors=1
        fi

        if ((enabled_by_transaction)); then
            systemctl disable "$SERVICE" >/dev/null 2>&1 || rollback_errors=1
        fi
        if ((service_created)); then
            { safe_regular "$unit_file" && cmp -s "$unit_file" "$staging/new-unit" && rm -f -- "$unit_file"; } || rollback_errors=1
        fi

        systemctl daemon-reload || rollback_errors=1
        if ((was_active && !rollback_errors)); then
            systemctl start "$SERVICE" && wait_service_stable || rollback_errors=1
        fi

        unset -f ari_tx_restore
        rm -f -- "$arinode_tmp" "$anctl_tmp" "$unit_tmp"

        if ((rollback_errors)); then
            # Rollback copies are still inside staging. Do not let the EXIT trap
            # delete the only remaining recovery material when rollback failed.
            trap - EXIT
            red "严重：回滚有步骤失败。临时恢复材料已保留：${staging}"
            red "请先人工检查并恢复文件及 systemd 状态，再手动清理该目录。"
        else
            red "本次安装已回滚，原有文件已恢复。"
        fi
        red "日志检查：journalctl -u ${SERVICE} -n 100 --no-pager"
        return 1
    }
    trap 'install_rollback || true; exit 130' INT TERM HUP
    # 替换正在运行的程序前先停止服务，避免旧进程继续运行。
    paths_unchanged "$unit_stamp" "$unit_file" || return 1
    if ((was_active)); then
        if ! systemctl stop "$SERVICE" || ! service_stopped; then
            red "无法确认当前 AriNode 已停止，未替换程序或配置。"
            if service_stopped; then systemctl start "$SERVICE" || yellow "原服务未恢复"; fi
            rm -f -- "$arinode_tmp" "$anctl_tmp" "$unit_tmp"
            return 1
        fi
    fi

    # 原子替换两个二进制。
    if ! install_config_tx verify; then install_rollback; return 1; fi
    for target in "$ARINODE_BIN" "$ANCTL_BIN"; do
        local saved="$staging/previous-${target##*/}"
        if [[ -f "$saved" ]]; then
            safe_regular "$target" && cmp -s -- "$target" "$saved" || { red "程序发生外部修改。"; install_rollback; return 1; }
        elif [[ -e "$target" || -L "$target" ]]; then red "程序路径被占用。"; install_rollback; return 1; fi
    done
    replaced_arinode=1
    if mv -fT -- "$arinode_tmp" "$ARINODE_BIN"; then
        :
    else
        tx_failed=1
    fi

    if ((tx_failed == 0)); then
        replaced_anctl=1
        if mv -fT -- "$anctl_tmp" "$ANCTL_BIN"; then
            :
        else
            tx_failed=1
        fi
    fi

    # 新服务文件先写临时文件，再验证并原子替换。
    if ((tx_failed == 0)) && ! paths_unchanged "$unit_stamp" "$unit_file"; then
        tx_failed=1
    elif ((tx_failed == 0)) && [[ "$unit_stamp" == absent ]]; then
        if ! cat > "$unit_tmp" <<'UNIT'
[Unit]
Description=AriNode node service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/arinode server --config /etc/arinode/config.json
WorkingDirectory=/etc/arinode
Restart=always
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
UNIT
        then
            tx_failed=1
        elif [[ ! -s "$unit_tmp" ]] ||
             ! chmod 644 "$unit_tmp" ||
             ! grep -q '^ExecStart=/usr/local/bin/arinode server --config /etc/arinode/config.json$' "$unit_tmp" ||
             ! cp -p -- "$unit_tmp" "$staging/new-unit" ||
             ! mv -nT -- "$unit_tmp" "$unit_file" || [[ -e "$unit_tmp" || -L "$unit_tmp" ]]; then
            tx_failed=1
        else
            service_created=1
        fi
    fi
    rm -f -- "$unit_tmp"

    # 新配置先写临时文件，校验 JSON 和内容后才替换正式配置。
    if ((tx_failed == 0)) && [[ "$config_mode" == new ]]; then
        dns_changed=1
        install_config_tx commit && install_config_tx check || tx_failed=1
    fi
    # 注册服务并执行启动健康检查。
    if ((tx_failed == 0)); then
        systemctl daemon-reload || tx_failed=1
        if ((tx_failed==0)); then
            check_managed_unit && [[ "$(systemctl show "$SERVICE" -p LoadState --value)" == loaded ]] || tx_failed=1
        fi
        if ((tx_failed == 0)); then
            if ((was_enabled == 0)); then enabled_by_transaction=1; fi
            systemctl enable "$SERVICE" || tx_failed=1
        fi
        if ((tx_failed == 0)); then
            systemctl start "$SERVICE" || tx_failed=1
            if ((tx_failed == 0)) && ! wait_service_stable; then
                tx_failed=1
            fi
        fi
    fi

    if ((tx_failed)); then install_rollback; return 1; fi
    if ! install_manager_command; then
        red "管理命令安装失败，正在撤销本次后端安装。"
        install_rollback
        return 1
    fi

    trap '' INT TERM HUP
    : > "$staging/committed" || { trap - EXIT; red "安装已完成，但无法标记事务提交；保留：$staging"; return 1; }
    trap - INT TERM HUP
    unset -f ari_tx_restore
    # ---------------- 安全安装事务结束 ----------------

    green "AriNode 已安装，服务及节点状态检查通过。"
    ui_field "管理命令" "ari-node"
    ui_field "核心命令" "arinode"
    ui_field "后端版本" "${release_version}"
    ui_field "主程序  " "${ARINODE_BIN}"
    ui_field "管理程序" "${ANCTL_BIN}"
    ui_field "运行内核" "${core_type:-保留现有配置}"
    ui_field "配置文件" "${CONFIG}"
    ui_field "系统服务" "${SERVICE}"
    if [[ "$config_mode" == new && "$dns_choice" != y ]]; then
        yellow "已按选择跳过自定义 DNS。"
    fi
    return 0
}

# Isolate install-time EXIT cleanup and shell state from the interactive manager.
install_arinode() {
    ari_locked _install_arinode_impl "$@"
}

# -------------------- Sing-box / Xray 双内核自定义 DNS --------------------
# Sing-box: Cores[].OriginalPath -> sing_origin.json
# Xray: Cores[].DnsConfigPath -> xray_dns.json; Nodes[].EnableDNS / DNSType

ari_locked() (
    require_command flock || return 1
    local lock=/run/ari-node-manager.lock
    [[ ! -e "$lock" ]] || safe_regular "$lock" || { red "管理锁文件不安全。"; return 1; }
    [[ ! -L "$lock" && ( ! -e "$lock" || -f "$lock" ) ]] || { red "管理锁路径异常"; return 1; }
    exec 9>>"$lock" || return 1
    flock -n 9 || { red "其他 AriNode 管理操作正在运行，请稍后再试。"; return 1; }
    case "$1" in
        _uninstall_arinode) ;;
        _service_action)
            check_managed_unit required && official_upgrade_lock || return 1
            if [[ "${2:-}" != stop ]]; then
                require_command python3 && check_config_paths || return 1
            fi ;;
        _dns_apply|_dns_disable|_cert_manager|_edit_config|_restore_backup) check_managed_unit && check_config_paths && official_upgrade_lock || return 1 ;;
        *) check_config_paths || return 1 ;;
    esac
    "$@" || return $?
)

dns_python() { require_command python3 || return 1; }

reset_managed_dns() {
    [[ -e "$DNS_META" ]] || return 0
    python3 -I - "$1" "$DNS_META" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" <<'PY_RESET_DNS'
import json,sys,pathlib
def unique_dns_fields(pairs):
    fields=dict(pairs)
    if len(fields)!=len(pairs): raise SystemExit("DNS 相关 JSON 存在重复字段，请先核对文件。")
    return fields
old,meta,sing,xray=map(pathlib.Path,sys.argv[1:])
data=json.loads(meta.read_text(),object_pairs_hook=unique_dns_fields)
cfg=json.loads(old.read_text(),object_pairs_hook=unique_dns_fields) if old.is_file() else {}
cores=cfg.get('Cores',[])
records=data.get('managed') if data.get('version')==3 else {'sing':{'path':data.get('managed_path')}} if data.get('version') in (1,2) else None
if not isinstance(records,dict): raise SystemExit('旧 DNS 元数据异常，拒绝自动清理。')
paths=[]
for kind,target,field in [('sing',sing,'OriginalPath'),('xray',xray,'DnsConfigPath')]:
    rec=records.get(kind)
    if not rec: continue
    if not isinstance(rec,dict) or rec.get('path')!=str(pathlib.Path('/etc/arinode')/target.name) or not any(isinstance(c,dict) and c.get(field)==str(pathlib.Path('/etc/arinode')/target.name) for c in cores):
        raise SystemExit('旧 DNS 文件归属无法确认，拒绝自动删除：'+str(target))
    if target.is_symlink() or not target.is_file(): raise SystemExit('旧 DNS 路径异常：'+str(target))
    native=json.loads(target.read_text(),object_pairs_hook=unique_dns_fields)
    if kind=='sing':
        dns=native.get('dns',{});route=native.get('route',{})
        tags={rec.get('tag','unlock-dns'),rec.get('system_tag','arinode-system-dns')}
        if set(native)-{'dns','route'} or set(dns)-{'servers','final'} or set(route)-{'default_domain_resolver'} or any(not isinstance(v,dict) or v.get('tag') not in tags for v in dns.get('servers',[])):
            raise SystemExit('旧 DNS 含额外规则或用户内容，拒绝自动删除：'+str(target))
    else:
        servers=native.get('servers',[])
        if set(native)-{'servers','queryStrategy'} or len(servers)!=1 or (isinstance(servers[0],dict) and servers[0].get('tag')!=rec.get('server_tag','arinode-unlock-dns')) or (not isinstance(servers[0],dict) and servers[0]!='localhost'):
            raise SystemExit('旧 Xray DNS 含额外规则或用户内容，拒绝自动删除：'+str(target))
    if kind=='sing':
        items=dns.get('servers',[])
        if len(items)!=1 or set(items[0])-{'type','tag','server','server_port','address','prefer_go'} or dns.get('final') not in tags or route.get('default_domain_resolver') not in tags:
            raise SystemExit('旧 Sing-box DNS 条目含自定义内容，拒绝清理。')
    else:
        if isinstance(servers[0],dict) and set(servers[0])-{'tag','address','port'}: raise SystemExit('旧 Xray 条目含自定义内容，拒绝清理。')
    paths.append(target)
for target in paths: target.unlink()
meta.unlink()
PY_RESET_DNS
}

# Temporary transaction snapshots live only in /run. They are not user backups
# and are deleted after a successful restart, rollback, or deferred restart.
snapshot_arinode_transaction() {
    local dir="$1"; shift
    mkdir -m 700 -p -- "$dir" || return 1
    local path base
    for path in "$@"; do
        base="${path##*/}"
        [[ ! -L "$path" ]] || { red "事务路径是符号链接：$path"; return 1; }
        if [[ -e "$path" ]]; then
            [[ -f "$path" || ( "$path" == "$CERT_DIR" && -d "$path" ) ]] || return 1
            cp -a -- "$path" "$dir/$base" || return 1
            : > "$dir/$base.present" || return 1
        else
            : > "$dir/$base.absent" || return 1
        fi
    done
}

guarded_rollback_ok() {
    local dir="$1"; shift
    local path base expected actual
    [[ -e "$dir/guarded" ]] || return 0
    for path in "$@"; do
        base="${path##*/}"
        [[ -f "$dir/$base.expected" ]] || continue
        [[ ! -L "$path" ]] || return 1
        if [[ -f "$dir/$base.present" && -f "$path" ]] && cmp -s "$path" "$dir/$base"; then continue; fi
        if [[ -f "$dir/$base.absent" && ! -e "$path" ]]; then continue; fi
        [[ -f "$path" ]] || return 1
        read -r expected < "$dir/$base.expected" || return 1
        actual="$(sha256sum "$path")" || return 1
        [[ "${actual%% *}" == "$expected" ]] || return 1
    done
}

restore_arinode_transaction() {
    local dir="$1"; shift
    local path base tmp failed=0 expected actual previous_stamp
    if [[ -e "$dir/guarded" ]]; then
        local -a changed=()
        for path in "$@"; do
            base="${path##*/}"
            [[ -f "$dir/$base.expected" ]] || continue
            [[ ! -L "$path" ]] || return 1
            if [[ -f "$dir/$base.present" ]] && [[ -f "$path" ]] && cmp -s "$path" "$dir/$base"; then continue; fi
            if [[ -f "$dir/$base.absent" && ! -e "$path" ]]; then continue; fi
            [[ -f "$path" ]] || { red "事务文件被外部移除：$path"; return 1; }
            read -r expected < "$dir/$base.expected" || return 1
            actual="$(sha256sum "$path")" || return 1
            [[ "${actual%% *}" == "$expected" ]] || { red "文件有外部修改，拒绝覆盖：$path"; return 1; }
            changed+=("$path")
        done
        set -- "${changed[@]}"
    fi
    for path in "$@"; do
        base="${path##*/}"
        if [[ -f "$dir/$base.present" && ! -e "$dir/$base.absent" && ! -L "$dir/$base" && ( -f "$dir/$base" || ( "$path" == "$CERT_DIR" && -d "$dir/$base" ) ) ]]; then
            :
        elif [[ -f "$dir/$base.absent" && ! -e "$dir/$base.present" && ! -e "$dir/$base" ]]; then
            :
        else
            red "快照不完整：$dir/$base"; return 1
        fi
        [[ ! -L "$path" ]] || return 1
    done
    for path in "$@"; do
        base="${path##*/}"
        previous_stamp="$(managed_paths_stamp "$path")" || return 1
        if [[ -e "$dir/guarded" ]]; then
            safe_regular "$path" || return 1
            read -r expected < "$dir/$base.expected" || return 1
            actual="$(timeout --kill-after=3s 30s sha256sum -- "$path")" || return 1
            [[ "${actual%% *}" == "$expected" ]] || { red "回滚期间发现外部修改：$path"; return 1; }
        fi
        if [[ -f "$dir/$base.absent" ]]; then
            paths_unchanged "$previous_stamp" "$path" || return 1
            if [[ "$path" == "$CERT_DIR" ]]; then rm -rf -- "$path" || failed=1; else rm -f -- "$path" || failed=1; fi
        elif [[ -d "$dir/$base" ]]; then
            tmp="$(mktemp -d "${path}.restore.XXXXXXXX")" || { failed=1; continue; }
            if cp -a -- "$dir/$base" "$tmp/new" && { [[ ! -e "$path" ]] || mv -T -- "$path" "$tmp/old"; }; then
                if mv -T -- "$tmp/new" "$path"; then rm -rf -- "$tmp" || failed=1
                else
                    [[ ! -e "$tmp/old" ]] || mv -T -- "$tmp/old" "$path" || true
                    red "证书回滚失败，恢复材料保留：$tmp"; failed=1
                fi
            else rm -rf -- "$tmp"; failed=1; fi
        else
            tmp="$(mktemp "${path}.restore.XXXXXXXX")" || { failed=1; continue; }
            if ! cp -a -- "$dir/$base" "$tmp" || ! cmp -s -- "$dir/$base" "$tmp" ||
               ! paths_unchanged "$previous_stamp" "$path" || ! mv -fT -- "$tmp" "$path"; then
                rm -f -- "$tmp"; failed=1
            fi
        fi
    done
    return "$failed"
}

check_node_readiness() {
    timeout --kill-after=1s 5s python3 -I - "$CONFIG" "$1" <<'PY_READY'
import json,sys,urllib.request,urllib.error,pathlib
try:
    cfg=json.loads(pathlib.Path(sys.argv[1]).read_text())
    pid=int(sys.argv[2])
    env=dict(x.split(b'=',1) for x in pathlib.Path(f'/proc/{pid}/environ').read_bytes().split(b'\0') if b'=' in x)
    token=env.get(b'ARINODE_STATUS_TOKEN',b'').decode()
    args=[v.decode() for v in pathlib.Path(f'/proc/{pid}/cmdline').read_bytes().split(b'\0') if v]
    addr='127.0.0.1:18086'
    for i,arg in enumerate(args):
        if arg.startswith('--status-listen='): addr=arg.split('=',1)[1]
        elif arg=='--status-listen' and i+1<len(args): addr=args[i+1]
    from urllib.parse import urlsplit
    import ipaddress
    u=urlsplit('http://'+addr)
    if not u.hostname or not u.port or (u.hostname!='localhost' and not ipaddress.ip_address(u.hostname).is_loopback) or u.path or u.query or u.fragment: raise ValueError('not a local status API')
    req=urllib.request.Request('http://'+addr+'/v1/status',headers={'Authorization':'Bearer '+token} if token else {})
    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self,*a,**kw): return None
    opener=urllib.request.build_opener(urllib.request.ProxyHandler({}),NoRedirect())
    with opener.open(req,timeout=2) as response:
        raw=response.read(4*1024*1024+1)
        if response.length and len(raw)<=4*1024*1024: raise ValueError("HTTP 响应提前结束")
    if len(raw)>4*1024*1024: raise ValueError('status response too large')
    data=json.loads(raw)
    if not isinstance(data,dict) or data.get('service')!='AriNode': raise SystemExit(21)
    # Go 的空节点切片可能编码为 null。其他非数组类型均为无效响应。
    nodes=data.get('nodes')
    if 'nodes' not in data: raise SystemExit(21)
    if nodes is None: nodes=[]
    if not isinstance(nodes,list): raise SystemExit(21)
    panelmap={p.get('Name'):p for p in cfg.get('Panels',[])}
    allow_wait=cfg.get('AllowEmpty') is True or bool(cfg.get('Machines'))
    def ident(host,typ,nid,mid):
        if type(nid) is not int or nid<=0 or type(mid) is not int or mid<0:
            raise SystemExit(21)
        if not isinstance(host,str) or not host.strip() or (typ is not None and not isinstance(typ,str)):
            raise SystemExit(21)
        host=host.rstrip('/')
        if mid:
            addr=urlsplit(host)
            host=addr._replace(netloc=addr.netloc.lower()).geturl()
        return (host,str(typ or '').lower(),nid,mid)
    wanted=set()
    discovered=set()
    for n in cfg.get('Nodes') or []:
        api=n.get('ApiConfig',n)
        panel=panelmap.get(n.get('Panel'),{}) if n.get('Panel') else {}
        mid=api.get('MachineID') or panel.get('MachineID') or 0
        nid=api.get('NodeID') or 0
        if mid: allow_wait=True
        if nid>0:
            source=panel or api
            host=source.get('ApiHost',source.get('APIHost'))
            binding=ident(host,api.get('NodeType'),nid,mid)
            # 自动发现允许仅指定节点编号，协议由机器接口补齐。
            if mid and not binding[1] and api.get('MachineAutoDiscover') is not False and api.get('Cluster') is None:
                discovered.add((binding[0],nid,mid))
            else:
                wanted.add(binding)
    if any(not isinstance(n,dict) for n in nodes): raise SystemExit(21)
    if any(n.get('state')!='running' for n in nodes): raise SystemExit(22)
    if any(not isinstance(n.get('type'),str) or not n['type'].strip() for n in nodes): raise SystemExit(21)
    actual={ident(n.get('panel'),n.get('type'),n.get('id'),n.get('machine_id',0)) for n in nodes}
    if not wanted.issubset(actual): raise SystemExit(22)
    if discovered and not discovered.issubset({(h,i,m) for h,t,i,m in actual}): raise SystemExit(22)
    if not wanted and not allow_wait: raise ValueError('no configured nodes')
    if data.get('status')!=('running' if nodes else 'waiting'): raise SystemExit(23)
    if not nodes: print('状态 API 可用，当前等待机器发现/空节点；未验证实际节点流量。')
except urllib.error.HTTPError as exc:
    raise SystemExit(24 if exc.code in (401,403) else 25)
except (urllib.error.URLError, TimeoutError, ConnectionError):
    raise SystemExit(25)
except Exception:
    raise SystemExit(1)
PY_READY
}

wait_service_stable() {
    local state previous="" stable=0 attempt deadline=$((SECONDS+180))
    local pid current ready_rc=0
    for ((attempt=0; attempt<45 && SECONDS<deadline; attempt++)); do
        state="$(systemctl show "$SERVICE" -p ActiveState -p SubState -p MainPID -p NRestarts 2>/dev/null)" || state=""
        if grep -qx 'ActiveState=active' <<< "$state" && grep -qx 'SubState=running' <<< "$state" && grep -Eq '^MainPID=[1-9][0-9]*$' <<< "$state"; then
            if [[ "$state" == "$previous" ]]; then stable=$((stable+1)); else stable=1; fi
            if ((stable>=4)); then
                pid="$(sed -n 's/^MainPID=//p' <<< "$state")"
                # 重启前处于运行状态时，旧进程通过健康检查也不能算作重启成功。
                if [[ "$pid" == "${1:-}" ]]; then return 26; fi
                if check_node_readiness "$pid"; then
                    # API 查询期间 PID 或重启计数改变，旧进程的就绪结果不再有效。
                    if current="$(systemctl show "$SERVICE" -p ActiveState -p SubState -p MainPID -p NRestarts 2>/dev/null)" &&
                       [[ "$current" == "$state" ]]; then return 0; fi
                    stable=0
                    ready_rc=1
                else ready_rc=$?
                fi
            fi
        else
            stable=0
        fi
        previous="$state"
        sleep 1
    done
    # 仅独立启动和重启需要细分失败原因，其他调用保留原有提示和返回值。
    if (($#)); then
        if ((stable>=4 && ready_rc!=0)); then return "$ready_rc"; fi
        return 1
    fi
    red "AriNode 进程或节点未通过状态 API 核验。请检查本机回环状态 API、监听端口占用、证书及面板同步。"
    return 1
}

abort_config_transaction() {
    local dir="$1" was_active="$2"; shift 2
    trap '' INT TERM HUP
    if [[ -d "$dir" ]]; then
        # 尚未重启服务时只撤销已记录的文件，包含以点开头的 DNS 元数据。
        if [[ -f "$dir/guarded" && ! -f "$dir/runtime" ]]; then
            if restore_arinode_transaction "$dir" "$@" && cleanup_install_certs "$dir/cert-created"; then
                rm -rf -- "$dir"
                red "操作中断，已撤销本次文件修改，服务未重启。"
            else
                red "操作中断，文件未能完全恢复。请核查 $dir 中的恢复材料。"
            fi
            exit 130
        fi
        if ! guarded_rollback_ok "$dir" "$@"; then red "配置被外部修改，未停止服务；恢复材料：$dir"; exit 130; fi
        if systemctl stop "$SERVICE" && service_stopped &&
           restore_arinode_transaction "$dir" "$@" && cleanup_install_certs "$dir/cert-created"; then
            if [[ "$was_active" != 1 ]] || { systemctl start "$SERVICE" && wait_service_stable; }; then
                rm -rf -- "$dir"; red "操作中断，原配置已恢复。"; exit 130
            fi
        fi
        red "操作中断；自动回滚未完成，恢复材料：$dir"
    fi
    exit 130
}

restart_with_transaction() {
    local dir="$1" was_active="$2"; shift 2
    local path base expected actual
    if [[ -e "$dir/guarded" ]]; then
        for path in "$@"; do
            base="${path##*/}"
            if [[ -f "$dir/$base.expected" ]]; then
                if safe_regular "$path" && read -r expected < "$dir/$base.expected" &&
                   actual="$(timeout --kill-after=3s 30s sha256sum -- "$path")" &&
                   [[ "${actual%% *}" == "$expected" ]]; then continue; fi
            elif [[ -f "$dir/$base.present" ]] && safe_regular "$path" && cmp -s -- "$path" "$dir/$base"; then
                continue
            elif [[ -f "$dir/$base.absent" && ! -e "$path" && ! -L "$path" ]]; then
                continue
            fi
            red "重启前发现外部配置修改或文件无法核验，未重启。恢复材料位于 $dir"
            return 1
        done
    fi
    if ! : > "$dir/runtime"; then
        trap '' INT TERM HUP
        if restore_arinode_transaction "$dir" "$@" && cleanup_install_certs "$dir/cert-created"; then
            rm -rf -- "$dir"
            red "无法写入重启记录，已撤销本次修改，服务未重启。"
        else
            red "无法写入重启记录，未重启服务，恢复材料保留在：$dir"
        fi
        return 1
    fi
    if systemctl restart "$SERVICE" && wait_service_stable; then
        rm -rf -- "$dir"
        green "AriNode 已重启，配置事务完成。"
        return 0
    fi
    red "重启失败，正在恢复操作前的临时配置快照……"
    local rollback_failed=0 service_restore_failed=0
    if ! guarded_rollback_ok "$dir" "$@"; then red "配置被外部修改，未停止服务；恢复材料：$dir"; return 1; fi
    if ! systemctl stop "$SERVICE" || ! service_stopped; then red "无法停止失败服务；恢复材料保留在：$dir"; return 1; fi
    if ! restore_arinode_transaction "$dir" "$@"; then
        rollback_failed=1
        red "警告：临时回滚文件恢复不完整，请立即检查 $CONFIG_DIR。"
    fi
    if ((rollback_failed == 0)); then
        cleanup_install_certs "$dir/cert-created" || rollback_failed=1
    fi
    if ((rollback_failed == 0)); then
        if [[ "$was_active" == "1" ]]; then
            if ! systemctl start "$SERVICE" || ! wait_service_stable; then
                service_restore_failed=1
                red "警告：原配置已恢复，但原服务未能重新启动。"
            else
                yellow "原配置已恢复，服务已重新启动。"
            fi
        else
            systemctl stop "$SERVICE" >/dev/null 2>&1 || service_restore_failed=1
            yellow "原配置已恢复；操作前服务未运行，因此保持停止状态。"
        fi
    fi
    if ((rollback_failed || service_restore_failed)); then
        yellow "为便于人工恢复，临时事务快照保留在：$dir"
    else
        rm -rf -- "$dir"
    fi
    return 1
}

dns_status() {
    [[ -f "$CONFIG" ]] || { yellow "尚未找到 config.json：$CONFIG"; return 1; }
    python3 -I - "$CONFIG" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" "$DNS_META" <<'PY_DNS_STATUS'
import json,os,pathlib,sys

def ui_tint(text, code):
    if code and sys.stdout.isatty() and os.environ.get("TERM") != "dumb" and not os.environ.get("NO_COLOR"):
        return f"\033[{code}m{text}\033[0m"
    return str(text)
def unique_dns_fields(pairs):
    fields=dict(pairs)
    if len(fields)!=len(pairs): raise SystemExit("DNS 相关 JSON 存在重复字段，请先核对文件。")
    return fields
cfgp,singp,xrayp,metap=map(pathlib.Path,sys.argv[1:])
try: cfg=json.loads(cfgp.read_text(encoding='utf-8'),object_pairs_hook=unique_dns_fields)
except Exception as e: print(ui_tint('  config.json 读取失败：'+str(e),'31')); sys.exit(1)
cores=cfg.get('Cores') or []; nodes=cfg.get('Nodes') or []
def norm(v):
 v=str(v or '').strip().lower(); return 'sing' if v in ('','sing','singbox','sing-box') else v
def opts_of(n):
 return n.get('Options') if isinstance(n.get('Options'),dict) else n
used_types=set()
if isinstance(nodes,list) and nodes:
 for n in nodes:
  if not isinstance(n,dict): continue
  opts=opts_of(n); name=str(opts.get('CoreName') or '').strip()
  if name:
   match=next((c for c in cores if isinstance(c,dict) and str(c.get('Name') or '').strip()==name),None)
   if match: used_types.add(norm(match.get('Type')))
  else: used_types.add(norm(opts.get('Core') or 'sing'))
else:
 used_types={norm(c.get('Type')) for c in cores if isinstance(c,dict)}
sing=[c for c in cores if isinstance(c,dict) and norm(c.get('Type'))=='sing']
xray=[c for c in cores if isinstance(c,dict) and norm(c.get('Type'))=='xray']
if 'sing' in used_types and not sing: sing=[{}]
if 'xray' in used_types and not xray: xray=[{}]
print('  Sing-box  ' + (ui_tint('已检测到', '32') if sing else '未检测到'))
print('  Xray      ' + (ui_tint('已检测到', '32') if xray else '未检测到'))
if metap.exists():
 try: meta=json.loads(metap.read_text(encoding='utf-8'),object_pairs_hook=unique_dns_fields)
 except Exception as e: print(ui_tint('  DNS 元数据损坏：'+str(e),'31')); sys.exit(1)
 if not isinstance(meta,dict): sys.exit('DNS 元数据格式错误。')
 if meta.get('version') in (1,2):
  print(ui_tint('  旧版 Sing-box DNS 将在修改或停用时自动迁移。','33'))
  try:
   servers=json.loads(singp.read_text(),object_pairs_hook=unique_dns_fields)['dns']['servers']
   print('  当前地址  '+next(str(s.get('address') or s.get('server')) for s in servers if s.get('tag')=='unlock-dns'))
  except Exception: sys.exit('无法读取旧版 DNS 文件。')
  sys.exit(0)
 if meta.get('version')!=3 or not isinstance(meta.get('managed'),dict) or not isinstance(meta.get('nodes'),dict): sys.exit('DNS 元数据结构异常。')
 state=meta.get('state','unknown')
 if state not in ('enabled','disabled'): sys.exit('DNS 管理状态异常。')
 invalid=False
 if state=='enabled' and any(isinstance(r,dict) and r.get('layout')!='flat' for r in (meta.get('nodes') or {}).values()):
  print(ui_tint('  注意  旧版 Xray DNS 可能未生效，请重新设置并重启。','33')); invalid=True
 for key,group,field,target in [('sing',sing,'OriginalPath',singp),('xray',xray,'DnsConfigPath',xrayp)]:
  if (meta.get('managed') or {}).get(key) and (not target.is_file() or not any(c.get(field)==str(target) for c in group)):
   print(ui_tint('  注意  '+key+' DNS 文件或内核引用与记录不符，请核对菜单 9。','33')); invalid=True
 print('  DNS 配置  '+(ui_tint('已启用自定义 DNS','32') if state=='enabled' else '已停用自定义 DNS，保留专用分流'))
 if meta.get('ip') and state=='enabled': print('  当前地址  '+ui_tint(meta['ip'],'1'))
 elif meta.get('ip') and state=='disabled': print('  上次地址  '+str(meta['ip']))
 if meta.get('managed',{}).get('sing'): print('  配置文件  '+str(singp))
 if meta.get('managed',{}).get('xray'): print('  配置文件  '+str(xrayp))
 import ipaddress,urllib.parse
 try:
  if not any(meta['managed'].get(k) for k in ('sing','xray')): raise ValueError('缺少 DNS Core 管理记录')
  ip=ipaddress.ip_address(meta['ip']) if state=='enabled' else None
  for key,target,field in [('sing',singp,'OriginalPath'),('xray',xrayp,'DnsConfigPath')]:
   rec=meta['managed'].get(key)
   if not rec: continue
   if not isinstance(rec,dict) or rec.get('path')!=str(target): raise ValueError('invalid record')
   if not isinstance(rec.get('cores'),list) or not rec['cores']: raise ValueError('Core 管理记录缺失')
   for saved in rec['cores']:
    matches=[c for c in cores if norm(c.get('Type'))==norm(saved.get('type')) and str(c.get('Name') or '')==str(saved.get('name') or '')]
    if len(matches)!=1 or matches[0].get(field)!=str(target): raise ValueError('Core 引用不一致')
   native=json.loads(target.read_text(),object_pairs_hook=unique_dns_fields)
   if key=='sing':
    tag=rec.get('tag','unlock-dns') if state=='enabled' else rec.get('system_tag','arinode-system-dns')
    dns=native['dns']
    match=[v for v in dns['servers'] if isinstance(v,dict) and v.get('tag')==tag]
    if len(match)!=1 or dns.get('final')!=tag or native.get('route',{}).get('default_domain_resolver')!=tag: raise ValueError('Sing-box 默认解析器不一致')
    if state=='enabled':
     if match[0].get('type')!='udp' or ipaddress.ip_address(match[0].get('server'))!=ip or match[0].get('server_port',53)!=53: raise ValueError('Sing-box DNS IP/端口不一致')
    elif match[0].get('type')!='local' or match[0].get('prefer_go') is not True: raise ValueError('Sing-box 未切换到系统解析器')
   else:
    servers=native['servers']
    if not servers: raise ValueError('Xray DNS servers 为空')
    if state=='enabled':
     if not isinstance(servers[0],dict) or ipaddress.ip_address(servers[0]['address'])!=ip or servers[0].get('port',53)!=53 or servers[0].get('tag')!=rec.get('server_tag','arinode-unlock-dns'): raise ValueError('Xray DNS IP/标签不一致')
    elif servers[0]!='localhost': raise ValueError('Xray 未切换到系统解析器')
    if native.get('script'): raise ValueError('Xray DNS 被 Lua 脚本接管')
  if state=='disabled' and meta['nodes']: raise ValueError('停用后仍有未恢复的节点记录')
  if state=='enabled':
   for key,rec in meta['nodes'].items():
    if not isinstance(rec,dict) or rec.get('layout')!='flat' or rec.get('managed') is not True: raise ValueError('节点管理记录异常')
    stable=rec.get('stable_key') or '|'.join(key.split('|')[:4])
    matches=[]
    for n in nodes:
     api=n.get('ApiConfig',n); host=str(api.get('ApiHost') or api.get('APIHost') or '').strip()
     u=urllib.parse.urlsplit(host)
     host=urllib.parse.urlunsplit((u.scheme.lower(),u.netloc.lower(),u.path.rstrip('/'),u.query,u.fragment)) if u.scheme and u.netloc else host.rstrip('/')
     ident='|'.join((host,str(n.get('Panel') or '').strip(),str(api.get('NodeID') or '').strip(),str(api.get('NodeType') or '').strip().lower()))
     if ident==stable: matches.append(n)
    if len(matches)!=1 or opts_of(matches[0]).get('EnableDNS') is not True or opts_of(matches[0]).get('DNSType')!='UseIP': raise ValueError('Xray 节点 DNS 字段不一致')
 except Exception as exc:
  print(ui_tint('  DNS 文件与管理记录不一致：'+str(exc),'31')); invalid=True
 if invalid: sys.exit(1)
else:
 print('  DNS 配置  '+ui_tint('尚未由本脚本配置','33'))
 for c in sing: print('  Sing-box OriginalPath  '+str(c.get('OriginalPath') or '未设置（内核默认）'))
 for c in xray: print('  Xray DnsConfigPath     '+str(c.get('DnsConfigPath') or '未设置（内核默认）'))
PY_DNS_STATUS
}

dns_apply() { ari_locked _dns_apply "$@"; }
_dns_apply() {
    require_arinode || return 1
    arinode_config_state || return 1
    check_backend_version || return 1
    dns_python || return 1
    [[ -f "$CONFIG" ]] || { red "找不到配置文件：$CONFIG"; return 1; }
    local current="1.1.1.1" dns_ip="${1:-}" txn_dir service_was_active=0
    if [[ -f "$DNS_META" ]]; then
        current="$(python3 -I - "$DNS_META" <<'PY_DNS_CURRENT' 2>/dev/null || true
import json,sys
try: print(json.load(open(sys.argv[1],encoding='utf-8')).get('ip') or '1.1.1.1')
except Exception: print('1.1.1.1')
PY_DNS_CURRENT
)"
    fi
    echo
    ui_note 36 "说明" "根据 config.json 自动识别 Sing-box 和 Xray。"
    if [[ -z "$dns_ip" ]]; then
        read -e -r -p "  请输入 DNS 解锁 IP [${current}]： " dns_ip || return 1
        dns_ip="${dns_ip:-$current}"
    fi
    txn_dir="$(mktemp -d /run/arinode-dns-txn.XXXXXX)" || { red "无法创建临时 DNS 事务目录。"; return 1; }
    chmod 700 "$txn_dir" || { rm -rf -- "$txn_dir"; return 1; }
    if [[ "${2:-}" != defer ]]; then service_was_active="$(service_active_flag)" || { rm -rf -- "$txn_dir"; return 1; }; fi
    if ! snapshot_arinode_transaction "$txn_dir" "$CONFIG" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" "$DNS_META"; then
        rm -rf -- "$txn_dir"; red "无法创建 DNS 临时回滚快照。"; return 1
    fi
    : > "$txn_dir/guarded" || { rm -rf -- "$txn_dir"; return 1; }
    if [[ "${2:-}" != defer ]]; then trap 'abort_config_transaction "$txn_dir" "$service_was_active" "$CONFIG" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" "$DNS_META"' INT TERM HUP; fi
    if ! ARI_TX_DIR="$txn_dir" timeout --foreground --kill-after=5s 300s python3 -I - "$CONFIG" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" "$DNS_META" "$dns_ip" <<'PY_DNS_APPLY'
import ipaddress,json,os,pathlib,sys,tempfile,subprocess,urllib.parse,urllib.request,urllib.error
def unique_dns_fields(pairs):
    fields=dict(pairs)
    if len(fields)!=len(pairs): raise SystemExit("DNS 相关 JSON 存在重复字段，请先核对文件。")
    return fields
def dns_error(kind,exc,trace):
 msg=str(exc) if kind is ValueError and not isinstance(exc,json.JSONDecodeError) else kind.__name__
 print('DNS 配置校验或写入失败：'+msg,file=sys.stderr)
sys.excepthook=dns_error
class SameOriginRedirect(urllib.request.HTTPRedirectHandler):
 def redirect_request(self,req,fp,code,msg,headers,newurl):
  a,b=urllib.parse.urlsplit(req.full_url),urllib.parse.urlsplit(newurl)
  if (a.scheme,a.hostname,a.port)!=(b.scheme,b.hostname,b.port): raise ValueError('面板跳转到不同来源，拒绝请求')
  return super().redirect_request(req,fp,code,msg,headers,newurl)
cfgp,singp,xrayp,metap=map(pathlib.Path,sys.argv[1:5]); ip=sys.argv[5]
def runtime_path(p): return str(pathlib.Path('/etc/arinode')/p.name)
def environment_value(name):
 if not name: return ''
 value=os.environ.get(name,'')
 try:
  result=subprocess.run(['systemctl','show','arinode','--property=MainPID','--value'],capture_output=True,text=True,timeout=5,check=True)
  pid=int(result.stdout.strip()); raw=pathlib.Path(f'/proc/{pid}/environ').read_bytes(); prefix=name.encode()+b'='
  for item in raw.split(b'\0'):
   if item.startswith(prefix):
    actual=item[len(prefix):].decode('utf-8',errors='strict')
    if value and value!=actual: raise RuntimeError('终端与 systemd 凭据不一致')
    return actual
 except PermissionError as exc:
  print(f'警告：无权读取 AriNode systemd 进程环境变量 {name!r}：{exc}',file=sys.stderr)
 except (subprocess.CalledProcessError,subprocess.TimeoutExpired,ValueError,FileNotFoundError): pass
 except Exception as exc:
  print(f'警告：读取 AriNode systemd 进程环境变量 {name!r} 失败：{exc}',file=sys.stderr)
 print('无法取得运行进程的 ApiKeyEnv；请核对服务环境。',file=sys.stderr)
 return ''
try:
 if "%" in ip: raise ValueError
 ipaddress.ip_address(ip)
except ValueError: raise SystemExit('DNS IP 无效，请输入 IPv4 或 IPv6 地址。')
for p in (cfgp,singp,xrayp,metap):
 if p.is_symlink(): raise SystemExit(f'检测到符号链接 {p}；为避免覆盖外部文件，停止操作。')
try: cfg=json.loads(cfgp.read_text(encoding='utf-8'),object_pairs_hook=unique_dns_fields)
except Exception as e: raise SystemExit('config.json 解析失败：'+str(e))
if not isinstance(cfg,dict): raise SystemExit('config.json 根节点必须是对象。')
nodes=cfg.get('Nodes')
if not isinstance(nodes,list) or not nodes: raise SystemExit('config.json 中没有有效 Nodes 数组。')
cores=cfg.get('Cores')
if cores is None: cores=[]
if not isinstance(cores,list): raise SystemExit('config.json 的 Cores 必须是数组。')
if any(not isinstance(c,dict) for c in cores): raise SystemExit('Cores 中存在非对象项目，拒绝修改。')
cfg['Cores']=cores

def norm(v):
 v=str(v or '').strip().lower()
 return 'sing' if v in ('','sing','singbox','sing-box') else v

def node_options(n):
 if 'Options' in n:
  if not isinstance(n['Options'],dict): raise ValueError(f'节点 {n.get("NodeID", "?")} 的 Options 不是对象。')
  return n['Options']
 return n

def node_api(n):
 api=n.get('ApiConfig')
 if api is not None:
  if not isinstance(api,dict): raise ValueError(f'节点 {n.get("NodeID", "?")} 的 ApiConfig 不是对象。')
  return api
 return n

def node_field(n,key,default=None):
 return n.get(key,default) if key=='Panel' else node_api(n).get(key,default)

def normalize_api_host(value):
 raw=str(value or '').strip()
 if not raw: return ''
 try:
  u=urllib.parse.urlsplit(raw)
 except ValueError as exc:
  raise ValueError(f'ApiHost 不是有效 URL：{raw}；{exc}')
 if u.scheme and u.netloc:
  return urllib.parse.urlunsplit((u.scheme.lower(),u.netloc.lower(),u.path.rstrip('/'),u.query,u.fragment))
 return raw.rstrip('/')

def stable_node_key(n):
 return '|'.join((normalize_api_host(node_field(n,'ApiHost')),str(node_field(n,'Panel') or '').strip(),
                  str(node_field(n,'NodeID') or '').strip(),str(node_field(n,'NodeType') or '').strip().lower()))

def saved_stable_key(key,saved):
 if isinstance(saved,dict) and saved.get('stable_key'):
  return str(saved.get('stable_key'))
 parts=str(key).split('|')
 if len(parts)<4: return ''
 parts[0]=normalize_api_host(parts[0])
 parts[1]=parts[1].strip()
 parts[2]=parts[2].strip()
 parts[3]=parts[3].strip().lower()
 return '|'.join(parts[:4])

def node_key(n):
 opts=node_options(n)
 return stable_node_key(n)+'|'+str(opts.get('CoreName') or '')+'|'+str(norm(opts.get('Core') or 'sing'))

def resolve_core(n):
 opts=node_options(n)
 name=str(opts.get('CoreName') or '').strip()
 if name:
  found=[i for i,c in enumerate(cores) if str(c.get('Name') or '').strip()==name]
  if len(found)!=1: raise ValueError(f'节点 {node_field(n,"NodeID","?")} 的 CoreName={name!r} 无法唯一匹配 Cores。')
  idx=found[0]; matched=norm(cores[idx].get('Type'))
  explicit=norm(opts.get('Core')) if opts.get('Core') else ''
  if explicit and explicit!=matched: raise ValueError(f'节点 {node_field(n,"NodeID","?")} 的 Core 与 CoreName 类型冲突。')
  return matched,idx
 kind=norm(opts.get('Core') or 'sing')
 if kind not in ('sing','xray'): return kind,None
 candidates=[i for i,c in enumerate(cores) if norm(c.get('Type'))==kind]
 unnamed=[i for i in candidates if not str(cores[i].get('Name') or '').strip()]
 if len(unnamed)>1: raise ValueError(f'存在多个未命名 {kind} Core，AriNode 的默认选择不明确。')
 if unnamed: return kind,unnamed[0]
 if candidates:
  candidates.sort(key=lambda i:str(cores[i].get('Name') or ''))
  return kind,candidates[0]
 return kind,None

def ensure_default_core(kind):
 # Match Selector.defaultCore(): prefer unnamed core; otherwise first named core
 # in lexical order; create an unnamed config only when no core of this type exists.
 candidates=[i for i,c in enumerate(cores) if norm(c.get('Type'))==kind]
 unnamed=[i for i in candidates if not str(cores[i].get('Name') or '').strip()]
 if len(unnamed)>1: raise ValueError(f'存在多个未命名 {kind} Core，无法匹配 AriNode 默认内核选择。')
 if unnamed: return unnamed[0]
 if candidates:
  candidates.sort(key=lambda i:str(cores[i].get('Name') or ''))
  return candidates[0]
 cores.append({'Type':kind})
 return len(cores)-1

def panel_auth_for_node(n):
 panel_name=str(node_field(n,'Panel') or '').strip()
 if panel_name:
  matches=[p for p in (cfg.get('Panels') or []) if isinstance(p,dict) and p.get('Name')==panel_name]
  if len(matches)!=1: raise ValueError(f'节点 {node_field(n,"NodeID","?")} 引用的 Panel={panel_name!r} 无法唯一匹配。')
  panel=matches[0]
  base=str(panel.get('ApiHost') or '').rstrip('/')
  token=str(panel.get('ApiKey') or '')
  env_name=str(panel.get('ApiKeyEnv') or '').strip()
  if not token and env_name: token=environment_value(env_name)

 else:
  api=node_api(n)
  base=str(api.get('ApiHost') or api.get('APIHost') or '').rstrip('/')
  token=str(api.get('ApiKey') or api.get('APIKey') or '')
 if not base or not token: raise ValueError(f'节点 {node_field(n,"NodeID","?")} 缺少有效面板 ApiHost/ApiKey，无法识别实际传输及 DNS 路由。')
 return base,token

_panel_data_cache={}
def panel_config_data(n):
 cache_key=(str(node_field(n,'Panel') or ''),normalize_api_host(node_field(n,'ApiHost') or ''),str(node_field(n,'NodeID') or ''),str(node_field(n,'NodeType') or ''))
 if cache_key in _panel_data_cache: return _panel_data_cache[cache_key]
 base,token=panel_auth_for_node(n)
 api=node_api(n)
 if api.get('MachineID') or any(p.get('Name')==n.get('Panel') and p.get('MachineID') for p in cfg.get('Panels',[])):
  raise ValueError('普通节点 DNS 查询不适用于机器凭据。')
 node_type=str(node_field(n,'NodeType') or '').strip().lower()
 node_type={'ss':'shadowsocks','v2ray':'vmess','hysteria2':'hysteria','hy2':'hysteria'}.get(node_type,node_type)
 if not node_type: raise ValueError(f'节点 {node_field(n,"NodeID","?")} 缺少 NodeType。')
 params=urllib.parse.urlencode({'token':token,'node_id':str(node_field(n,'NodeID') or ''),'node_type':node_type})
 req=urllib.request.Request(base+'/api/v1/server/UniProxy/config?'+params,headers={'Accept':'application/json','User-Agent':'AriNode-Manager/4.0'})
 try:
  with urllib.request.build_opener(SameOriginRedirect()).open(req,timeout=20) as rsp:
   raw=rsp.read(4*1024*1024+1)
   if rsp.length and len(raw)<=4*1024*1024: raise ValueError("HTTP 响应提前结束")
 except urllib.error.HTTPError as e: raise ValueError(f'读取 Xboard 节点 {node_field(n,"NodeID","?")} 配置失败：HTTP {e.code}')
 except urllib.error.URLError: raise ValueError(f'连接 Xboard 节点 {node_field(n,"NodeID","?")} 失败')
 if len(raw)>4*1024*1024: raise ValueError(f'Xboard 节点 {node_field(n,"NodeID","?")} 响应超过 4 MiB。')
 try: obj=json.loads(raw.decode('utf-8'))
 except Exception as e: raise ValueError(f'Xboard 节点 {node_field(n,"NodeID","?")} 响应不是有效 JSON：{e}')
 if not isinstance(obj,dict): raise ValueError('Xboard UniProxy 响应不是对象。')
 if str(obj.get('status','')).lower()=='fail': raise ValueError(f'Xboard 拒绝读取节点 {node_field(n,"NodeID","?")}')
 data=obj
 if data.get('data') is not None and not data.get('protocol'): raise ValueError('面板未返回顶层节点配置。')
 typ=str(data.get('protocol') or '').strip().lower()
 typ={'hysteria2':'hysteria','hy2':'hysteria','ss':'shadowsocks','v2ray':'vmess'}.get(typ,typ)
 if (typ and typ!=node_type) or (data.get('node_id') is not None and (type(data['node_id']) is not int or data['node_id']!=node_field(n,'NodeID'))):
  raise ValueError('面板 DNS 检查时节点身份或协议不一致。')
 if type(data.get('server_port')) is not int or not 1<=data['server_port']<=65535: raise ValueError('节点端口无效。')
 _panel_data_cache[cache_key]=data
 return data

def panel_network(n):
 data=panel_config_data(n)
 settings=data.get('protocol_settings') or data.get('protocolSettings') or {}
 network=data.get('network') or 'tcp'
 if isinstance(settings,dict) and settings.get('network') and settings['network']!=network:
  raise ValueError('嵌套 network 与后端读取的顶层 network 不一致，请核对面板。')
 if not isinstance(network,str) or network!=network.strip(): raise ValueError("面板 network 格式异常")
 return str(network).strip().lower() or 'tcp'

used={'sing':set(),'xray':set()}; sing_nodes=[]; xray_nodes=[]
for i,n in enumerate(nodes):
 if not isinstance(n,dict): raise SystemExit(f'Nodes[{i}] 不是对象。')
 if node_api(n).get('MachineID') or any(p.get('Name')==n.get('Panel') and p.get('MachineID') for p in cfg.get('Panels',[])):
  raise SystemExit('机器凭据无法通过普通节点接口验证 DNS，配置未改动。')
 configured_kind,idx=resolve_core(n)
 if configured_kind not in ('sing','xray'): raise SystemExit(f'节点 {node_field(n,"NodeID","?")} 使用本脚本不管理的内核 {configured_kind!r}。')
 runtime_kind=configured_kind
 opts=node_options(n)
 node_type=str(node_field(n,'NodeType') or '').strip().lower()
 node_type={'v2ray':'vmess'}.get(node_type,node_type)
 if configured_kind=='sing' and node_type in ('vmess','vless'):
  network=panel_network(n)
  if network in ('xhttp','splithttp'):
   if str(opts.get('CoreName') or '').strip():
    raise SystemExit(f'节点 {node_field(n,"NodeID","?")} 使用命名 Sing-box Core，但 AriNode 不支持该 Core 处理 XHTTP/SplitHTTP；请在配置中选择 Xray Core。')
   runtime_kind='xray'
   idx=ensure_default_core('xray')
 if idx is None:
  idx=ensure_default_core(runtime_kind)
 used[runtime_kind].add(idx)
 (sing_nodes if runtime_kind=='sing' else xray_nodes).append((i,n))
sing_idx=sorted(used['sing']); xray_idx=sorted(used['xray'])
if not sing_idx and not xray_idx: raise SystemExit('没有可管理的 Sing-box / Xray 节点。')

def assert_no_panel_dns_routes():
 # Xray core/xray/dns.go rewrites DnsConfigPath when a panel DNS route is
 # present. Check both explicitly configured Xray nodes and Sing-box bindings
 # that Selector automatically forwards to its default Xray core for XHTTP.
 for _,n in xray_nodes:
  data=panel_config_data(n)
  routes=data.get('routes') if data.get('routes') is not None else []
  if not isinstance(routes,list): raise ValueError(f'节点 {node_field(n,"NodeID","?")} 的 routes 不是数组，无法安全确认 DNS 行为。')
  for route in routes:
   if not isinstance(route,dict): raise ValueError('面板路由格式无效')
   if str(route.get('action') or '').strip().lower()!='dns': continue
   match=route.get('match')
   has_match=bool(match.strip()) if isinstance(match,str) else bool(match)
   if has_match:
    raise ValueError(
     f'节点 {node_field(n,"NodeID","?")} 存在 Xboard DNS 路由（route ID {route.get("id","未知")}）。'
     'AriNode 会在节点同步时用该路由重写 Xray DnsConfigPath，覆盖脚本设置的解锁 DNS。'
     '请先在 Xboard 停用/调整该节点 DNS 路由，再设置自定义 DNS。'
    )

try: meta=json.loads(metap.read_text(encoding='utf-8'),object_pairs_hook=unique_dns_fields) if metap.exists() else None
except Exception as e: raise SystemExit('DNS 管理元数据损坏，停止修改：'+str(e))
if isinstance(meta,dict) and type(meta.get('version')) is int and meta.get('version') in (1,2):
 if not singp.is_file() or meta.get('managed_path')!=runtime_path(singp): raise SystemExit('旧版 Sing-box DNS 元数据缺少对应配置文件，无法安全迁移。')
 old_dns=json.loads(singp.read_text(encoding='utf-8'),object_pairs_hook=unique_dns_fields).get('dns',{})
 old_servers=old_dns.get('servers',[]) if isinstance(old_dns,dict) else []
 old_unlock=next((x for x in old_servers if isinstance(x,dict) and x.get('tag')=='unlock-dns'),None)
 converted=[]
 legacy_cores=cfg.get('Cores') or []
 for item in (meta.get('previous') or []):
  idx=item.get('index') if isinstance(item,dict) else None
  if type(idx) is not int or not 0<=idx<len(legacy_cores): raise SystemExit('无法定位旧 DNS 所对应的 Core。')
  core=legacy_cores[idx]
  if str(core.get('Type') or 'sing').lower() not in ('sing','sing-box','singbox') or core.get('OriginalPath')!=runtime_path(singp):
   raise SystemExit('旧 DNS 对应的 Core 已变更，请先核对 OriginalPath。')
  converted.append({'index':idx,'name':str(core.get('Name') or ''),'type':'sing','had_path':bool(item.get('had')),'old_path':item.get('value')})
 if not converted: raise SystemExit('旧 DNS 记录没有 Core 信息，未迁移。')
 meta={'version':3,'state':'enabled' if old_unlock else 'disabled','ip':(old_unlock or {}).get('address') if old_unlock else None,'managed':{'sing':{'path':runtime_path(singp),'source_path':'','cores':converted,'tag':'unlock-dns','system_tag':'arinode-system-dns'},'xray':None},'nodes':{}}
if meta is not None and (not isinstance(meta,dict) or meta.get('version')!=3 or meta.get('state') not in ('enabled','disabled') or not isinstance(meta.get('nodes'),dict) or not isinstance(meta.get('managed'),dict)):
 raise SystemExit('DNS 管理元数据版本不兼容或结构损坏，停止修改。')
if meta is None:
 for enabled,path in ((bool(sing_idx),singp),(bool(xray_idx),xrayp)):
  if enabled and path.exists(): raise SystemExit(str(path)+' 已存在但没有本脚本元数据；为避免覆盖用户文件，停止。')
 meta={'version':3,'state':'disabled','ip':None,'managed':{'sing':None,'xray':None},'nodes':{}}
else:
 for key,path in (('sing',singp),('xray',xrayp)):
  record=meta['managed'].get(key)
  if record and (not isinstance(record,dict) or record.get("path")!=runtime_path(path) or not path.is_file()): raise SystemExit(f'{key} DNS 管理文件丢失：{path}')


for key,idxs in (('sing',sing_idx),('xray',xray_idx)):
 if meta['managed'].get(key) and not idxs and (meta.get('state')!='enabled' or meta.get('ip')!=ip):
  raise SystemExit('内核绑定与 DNS 管理记录已变化，请先核对旧配置，未覆盖。')
def core_snapshot(i,path_field):
 c=cores[i]
 return {'name':str(c.get('Name') or ''),'type':norm(c.get('Type')),'had_path':path_field in c,'old_path':c.get(path_field)}

def source_base(key,idxs,path_field,target):
 if not idxs: return None,None
 rec=meta['managed'].get(key)
 if rec:
  if rec.get('path')!=runtime_path(target): raise ValueError(f'{key} DNS 元数据路径不匹配。')
  snapshots=rec.get('cores') or []
  saved={(x.get('type'),x.get('name')):x for x in snapshots if isinstance(x,dict)}
  allowed_source=str(rec.get('source_path') or '')
  for i in idxs:
   snap=core_snapshot(i,path_field); ident=(snap['type'],snap['name'])
   current=str(cores[i].get(path_field) or '')
   old=saved.get(ident)
   allowed={runtime_path(target),allowed_source}
   if old is not None: allowed.add(str(old.get('old_path') or ''))
   if current not in allowed:
    raise ValueError(f'{key} Core {cores[i].get("Name") or "default"} 的 {path_field} 已被手动改动；拒绝覆盖。')
   if old is None:
    if current != allowed_source:
     raise ValueError(f'新加入的 {key} Core {cores[i].get("Name") or "default"} 使用了不同的原始 DNS 文件；无法安全共用管理文件。')
    rec.setdefault('cores',[]).append(snap)
  base=json.loads(target.read_text(encoding='utf-8'),object_pairs_hook=unique_dns_fields)
  if not isinstance(base,dict): raise ValueError(f'{key} DNS JSON 根节点必须为对象。')
  return rec,base
 old_paths={str(cores[i].get(path_field) or '') for i in idxs}
 if len(old_paths)>1: raise ValueError(f'检测到多个实际使用的 {key} Core 指向不同 {path_field}，无法安全共用单一管理文件。')
 old_path=next(iter(old_paths))
 if target.exists(): raise ValueError(f'{target} 已存在但未登记，拒绝覆盖。')
 base={}
 if old_path:
  src=pathlib.Path(old_path)
  if not src.is_absolute(): src=pathlib.Path('/etc/arinode')/src
  if not src.is_file(): raise ValueError(f'{key} 原 DNS 配置文件不存在：{old_path}')
  base=json.loads(src.read_text(encoding='utf-8'),object_pairs_hook=unique_dns_fields)
  if not isinstance(base,dict): raise ValueError(f'{key} 原 DNS 配置根节点必须为 JSON 对象。')
 rec={'path':runtime_path(target),'source_path':old_path,'cores':[core_snapshot(i,path_field) for i in idxs]}
 return rec,base


def rewrite_sing_rule_tags(value,mapping):
 if isinstance(value,dict):
  for k,v in list(value.items()):
   if k=='server' and isinstance(v,str) and v in mapping: value[k]=mapping[v]
   else: rewrite_sing_rule_tags(v,mapping)
 elif isinstance(value,list):
  for item in value: rewrite_sing_rule_tags(item,mapping)


def xray_domain_servers(servers):
 # Keep domain-specific resolvers and Xray's special FakeDNS entry.
 # Replace ordinary global upstreams with the selected unlock IP / system resolver.
 return [entry for entry in servers if (isinstance(entry,dict) and (bool(entry.get('domains')) or str(entry.get('address') or '').lower()=='fakedns')) or (isinstance(entry,str) and entry.lower()=='fakedns')]

sing_base=None; xray_base=None
if sing_idx:
 rec,sing_base=source_base('sing',sing_idx,'OriginalPath',singp)
 dns=sing_base.get('dns',{})
 if not isinstance(dns,dict): raise SystemExit('Sing-box 原配置中的 dns 字段不是对象，拒绝覆盖。')
 servers=dns.get('servers',[])
 if not isinstance(servers,list): raise SystemExit('Sing-box DNS servers 必须是数组，拒绝覆盖。')
 managed_tag=(rec or {}).get('tag','unlock-dns')
 system_tag=(rec or {}).get('system_tag','arinode-system-dns')
 reserved={managed_tag,system_tag}
 for entry in servers:
  if isinstance(entry,dict) and entry.get('tag') in reserved and not meta['managed'].get('sing'):
   raise SystemExit(f'Sing-box DNS tag {entry.get("tag")!r} 已被原配置占用，拒绝覆盖。')
 managed_entries=[v for v in servers if isinstance(v,dict) and v.get("tag") in (managed_tag,system_tag)]
 if len(managed_entries)>1 or any(set(v)-{"type","tag","server","server_port","address","prefer_go"} for v in managed_entries):
  raise ValueError("Sing-box 管理标签重复或包含自定义参数，拒绝覆盖。")
 servers=[entry for entry in servers if not (isinstance(entry,dict) and entry.get('tag') in reserved)]
 servers.append({'type':'udp','tag':managed_tag,'server':ip,'server_port':53})
 dns['servers']=servers
 dns['final']=managed_tag
 if dns.get('rules'): print('警告：保留已有 Sing-box DNS 分流规则，匹配域名可能使用其他解析器。',file=sys.stderr)
 if isinstance(dns.get('rules'),list): rewrite_sing_rule_tags(dns['rules'],{system_tag:managed_tag})
 route=sing_base.setdefault('route',{})
 if not isinstance(route,dict): raise SystemExit('Sing-box route 格式异常。')
 if route.get('default_domain_resolver') not in (None,managed_tag,system_tag): raise SystemExit('Sing-box 已指定独立的 default_domain_resolver，拒绝覆盖。')
 route['default_domain_resolver']=managed_tag
 sing_base['dns']=dns
 rec['tag']=managed_tag; rec['system_tag']=system_tag
 meta['managed']['sing']=rec
 for i in sing_idx: cores[i]['OriginalPath']=runtime_path(singp)

if xray_nodes:
 assert_no_panel_dns_routes()
 rec,xray_base=source_base('xray',xray_idx,'DnsConfigPath',xrayp)
 if str(xray_base.get('script') or '').strip():
  raise SystemExit('检测到 Xray DNS Lua script；它会接管 DNS 处理流程。为避免自定义 DNS IP 被脚本绕过，请先处理该 script。')
 servers=xray_base.get('servers',[])
 if not isinstance(servers,list): raise SystemExit('Xray DNS servers 必须是数组，拒绝覆盖。')
 server_tag=(rec or {}).get('server_tag','arinode-unlock-dns')
 if not meta['managed'].get('xray') and any(isinstance(v,dict) and v.get('tag')==server_tag for v in servers):
  raise ValueError("Xray 原配置占用了管理 DNS 标签，未覆盖")
 if meta["managed"].get("xray"):
  tag=meta["managed"]["xray"].get("server_tag","arinode-unlock-dns")
  entries=[v for v in servers if isinstance(v,dict) and v.get("tag")==tag]
  if len(entries)>1 or any(set(v)-{"tag","address","port"} for v in entries):
   raise ValueError("Xray 管理标签重复或含自定义参数，拒绝覆盖。")
  for v in servers:
   if v=="localhost" or (isinstance(v,str) and v.lower()=="fakedns"): continue
   if isinstance(v,dict) and (v.get("tag")==tag or v.get("domains") or str(v.get("address") or "").lower()=="fakedns"): continue
   if not meta["managed"]["xray"].get("server_tag"): continue
   raise ValueError("Xray 出现其他全局 DNS，拒绝覆盖。")
 kept=xray_domain_servers(servers)
 # Also remove the previous script-managed global entry from pre-tag metadata.
 kept=[entry for entry in kept if not (isinstance(entry,dict) and entry.get('tag')==server_tag)]
 if kept: print('警告：已有 Xray 域名分流或 FakeDNS 优先于全局 DNS。',file=sys.stderr)
 xray_base['servers']=[{'address':ip,'port':53,'tag':server_tag}]+kept
 rec['server_tag']=server_tag
 meta['managed']['xray']=rec
 for i in xray_idx: cores[i]['DnsConfigPath']=runtime_path(xrayp)
 for i,n in xray_nodes:
  opts=node_options(n)
  stable_key=stable_node_key(n)
  key=node_key(n)
  node_records=meta.setdefault('nodes',{})
  if not isinstance(node_records,dict): raise ValueError('Xray DNS 节点元数据结构无效。')
  saved=node_records.get(key)
  if saved is None:
   migrated=[old_key for old_key,old_value in node_records.items()
             if old_key!=key and saved_stable_key(old_key,old_value)==stable_key]
   if len(migrated)>1:
    raise ValueError(f'节点 {n.get("NodeID")} 存在多条历史 Xray DNS 记录，无法安全合并：{migrated!r}')
   if len(migrated)==1:
    saved=node_records.pop(migrated[0])
  # 旧版管理脚本的嵌套值从未被 UseCore 读取，先还原该层，再记录实际生效的同级字段。
  if saved is not None:
   if not isinstance(saved,dict) or not saved.get('managed'): raise ValueError('Xray DNS 节点元数据损坏。')
   previous=opts if saved.get('layout')=='flat' else opts.get('XrayOptions',{})
   if not isinstance(previous,dict): raise ValueError('旧 XrayOptions 不是对象。')
   if meta.get('state')=='enabled' and (previous.get('EnableDNS') is not True or previous.get('DNSType')!='UseIP'):
    raise ValueError('Xray DNS 参数已经变更，请核对后停用再设置。')
   if previous is not opts:
    for field in ('EnableDNS','DNSType'):
     if saved.get('had_'+field): previous[field]=saved.get('old_'+field)
     else: previous.pop(field,None)
    if not previous: opts.pop('XrayOptions',None)
    saved=None
  if saved is None:
   saved={'managed':True,'layout':'flat'}
   for field in ('EnableDNS','DNSType'):
    saved['had_'+field]=field in opts
    saved['old_'+field]=opts.get(field)
  saved['stable_key']=stable_key
  opts['EnableDNS']=True
  opts['DNSType']='UseIP'
  node_records[key]=saved

# Temporary multi-file transaction.
def guarded_replace(temp,path):
 tx=os.environ.get('ARI_TX_DIR')
 path=pathlib.Path(path)
 if tx:
  import hashlib
  directory=pathlib.Path(tx);base=path.name
  previous=directory/base
  if (directory/(base+'.present')).is_file():
   if path.is_symlink() or not path.is_file() or path.read_bytes()!=previous.read_bytes(): raise ValueError('原文件已发生外部修改：'+base)
   if (path.stat().st_mode & 0o7777)==0o600 and path.read_bytes()==pathlib.Path(temp).read_bytes(): return
  elif (directory/(base+'.absent')).is_file():
   if path.exists() or path.is_symlink(): raise ValueError('原文件已发生外部修改：'+base)
  else: raise ValueError('事务缺少原文件快照：'+base)
  digest=hashlib.sha256(pathlib.Path(temp).read_bytes()).hexdigest()
  fd,mark=tempfile.mkstemp(dir=directory,prefix='.expected.')
  with os.fdopen(fd,'w') as f:f.write(digest+'\n');f.flush();os.fsync(f.fileno())
  os.replace(mark,directory/(base+'.expected'))
 os.replace(temp,path)
def atomic_json(path,obj):
 path.parent.mkdir(parents=True,exist_ok=True)
 fd,tmp=tempfile.mkstemp(prefix='.'+path.name+'.',dir=str(path.parent))
 try:
  with os.fdopen(fd,'w',encoding='utf-8') as f:
   json.dump(obj,f,allow_nan=False,ensure_ascii=False,indent=2); f.write('\n'); f.flush(); os.fsync(f.fileno())
  os.chmod(tmp,0o600); guarded_replace(tmp,path)
 finally:
  if os.path.exists(tmp): os.unlink(tmp)
if not os.environ.get('ARI_TX_DIR'): raise SystemExit('DNS 事务快照缺失。')
meta['state']='enabled'; meta['ip']=ip
if sing_idx: atomic_json(singp,sing_base)
if xray_nodes: atomic_json(xrayp,xray_base)
atomic_json(cfgp,cfg)
atomic_json(metap,meta)
print('  自定义 DNS  '+ip)
if sing_idx: print(f'  Sing-box    已设置 {len(sing_idx)} 个在用内核\n              OriginalPath={runtime_path(singp)}')
if xray_nodes: print(f'  Xray        已设置 {len(xray_idx)} 个在用内核、{len(xray_nodes)} 个节点\n              DnsConfigPath={runtime_path(xrayp)}\n              EnableDNS=true，DNSType=UseIP')
if xray_nodes: print('  已核对面板 DNS 路由，实际解析需在重启后验证。')
print('  保留 Sing-box DNS 规则和 Xray 域名专用 DNS 服务器。\n  原始 DNS 文件未覆盖。')
PY_DNS_APPLY
    then
        if ! restore_arinode_transaction "$txn_dir" "$CONFIG" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" "$DNS_META"; then
            red "自定义 DNS 设置失败，且外层快照恢复不完整；恢复材料保留在：$txn_dir"
            return 1
        fi
        rm -rf -- "$txn_dir"
        red "自定义 DNS 设置失败；已恢复操作前的配置，服务未重启。"
        return 1
    fi
    finish_dns_change "$txn_dir" "$service_was_active" "${2:-no}"
}

# 仅显式输入 n 才延期。确认中断时恢复本次写入，不触碰正在运行的服务。
finish_dns_change() {
    local dir="$1" was_active="$2" mode="$3" answer=0
    local -a paths=("$CONFIG" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" "$DNS_META")
    if [[ "$mode" == defer ]]; then
        rm -rf -- "$dir"
        yellow "DNS 配置已保存，启动节点时将加载新配置。"
        return 0
    fi
    if [[ "$mode" != yes ]]; then
        confirm_yes_default_yes "是否立即重启节点使 DNS 设置生效？" || answer=$?
    fi
    case "$answer" in
        0) restart_with_transaction "$dir" "$was_active" "${paths[@]}" ;;
        1) rm -rf -- "$dir"
           ui_note 33 "待办" "DNS 配置已保存，请稍后重启节点。" \
                        "重启时将无法使用本次临时快照回滚。" ;;
        *) trap '' INT TERM HUP
           if restore_arinode_transaction "$dir" "${paths[@]}"; then
               rm -rf -- "$dir"
               red "确认输入中断或无效，已撤回本次 DNS 修改，未重启服务。"
           else
               red "DNS 修改未能完全撤回，请核查 $dir 中的恢复材料。"
           fi
           return 1 ;;
    esac
}

dns_disable() { ari_locked _dns_disable "$@"; }
_dns_disable() {
    [[ -f /etc/resolv.conf && -r /etc/resolv.conf ]] || { red "无法读取系统 DNS 配置。"; return 1; }
    require_arinode || return 1
    arinode_config_state || return 1
    check_backend_version || return 1
    [[ -f "$CONFIG" ]] || { red "找不到配置文件：$CONFIG"; return 1; }
    [[ -f "$DNS_META" ]] || { yellow "当前没有本脚本管理的自定义 DNS；未修改配置。"; return 0; }
    confirm_yes "确认停用自定义 DNS，改用系统 DNS（/etc/resolv.conf）？" || return 0
    local txn_dir service_was_active=0
    txn_dir="$(mktemp -d /run/arinode-dns-txn.XXXXXX)" || { red "无法创建临时 DNS 事务目录。"; return 1; }
    chmod 700 "$txn_dir" || { rm -rf -- "$txn_dir"; return 1; }
    service_was_active="$(service_active_flag)" || { rm -rf -- "$txn_dir"; return 1; }
    if ! snapshot_arinode_transaction "$txn_dir" "$CONFIG" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" "$DNS_META"; then
        rm -rf -- "$txn_dir"; red "无法创建 DNS 临时回滚快照。"; return 1
    fi
    : > "$txn_dir/guarded" || { rm -rf -- "$txn_dir"; return 1; }
    trap 'abort_config_transaction "$txn_dir" "$service_was_active" "$CONFIG" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" "$DNS_META"' INT TERM HUP
    if ! ARI_TX_DIR="$txn_dir" timeout --foreground --kill-after=5s 300s python3 -I - "$CONFIG" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" "$DNS_META" <<'PY_DNS_DISABLE'
import json,os,pathlib,sys,tempfile,subprocess,urllib.parse,urllib.request,urllib.error
def unique_dns_fields(pairs):
    fields=dict(pairs)
    if len(fields)!=len(pairs): raise SystemExit("DNS 相关 JSON 存在重复字段，请先核对文件。")
    return fields
def dns_error(kind,exc,trace):
 msg=str(exc) if kind is ValueError and not isinstance(exc,json.JSONDecodeError) else kind.__name__
 print('DNS 配置校验或写入失败：'+msg,file=sys.stderr)
sys.excepthook=dns_error
class SameOriginRedirect(urllib.request.HTTPRedirectHandler):
 def redirect_request(self,req,fp,code,msg,headers,newurl):
  a,b=urllib.parse.urlsplit(req.full_url),urllib.parse.urlsplit(newurl)
  if (a.scheme,a.hostname,a.port)!=(b.scheme,b.hostname,b.port): raise ValueError('面板跳转到不同来源，拒绝请求')
  return super().redirect_request(req,fp,code,msg,headers,newurl)
cfgp,singp,xrayp,metap=map(pathlib.Path,sys.argv[1:])
def environment_value(name):
 if not name: return ''
 value=os.environ.get(name,'')
 try:
  result=subprocess.run(['systemctl','show','arinode','--property=MainPID','--value'],capture_output=True,text=True,timeout=5,check=True)
  pid=int(result.stdout.strip()); raw=pathlib.Path(f'/proc/{pid}/environ').read_bytes(); prefix=name.encode()+b'='
  for item in raw.split(b'\0'):
   if item.startswith(prefix):
    actual=item[len(prefix):].decode('utf-8',errors='strict')
    if value and value!=actual: raise RuntimeError('终端与 systemd 凭据不一致')
    return actual
 except PermissionError as exc:
  print(f'警告：无权读取 AriNode systemd 进程环境变量 {name!r}：{exc}',file=sys.stderr)
 except (subprocess.CalledProcessError,subprocess.TimeoutExpired,ValueError,FileNotFoundError): pass
 except Exception as exc:
  print(f'警告：读取 AriNode systemd 进程环境变量 {name!r} 失败：{exc}',file=sys.stderr)
 return ''
for p in (cfgp,singp,xrayp,metap):
 if p.is_symlink(): raise SystemExit(f'检测到符号链接 {p}；为避免覆盖外部文件，停止操作。')
try: cfg=json.loads(cfgp.read_text(encoding='utf-8'),object_pairs_hook=unique_dns_fields); meta=json.loads(metap.read_text(encoding='utf-8'),object_pairs_hook=unique_dns_fields)
except Exception as e: raise SystemExit('配置/元数据读取失败：'+str(e))
if not isinstance(cfg,dict) or not isinstance(meta,dict): raise SystemExit('config.json 或 DNS 元数据根节点无效。')
if type(meta.get('version')) is int and meta.get('version') in (1,2):
 if not singp.is_file() or meta.get('managed_path')!=str(singp): raise SystemExit('旧版 Sing-box DNS 元数据缺少对应配置文件，无法安全迁移。')
 old_dns=json.loads(singp.read_text(encoding='utf-8'),object_pairs_hook=unique_dns_fields).get('dns',{})
 old_servers=old_dns.get('servers',[]) if isinstance(old_dns,dict) else []
 old_unlock=next((x for x in old_servers if isinstance(x,dict) and x.get('tag')=='unlock-dns'),None)
 converted=[]
 legacy_cores=cfg.get('Cores') or []
 for item in (meta.get('previous') or []):
  idx=item.get('index') if isinstance(item,dict) else None
  if type(idx) is not int or not 0<=idx<len(legacy_cores): raise SystemExit('无法定位旧 DNS 所对应的 Core。')
  core=legacy_cores[idx]
  if str(core.get('Type') or 'sing').lower() not in ('sing','sing-box','singbox') or core.get('OriginalPath')!=str(singp):
   raise SystemExit('旧 DNS 对应的 Core 已变更，请先核对 OriginalPath。')
  converted.append({'index':idx,'name':str(core.get('Name') or ''),'type':'sing','had_path':bool(item.get('had')),'old_path':item.get('value')})
 if not converted: raise SystemExit('旧 DNS 记录没有 Core 信息，未迁移。')
 meta={'version':3,'state':'enabled' if old_unlock else 'disabled','ip':(old_unlock or {}).get('address') if old_unlock else None,'managed':{'sing':{'path':str(singp),'source_path':'','cores':converted,'tag':'unlock-dns','system_tag':'arinode-system-dns'},'xray':None},'nodes':{}}
if meta.get('version')!=3 or meta.get('state') not in ('enabled','disabled') or not isinstance(meta.get('nodes'),dict) or not isinstance(meta.get('managed'),dict): raise SystemExit('DNS 元数据版本不匹配，停止修改。')
if not any(meta['managed'].get(k) for k in ('sing','xray')): raise SystemExit("DNS 元数据没有受管内核")
for key,path in (("sing",singp),("xray",xrayp)):
 rec=meta["managed"].get(key)
 if rec and (not isinstance(rec,dict) or rec.get("path")!=str(path)): raise SystemExit("DNS 元数据路径不一致")
if meta["nodes"] and not meta["managed"].get("xray"): raise SystemExit("Xray DNS 记录与内核不一致")
cores=cfg.get('Cores')
if cores is None: cores=[]
if not isinstance(cores,list) or any(not isinstance(c,dict) for c in cores): raise SystemExit('config.json 的 Cores 必须是对象数组。')
cfg['Cores']=cores
nodes=cfg.get('Nodes') or []
if not isinstance(nodes,list): raise SystemExit('config.json 的 Nodes 必须是数组。')
def norm(v):
 v=str(v or '').strip().lower()
 return 'sing' if v in ('','sing','singbox','sing-box') else v
def node_options(n):
 if 'Options' in n:
  if not isinstance(n['Options'],dict): raise ValueError(f'节点 {n.get("NodeID", "?")} 的 Options 不是对象。')
  return n['Options']
 return n

def node_api(n):
 api=n.get('ApiConfig')
 if api is not None:
  if not isinstance(api,dict): raise ValueError(f'节点 {n.get("NodeID", "?")} 的 ApiConfig 不是对象。')
  return api
 return n

def node_field(n,key,default=None):
 return n.get(key,default) if key=='Panel' else node_api(n).get(key,default)
def normalize_api_host(value):
 raw=str(value or '').strip()
 if not raw: return ''
 try:
  u=urllib.parse.urlsplit(raw)
 except ValueError as exc:
  raise ValueError(f'ApiHost 不是有效 URL：{raw}；{exc}')
 if u.scheme and u.netloc:
  return urllib.parse.urlunsplit((u.scheme.lower(),u.netloc.lower(),u.path.rstrip('/'),u.query,u.fragment))
 return raw.rstrip('/')
def stable_node_key(n):
 return '|'.join((normalize_api_host(node_field(n,'ApiHost')),str(node_field(n,'Panel') or '').strip(),
                  str(node_field(n,'NodeID') or '').strip(),str(node_field(n,'NodeType') or '').strip().lower()))
def saved_stable_key(key,saved):
 if isinstance(saved,dict) and saved.get('stable_key'): return str(saved.get('stable_key'))
 parts=str(key).split('|')
 if len(parts)<4: return ''
 parts[0]=normalize_api_host(parts[0]); parts[1]=parts[1].strip()
 parts[2]=parts[2].strip(); parts[3]=parts[3].strip().lower()
 return '|'.join(parts[:4])
def node_key(n):
 opts=node_options(n)
 return stable_node_key(n)+'|'+str(opts.get('CoreName') or '')+'|'+str(norm(opts.get('Core') or 'sing'))

managed_node_keys=meta.get('nodes',{})
if not isinstance(managed_node_keys,dict): raise SystemExit('Xray DNS 节点元数据结构无效。')
managed_stable_keys=set()
for saved_key,saved_record in managed_node_keys.items():
 stable_key=saved_stable_key(saved_key,saved_record)
 if stable_key: managed_stable_keys.add(stable_key)
managed_xray_nodes=[n for n in nodes if isinstance(n,dict) and (node_key(n) in managed_node_keys or stable_node_key(n) in managed_stable_keys)]

def panel_auth(n):
 panel_name=str(node_field(n,'Panel') or '').strip()
 if panel_name:
  matches=[p for p in (cfg.get('Panels') or []) if isinstance(p,dict) and p.get('Name')==panel_name]
  if len(matches)!=1: raise ValueError(f'节点 {n.get("NodeID")} 引用的 Panel={panel_name!r} 无法唯一匹配。')
  panel=matches[0]; base=str(panel.get('ApiHost') or '').rstrip('/'); token=str(panel.get('ApiKey') or '')
  env_name=str(panel.get('ApiKeyEnv') or '').strip()
  if not token and env_name: token=environment_value(env_name)

 else:
  api=node_api(n); base=str(api.get('ApiHost') or api.get('APIHost') or '').rstrip('/'); token=str(api.get('ApiKey') or api.get('APIKey') or '')
 if not base or not token: raise ValueError(f'节点 {n.get("NodeID")} 缺少有效面板 ApiHost/ApiKey，无法核对 Xray DNS 路由。')
 return base,token

def panel_dns_route_warnings():
 warnings=[]
 for n in managed_xray_nodes:
  try:
   base,token=panel_auth(n)
   typ=str(node_field(n,'NodeType') or '').strip().lower()
   typ={'ss':'shadowsocks','v2ray':'vmess','hysteria2':'hysteria','hy2':'hysteria'}.get(typ,typ)
   params=urllib.parse.urlencode({'token':token,'node_id':str(node_field(n,'NodeID') or ''),'node_type':typ})
   req=urllib.request.Request(base+'/api/v1/server/UniProxy/config?'+params,headers={'Accept':'application/json','User-Agent':'AriNode-Manager/4.0'})
   with urllib.request.build_opener(SameOriginRedirect()).open(req,timeout=15) as rsp:
    raw=rsp.read(4*1024*1024+1)
    if rsp.length and len(raw)<=4*1024*1024: raise ValueError("HTTP 响应提前结束")
   if len(raw)>4*1024*1024: raise ValueError('面板响应超过 4 MiB')
   obj=json.loads(raw.decode('utf-8'))
   if not isinstance(obj,dict): raise ValueError('UniProxy 响应不是对象')
   if str(obj.get('status','')).lower()=='fail': raise ValueError('面板返回失败状态')
   data=obj.get('data') if isinstance(obj.get('data'),dict) else obj.get('data',obj)
   if isinstance(data,str): data=json.loads(data)
   if not isinstance(data,dict): raise ValueError('UniProxy 配置不是对象')
   if str(data.get('status','')).lower()=='fail': raise ValueError('面板配置返回失败状态')
   routes=data.get('routes') or []
   if not isinstance(routes,list): raise ValueError('routes 不是数组')
   for route in routes:
    if isinstance(route,dict) and str(route.get('action') or '').strip().lower()=='dns':
     match=route.get('match'); has_match=bool(match.strip()) if isinstance(match,str) else bool(match)
     if has_match:
      warnings.append(f'节点 {node_field(n,"NodeID","?")} 仍有 Xboard DNS 路由（ID {route.get("id","未知")}）；AriNode 后续同步可能重写 xray_dns.json，该路由命中的域名仍按面板 DNS 规则解析。')
  except Exception as e:
   warnings.append(f'无法核实节点 {node_field(n,"NodeID","?")} 的 Xboard DNS 路由（{type(e).__name__}）。')
 return warnings


def set_managed_core_paths(record,key,path_field,target):
 if not record: return
 snapshots=record.get('cores') or []
 if not snapshots: raise ValueError(f'{key} DNS 元数据缺少 Core 快照，无法安全停用。')
 for snap in snapshots:
  if not isinstance(snap,dict): raise ValueError(f'{key} DNS Core 快照损坏。')
  name=str(snap.get('name') or ''); typ=norm(snap.get('type'))
  matches=[c for c in cores if norm(c.get('Type'))==typ and str(c.get('Name') or '')==name]
  if not matches:
   print(f'警告：原来管理的 {key} Core {name or "default"} 已从 config.json 移除；只清理其 DNS 管理文件，不重建该 Core。',file=sys.stderr)
   continue
  if len(matches)!=1: raise ValueError(f'无法唯一定位原来管理的 {key} Core：{name or "default"}。')
  c=matches[0]; current=str(c.get(path_field) or '')
  allowed={str(target)}
  if record.get('source_path'): allowed.add(str(record.get('source_path')))
  if snap.get('old_path'): allowed.add(str(snap.get('old_path')))
  if current not in allowed: raise ValueError(f'{key} Core {name or "default"} 的 {path_field} 已被手动修改；拒绝覆盖。')
  # Keep the Core pointed at the manager-owned file. On disable its contents
  # are switched to Sing-box type=local / Xray localhost, so it uses the system
  # resolver. Restoring old_path could reactivate a previous custom upstream.
  c[path_field]=str(target)

def rewrite_sing_rule_tags(value,mapping):
 if isinstance(value,dict):
  for k,v in list(value.items()):
   if k=='server' and isinstance(v,str) and v in mapping: value[k]=mapping[v]
   else: rewrite_sing_rule_tags(v,mapping)
 elif isinstance(value,list):
  for item in value: rewrite_sing_rule_tags(item,mapping)

def guarded_replace(temp,path):
 tx=os.environ.get('ARI_TX_DIR')
 path=pathlib.Path(path)
 if tx:
  import hashlib
  directory=pathlib.Path(tx);base=path.name
  previous=directory/base
  if (directory/(base+'.present')).is_file():
   if path.is_symlink() or not path.is_file() or path.read_bytes()!=previous.read_bytes(): raise ValueError('原文件已发生外部修改：'+base)
   if (path.stat().st_mode & 0o7777)==0o600 and path.read_bytes()==pathlib.Path(temp).read_bytes(): return
  elif (directory/(base+'.absent')).is_file():
   if path.exists() or path.is_symlink(): raise ValueError('原文件已发生外部修改：'+base)
  else: raise ValueError('事务缺少原文件快照：'+base)
  digest=hashlib.sha256(pathlib.Path(temp).read_bytes()).hexdigest()
  fd,mark=tempfile.mkstemp(dir=directory,prefix='.expected.')
  with os.fdopen(fd,'w') as f:f.write(digest+'\n');f.flush();os.fsync(f.fileno())
  os.replace(mark,directory/(base+'.expected'))
 os.replace(temp,path)
def atomic_json(path,obj):
 path.parent.mkdir(parents=True,exist_ok=True); fd,tmp=tempfile.mkstemp(prefix='.'+path.name+'.',dir=str(path.parent))
 try:
  with os.fdopen(fd,'w',encoding='utf-8') as f: json.dump(obj,f,allow_nan=False,ensure_ascii=False,indent=2);f.write('\n');f.flush();os.fsync(f.fileno())
  os.chmod(tmp,0o600);guarded_replace(tmp,path)
 finally:
  if os.path.exists(tmp):os.unlink(tmp)
if not os.environ.get('ARI_TX_DIR'): raise SystemExit('DNS 事务快照缺失。')
route_warnings=panel_dns_route_warnings()
try:
 if meta.get('managed',{}).get('sing'):
  if not singp.is_file(): raise ValueError('Sing-box DNS 管理文件丢失。')
  sb=json.loads(singp.read_text(encoding='utf-8'),object_pairs_hook=unique_dns_fields)
  if not isinstance(sb,dict): raise ValueError('Sing-box DNS JSON 根节点无效。')
  dns=sb.get('dns',{})
  if not isinstance(dns,dict): raise ValueError('Sing-box DNS 配置不是对象。')
  servers=dns.get('servers',[])
  if not isinstance(servers,list): raise ValueError('Sing-box DNS servers 不是数组。')
  rec=meta['managed']['sing']; managed_tag=rec.get('tag','unlock-dns'); system_tag=rec.get('system_tag','arinode-system-dns')
  managed_entries=[v for v in servers if isinstance(v,dict) and v.get("tag") in (managed_tag,system_tag)]
  if len(managed_entries)>1 or any(set(v)-{"type","tag","server","server_port","address","prefer_go"} for v in managed_entries):
   raise ValueError("Sing-box 管理标签重复或包含自定义参数，拒绝覆盖。")
  servers=[entry for entry in servers if not (isinstance(entry,dict) and entry.get('tag') in (managed_tag,system_tag))]
  servers.append({'type':'local','tag':system_tag,'prefer_go':True})
  # The system resolver must become the default after disabling the unlock IP;
  # restoring a former custom dns.final would re-enable that old upstream.
  dns['servers']=servers;dns['final']=system_tag
  if dns.get('rules'): print('警告：保留的 Sing-box 分流规则仍可能指定其他 DNS。',file=sys.stderr)
  if isinstance(dns.get('rules'),list): rewrite_sing_rule_tags(dns['rules'],{managed_tag:system_tag})
  route=sb.setdefault('route',{})
  if not isinstance(route,dict) or route.get('default_domain_resolver') not in (None,managed_tag,system_tag): raise ValueError('Sing-box 已指定独立的 default_domain_resolver，拒绝覆盖。')
  route['default_domain_resolver']=system_tag
  sb['dns']=dns;atomic_json(singp,sb)
  set_managed_core_paths(rec,'sing','OriginalPath',singp)
 if meta.get('managed',{}).get('xray'):
  if not xrayp.is_file(): raise ValueError('Xray DNS 管理文件丢失。')
  xr=json.loads(xrayp.read_text(encoding='utf-8'),object_pairs_hook=unique_dns_fields)
  if not isinstance(xr,dict): raise ValueError('Xray DNS JSON 根节点无效。')
  if str(xr.get('script') or '').strip(): raise ValueError('Xray DNS Lua script 已接管 DNS 流程；为避免破坏原配置，拒绝自动停用。')
  servers=xr.get('servers',[])
  if not isinstance(servers,list): raise ValueError('Xray DNS servers 不是数组。')
  if meta["managed"].get("xray"):
   tag=meta["managed"]["xray"].get("server_tag","arinode-unlock-dns")
   entries=[v for v in servers if isinstance(v,dict) and v.get("tag")==tag]
   if len(entries)>1 or any(set(v)-{"tag","address","port"} for v in entries):
    raise ValueError("Xray 管理标签重复或含自定义参数，拒绝覆盖。")
   for v in servers:
    if v=="localhost" or (isinstance(v,str) and v.lower()=="fakedns"): continue
    if isinstance(v,dict) and (v.get("tag")==tag or v.get("domains") or str(v.get("address") or "").lower()=="fakedns"): continue
    if not meta["managed"]["xray"].get("server_tag"): continue
    raise ValueError("Xray 出现其他全局 DNS，拒绝覆盖。")
  # Keep domain-specific upstreams and replace only the global resolver by localhost.
  domain_servers=[entry for entry in servers if (isinstance(entry,dict) and (bool(entry.get('domains')) or str(entry.get('address') or '').lower()=='fakedns')) or (isinstance(entry,str) and entry.lower()=='fakedns')]
  if domain_servers: print('警告：保留的 Xray 域名分流或 FakeDNS 仍可覆盖系统 DNS。',file=sys.stderr)
  xr['servers']=['localhost']+domain_servers
  rec=meta['managed']['xray']
  # 设置 DNS 时没有改写 queryStrategy，停用时也保留当前值。
  atomic_json(xrayp,xr)
  set_managed_core_paths(rec,'xray','DnsConfigPath',xrayp)
  node_records=meta.get('nodes',{})
  restored_records=set()
  for n in nodes:
   if not isinstance(n,dict): continue
   opts=node_options(n)
   key=node_key(n)
   record_key=key if key in node_records else None
   if record_key is None:
    stable=stable_node_key(n)
    candidates=[old_key for old_key,old_value in node_records.items()
                if saved_stable_key(old_key,old_value)==stable]
    if len(candidates)>1:
     raise ValueError(f'节点 {node_field(n,"NodeID","?")} 匹配到多条历史 Xray DNS 记录，拒绝猜测：{candidates!r}')
    if len(candidates)==1:
     record_key=candidates[0]
   if record_key is None:
    continue
   if record_key in restored_records:
    raise ValueError(f'多条当前节点配置匹配同一条历史 Xray DNS 记录：{record_key}')
   saved=node_records.get(record_key)
   if not isinstance(saved,dict) or not saved.get('managed'):
    raise ValueError(f'节点 {node_field(n,"NodeID","?")} 的 Xray DNS 元数据损坏。')
   xopts=opts if saved.get('layout')=='flat' else opts.get('XrayOptions')
   if xopts is None: xopts={}
   if not isinstance(xopts,dict): raise ValueError(f'节点 {node_field(n,"NodeID","?")} 的 XrayOptions 不是对象。')
   for field,managed_value in (('EnableDNS',True),('DNSType','UseIP')):
    unchanged=(field in xopts)==bool(saved.get('had_'+field)) and xopts.get(field)==saved.get('old_'+field)
    if not unchanged and (field not in xopts or type(xopts[field]) is not type(managed_value) or xopts[field]!=managed_value):
     raise ValueError('节点 DNS 字段已手动修改，拒绝覆盖：'+field)
   # Restore exact pre-manager values even if Core/CoreName changed after
   # DNS activation; XHTTP/SplitHTTP fallback nodes are included as well.
   if saved.get('had_EnableDNS'):
    xopts['EnableDNS']=saved.get('old_EnableDNS')
   else:
    xopts.pop('EnableDNS',None)
   if saved.get('had_DNSType'):
    xopts['DNSType']=saved.get('old_DNSType')
   else:
    xopts.pop('DNSType',None)
   if xopts is not opts:
    if xopts: opts['XrayOptions']=xopts
    else: opts.pop('XrayOptions',None)
   restored_records.add(record_key)
  orphaned={k:v for k,v in node_records.items() if k not in restored_records}
  if orphaned: raise ValueError('存在无法匹配的历史 Xray DNS 节点记录，拒绝宣称已完整停用。')
  meta['nodes']=orphaned
 # 单独使用 Sing-box 时也要提交配置及状态。
 atomic_json(cfgp,cfg)
 meta['state']='disabled'
 atomic_json(metap,meta)
except Exception as exc:
 raise SystemExit('DNS 停用失败：'+str(exc))
print('  已停用脚本管理的自定义 DNS 解锁 IP。')
if meta.get('managed',{}).get('sing'): print('  Sing-box  type=local，prefer_go=true\n            Go 解析器读取系统 DNS（通常为 /etc/resolv.conf）。')
if meta.get('managed',{}).get('xray'): print('  Xray      默认 DNS 已改为 localhost，保留域名专用 DNS。\n            EnableDNS 和 DNSType 已恢复为设置前的值。')
for warning in route_warnings: print('警告：'+warning,file=sys.stderr)
print('  原始 DNS 文件未覆盖。内核仍引用管理文件，\n  默认使用系统解析器，避免重新启用原自定义上游。')
PY_DNS_DISABLE
    then
        if ! restore_arinode_transaction "$txn_dir" "$CONFIG" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" "$DNS_META"; then
            red "停用 DNS 失败，且外层快照恢复不完整；恢复材料保留在：$txn_dir"
            return 1
        fi
        rm -rf -- "$txn_dir"
        red "停用 DNS 失败；已恢复操作前的配置，服务未重启。"
        return 1
    fi
    finish_dns_change "$txn_dir" "$service_was_active" no
}

dns_menu() {
    local choice
    require_arinode || return 1
    check_config_paths && arinode_config_state || { red "请先检查配置路径或配置结构。"; return 1; }
    while true; do
        echo
        ui_heading "自定义 DNS 解锁 IP"
        dns_status || true
        echo
        ui_note 36 "说明" "仅显示本地配置，未验证实际 DNS 流量。" \
                         "只修改在用内核的 DNS，其他参数不变。" \
                         "设置时按面板配置识别 XHTTP 节点的内核。"
        ui_note 33 "Xray" "若面板的 action=dns 路由设有匹配条件，" \
                         "设置时会拒绝覆盖，停用时会提示该路由。"
        echo
        ui_item 1 "设置或修改 DNS 解锁 IP（自动识别内核）"
        ui_item 2 "停用并切换到系统 DNS（/etc/resolv.conf）"
        ui_item 0 "返回主菜单"
        echo
        read -e -r -p "  请选择 [0-2]： " choice || return 1
        case "$choice" in
            1) dns_apply || red "DNS 设置失败。"; pause ;;
            2) dns_disable || red "停用 DNS 失败。"; pause ;;
            0) return 0 ;;
            *) red "无效选择。"; pause ;;
        esac
    done
}

# -------------------- 服务管理 --------------------
check_local_references() {
    python3 -I - "$2" "$CONFIG_DIR" "$1" <<'PY_RESTORE_REFS'
import json,pathlib,sys
sys.excepthook=lambda kind,exc,trace: print("证书或路径无法验证："+kind.__name__,file=sys.stderr)
root=pathlib.Path(sys.argv[1]); real=pathlib.Path(sys.argv[2])
cfg=json.loads(pathlib.Path(sys.argv[3]).read_text())
def check_san(decoded,name):
    if not name: return
    import ipaddress
    host=name.strip().strip('[]').lower().rstrip('.')
    try: ip=ipaddress.ip_address(host)
    except ValueError: ip=None
    for typ,value in decoded.get("subjectAltName",()):
        if not value or '\x00' in value: continue
        if ip is not None:
            if typ=="IP Address" and ipaddress.ip_address(value)==ip: return
        elif typ=="DNS":
            pattern=value.lower().rstrip('.')
            if pattern==host or (pattern.startswith('*.') and host.endswith(pattern[1:]) and host.count('.')==pattern.count('.')): return
    raise ValueError("文件证书 SAN 不覆盖配置的域名或 IP")
def check(p,required=True):
    if not p: return
    q=pathlib.Path(p)
    if '..' in q.parts: raise SystemExit('配置含不安全引用')
    if q.is_absolute():
        try: q=q.relative_to(real)
        except ValueError:
            if required and not q.is_file(): raise SystemExit('引用的外部文件不存在：'+str(q))
            return q
    if required and not (root/q).is_file(): raise SystemExit('缺少引用文件：'+str(q))
    return root/q
for c in cfg.get('Cores',[]):
    for key in ('OriginalPath','DnsConfigPath'): check(c.get(key))
for n in cfg.get('Nodes',[]):
    cert=n.get('Options',n).get('CertConfig') or {}
    mode=cert.get('CertMode')
    if mode in ('dns','http','self','file'):
        if not cert.get('CertFile') or not cert.get('KeyFile'):
            raise SystemExit('本地证书或私钥路径缺失')
        if any(c in str(cert.get('Email') or '') for c in ("/","\\","\r","\n","\0")):
            raise SystemExit('ACME 邮箱含非法字符')
        pair=[check(cert[k],mode=='file') for k in ('CertFile','KeyFile')]
        if pair[0].resolve()==pair[1].resolve() or (all(q.is_file() for q in pair) and pair[0].samefile(pair[1])):
            raise SystemExit('证书与私钥路径相同')
        if mode!='file' and any(q.resolve()!=q or (q.exists() and (not q.is_file() or q.stat().st_nlink!=1)) for q in pair):
            raise SystemExit('自动写入的证书路径不安全')
    if mode=='file':
        import ssl,time
        crt,key=pair
        if not crt or not key: raise SystemExit('文件证书缺少证书或私钥')
        context=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(str(crt),str(key),password="")
        decoded=ssl._ssl._test_decode_cert(str(crt))
        if not ssl.cert_time_to_seconds(decoded['notBefore'])<=time.time()<ssl.cert_time_to_seconds(decoded['notAfter']): raise SystemExit('文件证书不在有效期内')
        try: check_san(decoded,cert.get('CertDomain'))
        except ValueError as exc: raise SystemExit(str(exc))
PY_RESTORE_REFS
}

start_node()    { ari_locked _service_action start; }
stop_node()     { ari_locked _service_action stop; }
restart_node()  { ari_locked _service_action restart; }

# 只显示可确认的错误类别，不将配置内容、凭据、原始日志或终端控制符回显到菜单。
service_preflight() {
    local detail rc reason
    if [[ ! -f "$ARINODE_BIN" ]]; then reason="AriNode 主程序不存在"
    elif [[ ! -f "$ANCTL_BIN" ]]; then reason="anctl 管理程序不存在"
    elif [[ ! -x "$ARINODE_BIN" || ! -x "$ANCTL_BIN" ]]; then reason="AriNode 或 anctl 缺少执行权限"
    elif ! detail="$(check_backend_version 2>&1)"; then
        case "$detail" in
            *版本不一致*) reason="AriNode 主程序与 anctl 版本不一致" ;;
            *权限异常*) reason="程序路径或权限异常" ;;
            *) reason="无法核验 AriNode 或 anctl 版本" ;;
        esac
    elif [[ ! -f "$CONFIG" ]]; then reason="配置文件不存在"
    elif detail="$(arinode_config_state 2>&1)"; then
        if detail="$(check_local_references "$CONFIG" "$CONFIG_DIR" 2>&1)"; then return 0; fi
        case "$detail" in
            缺少引用文件*|引用的外部文件不存在*) reason="配置引用的文件不存在" ;;
            文件证书不在有效期内*) reason="证书不在有效期内" ;;
            文件证书\ SAN*) reason="证书与配置的域名或 IP 不匹配" ;;
            本地证书或私钥路径缺失*) reason="本地证书或私钥路径缺失" ;;
            *) reason="证书、私钥或引用文件校验失败" ;;
        esac
    else
        rc=$?
        case "$rc:$detail" in
            1:*) reason="节点配置为空或尚未初始化" ;;
            2:config.json\ 解析失败*) reason="配置文件格式错误" ;;
            2:*凭据*) reason="面板凭据未填写或无效" ;;
            2:面板地址格式异常*) reason="面板地址格式错误" ;;
            2:节点类型*) reason="节点类型无效" ;;
            *) reason="节点配置结构或参数无效" ;;
        esac
    fi
    red "失败原因：$reason"
    return 1
}

# 仅查询本次操作开始后的 AriNode 错误。逐行匹配，避免把无关警告当成故障原因。
service_log_reason() {
    local since="$1" line reason=""
    [[ "$since" =~ ^[0-9]+[.][0-9]+$ ]] && command -v journalctl >/dev/null 2>&1 || return 1
    while IFS= read -r line; do
        case "$line" in
            *'Start local status API failed'*|*'Node unavailable; other nodes remain running'*|\
            *'Start core failed'*|*'new core failed'*|*'Run nodes failed'*|*'Load config file failed'*|\
            *'level=fatal'*|*'level=panic'*) ;;
            *) continue ;;
        esac
        case "$line" in
            *'Start local status API failed'*'address already in use'*) reason="本地状态接口端口已被占用" ;;
            *'address already in use'*) reason="监听端口已被占用" ;;
            *'permission denied'*) reason="服务运行权限不足" ;;
            *'no space left on device'*) reason="磁盘空间或可用文件节点不足" ;;
            *'too many open files'*) reason="打开的文件数已达系统限制" ;;
            *'no such host'*) reason="域名解析失败" ;;
            *'network is unreachable'*) reason="目标网络不可达" ;;
            *'connection refused'*) reason="连接被目标服务拒绝" ;;
            *'i/o timeout'*) reason="网络或 I/O 操作超时" ;;
            *'Load config file failed'*) reason="AriNode 加载配置文件失败" ;;
            *'Start local status API failed'*) reason="本地状态接口启动失败" ;;
            *'new core failed'*|*'Start core failed'*) reason="节点内核初始化或启动失败" ;;
        esac
    done < <(timeout --kill-after=1s 3s journalctl "_SYSTEMD_UNIT=$SERVICE" --since="@$since" \
                --no-pager -o cat -n 60 2>/dev/null)
    [[ -n "$reason" ]] || return 1
    printf '%s\n' "$reason"
}

service_failure_reason() {
    local action="$1" cmd_rc="$2" detail="$3" ready_rc="$4" since="$5" state label
    case "$action" in start) label=启动 ;; stop) label=停止 ;; restart) label=重启 ;; esac
    case "$detail" in
        *'not found'*|*'not loaded'*) echo "未找到 AriNode 服务"; return ;;
        *'is masked'*) echo "AriNode 服务已被屏蔽"; return ;;
        *'Permission denied'*|*'Access denied'*|*'authentication is required'*) echo "服务管理权限不足"; return ;;
        *'Failed to connect to bus'*|*'not been booted with systemd'*) echo "无法连接 systemd"; return ;;
    esac
    if ((cmd_rc==124)); then echo "服务${label}超时"; return; fi
    # systemctl 命令失败时，旧进程仍可能处于 active，不能据此反推操作成功。
    if ((cmd_rc!=0)) && [[ "$detail" != *'Job for '* && "$detail" != *'timed out'* ]]; then
        echo "systemctl 执行失败（返回码 $cmd_rc）"; return
    fi
    case "$ready_rc" in
        21) echo "本地状态接口返回的数据异常"; return ;;
        24) echo "本地状态接口认证失败"; return ;;
        26) echo "重启后主进程未更换"; return ;;
    esac
    if [[ "$action" != stop ]] && service_log_reason "$since"; then return 0; fi
    state="$(systemctl show "$SERVICE" -p ActiveState -p SubState -p Result -p ExecMainStatus 2>/dev/null)" || {
        echo "无法查询 systemd 服务状态"; return
    }
    case "$state" in
        *Result=timeout*) echo "服务${label}超时"; return ;;
        *Result=oom-kill*) echo "服务进程因内存不足被终止"; return ;;
        *Result=resources*) echo "系统资源不足或资源分配失败"; return ;;
        *Result=start-limit-hit*) echo "服务启动过于频繁，已达到 systemd 限制"; return ;;
        *Result=signal*|*Result=core-dump*) echo "AriNode 进程被信号终止"; return ;;
        *Result=exit-code*)
            if grep -qx 'ExecMainStatus=203' <<< "$state"; then echo "systemd 无法执行 AriNode 主程序"
            else echo "AriNode 进程异常退出"; fi
            return ;;
    esac
    if [[ "$detail" == *'timed out'* ]]; then echo "服务${label}超时"; return; fi
    if [[ "$action" == stop ]]; then
        case "$state" in
            *ActiveState=failed*) echo "服务停止后仍处于失败状态" ;;
            *ActiveState=active*|*ActiveState=deactivating*) echo "服务尚未完全停止" ;;
            *) echo "未能确认服务已停止" ;;
        esac
        return
    fi
    case "$ready_rc" in
        22) echo "等待节点就绪超时" ;;
        23) echo "本地状态接口报告服务未就绪" ;;
        25) echo "本地状态接口请求失败" ;;
        124) echo "本地状态接口检查超时" ;;
        *)
            case "$state" in
                *SubState=auto-restart*) echo "AriNode 进程退出后正在自动重启" ;;
                *ActiveState=failed*|*ActiveState=inactive*) echo "AriNode 服务未能持续运行" ;;
                *ActiveState=activating*) echo "服务启动超时" ;;
                *) echo "未能确认进程稳定或节点就绪" ;;
            esac ;;
    esac
}

_service_action() {
    local action="$1" was_active="" old_pid="" since detail reason state cmd_rc=0 ready_rc=0
    if [[ "$action" != stop ]]; then
        service_preflight || return 1
        was_active="$(service_active_flag 2>/dev/null)" || {
            red "失败原因：无法确认操作前的服务状态"; return 1
        }
        if [[ "$action" == restart && "$was_active" == 1 ]]; then
            old_pid="$(systemctl show "$SERVICE" -p MainPID --value 2>/dev/null)" &&
                [[ "$old_pid" =~ ^[1-9][0-9]*$ ]] || { red "失败原因：无法确认重启前的主进程"; return 1; }
        fi
    fi
    since="${EPOCHREALTIME:-}"
    detail="$(LC_ALL=C systemctl "$action" "$SERVICE" 2>&1)" || cmd_rc=$?
    if ((cmd_rc==0)); then
        if [[ "$action" == stop ]]; then
            # 回滚时 failed 表示进程不在运行，但手动停止必须确认 inactive。
            state="$(systemctl show "$SERVICE" -p ActiveState --value 2>/dev/null)" || {
                red "失败原因：无法确认服务是否已停止"; return 1
            }
            if [[ "$state" == inactive ]]; then return 0; fi
        elif wait_service_stable "$old_pid"; then return 0
        else ready_rc=$?
        fi
    fi
    # 先记录原因，避免回滚覆盖本次启动的 systemd 结果。
    reason="$(service_failure_reason "$action" "$cmd_rc" "$detail" "$ready_rc" "$since")"
    if [[ "$was_active" == 0 ]] && ! { systemctl stop "$SERVICE" && service_stopped; } >/dev/null 2>&1; then
        reason+="，且未能恢复原停止状态"
    fi
    red "失败原因：$reason"
    return 1
}

menu_service_action() {
    local label="$1" detail reason
    echo
    if detail="$("$2" 2>&1)"; then
        green "  ${label}成功！"
    else
        # 锁、服务定义及路径检查可能在 _service_action 之前退出。
        case "$detail" in
            失败原因：*) reason="${detail#失败原因：}"; reason="${reason%%$'\n'*}" ;;
            *其他\ AriNode\ 管理操作正在运行*) reason="其他 AriNode 管理操作正在运行" ;;
            *官方升级正在运行*) reason="AriNode 正在升级" ;;
            *管理锁*|*升级锁*|*'.lock:'*) reason="无法安全获取管理锁或升级锁" ;;
            *服务定义与管理脚本不匹配*) reason="服务定义与管理脚本不匹配" ;;
            *配置路径异常*|*配置文件归属*|*目录必须由*|*不安全目录*|*独立挂载*) reason="配置路径、文件归属或权限异常" ;;
            *缺少命令：python3*) reason="缺少运行依赖 python3" ;;
            *缺少命令：flock*) reason="缺少运行依赖 flock" ;;
            *'Failed to connect to bus'*|*'not been booted with systemd'*) reason="无法连接 systemd" ;;
            *) reason="服务操作前的检查未通过" ;;
        esac
        red "  ${label}失败！"
        # 仅给标签着色，原因正文使用终端默认前景色，兼容浅色和深色背景。
        { printf '\n'; ui_text 33 "  失败原因："; printf '%s\n' "$reason"; } >&2
    fi
    pause
}

status_node() {
    local rc=0
    systemctl status "$SERVICE" --no-pager || rc=$?
    echo
    if command -v systemctl >/dev/null 2>&1; then
        printf '  开机启动  '
        systemctl is-enabled "$SERVICE" 2>/dev/null || true
        printf '  运行状态  '
        systemctl is-active "$SERVICE" 2>/dev/null || true
    fi
    if ((rc==3)); then yellow "服务未运行。"; return 0; fi
    return "$rc"
}
logs_node() {
    require_arinode || return 1
    ui_note 36 "日志" "按 Ctrl+C 退出实时日志。"
    local rc=0 interrupted=0
    trap 'interrupted=1' INT
    "$ANCTL_BIN" log || rc=$?
    trap - INT
    if ((interrupted || rc==130)); then echo "已退出日志查看。"; return 0; fi
    return "$rc"
}

# -------------------- 配置管理 --------------------
restore_file_state() {
    local root="${1:-$CONFIG_DIR}"
    local -a depth=()
    if [[ "$root" == "$CONFIG_DIR" ]]; then
        check_config_paths || return 1
        [[ -d "$root" ]] || { echo absent; return 0; }
    else
        [[ -d "$root" && ! -L "$root" ]] && check_no_submounts "$root" || return 1
    fi
    if (($#)); then
        # 同一文件系统内移动会改变目录自身的 ctime，子项仍要比较 ctime。
        stat -c '%d:%i:%f:%u:%g:%s:%y' -- "$root" || return 1
        depth=(-mindepth 1)
    fi
    find "$root" -xdev "${depth[@]}" -printf '%D:%i:%y:%s:%T@:%C@:%P\0' | LC_ALL=C sort -z | sha256sum
}

backup_all() { ari_locked _backup_all "$@"; }
_backup_all() (
    local stamp archive unsafe_entry draft initial_files current_files
    require_command awk && require_command cmp && require_command tar && require_command timeout &&
        require_command find && require_command sort && require_command sha256sum || return 1
    [[ -d "$CONFIG_DIR" ]] || { red "配置目录不存在：$CONFIG_DIR"; return 1; }
    [[ -f "$CONFIG" ]] || { red "缺少 config.json，无法创建完整 AriNode 备份。"; return 1; }
    initial_files="$(restore_file_state)" || return 1
    arinode_config_state || { red "配置结构无效，未发布备份。"; return 1; }
    unsafe_entry="$(find "$CONFIG_DIR" \( -name '*[[:cntrl:]]*' -o -type l -o \( ! -type f ! -type d \) -o -type f -links +1 \) -print -quit)" || return 1
    [[ -z "$unsafe_entry" ]] || { red "配置目录含链接、特殊文件或控制字符，无法安全恢复。"; return 1; }
    ensure_safe_directory "$BACKUP_DIR" || return 1
    mkdir -p "$BACKUP_DIR" || return 1
    chmod 700 "$BACKUP_DIR" || return 1
    stamp="$(date +%Y%m%d-%H%M%S-%N)" || return 1
    archive="${BACKUP_DIR}/arinode-backup-${stamp}.tar.gz"
    local -a items=()
    [[ -d "$CONFIG_DIR" ]] && items+=(etc/arinode)
    ((${#items[@]})) || { red "没有可备份的 AriNode 配置或证书。"; return 1; }
    draft="$(mktemp "$BACKUP_DIR/.partial.XXXXXXXX")" || return 1
    trap 'rm -f -- "$draft"' EXIT
    trap 'exit 130' INT TERM HUP
    timeout --kill-after=10s 600s tar -czf "$draft" -C / "${items[@]}" &&
        timeout --kill-after=10s 600s tar -tzf "$draft" | awk 'END {exit (NR > 100000)}' &&
        timeout --kill-after=10s 600s tar -xOzf "$draft" etc/arinode/config.json | cmp -s - "$CONFIG" &&
        chmod 600 "$draft" || {
            red "备份写入或校验失败，未发布备份包。"
            return 1
        }
    current_files="$(restore_file_state)" || return 1
    [[ "$current_files" == "$initial_files" ]] || { red "备份期间配置目录发生变化，未发布备份包。"; return 1; }
    ln -T -- "$draft" "$archive" || { red "备份发布失败，请检查文件系统及同名文件。"; return 1; }
    green "备份完成并通过校验："
    echo "$archive"
    ui_note 36 "内容" "备份 /etc/arinode/ 下的配置文件、证书和面板缓存，" \
                     "包括 config.json 和各节点配置。"

    ui_field "备份位置" "$BACKUP_DIR/"
)

edit_config() { ari_locked _edit_config "$@"; }
_edit_config() {
    require_arinode || return 1
    [[ -f "$CONFIG" ]] || { red "配置文件不存在：$CONFIG"; return 1; }
    require_command python3 && require_command sha256sum && require_command cmp || return 1
    yellow "修改前建议先创建配置备份。"
    local editor="${EDITOR:-nano}" tmp txn_dir was_active=0
    local original_stamp compare_rc
    original_stamp="$(managed_paths_stamp "$CONFIG")" || return 1
    local -a editor_argv
    local parsed
    parsed="$(python3 -I -c 'import shlex,sys
try: args=shlex.split(sys.argv[1])
except ValueError: sys.exit("EDITOR 引号不匹配")
if any(any(c in s for c in "\n\r\0") for s in args): sys.exit("EDITOR 参数包含控制字符")
print("\n".join(args))' "$editor")" || return 1
    mapfile -t editor_argv <<< "$parsed"
    if [[ ${#editor_argv[@]} == 0 ]] || ! command -v "${editor_argv[0]}" >/dev/null 2>&1; then editor_argv=(vi); fi
    command -v "${editor_argv[0]}" >/dev/null 2>&1 || { red "未找到可用编辑器。"; return 1; }
    tmp="$(mktemp "${CONFIG}.edit.XXXXXXXX")" || return 1
    txn_dir="$(mktemp -d /run/arinode-config-txn.XXXXXX)" || { rm -f -- "$tmp"; red "无法创建临时配置事务目录。"; return 1; }
    chmod 700 "$txn_dir" || { rm -f -- "$tmp"; rm -rf -- "$txn_dir"; return 1; }
    was_active="$(service_active_flag)" || { rm -f -- "$tmp"; rm -rf -- "$txn_dir"; return 1; }
    if ! snapshot_arinode_transaction "$txn_dir" "$CONFIG"; then
        rm -f -- "$tmp"; rm -rf -- "$txn_dir"; red "无法创建临时配置回滚快照。"; return 1
    fi
    trap 'rm -f -- "$tmp"; rm -rf -- "$txn_dir"; exit 130' INT TERM HUP
    if ! cp -- "$txn_dir/${CONFIG##*/}" "$tmp"; then
        rm -f -- "$tmp"; rm -rf -- "$txn_dir"; return 1
    fi
    if ! "${editor_argv[@]}" "$tmp"; then
        rm -f -- "$tmp"; rm -rf -- "$txn_dir"
        red "编辑器退出异常，原配置未改变。"
        return 1
    fi
    if ! safe_regular "$tmp" || ! arinode_config_state "$tmp" || ! check_local_references "$tmp" "$CONFIG_DIR"; then
        rm -f -- "$tmp"; rm -rf -- "$txn_dir"
        red "配置结构或文件引用校验失败，已丢弃临时文件；原配置保持不变。"
        return 1
    fi
    if ! safe_regular "$CONFIG" || ! cmp -s "$CONFIG" "$txn_dir/${CONFIG##*/}"; then
        rm -f -- "$tmp"; rm -rf -- "$txn_dir"; red "原配置已被其他进程修改，未覆盖。"; return 1
    fi
    local hash
    if ! : > "$txn_dir/guarded" || ! hash="$(sha256sum -- "$tmp")" ||
       ! printf '%s\n' "${hash%% *}" > "$txn_dir/${CONFIG##*/}.expected"; then
        rm -f -- "$tmp"; rm -rf -- "$txn_dir"
        red "无法写入配置校验记录，原配置未改变。"; return 1
    fi
    trap 'rm -f -- "$tmp"; abort_config_transaction "$txn_dir" "$was_active" "$CONFIG"' INT TERM HUP
    if cmp -s -- "$tmp" "$CONFIG"; then
        rm -f -- "$tmp"; rm -rf -- "$txn_dir"; green "配置未变化。"; return 0
    else
        compare_rc=$?
        if ((compare_rc != 1)); then
            rm -f -- "$tmp"; rm -rf -- "$txn_dir"; red "无法比较配置，未保存。"; return 1
        fi
    fi
    if ! chmod 600 "$tmp" || ! paths_unchanged "$original_stamp" "$CONFIG" || ! mv -fT -- "$tmp" "$CONFIG"; then
        rm -f -- "$tmp"; rm -rf -- "$txn_dir"; red "保存配置失败。"; return 1
    fi
    green "配置文件已通过 JSON 校验并保存。"
    if confirm_yes "是否立即重启 AriNode 使配置生效？"; then
        restart_with_transaction "$txn_dir" "$was_active" "$CONFIG"
    else
        rm -rf -- "$txn_dir"
        yellow "配置已保存；请稍后手动重启 AriNode；届时无本次临时回滚快照。"
    fi
}

show_config() {
    require_arinode || return 1
    check_config_paths || return 1
    [[ -f "$CONFIG" && ! -L "$CONFIG" ]] || { red "配置文件不存在或为符号链接。"; return 1; }
    ui_note 33 "注意" "配置中可能含有面板 Token 和 API 密钥。"
    confirm_yes "确认在终端显示完整明文配置？" || return 0
    cat "$CONFIG"
}




version_upgrade_menu() {
    local choice version_text
    require_arinode || return 1
    while true; do
        echo
        ui_heading "版本与升级管理"
        version_text="$(timeout --kill-after=3s 15s "$ANCTL_BIN" version 2>/dev/null)" || version_text=""
        version_text="${version_text:-未知}"
        printf '  %s\n' "${version_text/ (/$'\n  ('}"
        echo
        ui_item 1 "检查官方后端版本"
        ui_item 2 "升级节点后端"
        ui_item 0 "返回高级功能"
        echo
        read -e -r -p "  请选择 [0-2]： " choice || return 1
        case "$choice" in
            1) check_upgrade || red "版本检查失败。"; pause ;;
            2) upgrade_arinode || red "升级失败。"; pause ;;
            0) return 0 ;;
            *) red "无效选择。"; pause ;;
        esac
    done
}

# -------------------- 协议 / TLS / 证书管理 --------------------
cert_manager() { ari_locked _cert_manager "$@"; }
_cert_manager() {
    require_arinode || return 1
    arinode_config_state || return 1
    check_backend_version || return 1
    require_command python3 || return 1
    require_command sha256sum || return 1
    [[ -f "$CONFIG" ]] || { red "配置文件不存在：$CONFIG"; return 1; }
    yellow "修改证书配置前，建议先创建配置与证书备份。"
    local expected txn_dir was_active=0
    txn_dir="$(mktemp -d /run/arinode-cert-txn.XXXXXX)" || { red "无法创建临时证书事务目录。"; return 1; }
    chmod 700 "$txn_dir" || { rm -rf -- "$txn_dir"; return 1; }
    was_active="$(service_active_flag)" || { rm -rf -- "$txn_dir"; return 1; }
    if ! snapshot_arinode_transaction "$txn_dir" "$CONFIG"; then
        rm -rf -- "$txn_dir"; red "无法创建证书临时回滚快照。"; return 1
    fi
    : > "$txn_dir/guarded" || { rm -rf -- "$txn_dir"; return 1; }
    trap 'abort_config_transaction "$txn_dir" "$was_active" "$CONFIG"' INT TERM HUP
    yellow "命名面板必须使用自身 ApiKey 或 ApiKeyEnv，不使用其他面板的 Token。"
    if ! ARI_TX_DIR="$txn_dir" ARI_CERT_CREATED_LIST="$txn_dir/cert-created" ARINODE_PANEL_TOKEN="${ARINODE_PANEL_TOKEN:-}" configure_tls_certificates "$CONFIG" "" manage "$ARINODE_BIN"; then
        if ! restore_arinode_transaction "$txn_dir" "$CONFIG"; then
            red "证书配置失败，且外层快照恢复不完整；恢复材料保留在：$txn_dir"
            return 1
        fi
        cleanup_install_certs "$txn_dir/cert-created" || { red "证书清理失败：$txn_dir"; return 1; }
        rm -rf -- "$txn_dir"
        return 1
    fi
    if [[ -f "$txn_dir/${CONFIG##*/}.expected" ]]; then
        read -r expected < "$txn_dir/${CONFIG##*/}.expected" &&
            safe_regular "$CONFIG" &&
            [[ "$(timeout --kill-after=3s 30s sha256sum -- "$CONFIG")" == "$expected  $CONFIG" ]] ||
            { red "证书配置提交后被修改，未重启服务，保留：$txn_dir"; return 1; }
    fi
    if [[ -f "$txn_dir/${CONFIG##*/}.expected" || -s "$txn_dir/cert-created" ]]; then
        if confirm_yes "证书配置已修改，是否立即重启 AriNode 使其生效？"; then
            restart_with_transaction "$txn_dir" "$was_active" "$CONFIG"
        else
            rm -rf -- "$txn_dir"
            yellow "已保存证书配置；请稍后执行 ari-node 菜单第 4 项重启节点；届时无本次临时回滚快照。"
        fi
    else
        rm -rf -- "$txn_dir"
    fi
}

# -------------------- 升级管理 --------------------
check_upgrade() {
    require_arinode || return 1
    timeout --kill-after=5s 90s "$ANCTL_BIN" upgrade check
}

upgrade_arinode() { ari_locked _upgrade_arinode "$@"; }
_upgrade_arinode() {
    require_arinode && check_managed_unit || return 1
    if ! check_backend_version; then
        red "当前两份二进制版本不一致，无法可靠回滚。请使用菜单 1 保留配置重新安装官方版本。"
        return 1
    fi
    echo
    ui_note 33 "建议" "升级前请先在「备份与恢复管理」中备份配置和证书。"
    confirm_yes "确认升级 AriNode？" || return 0
    local was_active txdir rc=0 tag current ctl oldline
    was_active="$(service_active_flag)" || return 1
    txdir="$(mktemp -d /var/tmp/arinode-upgrade-manager.XXXXXX)" || return 1
    official_upgrade_lock || { rm -rf -- "$txdir"; return 1; }
    if ! check_backend_version || ! snapshot_arinode_transaction "$txdir" "$ARINODE_BIN" "$ANCTL_BIN"; then rm -rf -- "$txdir"; return 1; fi
    oldline="$(timeout --kill-after=3s 15s "$ARINODE_BIN" version)" || { rm -rf -- "$txdir"; return 1; }
    # The official CLI must take the same lock. If interrupted during handoff, preserve evidence;
    # do not replace binaries whose ownership cannot be established.
    trap 'red "升级中断，版本归属待核实，恢复材料：$txdir"; exit 130' INT TERM HUP
    flock -u 8 || return 1
    exec 8>&-
    timeout --foreground --kill-after=15s 1200s "$ANCTL_BIN" upgrade 2>&1 | tee "$txdir/upgrade.log" || rc=$?
    if ! official_upgrade_lock; then red "存在并发官方升级，未覆盖文件；恢复材料：$txdir"; return 1; fi
    if ! safe_regular "$ARINODE_BIN" || ! safe_regular "$ANCTL_BIN" || [[ ! -x "$ARINODE_BIN" || ! -x "$ANCTL_BIN" ]]; then
        red "升级后程序类型、归属或权限异常，已停止执行。恢复材料位于 $txdir"
        return 1
    fi
    if ((rc)); then
        if cmp -s "$ARINODE_BIN" "$txdir/${ARINODE_BIN##*/}" && cmp -s "$ANCTL_BIN" "$txdir/${ANCTL_BIN##*/}"; then
            if ((was_active)) && ! { { [[ "$(service_active_flag)" == 1 ]] || systemctl start "$SERVICE"; } && wait_service_stable; }; then
                red "官方升级失败，原服务未通过复核，恢复材料：$txdir"; return 1
            fi
            rm -rf -- "$txdir"
        else red "官方升级失败但文件发生变化，不能确认归属；恢复材料：$txdir"; fi
        return 1
    fi
    current="$(timeout --kill-after=3s 15s "$ARINODE_BIN" version)" || { red "无法核实升级版本：$txdir"; return 1; }
    ctl="$(timeout --kill-after=3s 15s "$ANCTL_BIN" version)" || { red "无法核实 CLI 版本：$txdir"; return 1; }
    tag="$(sed -n 's/^AriNode upgraded to \([^[:space:]]*\)$/\1/p' "$txdir/upgrade.log")"
    if [[ -z "$tag" ]]; then
        local reported
        reported="$(sed -n 's/^AriNode \([^[:space:]]*\) is current; latest stable is [^[:space:]]*$/\1/p' "$txdir/upgrade.log")" || return 1
        if [[ -z "$reported" || ( "$current" != "AriNode $reported "* && "$current" != "AriNode $reported" ) ]]; then
            red "未收到匹配的官方升级结果，未确认升级成功。恢复材料位于 $txdir"
            return 1
        fi
        if ! cmp -s "$ARINODE_BIN" "$txdir/${ARINODE_BIN##*/}" || ! cmp -s "$ANCTL_BIN" "$txdir/${ANCTL_BIN##*/}"; then
            red "未确认官方升级提交，恢复材料：$txdir"; return 1
        fi
    elif [[ ( "$current" != "AriNode $tag "* && "$current" != "AriNode $tag" ) || "$ctl" != "$current" || "$oldline" == "$current" ]]; then
        red "官方回执与当前版本不一致，拒绝自动覆盖；恢复材料：$txdir"; return 1
    fi
    local bin_digest ctl_digest
    bin_digest="$(sha256sum "$ARINODE_BIN")" || return 1
    ctl_digest="$(sha256sum "$ANCTL_BIN")" || return 1
    if [[ -n "$tag" ]] && ((was_active)) && ! wait_service_stable; then
        trap '' INT TERM HUP
        if [[ "$(sha256sum "$ARINODE_BIN")" != "$bin_digest" || "$(sha256sum "$ANCTL_BIN")" != "$ctl_digest" ]]; then red "升级后二进制被外部修改，未停止服务；恢复材料：$txdir"; return 1; fi
        # 停服期间程序仍可能被外部更新。让回滚函数在整组预检及逐文件恢复前复核。
        if ! printf '%s\n' "${bin_digest%% *}" > "$txdir/${ARINODE_BIN##*/}.expected" ||
           ! printf '%s\n' "${ctl_digest%% *}" > "$txdir/${ANCTL_BIN##*/}.expected" ||
           ! : > "$txdir/guarded"; then
            red "无法记录升级后文件校验值，未停止服务，恢复材料：$txdir"; return 1
        fi
        if systemctl stop "$SERVICE" && service_stopped &&
           restore_arinode_transaction "$txdir" "$ARINODE_BIN" "$ANCTL_BIN" &&
           systemctl start "$SERVICE" && wait_service_stable; then
            rm -rf -- "$txdir"; red "新版本健康检查失败，已恢复旧二进制及原运行状态。"; return 1
        fi
        red "自动回滚未完成；恢复材料：$txdir"; return 1
    fi
    check_backend_version || { red "升级版本核验失败；恢复材料：$txdir"; return 1; }
    trap - INT TERM HUP
    rm -rf -- "$txdir" || return 1
    if [[ -n "$tag" ]]; then
        green "AriNode 后端升级完成。"
    else
        green "AriNode 后端无需升级。"
    fi
}

# -------------------- 备份恢复 / DSOM / 高级功能 --------------------
list_backups() {
    ensure_safe_directory "$BACKUP_DIR" || return 1
    if [[ ! -d "$BACKUP_DIR" ]]; then yellow "尚无备份目录。"; return 0; fi
    ui_field "备份目录" "$BACKUP_DIR"
    local listing
    listing="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'arinode-backup-*.tar.gz' ! -name '*[[:cntrl:]]*' -printf '%TY-%Tm-%Td %TH:%TM  %s bytes  %p\n' | sort -r)" || return 1
    if [[ -n "$listing" ]]; then printf '%s\n' "$listing"; else yellow "尚无备份。"; fi
}

restore_backup() { ari_locked _restore_backup "$@"; }
_restore_backup() {
    require_arinode || return 1
    require_command python3 || return 1
    require_command find && require_command sort && require_command sha256sum || return 1
    check_config_paths || return 1
    ensure_safe_directory "$BACKUP_DIR" || return 1
    [[ ! -L "$BACKUP_DIR" ]] || { red "备份目录不能是符号链接：$BACKUP_DIR"; return 1; }
    mkdir -p "$BACKUP_DIR" && chmod 700 "$BACKUP_DIR" || return 1
    local -a archives=()
    local file base
    local -a candidates=()
    for file in "$BACKUP_DIR"/arinode-backup-*.tar.gz; do
        [[ -f "$file" && ! -L "$file" ]] || continue
        base="${file##*/}"
        [[ "$base" != *[[:cntrl:]]* ]] || { red "备份文件名含控制字符，停止恢复。"; return 1; }
        candidates+=("$base")
    done
    local i
    for ((i=${#candidates[@]}-1; i>=0; i--)); do archives+=("${candidates[i]}"); done
    ((${#archives[@]})) || { yellow "没有找到可用的备份。"; return 1; }
    ui_heading "可用备份（按时间倒序）"
    local i=1 name
    for name in "${archives[@]}"; do ui_item "$i" "$name"; ((i+=1)); done
    local choice archive
    read -r -p "  请输入备份编号（输入 0 取消）： " choice || return 1
    [[ "$choice" =~ ^[0-9]{1,9}$ ]] || { red "请输入有效的数字编号。"; return 1; }
    choice=$((10#$choice))
    # 以独立返回码标记“用户主动取消”，避免上层菜单把取消误当作普通操作完成并再次 pause。
    ((choice==0)) && return 2
    ((choice<=${#archives[@]})) || { red "备份编号超出范围。"; return 1; }
    archive="$BACKUP_DIR/${archives[$((choice-1))]}"
    safe_regular "$archive" || { red "备份文件类型、归属、链接或权限异常。"; return 1; }
    local selected_stamp
    selected_stamp="$(stat -c '%d:%i:%s:%y:%z' -- "$archive")" || return 1
    local initial_files was_active
    was_active="$(service_active_flag)" || return 1
    initial_files="$(restore_file_state "$CONFIG_DIR")" || return 1
    confirm_yes "恢复将覆盖当前 /etc/arinode，确认继续？" || return 2
    local restore_stage rollback_dir staged_config failed_config had_dir=0
    [[ ! -d "$CONFIG_DIR" ]] || had_dir=1
    restore_stage="$(mktemp -d /etc/.arinode-restore.XXXXXX)" || return 1
    if ! safe_regular "$archive" || [[ "$(stat -c '%d:%i:%s:%y:%z' -- "$archive")" != "$selected_stamp" ]] ||
       ! timeout --kill-after=10s 600s cp --no-dereference -- "$archive" "$restore_stage/archive.tar.gz" ||
       ! safe_regular "$restore_stage/archive.tar.gz" ||
       [[ "$(stat -c '%d:%i:%s:%y:%z' -- "$archive")" != "$selected_stamp" ]]; then
        rm -rf -- "$restore_stage"
        red "所选备份已变化或复制失败，取消恢复。"
        return 1
    fi
    archive="$restore_stage/archive.tar.gz"
    timeout --kill-after=10s 600s python3 -I - "$archive" <<'PY_TAR_CHECK' || { rm -rf -- "$restore_stage"; return 1; }
import sys,tarfile,shutil
from pathlib import PurePosixPath,Path
p=sys.argv[1]
try:
 with tarfile.open(p,'r:gz') as t:
  members=[]; total=0; free=shutil.disk_usage(Path(p).parent).free
  for member in t:
   total+=member.size
   if len(members)>=100000 or total>free: raise ValueError('备份文件数量或解压空间超限')
   members.append(member)
  if not members: raise ValueError('备份包为空')
  seen=set(); required='etc/arinode/config.json'
  for m in members:
   q=PurePosixPath(m.name)
   if m.size<0 or any(ord(c)<32 or ord(c)==127 for c in m.name): raise ValueError("无效归档条目")
   if q.is_absolute() or '..' in q.parts: raise ValueError('不安全路径：'+m.name)
   name=str(q)
   if name in ('','.'):
    if not m.isdir(): raise ValueError('无效归档根路径')
    continue
   if not (name=='etc/arinode' or name.startswith('etc/arinode/')): raise ValueError('备份包含非 AriNode 路径：'+m.name)
   if name in seen: raise ValueError('备份包含重复路径：'+m.name)
   seen.add(name)
   if not (m.isfile() or m.isdir()): raise ValueError('备份包含链接或特殊文件：'+m.name)
  regular={str(PurePosixPath(m.name)) for m in members if m.isfile()}
  if any(any(str(parent) in regular for parent in PurePosixPath(name).parents) for name in seen): raise ValueError('归档文件与目录路径冲突')
  if required not in seen: raise ValueError('备份包缺少 etc/arinode/config.json')
  item=next(m for m in members if str(PurePosixPath(m.name))==required)
  if not item.isfile(): raise ValueError('config.json 不是普通文件')
 print('备份包路径及文件类型校验通过。')
except Exception as e:
 print('备份包校验失败：'+str(e),file=sys.stderr); sys.exit(1)
PY_TAR_CHECK

    chmod 700 "$restore_stage" || { rm -rf -- "$restore_stage"; return 1; }
    rollback_dir="$restore_stage/current"
    staged_config="$restore_stage/etc/arinode"
    failed_config="$restore_stage/failed-config"

    if ! timeout --kill-after=10s 600s tar --extract --gzip --file="$archive" --directory="$restore_stage" --no-same-owner --no-same-permissions; then
        rm -rf -- "$restore_stage"
        red "备份解压失败；正式配置和服务状态均未改变。"
        return 1
    fi
    if [[ ! -f "$staged_config/config.json" || -L "$staged_config/config.json" ]] || ! arinode_config_state "$staged_config/config.json"; then
        rm -rf -- "$restore_stage"
        red "备份中的 config.json 无效；正式配置和服务状态均未改变。"
        return 1
    fi

    check_local_references "$staged_config/config.json" "$staged_config" || { rm -rf -- "$restore_stage"; return 1; }
    local start_after_restore=no reply
    if (( ! was_active )); then
        if ! read -e -r -p "  是否立即启动节点使恢复配置生效？[y/N]： " reply; then
            rm -rf -- "$restore_stage"; red "输入中断，未恢复备份。"; return 1
        fi
        case "$reply" in
            [Yy]|[Yy][Ee][Ss]) start_after_restore=yes ;;
            ""|[Nn]|[Nn][Oo]) ;;
            *) rm -rf -- "$restore_stage"; red "输入无效，未恢复备份。"; return 1 ;;
        esac
    fi
    # 在停服前完成权限设置和快照。失败或中断时只隔离本次放入的目录。
    local incoming_id incoming_files
    if ! chmod 700 "$staged_config" || ! chmod 600 "$staged_config/config.json" ||
       ! incoming_id="$(stat -c '%d:%i' -- "$staged_config")" ||
       ! incoming_files="$(restore_file_state "$staged_config")"; then
        rm -rf -- "$restore_stage"; red "无法准备恢复目录，未替换文件。"; return 1
    fi
    restore_move() {
        # mv -n 在目标被占用时也可能返回 0，必须确认源已移走。
        mv -nT -- "$1" "$2" && [[ ! -e "$1" && ! -L "$1" ]]
    }
    restore_original_tree() {
        local previous
        if ((had_dir)); then
            previous="$(restore_file_state "$rollback_dir")" && [[ "$previous" == "$initial_files" ]] ||
                { red "原目录发生变化，停止自动恢复，保留：$restore_stage"; return 1; }
        fi
        if [[ -e "$CONFIG_DIR" || -L "$CONFIG_DIR" ]]; then
            if [[ ! -d "$CONFIG_DIR" || -L "$CONFIG_DIR" || "$(stat -c '%d:%i' -- "$CONFIG_DIR")" != "$incoming_id" ]] ||
               ! check_no_submounts "$CONFIG_DIR" || ! restore_move "$CONFIG_DIR" "$failed_config"; then
                red "当前目录已替换或无法隔离，保留：$restore_stage"; return 1
            fi
        fi
        if ((had_dir)); then
            restore_move "$rollback_dir" "$CONFIG_DIR" || { red "原目录回滚失败，保留：$restore_stage"; return 1; }
        fi
        return 0
    }
    cleanup_restore_stage() {
        local tree expected current
        # 启动期间可能有证书更新，旧文件描述符也可能继续写入。变化时保留整个现场。
        for tree in "$failed_config" "$rollback_dir"; do
            [[ -e "$tree" || -L "$tree" ]] || continue
            if [[ "$tree" == "$failed_config" ]]; then expected="$incoming_files"; else expected="$initial_files"; fi
            if ! current="$(restore_file_state "$tree")" || [[ "$current" != "$expected" ]]; then
                yellow "恢复期间目录内容变化或无法核实，已保留：$tree"
                return 0
            fi
        done
        if ! check_no_submounts "$restore_stage" || ! rm -rf -- "$restore_stage"; then
            yellow "未能清理临时恢复目录：$restore_stage"
        fi
    }
    restore_interrupted() {
        trap '' INT TERM HUP
        if [[ -d "$rollback_dir" || ( "$had_dir" == 0 && ! -d "$staged_config" ) ]]; then
            if systemctl stop "$SERVICE" && service_stopped; then
                restore_original_tree || exit 130
            else red "不能停止服务，恢复材料：$restore_stage"; exit 130; fi
        fi
        if ((was_active)); then systemctl start "$SERVICE" && wait_service_stable || { red "原服务未恢复，材料：$restore_stage"; exit 130; }; fi
        cleanup_restore_stage
        red "恢复被中断，已恢复操作前状态。"
        exit 130
    }
    local now_active current_files
    now_active="$(service_active_flag)" || { rm -rf -- "$restore_stage"; return 1; }
    [[ "$now_active" == "$was_active" ]] || { rm -rf -- "$restore_stage"; red "恢复准备期间服务状态已变化，未替换文件。"; return 1; }
    if ! current_files="$(restore_file_state "$CONFIG_DIR")" || [[ "$current_files" != "$initial_files" ]]; then
        rm -rf -- "$restore_stage"; red "恢复准备期间配置路径或文件已变化，未覆盖。"; return 1
    fi
    trap restore_interrupted INT TERM HUP
    if ((was_active)); then
        if ! systemctl stop "$SERVICE"; then
            if service_stopped; then systemctl start "$SERVICE" || yellow "原服务未恢复"; fi
            rm -rf -- "$restore_stage"
            red "停止 AriNode 服务失败；未替换任何配置。"
            return 1
        fi
        if ! service_stopped; then
            rm -rf -- "$restore_stage"
            red "AriNode 服务仍处于活动状态；未替换任何配置。"
            return 1
        fi
    fi
    if ! current_files="$(restore_file_state "$CONFIG_DIR")" || [[ "$current_files" != "$initial_files" ]]; then
        trap - INT TERM HUP
        rm -rf -- "$restore_stage"
        if ((was_active)); then systemctl start "$SERVICE" || yellow "原服务未恢复"; fi
        red "恢复前配置路径或文件已变化，未覆盖。"
        return 1
    fi
    if ((had_dir)) && ! mv -T -- "$CONFIG_DIR" "$rollback_dir"; then
        rm -rf -- "$restore_stage"
        if ((was_active)); then systemctl start "$SERVICE" >/dev/null 2>&1 || yellow "原服务未能自动重新启动，请检查 systemctl。"; fi
        red "无法将当前配置移入同文件系统回滚目录；未应用备份。"
        return 1
    fi
    if ! restore_move "$staged_config" "$CONFIG_DIR"; then
        trap '' INT TERM HUP
        if ((had_dir)) && ! restore_move "$rollback_dir" "$CONFIG_DIR"; then
            red "严重：新配置安装失败，原配置自动回滚也失败。原配置保留在：$rollback_dir"
            red "临时恢复目录保留：$restore_stage"
            return 1
        fi
        rm -rf -- "$restore_stage"
        if ((was_active)); then systemctl start "$SERVICE" >/dev/null 2>&1 || yellow "原配置已恢复，但服务未能自动启动。"; fi
        red "备份恢复失败；原配置已恢复。"
        return 1
    fi

    rollback_to_original() {
        local reason="$1"
        trap '' INT TERM HUP
        if ! service_stopped; then
            if ! systemctl stop "$SERVICE" || ! service_stopped; then
                red "${reason}；无法停止服务，未覆盖当前目录。原配置仍保留在：$rollback_dir"
                red "临时恢复目录保留：$restore_stage"
                return 1
            fi
        fi
        restore_original_tree || { red "$reason，自动回滚未完成。"; return 1; }
        cleanup_restore_stage
        if ((was_active)); then
            if ! systemctl start "$SERVICE" || ! wait_service_stable; then
                red "${reason}；原配置已恢复，但原服务未能重新启动，请检查 journalctl -u ${SERVICE}。"
                return 1
            fi
        fi
        red "${reason}；已回滚到恢复前配置。"
        return 1
    }

    if ((was_active)); then
        if ! systemctl restart "$SERVICE" || ! wait_service_stable; then
            rollback_to_original "恢复的配置未能正常启动"
            return 1
        fi
    elif [[ "$start_after_restore" == yes ]]; then
        if ! systemctl start "$SERVICE" || ! wait_service_stable; then
            rollback_to_original "恢复的配置未能正常启动"
            return 1
        fi
    fi
    # 清理旧配置前确认服务与目录。仅在本次执行了启动验证时才报告通过。
    if [[ ! -d "$CONFIG_DIR" || -L "$CONFIG_DIR" || "$(stat -c '%d:%i' -- "$CONFIG_DIR")" != "$incoming_id" ]]; then
        trap - INT TERM HUP
        red "恢复后配置目录发生替换或无法核实，已保留：$restore_stage"
        return 1
    fi
    if ((was_active)) || [[ "$start_after_restore" == yes ]]; then
        if ! systemctl is-active --quiet "$SERVICE"; then
            rollback_to_original "恢复后未能确认服务仍在运行"
            return 1
        fi
    fi
    trap - INT TERM HUP
    cleanup_restore_stage
    if ((was_active)) || [[ "$start_after_restore" == yes ]]; then
        green "配置与证书恢复完成，运行状态已验证。"
    else
        yellow "文件恢复完成，尚未启动验证。"
    fi
}

dsom_status() {
    require_arinode || return 1
    echo "正在读取本机 AriNode 状态 API（默认 http://127.0.0.1:18086/v1/status）……"
    local pid token addr
    pid="$(systemctl show "$SERVICE" -p MainPID --value)" || return 1
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || { red "服务未运行，无法读取状态 API。"; return 1; }
    token="$(python3 -I - "$pid" <<'PY_STATUS_TOKEN'
import pathlib,sys
raw=pathlib.Path('/proc/'+sys.argv[1]+'/environ').read_bytes()
for item in raw.split(b'\0'):
    if item.startswith(b'ARINODE_STATUS_TOKEN='):
        sys.stdout.write(item.split(b'=',1)[1].decode()); break
PY_STATUS_TOKEN
)" || return 1
    addr="$(python3 -I - "$pid" <<'PY_STATUS_ADDR'
import sys,pathlib,ipaddress,urllib.parse
args=[x.decode() for x in pathlib.Path('/proc/'+sys.argv[1]+'/cmdline').read_bytes().split(b'\0') if x]
addr='127.0.0.1:18086'
for i,arg in enumerate(args):
 if arg.startswith('--status-listen='): addr=arg.split('=',1)[1]
 elif arg=='--status-listen' and i+1<len(args): addr=args[i+1]
u=urllib.parse.urlsplit('http://'+addr)
if not u.hostname or not u.port or u.username or u.password or u.path or u.query or u.fragment or (u.hostname!='localhost' and not ipaddress.ip_address(u.hostname).is_loopback): sys.exit('状态 API 必须是回环地址')
print('http://'+addr+'/v1/status')
PY_STATUS_ADDR
)" || return 1
    NO_PROXY=localhost,127.0.0.1,::1 no_proxy=localhost,127.0.0.1,::1 ARINODE_STATUS_TOKEN="$token" timeout --kill-after=5s 20s "$ANCTL_BIN" dsom status --url "$addr"
}

decimal_range() {
    local value="$1" minimum="$2" maximum="$3"
    [[ "$value" =~ ^[0-9]{1,9}$ ]] || return 1
    local number=$((10#$value))
    ((number>=minimum && number<=maximum)) || return 1
    printf '%d\n' "$number"
}
dsom_diagnose() {
    require_arinode || return 1
    local host port attempts timeout
    read -e -r -p "  请输入你有权诊断的 SOCKS5 网关主机名或 IP：" host || return 1
    [[ -n "$host" ]] || { red "主机不能为空。"; return 1; }
    read -e -r -p "  请输入网关 TCP 端口：" port || return 1
    port="$(decimal_range "$port" 1 65535)" || { red "端口无效。"; return 1; }
    read -e -r -p "  TCP 检测次数 [10]：" attempts || return 1; attempts="${attempts:-10}"
    read -e -r -p "  单次超时秒数 [5]：" timeout || return 1; timeout="${timeout:-5}"
    attempts="$(decimal_range "$attempts" 1 50)" || { red "检测次数必须为 1–50。"; return 1; }
    timeout="$(decimal_range "$timeout" 1 30)" || { red "超时必须为 1–30 秒。"; return 1; }
    yellow "最多约 $((attempts*(timeout+1))) 秒（另含 DNS 查询时间），可按 Ctrl+C 取消。"
    [[ "$host" != *[[:space:]]* && "$host" != -* && "$host" != */* ]] || { red "主机格式无效。"; return 1; }
    command timeout --foreground --kill-after=5s "$((attempts*(timeout+1)+30))s" "$ANCTL_BIN" dsom diagnose --host "$host" --port "$port" --attempts "$attempts" --timeout "$timeout"
}


backup_menu() {
    local sub restore_rc
    while true; do
        echo
        ui_heading "备份与恢复管理"
        ui_item 1 "创建配置与证书备份"
        ui_item 2 "查看已有备份"
        ui_item 3 "恢复配置与证书备份"
        ui_item 0 "返回高级功能"
        echo
        read -r -p "  请选择 [0-3]： " sub || return 1
        case "$sub" in
            1) backup_all || red "备份失败。"; pause ;;
            2) list_backups || red "备份列表读取失败。"; pause ;;
            3)
                if restore_backup; then
                    pause
                else
                    restore_rc=$?
                    if ((restore_rc != 2)); then
                        red "恢复失败。"
                        pause
                    fi
                fi
                ;;
            0) return 0 ;;
            *) red "无效选择。"; pause ;;
        esac
    done
}

dsom_menu() {
    local sub
    require_arinode || return 1
    while true; do
        echo
        ui_heading "DSOM 动态 SOCKS5 诊断"
        ui_note 36 "说明" "仅查询状态和测试 TCP 连通性。" \
                         "不会创建或修改 SOCKS5 出站。"
        echo
        ui_item 1 "查看 DSOM 运行状态"
        ui_item 2 "测试指定 SOCKS5 网关的连通性"
        ui_item 0 "返回高级功能"
        echo
        read -r -p "  请选择 [0-2]： " sub || return 1
        case "$sub" in
            1) dsom_status || red "DSOM 状态读取失败。"; pause ;;
            2) dsom_diagnose || red "DSOM 诊断失败。"; pause ;;
            0) return 0 ;;
            *) red "无效选择。"; pause ;;
        esac
    done
}

advanced_menu() {
    local choice
    while true; do
        echo
        ui_heading "高级功能"
        ui_item 1 "版本与升级管理"
        ui_item 2 "备份与恢复管理"
        ui_item 3 "协议 / TLS 检查与证书管理"
        ui_item 4 "DSOM 动态 SOCKS5 状态与诊断"
        ui_item 0 "返回主菜单"
        echo
        read -r -p "  请选择 [0-4]： " choice || return 1
        case "$choice" in
            1) version_upgrade_menu || return $? ;;
            2) backup_menu || return $? ;;
            3) cert_manager || red "协议 / TLS / 证书检查未通过。"; pause ;;
            4) dsom_menu || return $? ;;
            0) return 0 ;;
            *) red "无效选择。"; pause ;;
        esac
    done
}

# -------------------- 卸载 --------------------
uninstall_arinode() { ari_locked _uninstall_arinode "$@"; }
_uninstall_arinode() {
    echo
    ui_heading "卸载 AriNode" 31 >&2
    ui_note 33 "移除" "停止并禁用 AriNode 服务，删除主程序、anctl、" \
                     "systemd 服务文件和 ari-node 管理命令。"
    ui_note 36 "保留" "配置和证书  $CONFIG_DIR" \
                     "备份目录    $BACKUP_DIR"
    echo
    read -e -r -p "  确认卸载请输入大写 YES： " confirm || return 1
    [[ "$confirm" == "YES" ]] || { yellow "已取消卸载。"; return 2; }
    local unit_before files_before auto_before
    local -a files=("$ARINODE_BIN" "$ANCTL_BIN" "$MANAGER_BIN" "$MANAGER_CONFIG" "$LEGACY_MANAGER_BIN")
    local -a auto_units=(/etc/systemd/system/arinode-upgrade.timer /etc/systemd/system/arinode-upgrade.service)
    unit_before="$(managed_paths_stamp "/etc/systemd/system/$SERVICE")" || return 1
    files_before="$(managed_paths_stamp "${files[@]}")" || return 1
    auto_before="$(managed_paths_stamp "${auto_units[@]}")" || return 1
    check_manager_config_file "$MANAGER_CONFIG" || return 1
    if [[ -e "$MANAGER_BIN" || -L "$MANAGER_BIN" ]]; then
        is_manager_script "$MANAGER_BIN" || { red "管理命令身份不匹配，拒绝卸载。"; return 1; }
    fi
    check_managed_unit && official_upgrade_lock && check_existing_programs || return 1
    if [[ -e "/etc/systemd/system/$SERVICE" || -L "/etc/systemd/system/$SERVICE" ]]; then
        safe_regular "/etc/systemd/system/$SERVICE" &&
            grep -Fxq "ExecStart=$ARINODE_BIN server --config $CONFIG" "/etc/systemd/system/$SERVICE" ||
            { red "本地服务文件身份不符，未卸载。"; return 1; }
    fi
    local upgrade_state
    upgrade_state="$(systemctl show arinode-upgrade.service -p ActiveState --value)" || return 1
    [[ "$upgrade_state" == inactive || "$upgrade_state" == failed ]] || { red "升级服务仍处于活动状态，停止卸载。"; return 1; }
    # 官方 disable 会直接移除这两个同名文件，先核对来源。
    local unit path signature
    for unit in arinode-upgrade.timer arinode-upgrade.service; do
        path="/etc/systemd/system/$unit"
        if [[ -e "$path" || -L "$path" ]]; then
            if [[ "$unit" == *.service ]]; then signature="ExecStart=$ANCTL_BIN upgrade"
            else signature="Unit=arinode-upgrade.service"; fi
            safe_regular "$path" && grep -Fxq "$signature" "$path" ||
                { red "同名升级单元不符合官方格式，保留：$path"; return 1; }
        fi
        local fragment
        fragment="$(systemctl show "$unit" -p FragmentPath --value)" || return 1
        [[ -z "$fragment" || "$fragment" == "$path" ]] || { red "升级单元来自其他目录，停止卸载。"; return 1; }
    done
    paths_unchanged "$files_before" "${files[@]}" && paths_unchanged "$auto_before" "${auto_units[@]}" || return 1
    if [[ -x "$ANCTL_BIN" ]]; then
        timeout --kill-after=5s 120s "$ANCTL_BIN" upgrade auto disable >/dev/null 2>&1 || { red "官方自动升级停用失败，停止卸载。"; return 1; }
    fi
    local state
    for unit in arinode-upgrade.timer arinode-upgrade.service; do
        state="$(systemctl show "$unit" -p LoadState --value)" || return 1
        [[ "$state" == not-found ]] || { red "官方升级单元仍存在：$unit；停止卸载。"; return 1; }
    done
    state="$(systemctl show "$SERVICE" -p LoadState --value)" || return 1
    if [[ "$state" != not-found ]]; then
        systemctl disable --now "$SERVICE" || { red "停止或禁用服务失败，已停止卸载。"; return 1; }
        state="$(systemctl show "$SERVICE" -p ActiveState --value)" || return 1
        [[ "$state" == inactive || "$state" == failed ]] || { red "服务尚未停止。"; return 1; }
    fi
    paths_unchanged "$unit_before" "/etc/systemd/system/$SERVICE" &&
        paths_unchanged "$files_before" "${files[@]}" || return 1
    rm -f -- "/etc/systemd/system/${SERVICE}" || return 1
    systemctl daemon-reload || return 1
    systemctl reset-failed "$SERVICE" 2>/dev/null || true
    [[ "$(systemctl show "$SERVICE" -p LoadState --value)" == not-found ]] || { red "仍存在有效服务定义，保留程序。"; return 1; }
    paths_unchanged "$files_before" "${files[@]}" || return 1
    rm -f -- "$ARINODE_BIN" "$ANCTL_BIN" "$MANAGER_BIN" "$MANAGER_CONFIG" || return 1
    if is_manager_script "$LEGACY_MANAGER_BIN"; then
        yellow "检测到旧版 AriNode 管理脚本：$LEGACY_MANAGER_BIN；正在清理旧别名。"
        rm -f -- "$LEGACY_MANAGER_BIN" || yellow "旧管理别名删除失败，请核对文件权限。"
    fi
    green "AriNode 程序、服务文件及 ari-node 管理命令已卸载。"
    ui_note 36 "保留" "配置和证书  $CONFIG_DIR" \
                     "备份目录    $BACKUP_DIR"
}

# -------------------- 菜单 --------------------
show_menu() {
    if [[ -t 1 && ${TERM:-} != dumb ]]; then clear 2>/dev/null || true; fi
    blue '================================================='
    ui_text '1;36' "             AriNode 节点管理面板4.0"
    printf '\n'
    blue '================================================='
    ui_field "程序目录" "$BIN_DIR"
    ui_field "配置文件" "$CONFIG"
    ui_field "备份目录" "$BACKUP_DIR"
    local cfg_rc=0
    arinode_config_state >/dev/null 2>&1 || cfg_rc=$?
    local overview
    overview="$(timeout --kill-after=1s 3s systemctl show "$SERVICE" -p LoadState -p ActiveState 2>/dev/null)" || overview=""
    if [[ -z "$overview" ]]; then
        ui_field "安装状态" "无法查询 systemd，服务状态未知" 33
    elif [[ -x "$ARINODE_BIN" && -x "$ANCTL_BIN" && "$overview" == *LoadState=loaded* ]] &&
         safe_regular "$ARINODE_BIN" && safe_regular "$ANCTL_BIN"; then
        if ((cfg_rc==0)); then ui_field "安装状态" "已安装 / 已配置" 32
        elif ((cfg_rc==1)); then ui_field "安装状态" "已安装 / 待初始化" 33
        else ui_field "安装状态" "已安装 / 配置异常" 31 >&2; fi
        printf '  服务状态  '
        if [[ "$overview" == *ActiveState=active* ]]; then green "运行中"; else yellow "未运行"; fi
        local version_text
        # 主菜单只显示版本号，完整说明保留在“版本与升级管理”。
        if version_text="$(timeout --kill-after=1s 3s "$ANCTL_BIN" version 2>/dev/null)" &&
           [[ "$version_text" =~ ^AriNode[[:space:]]+([^[:space:]]+) ]]; then
            ui_field "后端版本" "${BASH_REMATCH[1]}"
        else
            ui_field "后端版本" "未知"
        fi
    else
        ui_field "安装状态" "未完整安装" 33
        if ((cfg_rc==2)); then ui_field "配置状态" "config.json 格式或结构异常" 31 >&2; fi
    fi
    ui_main_items "AriNode"
}

main_menu() {
    local choice
    require_root || exit 1
    check_platform || exit 1
    load_manager_config || exit 1
    while true; do
        show_menu
        read -e -r -p "  请输入操作编号 [0-11]： " choice || exit 0
        case "$choice" in
            1)
                install_arinode || red "安装未完成，请检查上方输出。"
                pause ;;
            2) menu_service_action 启动 start_node ;;
            3) menu_service_action 停止 stop_node ;;
            4) menu_service_action 重启 restart_node ;;
            5) status_node || red "状态查询失败。"; pause ;;
            6) logs_node || red "日志查看失败。"; pause ;;
            7) show_config || red "查看配置失败。"; pause ;;
            8) edit_config || red "编辑或校验配置失败。"; pause ;;
            9) dns_menu || { red "DNS 管理失败。"; pause; } ;;
            10) advanced_menu || { red "高级功能菜单异常退出。"; pause; } ;;
            11)
                if uninstall_arinode; then exit 0; else
                    local un_rc=$?
                    if ((un_rc!=2)); then red "卸载未完成。"; pause; fi
                fi
                ;;
            0) exit 0 ;;
            *) red "无效选项，请输入 0–11。"; pause ;;
        esac
    done
}

# -------------------- 入口 --------------------
main() {
    require_root || exit 1
    check_platform || exit 1
    load_manager_config || exit 1

    case "${1:-menu}" in
        menu|install|dns|cert-check|cert-config) require_interactive_tty || exit 1 ;;
    esac

    case "${1:-menu}" in
        menu)
            main_menu
            ;;
        install)
            install_arinode
            ;;
        start) start_node ;;
        stop) stop_node ;;
        restart) restart_node ;;
        status) status_node ;;
        log|logs) logs_node ;;
        backup) backup_all ;;
        dns) dns_menu ;;
        upgrade-check) check_upgrade ;;
        upgrade) upgrade_arinode ;;
        cert-check|cert-config) cert_manager ;;
        *)
            echo "用法："
            echo "  bash ${0##*/}                 打开管理菜单"
            echo "  bash ${0##*/} install         安装 / 初始化 AriNode"
            echo "  bash ${0##*/} status          查看服务状态"
            echo "  bash ${0##*/} backup          备份配置与证书"
            echo "  bash ${0##*/} dns             自定义 DNS 解锁 IP 管理"
            echo "  bash ${0##*/} upgrade-check   检查官方版本"
            echo "  bash ${0##*/} upgrade         升级 AriNode"
            echo "  bash ${0##*/} cert-check      自动识别协议 / TLS / 证书配置"
            exit 1
            ;;
    esac
}

main "$@"
