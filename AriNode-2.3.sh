#!/usr/bin/env bash
# AriNode 2.3 安装与管理脚本
# 安装后管理命令：ari-node
# 适用：Debian / Ubuntu（systemd，Linux amd64 / arm64）

set -Eeuo pipefail
umask 077

REPO="Foxtea267/AriNode"
# 安装时动态获取 GitHub 最新正式 Release；不将管理逻辑锁定到某个后端 Commit/Tag。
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
SELF_PATH="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || realpath "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")"

# -------------------- 基础函数 --------------------
green()  { printf '\033[32m%s\033[0m\n' "$*"; }
yellow() { printf '\033[33m%s\033[0m\n' "$*"; }
red()    { printf '\033[31m%s\033[0m\n' "$*" >&2; }
blue()   { printf '\033[36m%s\033[0m\n' "$*"; }
pause()  { echo; read -e -r -p "按回车键继续..." _ || true; }

require_root() {
    if [[ ${EUID} -ne 0 ]]; then
        red "请使用 root 用户运行：sudo bash AriNode.sh"
        return 1
    fi
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || {
        red "缺少命令：$1"
        return 1
    }
}

check_platform() {
    [[ $(uname -s) == Linux ]] || { red "AriNode 管理脚本仅支持 Linux。"; return 1; }
    command -v systemctl >/dev/null 2>&1 || { red "未检测到 systemd/systemctl。"; return 1; }
    case "$(uname -m)" in
        x86_64|amd64|aarch64|arm64) ;;
        *) red "暂不支持当前架构：$(uname -m)"; return 1 ;;
    esac
}

check_manager_config_file() {
    local file="$1" owner mode
    [[ -e "$file" ]] || return 0
    if [[ -L "$file" || ! -f "$file" ]]; then
        red "管理器配置不是普通文件或为符号链接：$file"
        return 1
    fi
    owner="$(stat -c '%u' -- "$file" 2>/dev/null)" || return 1
    mode="$(stat -c '%a' -- "$file" 2>/dev/null)" || return 1
    if [[ "$owner" != 0 ]] || (( (8#$mode & 077) != 0 )); then
        red "管理器配置必须由 root 所有且权限不宽于 600：$file"
        return 1
    fi
}

load_manager_config() {
    if [[ -e "$MANAGER_CONFIG" || -L "$MANAGER_CONFIG" ]]; then
        check_manager_config_file "$MANAGER_CONFIG" || return 1
        # 兼容旧版配置；文件须由 root 所有且仅 root 可读写后才允许加载。
        # shellcheck disable=SC1090
        source "$MANAGER_CONFIG"
    fi
    # 备份目录及 DNS 配置路径由脚本固定管理，不接受配置文件覆盖。
    BACKUP_DIR="/root/arinode-backups"
    DNS_CONFIG="${CONFIG_DIR}/sing_origin.json"
    XRAY_DNS_CONFIG="${CONFIG_DIR}/xray_dns.json"
    DNS_META="${CONFIG_DIR}/.arinode-dns-manager.json"
}

save_manager_config() {
    local dir tmp
    dir="$(dirname "$MANAGER_CONFIG")"
    mkdir -p "$dir" || return 1
    [[ ! -L "$dir" && ! -L "$MANAGER_CONFIG" ]] || { red "拒绝写入符号链接管理器配置路径。"; return 1; }
    tmp="$(mktemp "$dir/.arinode-manager.XXXXXXXX")" || return 1
    if ! printf 'BACKUP_DIR=%q\n' "$BACKUP_DIR" > "$tmp" || ! chmod 600 "$tmp" || ! mv -fT -- "$tmp" "$MANAGER_CONFIG"; then
        rm -f -- "$tmp"
        red "保存管理器配置失败。"
        return 1
    fi
}

is_installed() {
    [[ -x "$ARINODE_BIN" && -x "$ANCTL_BIN" && -f "/etc/systemd/system/${SERVICE}" ]]
}

require_arinode() {
    if [[ ! -x "$ANCTL_BIN" ]]; then
        red "尚未安装 AriNode，请先选择菜单 1。"
        return 1
    fi
}

check_backend_version() {
    [[ -x "$ARINODE_BIN" ]] || { red "找不到 AriNode 主程序：$ARINODE_BIN"; return 1; }
    [[ -x "$ANCTL_BIN" ]] || { red "找不到 AriNode 管理程序：$ANCTL_BIN"; return 1; }
    local version_line anctl_version
    version_line="$("$ARINODE_BIN" version 2>/dev/null || true)"
    anctl_version="$("$ANCTL_BIN" version 2>/dev/null || true)"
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
    read -e -r -p "$prompt [y/N]: " answer
    [[ "$answer" =~ ^[Yy]$ ]]
}

confirm_yes_default_yes() {
    local prompt="$1" answer
    read -e -r -p "$prompt [Y/n]: " answer
    [[ -z "$answer" || "$answer" =~ ^[Yy]$ ]]
}

# -------------------- 管理命令安装 --------------------
install_manager_command() {
    local source_path="$SELF_PATH"
    if [[ "$source_path" == "$MANAGER_BIN" ]]; then
        chmod 755 "$MANAGER_BIN"
    elif [[ -f "$source_path" && ! -L "$source_path" ]]; then
        install -D -m 755 "$source_path" "$MANAGER_BIN"
    else
        red "无法从当前执行方式复制管理脚本。请先将 AriNode.sh 保存到本地，再执行：bash AriNode.sh"
        return 1
    fi
    save_manager_config
    # 仅清理可明确识别的旧版 AriNode 管理脚本，避免全文 grep 误删其他程序。
    if [[ -f "$LEGACY_MANAGER_BIN" && ! -L "$LEGACY_MANAGER_BIN" ]] &&
       [[ "$(sed -n '1p' "$LEGACY_MANAGER_BIN" 2>/dev/null)" == '#!/usr/bin/env bash' ]] &&
       sed -n '2p' "$LEGACY_MANAGER_BIN" 2>/dev/null | grep -Eq '^# AriNode( [0-9]+\.[0-9]+(\.[0-9]+)?)? 安装与管理脚本$'; then
        yellow "检测到旧版 AriNode 管理脚本：$LEGACY_MANAGER_BIN；正在清理旧别名。"
        rm -f -- "$LEGACY_MANAGER_BIN"
    fi
    green "管理命令安装成功，以后输入 ari-node 即可打开自定义菜单；官方 arinode 命令保持不变。"
}

# -------------------- Xboard 协议 / TLS / 证书配置 --------------------
# 依据 Xboard 普通节点 UniProxy v1 返回的协议/TLS 字段，并在运行时核对当前 AriNode 二进制版本；
# 先判定 Security（None/TLS/REALITY），再按实际内核、协议版本和传输组合决定普通证书需求。
configure_tls_certificates() {
    local config_file="$1" panel_url="${2:-}" mode="${3:-initial}" binary_path="${4:-$ARINODE_BIN}"
    local version_line backend_version
    version_line="$("$binary_path" version 2>/dev/null)" || { red "无法读取 AriNode 版本，不能安全执行 TLS / 证书配置。"; return 1; }
    if [[ "$version_line" =~ ^AriNode[[:space:]]([^[:space:]]+)([[:space:]]|$) ]]; then
        backend_version="${BASH_REMATCH[1]}"
    else
        red "AriNode 版本输出格式无法识别：${version_line}"
        return 1
    fi
    ARINODE_PANEL_TOKEN="${ARINODE_PANEL_TOKEN:-}" python3 - "$config_file" "$panel_url" "$mode" "$binary_path" "$backend_version" <<'PY_TLS_SETUP'
import copy, hashlib, ipaddress, json, os, pathlib, re, shutil, socket, ssl, subprocess, sys, tempfile, time, urllib.error, urllib.parse, urllib.request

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
    api = node_api(node)
    return api.get(key, node.get(key, default))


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


def fetch_node_config(base, token, node_id, node_type):
    # 普通服务器 Token 必须使用 UniProxy v1，并携带 node_type；机器模式 v2 不在本脚本支持范围。
    query = urllib.parse.urlencode({'token': token, 'node_id': str(node_id), 'node_type': node_type})
    url = base.rstrip('/') + '/api/v1/server/UniProxy/config?' + query
    req = urllib.request.Request(url, headers={'Accept': 'application/json', 'User-Agent': 'AriNode-Manager/2.3'})
    try:
        with urllib.request.urlopen(req, timeout=25) as response:
            raw = response.read(4 * 1024 * 1024 + 1)
        if len(raw) > 4 * 1024 * 1024:
            raise RuntimeError('Xboard 节点配置响应超过 4 MiB')
        obj = json.loads(raw.decode('utf-8'))
    except urllib.error.HTTPError as e:
        raise RuntimeError(f'Xboard UniProxy API 返回 HTTP {e.code}')
    except urllib.error.URLError as e:
        raise RuntimeError(f'无法连接 Xboard UniProxy API：{e.reason}')
    except Exception as e:
        raise RuntimeError(f'读取 Xboard 节点配置失败：{e}')
    if isinstance(obj,dict) and isinstance(obj.get('data'),(dict,str)) and not obj.get('protocol'):
        raise RuntimeError('普通节点后端要求顶层返回协议配置，不支持仅返回 data 包装。')
    data = obj
    if not isinstance(data, dict):
        raise RuntimeError('Xboard UniProxy API 返回内容不是 JSON 对象')
    if str(data.get('status', '')).lower() == 'fail':
        raise RuntimeError('Xboard 拒绝读取节点配置：' + str(data.get('message', '未知原因')))
    # 至少应包含一个协议参数；空对象不作为“无 TLS”处理。
    known = {'tls', 'tls_settings', 'tlsSettings', 'reality_settings', 'realitySettings', 'protocol_settings', 'protocolSettings', 'version', 'server_name', 'cert_config', 'network', 'cipher', 'transport', 'up_mbps', 'down_mbps', 'host', 'server_port', 'routes', 'base_config', 'congestion_control', 'zero_rtt_handshake', 'padding_scheme'}
    has_protocol_identity = any(str(data.get(k) or '').strip() for k in ('protocol', 'node_type', 'type'))
    if not any(k in data for k in known) and not has_protocol_identity:
        raise RuntimeError('Xboard 返回的节点配置缺少 TLS/协议字段及 protocol/node_type 标识，拒绝猜测')
    return data


def environment_value(name):
    if not name:
        return ''
    value = os.environ.get(name, '')
    if value:
        return value
    # ApiKeyEnv may be exported only to the running AriNode systemd process.
    try:
        result = subprocess.run(['systemctl', 'show', 'arinode', '--property=MainPID', '--value'], capture_output=True, text=True, timeout=5, check=True)
        pid = int(result.stdout.strip())
        raw = pathlib.Path(f'/proc/{pid}/environ').read_bytes()
        prefix = name.encode() + b'='
        for item in raw.split(b'\0'):
            if item.startswith(prefix):
                return item[len(prefix):].decode('utf-8', errors='strict')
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
        if not token and env_token:
            print(f'警告：Panel {panel_name!r} 未能从 ApiKey/ApiKeyEnv 取得 Token，临时使用 ARINODE_PANEL_TOKEN；请确认该 Token 属于此 Panel。', file=sys.stderr)
            token = env_token
        if not base or not token:
            raise RuntimeError(f'Panel {panel_name!r} 缺少有效 ApiHost 或 ApiKey/ApiKeyEnv；AriNode 后端不会回退使用 Nodes[].ApiKey。')
        return base, token
    api = node_api(node)
    base = str(api.get('ApiHost') or api.get('APIHost') or node.get('ApiHost') or node.get('APIHost') or panel_url or '').rstrip('/')
    token = str(api.get('ApiKey') or api.get('APIKey') or node.get('ApiKey') or node.get('APIKey') or env_token or '')
    if not base or not token:
        raise RuntimeError(f'节点 {node_field(node, "NodeID", "?")} 缺少 ApiHost 或 ApiKey。')
    return base, token


def _ss_plugin_certificate_info(data, settings):
    """AriNode 的 Shadowsocks 入站不实现 Xboard plugin/plugin_opts。"""
    plugin = settings.get('plugin', data.get('plugin'))
    disabled=('', 'none', 'null', 'off', 'false', '0')
    options=settings.get('plugin_opts',data.get('plugin_opts'))
    if str(plugin or '').strip().lower() not in disabled and str(options or '').strip() not in ('','{}','[]'):
        raise RuntimeError(
            f'Shadowsocks 配置启用了插件 {plugin!r}；本管理脚本尚不支持将 Xboard Shadowsocks plugin '
            '转换为 AriNode 入站配置，拒绝生成无法运行的节点。'
        )
    # Xboard 只有在 plugin 与 plugin_opts 同时非空时才会把插件写入订阅；
    # plugin 为空时残留的 plugin_opts 不会启用插件，不应误报为不兼容。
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
    for name in ('tls','version'):
        if data.get(name) is not None and type(data[name]) is not int:
            raise RuntimeError(f'面板 {name} 须为 JSON 整数，AriNode 无法按当前格式解析。')
    for key in ('protocol_settings','protocolSettings'):
        nested=data.get(key)
        if isinstance(nested,dict):
            for field in ('tls','version','tls_settings','tlsSettings','network','cert_config','plugin','plugin_opts'):
                if field in nested and nested[field] is not None and data.get(field)!=nested[field]:
                    raise RuntimeError(f'请将 {key}.{field} 按后端要求返回到顶层，并保持值一致。')
    if data.get('certConfig') and not data.get('cert_config'):
        raise RuntimeError('请使用顶层 cert_config，AriNode 不读取 certConfig。')
    if data.get('tlsSettings') is not None and data.get('tls_settings') is not None and data['tlsSettings']!=data['tls_settings']:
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

    tls_value = data.get('tls')
    if protocol in ('vmess','vless') and tls_value is None and (data.get('tls_settings') or data.get('tlsSettings') or data.get('cert_config')):
        raise RuntimeError('面板返回了 TLS 或证书参数但缺少 tls 开关，请明确返回 0、1 或 2。')
    for field in ('tls_settings','tlsSettings'):
        t=data.get(field)
        if t is None: continue
        if not isinstance(t,dict): raise RuntimeError(f'{field} 必须为对象。')
        if t.get('allow_insecure') is not None and type(t['allow_insecure']) is not bool:
            raise RuntimeError(f'{field}.allow_insecure 必须为 JSON 布尔值。')
    tls_settings = data.get('tlsSettings') or data.get('tls_settings') or {}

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
        if protocol == 'trojan' and security == 0:
            raise RuntimeError(
                f'节点 {node_field(node, "NodeID", "?")}：Xboard 官方 Trojan 订阅按标准 TLS 生成客户端配置，'
                '但 AriNode 后端会按 tls=0 关闭服务端 TLS；前后端不一致，拒绝继续。'
            )

    def first_value(*pairs):
        for obj, keys in pairs:
            if isinstance(obj, dict):
                for key in keys:
                    value = obj.get(key)
                    if value not in (None, ''):
                        return str(value).strip()
        return ''

    server_name = first_value((tls_settings, ('server_name',)), (data, ('server_name',)))
    # When SNI is not explicitly configured, clients normally verify against
    # the node address. Xboard does not include host for every protocol, so
    # use it only when the API actually supplies it.
    verify_name = server_name or first_value((data, ('host', 'address')))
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
            short_id = str(tls_settings.get('short_id') or '').strip()
            reality_sni = str(tls_settings.get('server_name') or '').strip()
            server_port = tls_settings.get('server_port')
            if not isinstance(private_key,str) or not private_key.strip():
                raise RuntimeError('REALITY 需要 tls_settings.private_key。')
            try: port = int(str(server_port).strip())
            except (TypeError, ValueError): port = 0
            # Xray Reality permits an empty shortId; a non-empty value must be
            # hexadecimal and no longer than 16 characters.
            short_id_valid = len(short_id) <= 16 and len(short_id) % 2 == 0 and re.fullmatch(r'[0-9a-fA-F]*', short_id) is not None
            if not private_key or not short_id_valid or not reality_sni or not 1 <= port <= 65535:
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
            try:
                if float(up) <= 0 or float(down) <= 0: raise ValueError
            except (TypeError, ValueError):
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
    if san:
        return any(_dns_name_matches(value, name) for value in dns_sans)
    # Match the legacy CN fallback only when the certificate has no SAN extension.
    common_names = []
    for rdn in decoded.get('subject', ()) or ():
        for key, value in rdn:
            if key == 'commonName':
                common_names.append(value)
    return any(_dns_name_matches(value, name) for value in common_names)


def decode_certificate_public(cert_path):
    """Use the OpenSSL CLI rather than CPython's private ssl._ssl decoder."""
    openssl = shutil.which('openssl')
    if not openssl:
        raise RuntimeError('证书验证需要 openssl 命令；请先安装 openssl 后重试。')
    base = [openssl, 'x509', '-in', str(cert_path), '-noout']
    try:
        dates_subject = subprocess.run(
            base + ['-startdate', '-enddate', '-subject', '-nameopt', 'RFC2253'],
            capture_output=True, text=True, timeout=15, check=True
        ).stdout
        san_result = subprocess.run(
            base + ['-ext', 'subjectAltName'],
            capture_output=True, text=True, timeout=15, check=False
        )
        san_output = (san_result.stdout or '') + '\n' + (san_result.stderr or '')
        if san_result.returncode != 0:
            if not re.search(r'no extensions|unable to find.{0,30}extension|x509v3_ext_get_nid|invalid nid', san_output, re.I):
                detail = san_output.strip()
                raise ValueError('openssl 无法读取证书 SAN' + (f'：{detail}' if detail else ''))
        if re.search(r'no extensions in certificate', san_output, re.I):
            san_output = ''
    except subprocess.CalledProcessError as exc:
        detail = (exc.stderr or exc.stdout or '').strip()
        raise ValueError('openssl 无法解析证书' + (f'：{detail}' if detail else ''))
    except subprocess.TimeoutExpired:
        raise ValueError('openssl 证书解析超时')
    fields = {}
    for line in dates_subject.splitlines():
        if line.startswith('notBefore='):
            fields['notBefore'] = line.split('=', 1)[1].strip()
        elif line.startswith('notAfter='):
            fields['notAfter'] = line.split('=', 1)[1].strip()
        elif line.startswith('subject='):
            fields['subject'] = line.split('=', 1)[1].strip()
    if not fields.get('notBefore') or not fields.get('notAfter'):
        raise ValueError('openssl 输出缺少证书有效期字段')
    san = []
    san_lines = []
    in_san = False
    for line in san_output.splitlines():
        stripped = line.strip()
        if 'Subject Alternative Name:' in stripped:
            in_san = True
            tail = stripped.split('Subject Alternative Name:', 1)[1].strip()
            if tail:
                san_lines.append(tail)
            continue
        if in_san:
            if stripped:
                san_lines.append(stripped)
            else:
                continue
    san_text = ' '.join(san_lines)
    for kind, value in re.findall(r'(DNS|IP Address):\s*([^,\s]+)', san_text):
        san.append(('DNS' if kind == 'DNS' else 'IP Address', value.strip()))
    common_names = []
    subject = fields.get('subject', '')
    match = re.search(r'(?:^|,)CN=((?:\\.|[^,])*)', subject)
    if match:
        cn = match.group(1).replace(r'\,', ',').replace(r'\=', '=').strip()
        common_names.append((('commonName', cn),))
    return {
        'notBefore': fields['notBefore'],
        'notAfter': fields['notAfter'],
        'subjectAltName': tuple(san),
        'subject': tuple(common_names),
    }


def validate_pair(cert_path, key_path, server_name=''):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(str(cert_path), str(key_path))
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
        cert.get('domain') or cert.get('cert_domain') or
        cert.get('CertDomain') or verify_name or server_name or ''
    ).strip()
    cert_file = str(cert.get('cert_file') or cert.get('CertFile') or '').strip()
    key_file = str(cert.get('key_file') or cert.get('KeyFile') or '').strip()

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
    if bool(cert_file) != bool(key_file):
        raise RuntimeError(
            f'节点 {node_id} 的面板证书只填写了 cert_file 或 key_file 其中一个；'
            '两者必须同时填写，或同时留空交由 AriNode 自动生成路径。'
        )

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
        cert_pem = cert.get('cert_content') or cert.get('CertContent')
        key_pem = cert.get('key_content') or cert.get('KeyContent')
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
        if bool(cert_file) != bool(key_file):
            raise RuntimeError(f'节点 {node_id} 的面板 self 模式只提供了 cert_file/key_file 其中一个，拒绝让后端覆盖单边文件。')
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
        if bool(cert_file) != bool(key_file):
            raise RuntimeError(f'节点 {node_id} 的面板 {mode} 模式只提供了 cert_file/key_file 其中一个，拒绝覆盖单边文件。')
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
            raw_port = cert.get('http_port', cert.get('HTTPPort', 0))
            try:
                port = int(raw_port or 0)
            except (TypeError, ValueError):
                raise RuntimeError(f'节点 {node_id} 的 HTTP-01 http_port 无效：{raw_port!r}')
            if not 0 <= port <= 65535:
                raise RuntimeError(f'节点 {node_id} 的 HTTP-01 http_port 超出 0–65535。')
            if port == 0:
                print('  HTTP-01 未指定端口，AriNode 将使用默认 TCP 80。')
        else:
            provider = (
                cert.get('dns_provider') or cert.get('Provider') or
                cert.get('provider') or ''
            )
            dns_env = cert.get('dns_env') or cert.get('DNSEnv') or {}
            if not provider or not isinstance(dns_env, dict) or not dns_env:
                raise RuntimeError(
                    f'节点 {node_id} 的面板 DNS-01 配置缺少 dns_provider 或 dns_env。'
                )
            if any(not str(k).strip() or not str(v).strip() for k, v in dns_env.items()):
                raise RuntimeError(f'节点 {node_id} 的 DNS-01 环境变量包含空 KEY/VALUE。')

    print(
        f'  面板证书配置已通过 AriNode 兼容性检查：{mode}'
        + (f'，域名：{domain}' if domain else '')
        + ('（证书路径由 AriNode 自动生成）' if mode in ('http', 'dns', 'self') and not cert_file else '')
    )
    return True

def configure_one(node, data, info, cfg):
    node_id = int(node_field(node, 'NodeID', '?') or 0)
    protocol, label, need, server_name, verify_name, allow_insecure, panel_cert, panel_mode, transport, effective_core = info
    options = node_options(node)
    print(f'\n节点 {node_id}：{label}；传输：{transport or "面板默认"}；TLS 证书：{"需要" if need else "不需要普通证书"}')
    core_changed = False
    if effective_core != _resolve_node_core(node, cfg):
        print('  提示：该节点的 XHTTP/splithttp 将按 AriNode Selector 规则使用 Xray。')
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
        answer = ask(f'  节点 {node_id} 是 VMess，现有 CertConfig=self 与 Xboard 官方订阅的严格校验不兼容；是否改为受信任证书配置？[Y/n]: ', 'y')
        if answer.lower() not in ('y', 'yes'):
            raise RuntimeError(f'节点 {node_id} 保留 CertConfig=self 会导致 VMess 客户端证书校验失败；已停止。')
        print('  已选择替换不兼容的 VMess self 证书配置。')
        force_reconfigure = True
    if not force_reconfigure and existing_mode in ('file', 'http', 'dns', 'self'):
        prompt = (f'  检测到已有本地证书模式 {existing_mode}，首次初始化也可以重新配置；是否重新配置？[y/N]: '
                  if run_mode == 'initial' else f'  已有本地证书模式 {existing_mode}，是否重新配置？[y/N]: ')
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
        if ask('  当前本地 CertConfig=auto，面板允许自签；是否改为显式证书？[y/N]: ', 'n').lower() not in ('y', 'yes'):
            print('  保留 AriNode auto 自签模式。')
            return core_changed

    default_domain = verify_name or server_name
    if server_name:
        print('  面板 SNI：' + server_name)
    elif default_domain:
        print('  面板未设置 SNI；按节点地址校验名称：' + default_domain)
    if not allow_insecure:
        print('  面板未允许跳过证书校验；必须配置受信任证书，否则节点可能无法启动。')
        choices = '1-4'
    else:
        print('  面板允许跳过证书校验；也可选择 0 保留 AriNode auto 自签模式。')
        choices = '0-4'
    print('  证书方式：')
    print('    1. HTTP-01 自动申请（域名需解析到本机；公网 TCP 80 必须可访问且未被其他服务占用）')
    print('    2. DNS-01 自动申请（无需开放 80 端口；需要 DNS Provider API 凭据）')
    print('    3. 自签名证书（客户端必须允许/信任自签）')
    print('    4. 使用已有证书和私钥文件')
    if allow_insecure:
        print('    0. 保留 auto（由 AriNode 按面板 allow_insecure 自动自签）')
    choice = ask('  请选择 [1]：', '1')
    if choice == '0':
        if not allow_insecure:
            raise RuntimeError(f'节点 {node_id} 不允许跳过证书校验，不能使用 auto 自签模式')
        options.pop('CertConfig', None)
        print('  保留 auto 模式。')
        return True
    if choice not in ('1', '2', '3', '4'):
        raise RuntimeError(f'节点 {node_id} 的证书方式选择无效（允许：{choices}）')

    domain = ask(f'  请输入节点 {node_id} 的证书域名' + (f'（回车使用面板 SNI：{default_domain}）：' if default_domain else '：'), default_domain)
    if not valid_domain(domain, allow_wildcard=(choice in ('2', '3', '4')), allow_ip=(choice in ('3', '4'))):
        raise RuntimeError(f'节点 {node_id} 的证书域名无效：HTTP-01 不支持 IP/通配符；DNS-01 不支持 IP；自签和已有证书可使用 IP。')
    expected_name = verify_name or server_name
    if expected_name and not domain_covers(domain, expected_name):
        raise RuntimeError(f'节点 {node_id} 的证书域名 {domain!r} 不覆盖客户端校验名称 {expected_name!r}；请修改域名后重试。')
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
    target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(target.parent, 0o700)
    target.mkdir(mode=0o700)
    os.chmod(target, 0o700)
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
        try:
            socket.getaddrinfo(domain, None)
        except OSError:
            print('  警告：当前无法解析该域名；请确认 DNS A/AAAA 记录指向本 VPS。')
        if shutil.which('ss'):
            result = subprocess.run(['ss', '-ltn'], capture_output=True, text=True)
            if re.search(r'[:.]' + re.escape(port) + r'\s', result.stdout):
                print(f'  警告：本机似乎已有进程监听 TCP {port}；HTTP-01 申请时可能发生端口冲突。')
    elif choice == '2':
        email = ask('  证书通知邮箱（可留空）：', '')
        print('  DNS 服务商：1. Cloudflare  2. AliDNS  3. 其他服务商（手动输入环境变量）')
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
        if not source_cert.is_file() or not source_key.is_file():
            raise RuntimeError('证书或私钥文件不存在')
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

    options['CertConfig'] = cert_cfg
    print(f'  已为节点 {node_id} 写入本地 CertConfig：{cert_cfg.get("CertMode")} / {domain}')
    return True


def save_config(data):
    # 按用户要求：证书管理不自动创建备份；备份仅由手动备份菜单执行。
    fd, temp_name = tempfile.mkstemp(prefix='.arinode-config-', dir=str(config_path.parent))
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as f:
            json.dump(data, f, ensure_ascii=False, indent=2)
            f.write('\n')
            f.flush()
            os.fsync(f.fileno())
        os.chmod(temp_name, 0o600)
        os.replace(temp_name, config_path)
        os.chmod(config_path, 0o600)
    finally:
        if os.path.exists(temp_name):
            os.unlink(temp_name)


def main():
    binary_path = pathlib.Path(sys.argv[4])
    expected_backend_version = sys.argv[5]
    if not binary_path.is_file() or not os.access(binary_path, os.X_OK):
        raise RuntimeError(f'找不到可执行的 AriNode 主程序：{binary_path}')
    version_result = subprocess.run([str(binary_path), 'version'], capture_output=True, text=True)
    version_match = re.match(r'AriNode\s+(\S+)', (version_result.stdout or '').strip())
    if version_result.returncode != 0 or not version_match or version_match.group(1) != expected_backend_version:
        raise RuntimeError(f'无法确认 AriNode 二进制版本，或其版本在 TLS 配置启动前发生变化；预期 {expected_backend_version}，实际 {(version_result.stdout or version_result.stderr).strip()!r}')
    if not config_path.is_file():
        raise RuntimeError(f'找不到配置文件：{config_path}')
    cfg = json.loads(config_path.read_text(encoding='utf-8'))
    nodes = cfg.get('Nodes') or []
    if not isinstance(nodes, list) or not nodes:
        raise RuntimeError('配置文件中没有 Nodes 节点列表')

    changed = False
    checked = 0
    for node in nodes:
        node_id = int(node_field(node, 'NodeID') or 0)
        node_type = str(node_field(node, 'NodeType') or '').strip().lower()
        if not node_id or not node_type:
            raise RuntimeError('节点配置缺少 NodeID 或 NodeType')
        base, token = panel_binding(cfg, node)
        if not base or not token:
            raise RuntimeError(f'节点 {node_id} 缺少面板地址或 Token，无法安全识别 TLS')
        print(f'正在查询节点 {node_id} 的 UniProxy 协议/TLS 配置（不显示 Token）……')
        api_node_type = {'hysteria2': 'hysteria', 'hy2': 'hysteria', 'ss': 'shadowsocks', 'v2ray': 'vmess'}.get(node_type, node_type)
        data = fetch_node_config(base, token, node_id, api_node_type)
        info = tls_info(node, data, cfg)
        checked += 1
        changed = configure_one(node, data, info, cfg) or changed

    if changed:
        save_config(cfg)
        print('\nTLS/证书配置已保存。ACME HTTP-01/DNS-01 证书将在 AriNode 启动时申请并由 AriNode 管理续期。')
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
    python3 - "$CONFIG" <<'PY_ARINODE_CONFIG_STATE'
import json, pathlib, sys
p=pathlib.Path(sys.argv[1])
if not p.is_file() or p.stat().st_size == 0:
    raise SystemExit(1)
try:
    data=json.loads(p.read_text(encoding="utf-8"))
except Exception:
    raise SystemExit(2)
if not isinstance(data,dict) or not data:
    raise SystemExit(1)
nodes=data.get("Nodes")
if nodes is None:
    raise SystemExit(2)
if not isinstance(nodes,list):
    raise SystemExit(2)
if not nodes:
    raise SystemExit(1)
for node in nodes:
    if not isinstance(node,dict):
        raise SystemExit(2)
    opts=node.get("Options",node)
    if not isinstance(opts,dict):
        raise SystemExit(2)
    if not opts.get("NodeID") or not opts.get("NodeType"):
        raise SystemExit(2)
cores=data.get("Cores",[])
if cores is not None and not isinstance(cores,list):
    raise SystemExit(2)
raise SystemExit(0)
PY_ARINODE_CONFIG_STATE
}

# -------------------- 安装 / 初始化 --------------------
# 本管理脚本直接下载并校验 AriNode Release 二进制，不调用官方 install.sh，
# 也不调用 anctl bash 官方交互向导。配置由本脚本收集参数，再调用 anctl init 生成。
_install_arinode_impl() {
    require_command curl || return 1
    require_command tar || return 1
    require_command sha256sum || return 1
    require_command awk || return 1
    require_command install || return 1
    require_command python3 || return 1
    check_platform || return 1

    local arch asset staging expected actual version_line release_version latest_release_tag release_api_json sha256_download_url archive_download_url item_protocol
    local panel_url panel_token node_count node_id node_protocol node_result node_display config_mode="new"
    local config_stage
    local dns_choice="" dns_ip="1.1.1.1"
    local core_choice="1" core_type=""
    local had_arinode=0 had_anctl=0
    local -a node_items=() init_args=() release_info=()

    case "$(uname -m)" in
        x86_64|amd64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        *) red "暂不支持当前架构：$(uname -m)"; return 1 ;;
    esac
    asset="arinode-linux-${arch}.tar.gz"

    echo
    blue "========== AriNode 自主安装 / 初始化 =========="
    echo "本脚本直接下载官方 Release 二进制并校验 SHA256。"
    echo "不会运行官方 install.sh，也不会进入 anctl bash 官方交互菜单。"
    echo

    mkdir -p "$CONFIG_DIR" "$BACKUP_DIR"
    chmod 700 "$CONFIG_DIR" "$BACKUP_DIR"

    if [[ -L "$CONFIG" ]]; then
        red "检测到 config.json 是符号链接，为避免覆盖外部文件，已停止安装。"
        return 1
    fi
    local config_state_rc=0
    arinode_config_state || config_state_rc=$?
    case "$config_state_rc" in
        0)
            echo
            yellow "检测到有效的 AriNode 节点配置。"
            echo "1. 保留现有配置，仅安装 / 更新 AriNode 程序"
            echo "2. 重新生成节点配置"
            read -e -r -p "请选择 [1]： " config_choice || return 1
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
            red "检测到 config.json 非空但格式或结构异常。为避免覆盖现有数据，已停止初始化。"
            red "请先检查配置文件，或确认后手动移走该文件再重新初始化。"
            return 1
            ;;
    esac

    staging="$(mktemp -d /var/tmp/arinode-release.XXXXXX)" || return 1
    # This implementation runs in a dedicated subshell; EXIT cleanup cannot
    # overwrite or eval a caller's RETURN trap.
    local cleanup_command
    printf -v cleanup_command 'rm -rf -- %q' "$staging"
    trap "$cleanup_command" EXIT

    blue "正在查询 AriNode GitHub 最新正式 Release……"
    release_api_json="${staging}/latest-release.json"
    curl --fail --silent --show-error --location --retry 3 --connect-timeout 15 --max-time 45 \
        --proto '=https' --proto-redir '=https' \
        -H 'Accept: application/vnd.github+json' \
        -H 'X-GitHub-Api-Version: 2022-11-28' \
        -H 'User-Agent: AriNode-Manager/2.3' \
        "$RELEASE_API_URL" -o "$release_api_json" || {
        red "无法获取 GitHub 最新正式 Release 信息；未安装任何文件。"; return 1;
    }
    if ! python3 - "$release_api_json" "$REPO" "$asset" <<'PY_LATEST_RELEASE' > "${staging}/release-info"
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
    mapfile -t release_info < "${staging}/release-info"
    [[ ${#release_info[@]} -eq 3 && -n "${release_info[0]}" && -n "${release_info[1]}" && -n "${release_info[2]}" ]] || {
        red "GitHub 最新 Release 信息字段不完整。"; return 1;
    }
    latest_release_tag="${release_info[0]}"
    sha256_download_url="${release_info[1]}"
    archive_download_url="${release_info[2]}"
    green "已获取最新正式版 Release：${latest_release_tag}"

    blue "正在下载 AriNode ${arch} 正式版及 SHA256 校验文件……"
    curl --fail --silent --show-error --location --retry 3 --connect-timeout 15 \
        --proto '=https' --proto-redir '=https' \
        "$sha256_download_url" -o "${staging}/SHA256SUMS" || {
        red "SHA256SUMS 下载失败。"; return 1;
    }
    curl --fail --silent --show-error --location --retry 3 --connect-timeout 15 \
        --proto '=https' --proto-redir '=https' \
        "$archive_download_url" -o "${staging}/${asset}" || {
        red "AriNode Release 下载失败。"; return 1;
    }

    expected="$(awk -v name="$asset" '{ file=$2; sub(/^\*/, "", file); if (file == name) { print $1; exit } }' "${staging}/SHA256SUMS")"
    [[ "$expected" =~ ^[[:xdigit:]]{64}$ ]] || {
        red "Release 中没有有效的 ${asset} SHA256。"; return 1;
    }
    actual="$(sha256sum "${staging}/${asset}")"
    [[ "${actual%% *}" == "$expected" ]] || {
        red "AriNode Release SHA256 校验失败，未安装任何文件。"; return 1;
    }
    green "SHA256 校验通过。"

    python3 - "${staging}/${asset}" "$staging" <<'PY_ARCHIVE_EXTRACT' || return 1
import pathlib, sys, tarfile, os
archive=pathlib.Path(sys.argv[1]); dest=pathlib.Path(sys.argv[2])
required={'arinode','anctl'}; found={}
try:
    with tarfile.open(archive,'r:gz') as tf:
        for member in tf.getmembers():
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
        chmod 755 "${staging}/${binary}"
    done
    version_line="$("${staging}/arinode" version 2>/dev/null)" || { red "无法读取新版本 arinode 版本号。"; return 1; }
    [[ "$version_line" =~ ^AriNode[[:space:]]([^[:space:]]+)([[:space:]]|$) ]] || {
        red "Release 版本号格式异常：${version_line}"; return 1;
    }
    release_version="${BASH_REMATCH[1]}"
    [[ "$("${staging}/anctl" version 2>/dev/null)" == "$version_line" ]] || {
        red "arinode 与 anctl 版本不一致，已停止安装。"; return 1;
    }
    green "已验证 GitHub 最新正式版资产：Release ${latest_release_tag}；后端版本 ${release_version}（linux/${arch}）"

    # 如需重新生成配置，全部先写入临时文件；验证成功后才替换正式配置。
    if [[ "$config_mode" == "new" ]]; then
        # 按用户要求：安装/重新生成配置不自动创建持久备份。

        echo
        blue "========== 选择运行内核 =========="
        echo "1. Sing-box"
        echo "2. Xray"
        read -e -r -p "请选择运行内核 [1]： " core_choice
        core_choice="${core_choice:-1}"
        case "$core_choice" in
            1) core_type="sing"; green "已选择 Sing-box 内核。" ;;
            2) core_type="xray"; yellow "已选择 Xray 内核；稍后会检查所有节点协议兼容性。" ;;
            *) red "无效内核选择，请输入 1 或 2。"; return 1 ;;
        esac

        echo
        blue "========== 自定义 DNS 解锁 IP =========="
        echo "新安装默认启用自定义 DNS。"
        echo "直接回车将启用自定义 DNS，并采用默认地址 1.1.1.1。"
        read -e -r -p "是否启用自定义 DNS？[Y/n]： " dns_choice || return 1
        dns_choice="${dns_choice:-y}"
        case "$dns_choice" in
            y|Y|yes|YES|Yes)
                dns_choice="y"
                read -e -r -p "请输入 DNS 解锁 IP [1.1.1.1]： " dns_ip || return 1
                dns_ip="${dns_ip:-1.1.1.1}"
                python3 - "$dns_ip" <<'PY_DNS_IP_CHECK' || return 1
import ipaddress,sys
try: ipaddress.ip_address(sys.argv[1])
except ValueError: raise SystemExit('DNS IP 无效，请输入 IPv4 或 IPv6 地址。')
PY_DNS_IP_CHECK
                ;;
            n|N|no|NO|No)
                dns_choice="n"
                yellow "已选择系统 DNS；以后可通过主菜单第 9 项启用自定义 DNS。"
                ;;
            *) red "输入无效，请输入 y 或 n；直接回车默认启用自定义 DNS。"; return 1 ;;
        esac

        echo
        blue "========== Xboard 面板及节点配置 =========="
        read -e -r -p "面板地址：" panel_url
        [[ -n "$panel_url" ]] || { red "面板地址不能为空。"; return 1; }
        [[ "$panel_url" =~ ^https?://[^[:space:]]+$ ]] || {
            red "面板地址格式无效，必须以 http:// 或 https:// 开头。"; return 1;
        }
        panel_url="${panel_url%/}"
        read -e -r -p "请输入面板 Token：" panel_token
        echo
        [[ -n "$panel_token" ]] || { red "面板 Token 不能为空，已取消配置生成。"; return 1; }
        read -e -r -p "请输入节点数量 [1]: " node_count
        node_count="${node_count:-1}"
        [[ "$node_count" =~ ^[1-9][0-9]*$ ]] && ((node_count <= 30)) || {
            red "节点数量必须是 1–30 之间的整数。"; return 1;
        }

        local -A seen_node_ids=()
        for ((node_index=1; node_index<=node_count; node_index++)); do
            read -e -r -p "请输入第 ${node_index} 个节点 ID：" node_id
            [[ "$node_id" =~ ^[1-9][0-9]*$ ]] || { red "节点 ID 必须是正整数。"; return 1; }
            [[ -z "${seen_node_ids[$node_id]+x}" ]] || { red "节点 ID ${node_id} 重复，请重新执行配置。"; return 1; }
            seen_node_ids[$node_id]=1

            blue "正在从 Xboard 查询节点 ${node_id} 配置……"
            node_result="$(ARINODE_PANEL_TOKEN="$panel_token" python3 - "$panel_url" "$node_id" <<'PY_NODE_QUERY'
import json,os,sys,urllib.parse,urllib.request,urllib.error
base,node_id=sys.argv[1:]
token=os.environ.get('ARINODE_PANEL_TOKEN','')
# AriNode legacy UniProxy inbound bindings; Xboard-only socks/http/naive are intentionally excluded.
allowed={'vmess','vless','trojan','shadowsocks','hysteria','tuic','anytls','mieru'}
alias={'hysteria2':'hysteria','hy2':'hysteria','ss':'shadowsocks','v2ray':'vmess'}
headers={'Accept':'application/json','User-Agent':'AriNode-Manager/2.3'}

def get_json(path, params):
    url=base.rstrip('/')+path+'?'+urllib.parse.urlencode(params)
    req=urllib.request.Request(url,headers=headers)
    try:
        with urllib.request.urlopen(req,timeout=20) as r:
            raw=r.read(4*1024*1024+1)
        if len(raw)>4*1024*1024:
            raise RuntimeError('面板响应超过 4 MiB')
        obj=json.loads(raw.decode('utf-8'))
        if not isinstance(obj,dict):
            raise RuntimeError('响应不是 JSON 对象')
        if str(obj.get('status','')).lower()=='fail':
            raise RuntimeError(str(obj.get('message','面板拒绝查询')))
        data=obj.get('data') if isinstance(obj.get('data'),dict) else obj
        if isinstance(data,str):
            data=json.loads(data)
        if not isinstance(data,dict):
            raise RuntimeError('data 字段不是 JSON 对象')
        return data
    except urllib.error.HTTPError as e:
        raise RuntimeError(f'HTTP {e.code}')
    except urllib.error.URLError as e:
        raise RuntimeError(f'连接失败：{e.reason}')

# 本脚本只使用普通节点模式：Xboard 全局 server token + UniProxy v1。
# /api/v2/server/config 属于机器模式，不在本脚本的普通节点初始化流程中使用。
# 先覆盖 Xboard 当前所有有效节点类型，再明确区分 AriNode 是否支持该入站协议。
xboard_candidates=('vmess','vless','trojan','shadowsocks','hysteria','tuic','anytls','socks','naive','http','mieru')
arinode_supported={'vmess','vless','trojan','shadowsocks','hysteria','tuic','anytls','mieru'}
errors=[]
for candidate in xboard_candidates:
    try:
        data=get_json('/api/v1/server/UniProxy/config',{
            'node_id':node_id,'node_type':candidate,'token':token
        })
        returned=data.get('protocol') or data.get('node_type') or data.get('type')
        if isinstance(returned,dict):
            returned=returned.get('protocol') or returned.get('type')
        returned=alias.get(str(returned or '').strip().lower(),str(returned or '').strip().lower())
        if returned==candidate:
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
                display='Trojan REALITY' if str(tls)=='2' else 'Trojan + TLS'
            elif returned=='tuic': display='TUIC v5'
            elif returned=='anytls': display='AnyTLS'
            elif returned=='shadowsocks': display='Shadowsocks'
            elif returned=='mieru': display='Mieru'
            else: display=returned.upper()
            print(returned+'|'+display)
            raise SystemExit(0)
    except SystemExit:
        raise
    except Exception as e:
        errors.append(candidate+': '+str(e))
summary='；'.join(errors[:3])
raise SystemExit('无法自动识别节点协议。仅使用普通节点 UniProxy v1 接口查询；没有根据节点 ID 猜测协议。请检查 server token、节点 ID 和 Xboard API。'+((' 接口错误摘要：'+summary) if summary else ''))
PY_NODE_QUERY
            )" || { red "节点 ${node_id} 查询失败，已停止生成配置。"; return 1; }
            node_protocol="${node_result%%|*}"
            node_display="${node_result#*|}"
            [[ -n "$node_protocol" && -n "$node_display" ]] || { red "节点 ${node_id} 协议查询结果格式异常。"; return 1; }
            node_items+=("${node_protocol}:${node_id}")
            init_args+=(--node "${node_protocol}:${node_id}")
            green "节点 ${node_id}：${node_display}（NodeType：${node_protocol}）"

            # 当前节点立即生成临时单节点配置，并完成该节点的 TLS / 证书设置；
            # 完成后才会进入下一轮，提示输入下一个节点 ID。
            local node_config_stage="${staging}/node-${node_id}.json"
            local -a node_init_args=(--node "${node_protocol}:${node_id}")
            blue "正在生成节点 ${node_id} 的临时配置，以便立即处理该节点证书……"
            if ! ARINODE_PANEL_TOKEN="$panel_token" "${staging}/anctl" init \
                --panel "$panel_url" "${node_init_args[@]}" --output "$node_config_stage"; then
                red "节点 ${node_id} 的临时配置生成失败，已停止；正式配置和服务未修改。"
                return 1
            fi
            [[ -s "$node_config_stage" ]] || { red "节点 ${node_id} 没有生成临时配置。"; return 1; }
            python3 -m json.tool "$node_config_stage" >/dev/null || {
                red "节点 ${node_id} 的临时配置 JSON 校验失败。"; return 1;
            }

            # 临时单节点配置也必须使用用户选择的实际内核，供 TLS 决策引擎判断兼容性。
            python3 - "$node_config_stage" "$core_type" <<'PY_NODE_CORE' || return 1
import json, pathlib, sys, tempfile, os
p=pathlib.Path(sys.argv[1]); core=sys.argv[2]
cfg=json.loads(p.read_text(encoding='utf-8'))
nodes=cfg.get('Nodes')
if not isinstance(nodes,list) or len(nodes)!=1 or not isinstance(nodes[0],dict):
    raise SystemExit('节点临时配置必须且只能包含一个 Nodes 节点。')
def node_options(n):
    if 'Options' in n:
        if not isinstance(n['Options'],dict): raise SystemExit('节点 Options 必须是对象。')
        return n['Options']
    return n
cores=cfg.get('Cores')
if not isinstance(cores,list): cores=[]; cfg['Cores']=cores
unnamed=[c for c in cores if isinstance(c,dict) and not str(c.get('Name') or '').strip()]
if len(unnamed)>1: raise SystemExit('临时配置存在多个未命名 Core，无法确定默认内核。')
if unnamed:
    unnamed[0]['Type']=core
else:
    cores.append({'Type':core})
opts=node_options(nodes[0])
core_name=str(opts.get('CoreName') or '').strip()
if core_name:
    matches=[c for c in cores if isinstance(c,dict) and str(c.get('Name') or '').strip()==core_name]
    if len(matches)!=1: raise SystemExit(f'节点引用的 CoreName={core_name!r} 无法唯一匹配 Cores。')
    if str(matches[0].get('Type') or '').strip().lower()!=core:
        raise SystemExit(f'节点 CoreName={core_name!r} 的类型与选择的 {core} 内核不一致。')
opts['Core']=core
fd,tmp=tempfile.mkstemp(prefix='.node-core-',dir=str(p.parent))
try:
    with os.fdopen(fd,'w',encoding='utf-8') as f:
        json.dump(cfg,f,ensure_ascii=False,indent=2); f.write('\n'); f.flush(); os.fsync(f.fileno())
    os.chmod(tmp,0o600); os.replace(tmp,p)
finally:
    if os.path.exists(tmp): os.unlink(tmp)
PY_NODE_CORE
            echo
            blue "========== 立即处理节点 ${node_id} 的 TLS / 证书 =========="
            if ! ARINODE_PANEL_TOKEN="$panel_token" configure_tls_certificates "$node_config_stage" "$panel_url" initial "${staging}/arinode"; then
                red "节点 ${node_id} 的 TLS / 证书配置未完成；已停止，不会进入下一个节点。"
                return 1
            fi
        done

        if [[ "$core_type" == "xray" ]]; then
            for item in "${node_items[@]}"; do
                item_protocol="${item%%:*}"
                case "$item_protocol" in
                    vmess|vless|trojan|shadowsocks) ;;
                    *)
                        red "Xray 不支持 AriNode 的 ${item_protocol} 节点绑定；请重新安装并选择 Sing-box。"
                        return 1
                        ;;
                esac
            done
        fi

        config_stage="${staging}/config.json"
        blue "正在由 AriNode CLI 生成 config.json（不是运行官方安装脚本）……"
        if ! ARINODE_PANEL_TOKEN="$panel_token" "${staging}/anctl" init \
            --panel "$panel_url" "${init_args[@]}" --output "$config_stage"; then
            red "anctl init 配置生成失败。旧配置未修改，服务未重启。"
            return 1
        fi
        [[ -s "$config_stage" ]] || { red "没有生成 config.json。"; return 1; }
        python3 -m json.tool "$config_stage" >/dev/null || {
            red "生成的 config.json JSON 校验失败。"; return 1;
        }
        # anctl init 默认生成 sing；按用户选择明确写入 Cores.Type 和每个 Nodes[].Core。
        python3 - "$config_stage" "$core_type" <<'PY_CORE_SELECT' || return 1
import json, pathlib, sys, tempfile, os
p=pathlib.Path(sys.argv[1]); core=sys.argv[2]
cfg=json.loads(p.read_text(encoding='utf-8'))
nodes=cfg.get('Nodes')
if not isinstance(nodes,list) or not nodes:
    raise SystemExit('生成配置缺少 Nodes 列表。')
def node_options(n):
    if 'Options' in n:
        if not isinstance(n['Options'],dict): raise SystemExit('节点 Options 必须是对象。')
        return n['Options']
    return n
cores=cfg.get('Cores')
if not isinstance(cores,list): cores=[]; cfg['Cores']=cores
unnamed=[c for c in cores if isinstance(c,dict) and not str(c.get('Name') or '').strip()]
if len(unnamed)>1: raise SystemExit('配置存在多个未命名 Core，无法确定默认内核。')
if unnamed:
    unnamed[0]['Type']=core
else:
    cores.append({'Type':core})
for n in nodes:
    if not isinstance(n,dict): raise SystemExit('Nodes 中存在无效节点对象。')
    opts=node_options(n)
    core_name=str(opts.get('CoreName') or '').strip()
    if core_name:
        matches=[c for c in cores if isinstance(c,dict) and str(c.get('Name') or '').strip()==core_name]
        if len(matches)!=1: raise SystemExit(f'节点 CoreName={core_name!r} 无法唯一匹配 Cores。')
        if str(matches[0].get('Type') or '').strip().lower()!=core:
            raise SystemExit(f'节点 CoreName={core_name!r} 的类型与选择的 {core} 内核不一致。')
    opts['Core']=core
fd,tmp=tempfile.mkstemp(prefix='.config-core-',dir=str(p.parent))
try:
    with os.fdopen(fd,'w',encoding='utf-8') as f:
        json.dump(cfg,f,ensure_ascii=False,indent=2); f.write('\n'); f.flush(); os.fsync(f.fileno())
    os.chmod(tmp,0o600); os.replace(tmp,p)
finally:
    if os.path.exists(tmp): os.unlink(tmp)
print('已写入运行内核：'+core+'；节点数：'+str(len(nodes)))
PY_CORE_SELECT
        # 将逐个节点临时配置中已完成的 CertConfig 合并回最终完整配置。
        # TLS 判断与证书交互已在上面的节点循环内逐个完成，此处不再重复询问。
        python3 - "$config_stage" "${staging}"/node-*.json <<'PY_MERGE_NODE_CERTS' || return 1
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
    return node_api(n).get(k,n.get(k,default))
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
    return '|'.join(identity_parts(n))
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
    if key in per_node: raise SystemExit('临时节点配置重复：'+key)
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
        raise SystemExit('最终节点未找到身份完全匹配的单节点证书配置；已规范化 ApiHost 大小写及末尾斜杠，拒绝仅凭 NodeID 猜测：'+key)
    if key in matched_temp_keys:
        raise SystemExit('多个最终节点匹配到同一个单节点临时配置：'+key)
    matched_temp_keys.add(key)
    target_opts=node_options(node)
    target_opts.update(per_node[key])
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
        json.dump(final_cfg,f,ensure_ascii=False,indent=2); f.write('\n'); f.flush(); os.fsync(f.fileno())
    os.chmod(tmp,0o600); os.replace(tmp,final_path)
finally:
    if os.path.exists(tmp): os.unlink(tmp)
print('已将逐个节点的 CertConfig/Core 合并到正确的节点配置层，并保留实际引用的 Core 配置。')
PY_MERGE_NODE_CERTS
        unset panel_token
        python3 -m json.tool "$config_stage" >/dev/null || {
            red "最终配置 JSON 校验失败。"; return 1;
        }
        chmod 600 "$config_stage"
    fi


    echo
    blue "========== 初始化完成，正在启动节点 =========="
    echo "配置文件：${CONFIG}"
    echo "运行方式：systemd"
    # 初始化完成后自动启动并执行健康检查；不再让用户重复确认。
    start_choice=yes

    # ---------------- 安全安装事务 ----------------
    local unit_file="/etc/systemd/system/${SERVICE}"
    local unit_tmp="${unit_file}.new.$$"
    local arinode_tmp="${ARINODE_BIN}.new.$$"
    local anctl_tmp="${ANCTL_BIN}.new.$$"
    local config_tmp="${CONFIG}.new.$$"
    local had_config=0
    local was_enabled=0
    local was_active=0
    local replaced_arinode=0
    local replaced_anctl=0
    local replaced_config=0
    local enabled_by_transaction=0
    local tx_failed=0
    local rollback_errors=0
    local unit_state available_kb required_kb new_bytes old_bytes
    local service_created=0

    # 拒绝被屏蔽的服务。
    unit_state="$(systemctl is-enabled "$SERVICE" 2>/dev/null || true)"
    if [[ "$unit_state" == "masked" ]] ||
       { [[ -L "$unit_file" ]] &&
         [[ "$(readlink -f "$unit_file" 2>/dev/null || true)" == "/dev/null" ]]; }; then
        red "服务 ${SERVICE} 已被屏蔽，停止安装。"
        return 1
    fi

    systemctl is-enabled --quiet "$SERVICE" 2>/dev/null && was_enabled=1
    systemctl is-active --quiet "$SERVICE" 2>/dev/null && was_active=1
    [[ -f "$CONFIG" ]] && had_config=1

    # 按实际新旧二进制大小检查剩余空间。
    new_bytes=$(( $(stat -c %s "${staging}/arinode") + $(stat -c %s "${staging}/anctl") ))
    old_bytes=0
    [[ -f "$ARINODE_BIN" ]] && old_bytes=$((old_bytes + $(stat -c %s "$ARINODE_BIN")))
    [[ -f "$ANCTL_BIN" ]] && old_bytes=$((old_bytes + $(stat -c %s "$ANCTL_BIN")))
    required_kb=$(( (new_bytes + old_bytes) / 1024 + 32768 ))
    available_kb="$(df -Pk "$BIN_DIR" | awk 'NR==2 {print $4}')"

    if [[ ! "$available_kb" =~ ^[0-9]+$ ]] || (( available_kb < required_kb )); then
        red "磁盘空间不足：可用 ${available_kb:-未知} KB，需要约 ${required_kb} KB。"
        return 1
    fi

    # 备份所有现有文件；备份不完整则禁止替换。
    if [[ -f "$ARINODE_BIN" ]]; then
        if ! cp -p -- "$ARINODE_BIN" "${staging}/previous-arinode" ||
           ! cmp -s -- "$ARINODE_BIN" "${staging}/previous-arinode"; then
            red "旧 arinode 备份失败，停止安装。"
            return 1
        fi
        had_arinode=1
    fi

    if [[ -f "$ANCTL_BIN" ]]; then
        if ! cp -p -- "$ANCTL_BIN" "${staging}/previous-anctl" ||
           ! cmp -s -- "$ANCTL_BIN" "${staging}/previous-anctl"; then
            red "旧 anctl 备份失败，停止安装。"
            return 1
        fi
        had_anctl=1
    fi

    if ((had_config)); then
        if ! cp -a -- "$CONFIG" "${staging}/previous-config.json" ||
           ! cmp -s -- "$CONFIG" "${staging}/previous-config.json"; then
            red "旧 config.json 备份失败，停止安装。"
            return 1
        fi
    fi

    # 在正式路径所在文件系统中准备二进制临时文件。
    if ! install -d -m 755 "$BIN_DIR" ||
       ! install -m 755 "${staging}/arinode" "$arinode_tmp" ||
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
        local saved="$1" target="$2" mode="$3"
        local tmp="${target}.rollback.$$"
        if [[ -f "$saved" ]]; then
            if ! install -m "$mode" "$saved" "$tmp" ||
               [[ ! -s "$tmp" ]] ||
               ! cmp -s -- "$saved" "$tmp" ||
               ! mv -f -- "$tmp" "$target"; then
                rm -f -- "$tmp"
                return 1
            fi
        else
            rm -f -- "$target" || return 1
        fi
        return 0
    }

    # 替换正在运行的程序前先停止服务，避免旧进程继续运行。
    if ((was_active)); then
        if ! systemctl stop "$SERVICE"; then
            red "无法停止当前 AriNode 服务，未替换程序或配置。"
            rm -f -- "$arinode_tmp" "$anctl_tmp" "$config_tmp" "$unit_tmp"
            return 1
        fi
    fi

    # 原子替换两个二进制。
    if mv -f -- "$arinode_tmp" "$ARINODE_BIN"; then
        replaced_arinode=1
    else
        tx_failed=1
    fi

    if ((tx_failed == 0)); then
        if mv -f -- "$anctl_tmp" "$ANCTL_BIN"; then
            replaced_anctl=1
        else
            tx_failed=1
        fi
    fi

    # 新服务文件先写临时文件，再验证并原子替换。
    if ((tx_failed == 0)) && [[ ! -e "$unit_file" ]]; then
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
             ! mv -f -- "$unit_tmp" "$unit_file"; then
            tx_failed=1
        else
            service_created=1
        fi
    fi
    rm -f -- "$unit_tmp"

    # 新配置先写临时文件，校验 JSON 和内容后才替换正式配置。
    if ((tx_failed == 0)) && [[ "$config_mode" == "new" ]]; then
        if ! install -m 600 "$config_stage" "$config_tmp" ||
           [[ ! -s "$config_tmp" ]] ||
           ! python3 -m json.tool "$config_tmp" >/dev/null 2>&1 ||
           ! cmp -s -- "$config_stage" "$config_tmp" ||
           ! mv -f -- "$config_tmp" "$CONFIG"; then
            tx_failed=1
        else
            replaced_config=1
        fi
    fi
    rm -f -- "$config_tmp"

    # 注册服务；只有用户确认后才启动并执行 active 状态检查。
    if ((tx_failed == 0)); then
        systemctl daemon-reload || tx_failed=1
        if ((tx_failed == 0)); then
            if systemctl enable "$SERVICE"; then
                if ((was_enabled == 0)); then
                    enabled_by_transaction=1
                fi
            else
                tx_failed=1
            fi
        fi
        if ((tx_failed == 0)) && [[ "$start_choice" == yes ]]; then
            systemctl start "$SERVICE" || tx_failed=1
            if ((tx_failed == 0)) && ! systemctl is-active --quiet "$SERVICE"; then
                tx_failed=1
            fi
        fi
    fi

    # 任何失败都恢复本次已替换的文件。
    if ((tx_failed)); then
        red "安装事务失败，开始回滚。"
        systemctl stop "$SERVICE" 2>/dev/null || true

        if ((replaced_config)); then
            ari_tx_restore "${staging}/previous-config.json" "$CONFIG" 600 || rollback_errors=1
        fi
        if ((replaced_anctl)); then
            ari_tx_restore "${staging}/previous-anctl" "$ANCTL_BIN" 755 || rollback_errors=1
        fi
        if ((replaced_arinode)); then
            ari_tx_restore "${staging}/previous-arinode" "$ARINODE_BIN" 755 || rollback_errors=1
        fi

        if ((enabled_by_transaction)); then
            systemctl disable "$SERVICE" >/dev/null 2>&1 || rollback_errors=1
        fi
        if ((service_created)); then
            rm -f -- "$unit_file" || rollback_errors=1
        fi

        systemctl daemon-reload || rollback_errors=1
        if ((was_active)); then
            systemctl start "$SERVICE" || rollback_errors=1
        fi

        unset -f ari_tx_restore
        rm -f -- "$arinode_tmp" "$anctl_tmp" "$config_tmp" "$unit_tmp"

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
    fi

    unset -f ari_tx_restore
    if [[ "$start_choice" == yes ]]; then
        green "安装事务及服务健康检查全部通过，AriNode 已启动。"
    else
        green "AriNode 程序及配置安装完成，服务保持停止状态。"
        yellow "需要启动时，可通过主菜单 2 启动节点。"
    fi
    # ---------------- 安全安装事务结束 ----------------

    green "AriNode 已安装，接下来核对 DNS 设置。"
    echo "管理菜单命令：ari-node"
    echo "官方核心命令：arinode（保持不变）"
    echo "版本：${release_version}"
    echo "二进制：${ARINODE_BIN}"
    echo "管理 CLI：${ANCTL_BIN}"
    echo "运行内核：${core_type:-保留现有配置}"
    echo "配置文件：${CONFIG}"
    echo "systemd：${SERVICE}"
    if [[ -f "$CONFIG" && "$config_mode" == "new" ]]; then
        if [[ "$dns_choice" == "y" ]]; then
            if [[ "$start_choice" == yes ]]; then
                _dns_apply "$dns_ip" yes || { red "节点已安装，但默认自定义 DNS 应用失败。请检查 DNS 配置并通过菜单 9 重试。"; return 23; }
            else
                _dns_apply "$dns_ip" defer || { red "节点已安装，但默认自定义 DNS 应用失败。请检查 DNS 配置并通过菜单 9 重试。"; return 23; }
            fi
        else
            yellow "已按选择跳过自定义 DNS。"
        fi
    fi
}

# Isolate install-time EXIT cleanup and shell state from the interactive manager.
install_arinode() {
    local code=0
    ari_locked _install_arinode_impl "$@" || code=$?
    if ((code==23)) && [[ -x "$ANCTL_BIN" && -f "$CONFIG" ]]; then
        install_manager_command || red "管理命令安装失败。"
    fi
    return "$code"
}

# -------------------- Sing-box / Xray 双内核自定义 DNS --------------------
# Sing-box: Cores[].OriginalPath -> sing_origin.json
# Xray: Cores[].DnsConfigPath -> xray_dns.json; Nodes[].EnableDNS / DNSType

ari_locked() (
    require_command flock || return 1
    exec 9>"/run/ari-node-manager.lock" || return 1
    flock -n 9 || { red "其他 AriNode 管理操作正在运行，请稍后再试。"; return 1; }
    "$@"
)

dns_python() { require_command python3 || return 1; }

# Temporary transaction snapshots live only in /run. They are not user backups
# and are deleted after a successful restart, rollback, or deferred restart.
snapshot_arinode_transaction() {
    local dir="$1"; shift
    mkdir -m 700 -p -- "$dir" || return 1
    local path base
    for path in "$@"; do
        base="${path##*/}"
        if [[ -L "$path" ]]; then
            red "事务文件是符号链接，拒绝快照：$path"
            return 1
        elif [[ -e "$path" ]]; then
            if [[ ! -f "$path" ]]; then
                red "事务文件不是普通文件，拒绝快照：$path"
                return 1
            fi
            cp -a -- "$path" "$dir/$base" || return 1
            : > "$dir/$base.present"
        else
            : > "$dir/$base.absent"
        fi
    done
}

restore_arinode_transaction() {
    local dir="$1"; shift
    local path base failed=0
    for path in "$@"; do
        base="${path##*/}"
        rm -rf -- "$path" || { failed=1; continue; }
        if [[ -f "$dir/$base.present" ]]; then
            cp -a -- "$dir/$base" "$path" || failed=1
        fi
    done
    return "$failed"
}

restart_with_transaction() {
    local dir="$1" was_active="$2"; shift 2
    if "$ANCTL_BIN" restart && systemctl is-active --quiet "$SERVICE"; then
        rm -rf -- "$dir"
        green "AriNode 已重启，配置事务完成。"
        return 0
    fi
    red "重启失败，正在恢复操作前的临时配置快照……"
    local rollback_failed=0 service_restore_failed=0
    if ! restore_arinode_transaction "$dir" "$@"; then
        rollback_failed=1
        red "警告：临时回滚文件恢复不完整，请立即检查 $CONFIG_DIR。"
    fi
    if ((rollback_failed == 0)); then
        if [[ "$was_active" == "1" ]]; then
            if ! "$ANCTL_BIN" restart || ! systemctl is-active --quiet "$SERVICE"; then
                service_restore_failed=1
                red "警告：原配置已恢复，但原服务未能重新启动。"
            else
                yellow "原配置已恢复，服务已重新启动。"
            fi
        else
            systemctl stop "$SERVICE" >/dev/null 2>&1 || true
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
    python3 - "$CONFIG" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" "$DNS_META" <<'PY_DNS_STATUS'
import json,pathlib,sys
cfgp,singp,xrayp,metap=map(pathlib.Path,sys.argv[1:])
try: cfg=json.loads(cfgp.read_text(encoding='utf-8'))
except Exception as e: print('config.json 读取失败：'+str(e)); sys.exit(1)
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
print('以下为本地 Core 配置，XHTTP 实际内核在设置时按面板重新判断。')
print('Sing-box 核心：'+('已检测到' if sing else '未检测到'))
print('Xray 核心：'+('已检测到' if xray else '未检测到'))
if metap.exists():
 try: meta=json.loads(metap.read_text(encoding='utf-8'))
 except Exception as e: print('DNS 元数据损坏：'+str(e)); sys.exit(1)
 if not isinstance(meta,dict): sys.exit('DNS 元数据格式错误。')
 if meta.get('version') in (1,2):
  print('旧版 Sing-box DNS，修改或停用时将自动迁移。')
  try:
   servers=json.loads(singp.read_text())['dns']['servers']
   print('当前 DNS IP：'+next(str(s.get('address') or s.get('server')) for s in servers if s.get('tag')=='unlock-dns'))
  except Exception: sys.exit('无法读取旧版 DNS 文件。')
  sys.exit(0)
 state=meta.get('state','unknown')
 if state=='enabled' and any(isinstance(r,dict) and r.get('layout')!='flat' for r in (meta.get('nodes') or {}).values()):
  print('警告：旧版 Xray DNS 字段可能未生效，请重新设置 DNS 并重启。')
 for key,group,field,target in [('sing',sing,'OriginalPath',singp),('xray',xray,'DnsConfigPath',xrayp)]:
  if (meta.get('managed') or {}).get(key) and (not target.is_file() or not any(c.get(field)==str(target) for c in group)):
   print('警告：'+key+' DNS 文件或 Core 引用与记录不符，请重新核对菜单 9。')
 print('DNS 管理记录：'+('已启用自定义 DNS' if state=='enabled' else '已停用（系统 DNS）' if state=='disabled' else state))
 if meta.get('ip') and state=='enabled': print('当前 DNS 解锁 IP：'+str(meta['ip']))
 elif meta.get('ip') and state=='disabled': print('上次使用的 DNS IP：'+str(meta['ip']))
 if meta.get('managed',{}).get('sing'): print('Sing-box 配置：'+str(singp))
 if meta.get('managed',{}).get('xray'): print('Xray 配置：'+str(xrayp))
else:
 print('DNS 管理状态：尚未由本脚本配置')
 for c in sing: print('Sing-box OriginalPath：'+str(c.get('OriginalPath') or '未设置（内核默认）'))
 for c in xray: print('Xray DnsConfigPath：'+str(c.get('DnsConfigPath') or '未设置（内核默认）'))
PY_DNS_STATUS
}

dns_apply() { ari_locked _dns_apply "$@"; }
_dns_apply() {
    require_arinode || return 1
    check_backend_version || return 1
    dns_python || return 1
    [[ -f "$CONFIG" ]] || { red "找不到配置文件：$CONFIG"; return 1; }
    local current="1.1.1.1" dns_ip="${1:-}" txn_dir service_was_active=0
    if [[ -f "$DNS_META" ]]; then
        current="$(python3 - "$DNS_META" <<'PY_DNS_CURRENT' 2>/dev/null || true
import json,sys
try: print(json.load(open(sys.argv[1],encoding='utf-8')).get('ip') or '1.1.1.1')
except Exception: print('1.1.1.1')
PY_DNS_CURRENT
)"
    fi
    echo
    echo "支持 Sing-box 和 Xray；自动识别 config.json 中实际使用的内核。"
    if [[ -z "$dns_ip" ]]; then
        read -e -r -p "请输入 DNS 解锁 IP [${current}]: " dns_ip
        dns_ip="${dns_ip:-$current}"
    fi
    txn_dir="$(mktemp -d /run/arinode-dns-txn.XXXXXX)" || { red "无法创建临时 DNS 事务目录。"; return 1; }
    chmod 700 "$txn_dir"
    systemctl is-active --quiet "$SERVICE" && service_was_active=1
    if ! snapshot_arinode_transaction "$txn_dir" "$CONFIG" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" "$DNS_META"; then
        rm -rf -- "$txn_dir"; red "无法创建 DNS 临时回滚快照。"; return 1
    fi
    if ! python3 - "$CONFIG" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" "$DNS_META" "$dns_ip" <<'PY_DNS_APPLY'
import copy,ipaddress,json,os,pathlib,sys,tempfile,subprocess,urllib.parse,urllib.request,urllib.error
cfgp,singp,xrayp,metap=map(pathlib.Path,sys.argv[1:5]); ip=sys.argv[5]
def environment_value(name):
 if not name: return ''
 value=os.environ.get(name,'')
 if value: return value
 try:
  result=subprocess.run(['systemctl','show','arinode','--property=MainPID','--value'],capture_output=True,text=True,timeout=5,check=True)
  pid=int(result.stdout.strip()); raw=pathlib.Path(f'/proc/{pid}/environ').read_bytes(); prefix=name.encode()+b'='
  for item in raw.split(b'\0'):
   if item.startswith(prefix): return item[len(prefix):].decode('utf-8',errors='strict')
 except PermissionError as exc:
  print(f'警告：无权读取 AriNode systemd 进程环境变量 {name!r}：{exc}',file=sys.stderr)
 except (subprocess.CalledProcessError,subprocess.TimeoutExpired,ValueError,FileNotFoundError): pass
 except Exception as exc:
  print(f'警告：读取 AriNode systemd 进程环境变量 {name!r} 失败：{exc}',file=sys.stderr)
 return ''
try: ipaddress.ip_address(ip)
except ValueError: raise SystemExit('DNS IP 无效，请输入 IPv4 或 IPv6 地址。')
for p in (cfgp,singp,xrayp,metap):
 if p.is_symlink(): raise SystemExit(f'检测到符号链接 {p}；为避免覆盖外部文件，停止操作。')
try: cfg=json.loads(cfgp.read_text(encoding='utf-8'))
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
 return node_api(n).get(key,n.get(key,default))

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
  if not token:
   token=os.environ.get('ARINODE_PANEL_TOKEN','')
   if token:
    print(f'警告：Panel {panel_name!r} 未能从 ApiKey/ApiKeyEnv 取得 Token，临时使用 ARINODE_PANEL_TOKEN；请确认该 Token 属于此 Panel。',file=sys.stderr)
 else:
  api=node_api(n)
  base=str(api.get('ApiHost') or n.get('ApiHost') or '').rstrip('/')
  token=str(api.get('ApiKey') or n.get('ApiKey') or os.environ.get('ARINODE_PANEL_TOKEN',''))
 if not base or not token: raise ValueError(f'节点 {node_field(n,"NodeID","?")} 缺少有效面板 ApiHost/ApiKey，无法识别实际传输及 DNS 路由。')
 return base,token

_panel_data_cache={}
def panel_config_data(n):
 cache_key=(str(node_field(n,'Panel') or ''),normalize_api_host(node_field(n,'ApiHost') or ''),str(node_field(n,'NodeID') or ''),str(node_field(n,'NodeType') or ''))
 if cache_key in _panel_data_cache: return _panel_data_cache[cache_key]
 base,token=panel_auth_for_node(n)
 node_type=str(node_field(n,'NodeType') or '').strip().lower()
 node_type={'ss':'shadowsocks','v2ray':'vmess','hysteria2':'hysteria','hy2':'hysteria'}.get(node_type,node_type)
 if not node_type: raise ValueError(f'节点 {node_field(n,"NodeID","?")} 缺少 NodeType。')
 params=urllib.parse.urlencode({'token':token,'node_id':str(node_field(n,'NodeID') or ''),'node_type':node_type})
 req=urllib.request.Request(base+'/api/v1/server/UniProxy/config?'+params,headers={'Accept':'application/json','User-Agent':'AriNode-Manager/2.3'})
 try:
  with urllib.request.urlopen(req,timeout=20) as rsp: raw=rsp.read(4*1024*1024+1)
 except urllib.error.HTTPError as e: raise ValueError(f'读取 Xboard 节点 {node_field(n,"NodeID","?")} 配置失败：HTTP {e.code}')
 except urllib.error.URLError as e: raise ValueError(f'连接 Xboard 节点 {node_field(n,"NodeID","?")} 失败：{e.reason}')
 if len(raw)>4*1024*1024: raise ValueError(f'Xboard 节点 {node_field(n,"NodeID","?")} 响应超过 4 MiB。')
 try: obj=json.loads(raw.decode('utf-8'))
 except Exception as e: raise ValueError(f'Xboard 节点 {node_field(n,"NodeID","?")} 响应不是有效 JSON：{e}')
 if not isinstance(obj,dict): raise ValueError('Xboard UniProxy 响应不是对象。')
 if str(obj.get('status','')).lower()=='fail': raise ValueError(f'Xboard 拒绝读取节点 {node_field(n,"NodeID","?")}：{obj.get("message","未知原因")}')
 data=obj.get('data') if isinstance(obj.get('data'),dict) else obj.get('data',obj)
 if isinstance(data,str):
  try: data=json.loads(data)
  except Exception as e: raise ValueError(f'节点 {node_field(n,"NodeID","?")} 的 data 不是有效 JSON：{e}')
 if not isinstance(data,dict): raise ValueError(f'节点 {node_field(n,"NodeID","?")} 的 UniProxy 配置不是对象。')
 if str(data.get('status','')).lower()=='fail': raise ValueError(f'Xboard 拒绝读取节点 {node_field(n,"NodeID","?")}：{data.get("message","未知原因")}')
 _panel_data_cache[cache_key]=data
 return data

def panel_network(n):
 data=panel_config_data(n)
 settings=data.get('protocol_settings') or data.get('protocolSettings') or {}
 network=data.get('network') or data.get('Network') or 'tcp'
 if isinstance(settings,dict) and settings.get('network') and settings['network']!=network:
  raise ValueError('嵌套 network 与后端读取的顶层 network 不一致，请核对面板。')
 return str(network).strip().lower() or 'tcp'

used={'sing':set(),'xray':set()}; sing_nodes=[]; xray_nodes=[]
for i,n in enumerate(nodes):
 if not isinstance(n,dict): raise SystemExit(f'Nodes[{i}] 不是对象。')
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

def panel_auth(n):
 panel_name=str(node_field(n,'Panel') or '').strip()
 if panel_name:
  matches=[p for p in (cfg.get('Panels') or []) if isinstance(p,dict) and p.get('Name')==panel_name]
  if len(matches)!=1: raise ValueError(f'节点 {n.get("NodeID")} 引用的 Panel={panel_name!r} 无法唯一匹配。')
  panel=matches[0]
  base=str(panel.get('ApiHost') or '').rstrip('/')
  token=str(panel.get('ApiKey') or '')
  env_name=str(panel.get('ApiKeyEnv') or '').strip()
  if not token and env_name: token=environment_value(env_name)
  if not token:
   token=os.environ.get('ARINODE_PANEL_TOKEN','')
   if token:
    print(f'警告：Panel {panel_name!r} 未能从 ApiKey/ApiKeyEnv 取得 Token，临时使用 ARINODE_PANEL_TOKEN；请确认该 Token 属于此 Panel。',file=sys.stderr)
 else:
  api=node_api(n)
  base=str(api.get('ApiHost') or n.get('ApiHost') or '').rstrip('/')
  token=str(api.get('ApiKey') or n.get('ApiKey') or os.environ.get('ARINODE_PANEL_TOKEN',''))
 if not base or not token: raise ValueError(f'节点 {n.get("NodeID")} 缺少有效面板 ApiHost/ApiKey，无法核对 Xboard DNS 路由。')
 return base,token

def assert_no_panel_dns_routes():
 # Xray core/xray/dns.go rewrites DnsConfigPath when a panel DNS route is
 # present. Check both explicitly configured Xray nodes and Sing-box bindings
 # that Selector automatically forwards to its default Xray core for XHTTP.
 for _,n in xray_nodes:
  data=panel_config_data(n)
  routes=data.get('routes') or []
  if not isinstance(routes,list): raise ValueError(f'节点 {node_field(n,"NodeID","?")} 的 routes 不是数组，无法安全确认 DNS 行为。')
  for route in routes:
   if not isinstance(route,dict) or str(route.get('action') or '').strip().lower()!='dns': continue
   match=route.get('match')
   has_match=bool(match.strip()) if isinstance(match,str) else bool(match)
   if has_match:
    raise ValueError(
     f'节点 {node_field(n,"NodeID","?")} 存在 Xboard DNS 路由（route ID {route.get("id","未知")}）。'
     'AriNode 会在节点同步时用该路由重写 Xray DnsConfigPath，覆盖脚本设置的解锁 DNS。'
     '请先在 Xboard 停用/调整该节点 DNS 路由，再设置自定义 DNS。'
    )

try: meta=json.loads(metap.read_text(encoding='utf-8')) if metap.exists() else None
except Exception as e: raise SystemExit('DNS 管理元数据损坏，停止修改：'+str(e))
if isinstance(meta,dict) and type(meta.get('version')) is int and meta.get('version') in (1,2):
 if not singp.is_file() or meta.get('managed_path')!=str(singp): raise SystemExit('旧版 Sing-box DNS 元数据缺少对应配置文件，无法安全迁移。')
 old_dns=json.loads(singp.read_text(encoding='utf-8')).get('dns',{})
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
if meta is not None and (not isinstance(meta,dict) or meta.get('version')!=3 or not isinstance(meta.get('managed'),dict)):
 raise SystemExit('DNS 管理元数据版本不兼容或结构损坏，停止修改。')
if meta is None:
 for enabled,path in ((bool(sing_idx),singp),(bool(xray_idx),xrayp)):
  if enabled and path.exists(): raise SystemExit(str(path)+' 已存在但没有本脚本元数据；为避免覆盖用户文件，停止。')
 meta={'version':3,'state':'disabled','ip':None,'managed':{'sing':None,'xray':None},'nodes':{}}
else:
 for key,path in (('sing',singp),('xray',xrayp)):
  record=meta['managed'].get(key)
  if record and not path.is_file(): raise SystemExit(f'{key} DNS 管理文件丢失：{path}')


def core_snapshot(i,path_field):
 c=cores[i]
 return {'name':str(c.get('Name') or ''),'type':norm(c.get('Type')),'had_path':path_field in c,'old_path':c.get(path_field)}

def source_base(key,idxs,path_field,target):
 if not idxs: return None,None
 rec=meta['managed'].get(key)
 if rec:
  if rec.get('path')!=str(target): raise ValueError(f'{key} DNS 元数据路径不匹配。')
  snapshots=rec.get('cores') or []
  saved={(x.get('type'),x.get('name')):x for x in snapshots if isinstance(x,dict)}
  allowed_source=str(rec.get('source_path') or '')
  for i in idxs:
   snap=core_snapshot(i,path_field); ident=(snap['type'],snap['name'])
   current=str(cores[i].get(path_field) or '')
   old=saved.get(ident)
   allowed={str(target),allowed_source}
   if old is not None: allowed.add(str(old.get('old_path') or ''))
   if current not in allowed:
    raise ValueError(f'{key} Core {cores[i].get("Name") or "default"} 的 {path_field} 已被手动改动；拒绝覆盖。')
   if old is None:
    if current != allowed_source:
     raise ValueError(f'新加入的 {key} Core {cores[i].get("Name") or "default"} 使用了不同的原始 DNS 文件；无法安全共用管理文件。')
    rec.setdefault('cores',[]).append(snap)
  base=json.loads(target.read_text(encoding='utf-8'))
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
  base=json.loads(src.read_text(encoding='utf-8'))
  if not isinstance(base,dict): raise ValueError(f'{key} 原 DNS 配置根节点必须为 JSON 对象。')
 rec={'path':str(target),'source_path':old_path,'cores':[core_snapshot(i,path_field) for i in idxs]}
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
 for i in sing_idx: cores[i]['OriginalPath']=str(singp)

if xray_nodes:
 assert_no_panel_dns_routes()
 rec,xray_base=source_base('xray',xray_idx,'DnsConfigPath',xrayp)
 if str(xray_base.get('script') or '').strip():
  raise SystemExit('检测到 Xray DNS Lua script；它会接管 DNS 处理流程。为避免自定义 DNS IP 被脚本绕过，请先处理该 script。')
 servers=xray_base.get('servers',[])
 if not isinstance(servers,list): raise SystemExit('Xray DNS servers 必须是数组，拒绝覆盖。')
 server_tag=(rec or {}).get('server_tag','arinode-unlock-dns')
 previous_ip=meta.get('ip')
 kept=xray_domain_servers(servers)
 # Also remove the previous script-managed global entry from pre-tag metadata.
 kept=[entry for entry in kept if not (isinstance(entry,dict) and entry.get('tag')==server_tag)]
 if kept: print('警告：已有 Xray 域名分流或 FakeDNS 优先于全局 DNS。',file=sys.stderr)
 xray_base['servers']=[{'address':ip,'port':53,'tag':server_tag}]+kept
 if 'had_query_strategy' not in rec:
  rec['had_query_strategy']='queryStrategy' in xray_base
  rec['old_query_strategy']=xray_base.get('queryStrategy')
 rec['server_tag']=server_tag
 meta['managed']['xray']=rec
 for i in xray_idx: cores[i]['DnsConfigPath']=str(xrayp)
 for i,n in xray_nodes:
  opts=node_options(n)
  stable_key=stable_node_key(n)
  key=stable_key+'|'+str(opts.get('CoreName') or '')+'|'+str(norm(opts.get('Core') or 'sing'))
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
  # 2.2 的嵌套值从未被 UseCore 读取，先还原该层，再记录实际生效的同级字段。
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

# Atomic multi-file write with in-memory rollback; these bytes are transient only.
def atomic_json(path,obj):
 path.parent.mkdir(parents=True,exist_ok=True)
 fd,tmp=tempfile.mkstemp(prefix='.'+path.name+'.',dir=str(path.parent))
 try:
  with os.fdopen(fd,'w',encoding='utf-8') as f:
   json.dump(obj,f,ensure_ascii=False,indent=2); f.write('\n'); f.flush(); os.fsync(f.fileno())
  os.chmod(tmp,0o600); os.replace(tmp,path)
 finally:
  if os.path.exists(tmp): os.unlink(tmp)
def restore(path,raw):
 if raw is None:
  try:path.unlink()
  except FileNotFoundError:pass
 else:
  fd,tmp=tempfile.mkstemp(prefix='.'+path.name+'.rollback.',dir=str(path.parent))
  try:
   with os.fdopen(fd,'wb') as f:f.write(raw);f.flush();os.fsync(f.fileno())
   os.chmod(tmp,0o600);os.replace(tmp,path)
  finally:
   if os.path.exists(tmp):os.unlink(tmp)
files=[cfgp]
if sing_idx: files.append(singp)
if xray_nodes: files.append(xrayp)
files.append(metap)
old={p:(p.read_bytes() if p.exists() else None) for p in files}
meta['state']='enabled'; meta['ip']=ip
try:
 if sing_idx: atomic_json(singp,sing_base)
 if xray_nodes: atomic_json(xrayp,xray_base)
 atomic_json(cfgp,cfg)
 atomic_json(metap,meta)
except Exception as exc:
 rollback_errors=[]
 for path in reversed(files):
  try: restore(path,old[path])
  except Exception as rollback_exc: rollback_errors.append(f'{path}: {rollback_exc}')
 if rollback_errors: raise RuntimeError('DNS 修改失败，且临时回滚不完整：'+'；'.join(rollback_errors)) from exc
 raise
print('自定义 DNS 已设置：'+ip)
if sing_idx: print(f'Sing-box：已设置 {len(sing_idx)} 个实际使用的 Core，OriginalPath={singp}')
if xray_nodes: print(f'Xray：已设置 {len(xray_idx)} 个实际使用的 Core、{len(xray_nodes)} 个节点，DnsConfigPath={xrayp}，EnableDNS=true，DNSType=UseIP')
if xray_nodes: print('已核对面板 DNS 路由；这里只确认配置写入，实际解析需重启后验证。')
print('保留 Sing-box DNS rules 和 Xray 域名专用 DNS servers；原始 DNS 源文件未覆盖。')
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
    green "自定义 DNS 已保存。"
    if [[ "${2:-no}" == defer ]]; then
        rm -rf -- "$txn_dir"
        yellow "DNS 配置已保存；按初始化启动选择，节点保持停止状态。启动节点时将加载新 DNS 配置。"
    elif [[ "${2:-no}" == yes ]] || confirm_yes_default_yes "是否立即重启节点使 DNS 设置生效？"; then
        restart_with_transaction "$txn_dir" "$service_was_active" "$CONFIG" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" "$DNS_META"
    else
        rm -rf -- "$txn_dir"
        yellow "DNS 配置已保存；节点未重启，请稍后手动重启使其生效。"
    fi
}

dns_disable() { ari_locked _dns_disable "$@"; }
_dns_disable() {
    require_arinode || return 1
    check_backend_version || return 1
    [[ -f "$CONFIG" ]] || { red "找不到配置文件：$CONFIG"; return 1; }
    [[ -f "$DNS_META" ]] || { yellow "当前没有本脚本管理的自定义 DNS；未修改配置。"; return 0; }
    confirm_yes "确认停用当前节点使用的自定义 DNS，并切换到系统 DNS（/etc/resolv.conf）？" || return 0
    local txn_dir service_was_active=0
    txn_dir="$(mktemp -d /run/arinode-dns-txn.XXXXXX)" || { red "无法创建临时 DNS 事务目录。"; return 1; }
    chmod 700 "$txn_dir"
    systemctl is-active --quiet "$SERVICE" && service_was_active=1
    if ! snapshot_arinode_transaction "$txn_dir" "$CONFIG" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" "$DNS_META"; then
        rm -rf -- "$txn_dir"; red "无法创建 DNS 临时回滚快照。"; return 1
    fi
    if ! python3 - "$CONFIG" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" "$DNS_META" <<'PY_DNS_DISABLE'
import json,os,pathlib,sys,tempfile,subprocess,urllib.parse,urllib.request,urllib.error
cfgp,singp,xrayp,metap=map(pathlib.Path,sys.argv[1:])
def environment_value(name):
 if not name: return ''
 value=os.environ.get(name,'')
 if value: return value
 try:
  result=subprocess.run(['systemctl','show','arinode','--property=MainPID','--value'],capture_output=True,text=True,timeout=5,check=True)
  pid=int(result.stdout.strip()); raw=pathlib.Path(f'/proc/{pid}/environ').read_bytes(); prefix=name.encode()+b'='
  for item in raw.split(b'\0'):
   if item.startswith(prefix): return item[len(prefix):].decode('utf-8',errors='strict')
 except PermissionError as exc:
  print(f'警告：无权读取 AriNode systemd 进程环境变量 {name!r}：{exc}',file=sys.stderr)
 except (subprocess.CalledProcessError,subprocess.TimeoutExpired,ValueError,FileNotFoundError): pass
 except Exception as exc:
  print(f'警告：读取 AriNode systemd 进程环境变量 {name!r} 失败：{exc}',file=sys.stderr)
 return ''
for p in (cfgp,singp,xrayp,metap):
 if p.is_symlink(): raise SystemExit(f'检测到符号链接 {p}；为避免覆盖外部文件，停止操作。')
try: cfg=json.loads(cfgp.read_text(encoding='utf-8')); meta=json.loads(metap.read_text(encoding='utf-8'))
except Exception as e: raise SystemExit('配置/元数据读取失败：'+str(e))
if not isinstance(cfg,dict) or not isinstance(meta,dict): raise SystemExit('config.json 或 DNS 元数据根节点无效。')
if type(meta.get('version')) is int and meta.get('version') in (1,2):
 if not singp.is_file() or meta.get('managed_path')!=str(singp): raise SystemExit('旧版 Sing-box DNS 元数据缺少对应配置文件，无法安全迁移。')
 old_dns=json.loads(singp.read_text(encoding='utf-8')).get('dns',{})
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
if meta.get('version')!=3 or not isinstance(meta.get('managed'),dict): raise SystemExit('DNS 元数据版本不匹配，停止修改。')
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
 return node_api(n).get(key,n.get(key,default))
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
  if not token:
   token=os.environ.get('ARINODE_PANEL_TOKEN','')
   if token:
    print(f'警告：Panel {panel_name!r} 未能从 ApiKey/ApiKeyEnv 取得 Token，临时使用 ARINODE_PANEL_TOKEN；请确认该 Token 属于此 Panel。',file=sys.stderr)
 else:
  api=node_api(n); base=str(api.get('ApiHost') or n.get('ApiHost') or '').rstrip('/'); token=str(api.get('ApiKey') or n.get('ApiKey') or os.environ.get('ARINODE_PANEL_TOKEN',''))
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
   req=urllib.request.Request(base+'/api/v1/server/UniProxy/config?'+params,headers={'Accept':'application/json','User-Agent':'AriNode-Manager/2.3'})
   with urllib.request.urlopen(req,timeout=15) as rsp: raw=rsp.read(4*1024*1024+1)
   if len(raw)>4*1024*1024: raise ValueError('面板响应超过 4 MiB')
   obj=json.loads(raw.decode('utf-8'))
   if not isinstance(obj,dict): raise ValueError('UniProxy 响应不是对象')
   if str(obj.get('status','')).lower()=='fail': raise ValueError(str(obj.get('message') or '面板返回失败状态'))
   data=obj.get('data') if isinstance(obj.get('data'),dict) else obj.get('data',obj)
   if isinstance(data,str): data=json.loads(data)
   if not isinstance(data,dict): raise ValueError('UniProxy 配置不是对象')
   if str(data.get('status','')).lower()=='fail': raise ValueError(str(data.get('message') or '面板配置返回失败状态'))
   routes=data.get('routes') or []
   if not isinstance(routes,list): raise ValueError('routes 不是数组')
   for route in routes:
    if isinstance(route,dict) and str(route.get('action') or '').strip().lower()=='dns':
     match=route.get('match'); has_match=bool(match.strip()) if isinstance(match,str) else bool(match)
     if has_match:
      warnings.append(f'节点 {node_field(n,"NodeID","?")} 仍有 Xboard DNS 路由（ID {route.get("id","未知")}）；AriNode 后续同步可能重写 xray_dns.json，该路由命中的域名仍按面板 DNS 规则解析。')
  except Exception as e:
   warnings.append(f'无法核实节点 {node_field(n,"NodeID","?")} 的 Xboard DNS 路由：{e}。')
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

def atomic_json(path,obj):
 path.parent.mkdir(parents=True,exist_ok=True); fd,tmp=tempfile.mkstemp(prefix='.'+path.name+'.',dir=str(path.parent))
 try:
  with os.fdopen(fd,'w',encoding='utf-8') as f: json.dump(obj,f,ensure_ascii=False,indent=2);f.write('\n');f.flush();os.fsync(f.fileno())
  os.chmod(tmp,0o600);os.replace(tmp,path)
 finally:
  if os.path.exists(tmp):os.unlink(tmp)
def restore(path,raw):
 if raw is None:
  try:path.unlink()
  except FileNotFoundError:pass
 else:
  fd,tmp=tempfile.mkstemp(prefix='.'+path.name+'.rollback.',dir=str(path.parent))
  try:
   with os.fdopen(fd,'wb') as f:f.write(raw);f.flush();os.fsync(f.fileno())
   os.chmod(tmp,0o600);os.replace(tmp,path)
  finally:
   if os.path.exists(tmp):os.unlink(tmp)

files=[cfgp]
if meta.get('managed',{}).get('sing'): files.append(singp)
if meta.get('managed',{}).get('xray'): files.append(xrayp)
files.append(metap)
old={p:(p.read_bytes() if p.exists() else None) for p in files}
try:
 if meta.get('managed',{}).get('sing'):
  if not singp.is_file(): raise ValueError('Sing-box DNS 管理文件丢失。')
  sb=json.loads(singp.read_text(encoding='utf-8'))
  if not isinstance(sb,dict): raise ValueError('Sing-box DNS JSON 根节点无效。')
  dns=sb.get('dns',{})
  if not isinstance(dns,dict): raise ValueError('Sing-box DNS 配置不是对象。')
  servers=dns.get('servers',[])
  if not isinstance(servers,list): raise ValueError('Sing-box DNS servers 不是数组。')
  rec=meta['managed']['sing']; managed_tag=rec.get('tag','unlock-dns'); system_tag=rec.get('system_tag','arinode-system-dns')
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
  xr=json.loads(xrayp.read_text(encoding='utf-8'))
  if not isinstance(xr,dict): raise ValueError('Xray DNS JSON 根节点无效。')
  if str(xr.get('script') or '').strip(): raise ValueError('Xray DNS Lua script 已接管 DNS 流程；为避免破坏原配置，拒绝自动停用。')
  servers=xr.get('servers',[])
  if not isinstance(servers,list): raise ValueError('Xray DNS servers 不是数组。')
  # Keep domain-specific upstreams and replace only the global resolver by localhost.
  domain_servers=[entry for entry in servers if (isinstance(entry,dict) and (bool(entry.get('domains')) or str(entry.get('address') or '').lower()=='fakedns')) or (isinstance(entry,str) and entry.lower()=='fakedns')]
  if domain_servers: print('警告：保留的 Xray 域名分流或 FakeDNS 仍可覆盖系统 DNS。',file=sys.stderr)
  xr['servers']=['localhost']+domain_servers
  rec=meta['managed']['xray']
  if rec.get('had_query_strategy') and rec.get('old_query_strategy') is not None:
   xr['queryStrategy']=rec.get('old_query_strategy')
  else:
   xr.pop('queryStrategy',None)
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
  for orphan_key in orphaned:
   print(f'警告：历史 Xray DNS 节点记录 {orphan_key!r} 已无法匹配当前 Nodes；对应 XrayOptions 未能自动恢复，请检查节点是否已删除或重命名。',file=sys.stderr)
  meta['nodes']=orphaned
 # 单独使用 Sing-box 时也要提交配置及状态。
 atomic_json(cfgp,cfg)
 meta['state']='disabled'
 atomic_json(metap,meta)
except Exception as exc:
 rollback_errors=[]
 for path in reversed(files):
  try: restore(path,old[path])
  except Exception as rollback_exc: rollback_errors.append(f'{path}: {rollback_exc}')
 if rollback_errors: raise RuntimeError('DNS 停用失败，且临时回滚不完整：'+'；'.join(rollback_errors)) from exc
 raise
print('脚本管理的自定义 DNS 解锁 IP 已停用。')
if meta.get('managed',{}).get('sing'): print('Sing-box：type=local、prefer_go=true，使用 Go 系统解析器读取系统 DNS 配置（通常为 /etc/resolv.conf）。')
if meta.get('managed',{}).get('xray'): print('Xray：全局 DNS 默认服务器已切换为 localhost；节点的 EnableDNS / DNSType 已恢复为设置自定义 DNS 前的原值。保留域名专用 DNS servers。')
for warning in panel_dns_route_warnings(): print('警告：'+warning,file=sys.stderr)
print('原始 DNS 源文件未覆盖；停用后管理文件继续被 Core 引用，但默认解析器已切换为系统解析器，以避免重新启用原自定义上游。')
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
    green "自定义 DNS 已停用。"
    if confirm_yes_default_yes "是否立即重启节点使 DNS 设置生效？"; then
        restart_with_transaction "$txn_dir" "$service_was_active" "$CONFIG" "$DNS_CONFIG" "$XRAY_DNS_CONFIG" "$DNS_META"
    else
        rm -rf -- "$txn_dir"
        yellow "已保存配置；请稍后重启 AriNode。"
    fi
}

dns_menu() {
    require_arinode || return 1
    while true; do
        echo
        blue "========== 自定义 DNS 解锁 IP 管理 =========="
        dns_status || true
        echo
        echo "1. 设置 / 修改 DNS 解锁 IP（自动识别 Sing-box / Xray）"
        echo "2. 停用自定义 DNS（切换为系统 DNS /etc/resolv.conf）"
        echo "说明：只修改实际使用内核的 DNS 字段；不会修改另一内核或其他节点参数。"
        echo "Xray 注意：设置时若 Xboard 节点存在 action=dns 路由，脚本将拒绝覆盖；停用时会恢复脚本配置并提示仍生效的面板 DNS 路由。"
        echo "0. 返回主菜单"
        read -e -r -p "请选择 [0-2]： " choice
        case "$choice" in
            1) dns_apply || red "DNS 设置失败。"; pause ;;
            2) dns_disable || red "停用 DNS 失败。"; pause ;;
            0) return 0 ;;
            *) red "无效选择。"; pause ;;
        esac
    done
}

# -------------------- 服务管理 --------------------
start_node()    { require_arinode && "$ANCTL_BIN" start; }
stop_node()     { require_arinode && "$ANCTL_BIN" stop; }
restart_node()  { require_arinode && "$ANCTL_BIN" restart; }
status_node() {
    local rc=0
    if [[ -x "$ANCTL_BIN" ]]; then
        "$ANCTL_BIN" status || rc=$?
    else
        systemctl status "$SERVICE" --no-pager || rc=$?
    fi
    echo
    if command -v systemctl >/dev/null 2>&1; then
        printf '开机启动：'
        systemctl is-enabled "$SERVICE" 2>/dev/null || true
        printf '运行状态：'
        systemctl is-active "$SERVICE" 2>/dev/null || true
    fi
    if ((rc==3)); then yellow "服务未运行。"; return 0; fi
    return "$rc"
}
logs_node() {
    require_arinode || return 1
    echo "按 Ctrl+C 退出实时日志。"
    local rc=0 interrupted=0
    trap 'interrupted=1' INT
    "$ANCTL_BIN" log || rc=$?
    trap - INT
    if ((interrupted || rc==130)); then echo "已退出日志查看。"; return 0; fi
    return "$rc"
}

# -------------------- 配置管理 --------------------
backup_all() { ari_locked _backup_all "$@"; }
_backup_all() (
    local stamp archive unsafe_entry draft
    [[ -d "$CONFIG_DIR" ]] || { red "配置目录不存在：$CONFIG_DIR"; return 1; }
    [[ -f "$CONFIG" ]] || { red "缺少 config.json，无法创建完整 AriNode 备份。"; return 1; }
    unsafe_entry="$(find "$CONFIG_DIR" \( -type l -o \( ! -type f ! -type d \) -o -type f -links +1 \) -print -quit)" || return 1
    [[ -z "$unsafe_entry" ]] || { red "发现符号链接、硬链接或特殊文件：$unsafe_entry；为确保备份可安全恢复，请先处理该文件。"; return 1; }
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
    tar -czf "$draft" -C / "${items[@]}" &&
        tar -tzf "$draft" >/dev/null &&
        tar -xOzf "$draft" etc/arinode/config.json | python3 -m json.tool >/dev/null &&
        chmod 600 "$draft" && ln -T -- "$draft" "$archive" || {
            red "备份写入或校验失败，未发布备份包。"
            return 1
        }
    green "备份完成并通过校验："
    echo "$archive"
    echo "备份内容：/etc/arinode/ 下的 config.json、节点配置、证书、面板缓存及其他 AriNode 配置文件。"
    echo "注意：如果 /etc/arinode/ 下存在独立子挂载点，备份也会包含其内容。"
    echo "备份位置：/root/arinode-backups/"
)

edit_config() { ari_locked _edit_config "$@"; }
_edit_config() {
    require_arinode || return 1
    [[ -f "$CONFIG" ]] || { red "配置文件不存在：$CONFIG"; return 1; }
    require_command python3 || return 1
    yellow "修改前建议先通过「备份与恢复管理」创建配置备份。"
    local editor="${EDITOR:-nano}" tmp="${CONFIG}.edit.$$" txn_dir was_active=0
    command -v "$editor" >/dev/null 2>&1 || editor=vi
    txn_dir="$(mktemp -d /run/arinode-config-txn.XXXXXX)" || { red "无法创建临时配置事务目录。"; return 1; }
    chmod 700 "$txn_dir"
    systemctl is-active --quiet "$SERVICE" && was_active=1
    if ! snapshot_arinode_transaction "$txn_dir" "$CONFIG"; then
        rm -rf -- "$txn_dir"; red "无法创建临时配置回滚快照。"; return 1
    fi
    if ! cp -a -- "$CONFIG" "$tmp"; then
        rm -f -- "$tmp"; rm -rf -- "$txn_dir"; return 1
    fi
    if ! "$editor" "$tmp"; then
        rm -f -- "$tmp"; rm -rf -- "$txn_dir"
        red "编辑器退出异常，原配置未改变。"
        return 1
    fi
    if ! python3 -m json.tool "$tmp" >/dev/null; then
        rm -f -- "$tmp"; rm -rf -- "$txn_dir"
        red "JSON 格式校验失败，已丢弃临时文件；原配置保持不变。"
        return 1
    fi
    chmod 600 "$tmp"
    if ! mv -f -- "$tmp" "$CONFIG"; then
        rm -f -- "$tmp"; rm -rf -- "$txn_dir"; red "保存配置失败。"; return 1
    fi
    green "配置文件已通过 JSON 校验并保存。"
    if confirm_yes "是否立即重启 AriNode 使配置生效？"; then
        restart_with_transaction "$txn_dir" "$was_active" "$CONFIG"
    else
        rm -rf -- "$txn_dir"
        yellow "配置已保存；请稍后手动重启 AriNode。"
    fi
}

show_config() {
    require_arinode || return 1
    [[ -f "$CONFIG" ]] || { red "配置文件不存在。"; return 1; }
    yellow "配置文件包含 Xboard Token、API Key 等敏感信息。"
    confirm_yes "确认在终端显示完整明文配置？" || return 0
    cat "$CONFIG"
}




version_upgrade_menu() {
    require_arinode || return 1
    while true; do
        echo
        blue "========== 版本与升级管理 =========="
        "$ANCTL_BIN" version 2>/dev/null || true
        echo
        echo "1. 检查官方后端版本"
        echo "2. 升级节点后端"
        echo "0. 返回高级功能"
        read -e -r -p "请选择 [0-2]： " choice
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
    check_backend_version || return 1
    require_command python3 || return 1
    require_command sha256sum || return 1
    [[ -f "$CONFIG" ]] || { red "配置文件不存在：$CONFIG"; return 1; }
    yellow "修改证书配置前，建议先通过「备份与恢复管理」创建配置与证书备份。"
    local before after txn_dir was_active=0
    txn_dir="$(mktemp -d /run/arinode-cert-txn.XXXXXX)" || { red "无法创建临时证书事务目录。"; return 1; }
    chmod 700 "$txn_dir"
    systemctl is-active --quiet "$SERVICE" && was_active=1
    if ! snapshot_arinode_transaction "$txn_dir" "$CONFIG"; then
        rm -rf -- "$txn_dir"; red "无法创建证书临时回滚快照。"; return 1
    fi
    before="$(sha256sum "$CONFIG" | awk '{print $1}')"
    if [[ -z "${ARINODE_PANEL_TOKEN:-}" ]]; then
        yellow "提示：若 Panel.ApiKey 为空且 ApiKeyEnv 无法从 AriNode systemd 环境读取，请先在当前终端设置 ARINODE_PANEL_TOKEN 后重新运行证书管理。"
    fi
    if ! ARINODE_PANEL_TOKEN="${ARINODE_PANEL_TOKEN:-}" configure_tls_certificates "$CONFIG" "" manage "$ARINODE_BIN"; then
        if ! restore_arinode_transaction "$txn_dir" "$CONFIG"; then
            red "证书配置失败，且外层快照恢复不完整；恢复材料保留在：$txn_dir"
            return 1
        fi
        rm -rf -- "$txn_dir"
        return 1
    fi
    after="$(sha256sum "$CONFIG" | awk '{print $1}')"
    if [[ "$before" != "$after" ]]; then
        if confirm_yes "证书配置已修改，是否立即重启 AriNode 使其生效？"; then
            restart_with_transaction "$txn_dir" "$was_active" "$CONFIG"
        else
            rm -rf -- "$txn_dir"
            yellow "已保存证书配置；请稍后执行 ari-node 菜单第 4 项重启节点。"
        fi
    else
        rm -rf -- "$txn_dir"
    fi
}

# -------------------- 升级管理 --------------------
check_upgrade() {
    require_arinode || return 1
    "$ANCTL_BIN" upgrade check
}

upgrade_arinode() { ari_locked _upgrade_arinode "$@"; }
_upgrade_arinode() {
    require_arinode || return 1
    echo
    yellow "AriNode 将通过官方 anctl 升级到最新正式版；本管理脚本不固定后端 Commit 或 Release。"
    echo "升级后只检查 arinode 与 anctl 是否来自同一版本；不会仅因版本号变化而阻止证书和 DNS 管理。"
    echo "若新后端实际改变配置格式、Panel API、协议、TLS 或 DNS 行为，再根据具体问题更新管理脚本。"
    echo "升级前建议通过「备份与恢复管理」创建配置与证书备份。"
    confirm_yes "确认升级 AriNode？" || return 0
    if ! "$ANCTL_BIN" upgrade; then
        red "AriNode 官方升级命令执行失败。"
        return 1
    fi
    check_backend_version || { red "升级后 arinode 与 anctl 版本不一致，请检查官方升级结果。"; return 1; }
    green "AriNode 后端升级完成；管理脚本未对后端版本设置固定限制。"
}


# -------------------- 备份恢复 / DSOM / 高级功能 --------------------
list_backups() {
    mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
    echo "备份目录（仅手动备份）：$BACKUP_DIR"
    find "$BACKUP_DIR" -maxdepth 1 -type f -name 'arinode-backup-*.tar.gz' -printf '%TY-%Tm-%Td %TH:%TM  %s bytes  %p\n' 2>/dev/null | sort -r || true
}

restore_backup() { ari_locked _restore_backup "$@"; }
_restore_backup() {
    require_arinode || return 1
    require_command python3 || return 1
    [[ -d "$CONFIG_DIR" && ! -L "$CONFIG_DIR" && -f "$CONFIG" && ! -L "$CONFIG" ]] || {
        red "当前 AriNode 配置目录或 config.json 不存在，或为符号链接；拒绝恢复。"
        return 1
    }
    [[ ! -L "$BACKUP_DIR" ]] || { red "备份目录不能是符号链接：$BACKUP_DIR"; return 1; }
    mkdir -p "$BACKUP_DIR" && chmod 700 "$BACKUP_DIR" || return 1
    local -a archives=()
    mapfile -t archives < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'arinode-backup-*.tar.gz' -printf '%f\n' | sort -r)
    ((${#archives[@]})) || { yellow "没有找到可用的手动备份。"; return 1; }
    echo "可用备份（按时间倒序）："
    local i=1 name
    for name in "${archives[@]}"; do printf ' %2d. %s\n' "$i" "$name"; ((i+=1)); done
    local choice archive
    read -r -p "请输入备份编号（输入 0 取消）： " choice || return 1
    [[ "$choice" =~ ^[0-9]{1,9}$ ]] || { red "请输入有效的数字编号。"; return 1; }
    choice=$((10#$choice))
    # 以独立返回码标记“用户主动取消”，避免上层菜单把取消误当作普通操作完成并再次 pause。
    ((choice==0)) && return 2
    ((choice<=${#archives[@]})) || { red "备份编号超出范围。"; return 1; }
    archive="$BACKUP_DIR/${archives[$((choice-1))]}"
    [[ -f "$archive" && ! -L "$archive" ]] || { red "备份文件无效或已被替换。"; return 1; }
    python3 - "$archive" <<'PY_TAR_CHECK' || return 1
import sys,tarfile
from pathlib import PurePosixPath
p=sys.argv[1]
try:
 with tarfile.open(p,'r:gz') as t:
  members=t.getmembers()
  if not members: raise ValueError('备份包为空')
  seen=set(); required='etc/arinode/config.json'
  for m in members:
   q=PurePosixPath(m.name)
   if q.is_absolute() or '..' in q.parts: raise ValueError('不安全路径：'+m.name)
   name=str(q)
   if name in ('','.'): continue
   if not (name=='etc/arinode' or name.startswith('etc/arinode/')): raise ValueError('备份包含非 AriNode 路径：'+m.name)
   if name in seen: raise ValueError('备份包含重复路径：'+m.name)
   seen.add(name)
   if not (m.isfile() or m.isdir()): raise ValueError('备份包含链接或特殊文件：'+m.name)
  if required not in seen: raise ValueError('备份包缺少 etc/arinode/config.json')
  item=next(m for m in members if str(PurePosixPath(m.name))==required)
  if not item.isfile(): raise ValueError('config.json 不是普通文件')
 print('备份包路径及文件类型校验通过。')
except Exception as e:
 print('备份包校验失败：'+str(e),file=sys.stderr); sys.exit(1)
PY_TAR_CHECK
    confirm_yes "恢复会覆盖当前 /etc/arinode；不创建永久自动备份，但会保留本次操作的临时回滚副本。确认继续？" || return 0

    local restore_stage rollback_dir staged_config was_active=0 failed_config
    restore_stage="$(mktemp -d /etc/.arinode-restore.XXXXXX)" || { red "无法创建同文件系统的临时恢复目录。"; return 1; }
    chmod 700 "$restore_stage" || { rm -rf -- "$restore_stage"; return 1; }
    rollback_dir="$restore_stage/current"
    staged_config="$restore_stage/etc/arinode"
    failed_config="$restore_stage/failed-config"
    if systemctl is-active --quiet "$SERVICE" 2>/dev/null; then was_active=1; fi

    if ! tar --extract --gzip --file="$archive" --directory="$restore_stage" --no-same-owner --no-same-permissions; then
        rm -rf -- "$restore_stage"
        red "备份解压失败；正式配置和服务状态均未改变。"
        return 1
    fi
    if [[ ! -f "$staged_config/config.json" || -L "$staged_config/config.json" ]] || ! python3 -m json.tool "$staged_config/config.json" >/dev/null; then
        rm -rf -- "$restore_stage"
        red "备份中的 config.json 无效；正式配置和服务状态均未改变。"
        return 1
    fi

    if ((was_active)); then
        if ! systemctl stop "$SERVICE"; then
            rm -rf -- "$restore_stage"
            red "停止 AriNode 服务失败；未替换任何配置。"
            return 1
        fi
        if systemctl is-active --quiet "$SERVICE"; then
            rm -rf -- "$restore_stage"
            red "AriNode 服务仍处于活动状态；未替换任何配置。"
            return 1
        fi
    fi

    if ! mv -T -- "$CONFIG_DIR" "$rollback_dir"; then
        rm -rf -- "$restore_stage"
        if ((was_active)); then "$ANCTL_BIN" start >/dev/null 2>&1 || yellow "原服务未能自动重新启动，请检查 systemctl。"; fi
        red "无法将当前配置移入同文件系统回滚目录；未应用备份。"
        return 1
    fi
    if ! mv -T -- "$staged_config" "$CONFIG_DIR"; then
        if ! mv -T -- "$rollback_dir" "$CONFIG_DIR"; then
            red "严重：新配置安装失败，原配置自动回滚也失败。原配置保留在：$rollback_dir"
            red "临时恢复目录保留：$restore_stage"
            return 1
        fi
        rm -rf -- "$restore_stage"
        if ((was_active)); then "$ANCTL_BIN" start >/dev/null 2>&1 || yellow "原配置已恢复，但服务未能自动启动。"; fi
        red "备份恢复失败；原配置已恢复。"
        return 1
    fi

    rollback_to_original() {
        local reason="$1"
        if systemctl is-active --quiet "$SERVICE" 2>/dev/null; then
            if ! systemctl stop "$SERVICE" || systemctl is-active --quiet "$SERVICE"; then
                red "${reason}；无法停止服务，未覆盖当前目录。原配置仍保留在：$rollback_dir"
                red "临时恢复目录保留：$restore_stage"
                return 1
            fi
        fi
        if [[ -d "$CONFIG_DIR" ]]; then
            mv -T -- "$CONFIG_DIR" "$failed_config" || {
                red "${reason}；无法隔离失败配置。原配置保留在：$rollback_dir"
                red "临时恢复目录保留：$restore_stage"
                return 1
            }
        fi
        mv -T -- "$rollback_dir" "$CONFIG_DIR" || {
            red "${reason}；原配置回滚失败，原配置保留在：$rollback_dir"
            red "临时恢复目录保留：$restore_stage"
            return 1
        }
        chmod 700 "$CONFIG_DIR" || {
            red "${reason}；原配置已放回，但目录权限设置失败。"
            red "临时恢复目录保留：$restore_stage"
            return 1
        }
        rm -rf -- "$restore_stage"
        if ((was_active)); then
            if ! "$ANCTL_BIN" start || ! systemctl is-active --quiet "$SERVICE"; then
                red "${reason}；原配置已恢复，但原服务未能重新启动，请检查 journalctl -u ${SERVICE}。"
                return 1
            fi
        fi
        red "${reason}；已回滚到恢复前配置。"
        return 1
    }

    if ! chmod 700 "$CONFIG_DIR"; then
        rollback_to_original "恢复目录权限设置失败"
        return 1
    fi
    if ((was_active)); then
        if ! "$ANCTL_BIN" restart || ! systemctl is-active --quiet "$SERVICE"; then
            rollback_to_original "恢复的配置未能正常启动"
            return 1
        fi
    elif confirm_yes "是否立即启动节点使恢复配置生效？"; then
        if ! "$ANCTL_BIN" start || ! systemctl is-active --quiet "$SERVICE"; then
            rollback_to_original "恢复的配置未能正常启动"
            return 1
        fi
    fi
    rm -rf -- "$restore_stage"
    green "配置与证书恢复完成，服务状态已按选择处理。"
}

dsom_status() {
    require_arinode || return 1
    echo "正在读取本机 AriNode 状态 API（默认 http://127.0.0.1:18086/v1/status）……"
    "$ANCTL_BIN" dsom status --url http://127.0.0.1:18086/v1/status
}

dsom_diagnose() {
    require_arinode || return 1
    local host port attempts timeout
    read -e -r -p "请输入你有权诊断的 SOCKS5 网关主机名或 IP：" host
    [[ -n "$host" ]] || { red "主机不能为空。"; return 1; }
    read -e -r -p "请输入网关 TCP 端口：" port
    [[ "$port" =~ ^[0-9]+$ ]] && ((port>=1 && port<=65535)) || { red "端口无效。"; return 1; }
    read -e -r -p "TCP 检测次数 [10]：" attempts; attempts="${attempts:-10}"
    read -e -r -p "单次超时秒数 [5]：" timeout; timeout="${timeout:-5}"
    [[ "$attempts" =~ ^[0-9]+$ ]] && ((attempts>=1 && attempts<=50)) || { red "检测次数必须为 1–50。"; return 1; }
    [[ "$timeout" =~ ^[0-9]+$ ]] && ((timeout>=1 && timeout<=30)) || { red "超时必须为 1–30 秒。"; return 1; }
    "$ANCTL_BIN" dsom diagnose --host "$host" --port "$port" --attempts "$attempts" --timeout "$timeout"
}


backup_menu() {
    require_arinode || return 1
    while true; do
        echo
        blue "========== 备份与恢复管理 =========="
        echo "1. 手动创建配置与证书备份"
        echo "2. 查看已有备份"
        echo "3. 恢复配置与证书备份"
        echo "0. 返回高级功能"
        read -r -p "请选择 [0-3]： " sub || return 1
        case "$sub" in
            1) backup_all || red "备份失败。"; pause ;;
            2) list_backups; pause ;;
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
    require_arinode || return 1
    while true; do
        echo
        blue "========== DSOM 动态 SOCKS5 出站 =========="
        echo "1. 查看 DSOM 动态 SOCKS5 运行状态"
        echo "2. 诊断指定 SOCKS5 网关连通性"
        echo "0. 返回高级功能"
        echo "说明：当前 AriNode 源码提供状态查询和网关诊断；不在此菜单中创建或修改 SOCKS5 出站。"
        read -r -p "请选择 [0-2]： " sub || return 1
        case "$sub" in
            1) dsom_status || red "DSOM 状态读取失败。"; pause ;;
            2) dsom_diagnose || red "DSOM 诊断失败。"; pause ;;
            0) return 0 ;;
            *) red "无效选择。"; pause ;;
        esac
    done
}

advanced_menu() {
    while true; do
        echo
        blue "================ 节点管理高级功能 ================"
        echo "1. 版本与升级管理"
        echo "2. 备份与恢复管理"
        echo "3. 协议 / TLS / 证书检查"
        echo "4. DSOM 动态 SOCKS5 出站状态 / 诊断"
        echo "0. 返回主菜单"
        read -r -p "请选择 [0-4]： " choice || return 1
        case "$choice" in
            1) version_upgrade_menu ;;
            2) backup_menu ;;
            3) cert_manager || red "协议 / TLS / 证书检查未通过。"; pause ;;
            4) dsom_menu ;;
            0) return 0 ;;
            *) red "无效选择。"; pause ;;
        esac
    done
}

# -------------------- 卸载 --------------------
uninstall_arinode() { ari_locked _uninstall_arinode "$@"; }
_uninstall_arinode() {
    echo
    red "========== 卸载 AriNode =========="
    echo "将停止并禁用 AriNode 服务，删除 AriNode 主程序、anctl、systemd 服务文件及 ari-node 管理命令。"
    echo "保留配置/证书目录：$CONFIG_DIR"
    echo "保留备份目录：$BACKUP_DIR"
    echo
    read -e -r -p "确认卸载请输入大写 YES： " confirm
    [[ "$confirm" == "YES" ]] || { yellow "已取消卸载。"; return 0; }
    if [[ -x "$ANCTL_BIN" ]]; then
        "$ANCTL_BIN" upgrade auto disable >/dev/null 2>&1 || true
    fi
    local state
    state="$(systemctl show "$SERVICE" -p LoadState --value)" || return 1
    if [[ "$state" != not-found ]]; then
        systemctl disable --now "$SERVICE" || { red "停止或禁用服务失败，已停止卸载。"; return 1; }
        state="$(systemctl show "$SERVICE" -p ActiveState --value)" || return 1
        [[ "$state" == inactive || "$state" == failed ]] || { red "服务尚未停止。"; return 1; }
    fi
    rm -f -- "/etc/systemd/system/${SERVICE}" || return 1
    systemctl daemon-reload || return 1
    systemctl reset-failed "$SERVICE" 2>/dev/null || true
    rm -f -- "$ARINODE_BIN" "$ANCTL_BIN" "$MANAGER_BIN" "$MANAGER_CONFIG" || return 1
    if [[ -f "$LEGACY_MANAGER_BIN" && ! -L "$LEGACY_MANAGER_BIN" ]] &&
       [[ "$(sed -n '1p' "$LEGACY_MANAGER_BIN" 2>/dev/null)" == '#!/usr/bin/env bash' ]] &&
       sed -n '2p' "$LEGACY_MANAGER_BIN" 2>/dev/null | grep -Eq '^# AriNode( [0-9]+\.[0-9]+(\.[0-9]+)?)? 安装与管理脚本$'; then
        yellow "检测到旧版 AriNode 管理脚本：$LEGACY_MANAGER_BIN；正在清理旧别名。"
        rm -f -- "$LEGACY_MANAGER_BIN"
    fi
    green "AriNode 程序、服务文件及 ari-node 管理命令已卸载。"
    echo "配置和证书仍保留：$CONFIG_DIR"
    echo "备份仍保留：$BACKUP_DIR"
}

# -------------------- 菜单 --------------------
show_menu() {
    clear 2>/dev/null || true
    echo
    blue "=================================================="
    blue "                 AriNode 节点管理面板 2.3"
    blue "=================================================="
    echo "程序目录：$BIN_DIR"
    echo "配置文件：$CONFIG"
    echo "备份目录：$BACKUP_DIR"
    local cfg_rc=0
    arinode_config_state >/dev/null 2>&1 || cfg_rc=$?
    if is_installed; then
        if ((cfg_rc==0)); then green "安装状态：已安装 / 已配置"
        elif ((cfg_rc==1)); then yellow "安装状态：已安装 / 待初始化"
        else red "安装状态：已安装 / 配置异常"; fi
        printf '服务状态：'
        if systemctl is-active --quiet "$SERVICE"; then green "运行中"; else yellow "未运行"; fi
        printf '当前版本：'; "$ANCTL_BIN" version 2>/dev/null || echo "未知"
    else
        yellow "安装状态：未完整安装"
        if ((cfg_rc==2)); then red "配置状态：config.json 格式或结构异常"; fi
    fi
    echo
    echo " 1. 安装 / 初始化节点"
    echo " 2. 启动节点"
    echo " 3. 停止节点"
    echo " 4. 重启节点"
    echo " 5. 查看运行状态"
    echo " 6. 查看实时日志"
    echo " 7. 查看节点配置"
    echo " 8. 编辑节点配置"
    echo " 9. 自定义 DNS 解锁 IP"
    echo "10. 高级功能"
    echo "11. 卸载 AriNode"
    echo " 0. 退出"
    echo
}

main_menu() {
    require_root || exit 1
    check_platform || exit 1
    load_manager_config || exit 1
    while true; do
        show_menu
        read -e -r -p "请输入操作编号 [0-11]： " choice || exit 0
        case "$choice" in
            1)
                if install_arinode; then install_manager_command || red "管理命令安装失败。"; else red "安装未完成，请检查上方输出。"; fi
                pause ;;
            2) start_node || red "启动失败。"; pause ;;
            3) stop_node || red "停止失败。"; pause ;;
            4) restart_node || red "重启失败。"; pause ;;
            5) status_node || red "状态查询失败。"; pause ;;
            6) logs_node || red "日志查看失败。"; pause ;;
            7) show_config || red "查看配置失败。"; pause ;;
            8) edit_config || red "编辑或校验配置失败。"; pause ;;
            9) dns_menu || { red "DNS 管理失败。"; pause; } ;;
            10) advanced_menu || { red "高级功能菜单异常退出。"; pause; } ;;
            11)
                uninstall_arinode || red "卸载未完成。"
                [[ ! -f "$MANAGER_CONFIG" ]] && exit 0
                ;;
            0) exit 0 ;;
            *) red "无效选项。"; pause ;;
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
            install_arinode && install_manager_command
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
            echo "  bash AriNode.sh                 打开管理菜单"
            echo "  bash AriNode.sh install         安装 / 初始化 AriNode"
            echo "  bash AriNode.sh status          查看服务状态"
            echo "  bash AriNode.sh backup          备份配置与证书"
            echo "  bash AriNode.sh dns             自定义 DNS 解锁 IP 管理"
            echo "  bash AriNode.sh upgrade-check   检查官方版本"
            echo "  bash AriNode.sh upgrade         升级 AriNode"
            echo "  bash AriNode.sh cert-check      自动识别协议 / TLS / 证书配置"
            exit 1
            ;;
    esac
}

main "$@"
