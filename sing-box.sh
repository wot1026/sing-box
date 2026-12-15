#!/usr/bin/env bash
# =========================
# 自用 sing-box 安装脚本
# 协议: vless-argo(固定隧道, 仅 Token) + hysteria2 (+ 可选 xray XHTTP-Argo)
# hysteria2 可选: 混淆(salamander / gecko) + 端口跳跃，见菜单 6 → 5
# 平台: Ubuntu / Debian (systemd)
# 最后更新时间: 2026.12.15
# =========================

export LANG=en_US.UTF-8
export DEBIAN_FRONTEND=noninteractive

# ── 颜色 ──────────────────────────────────────────
red()    { echo -e "\e[1;91m$1\033[0m"; }
green()  { echo -e "\e[1;32m$1\033[0m"; }
yellow() { echo -e "\e[1;33m$1\033[0m"; }
purple() { echo -e "\e[1;35m$1\033[0m"; }
skyblue(){ echo -e "\e[1;36m$1\033[0m"; }
reading(){ read -p "$(red "$1")" "$2" || exit 1; }

# ── 常量 ──────────────────────────────────────────
work_dir="/etc/sing-box"
conf_dir="${work_dir}/conf"
client_dir="${work_dir}/url.txt"
backup_dir="/etc/sing-box-backup"
argo_proto_file="${work_dir}/argo_proto"   # cloudflared 回源协议：http2 / quic / auto
hy2_hop_file="${work_dir}/hy2_hop.env"     # hy2 端口跳跃配置：HOP_RANGE=起-止
HY2_HOP_CHAIN="SBOX_HY2_HOP"               # 端口跳跃使用的 nat 自定义链
HY2_HOP_SPAN=1000                          # 自动选段时的端口数量（1000 个足够，段越大越容易与其他 UDP 服务冲突）
SCRIPT_URL="https://raw.githubusercontent.com/wot1026/sing-box/main/sing-box.sh"
ARGO_PORT="8001"

SB_VERSION="1.14.8"
XRAY_VERSION="26.11.9"   # 查询最新版本失败时的兜底版本
xray_dir="${work_dir}/xray"
xray_bin="${xray_dir}/xray"
xray_conf="${xray_dir}/config.json"

export CFIP=${CFIP:-'cf.877774.xyz'}
export CFPORT=${CFPORT:-'443'}

# ── 前置检查 ──────────────────────────────────────
[[ $EUID -ne 0 ]] && red "请在 root 用户下运行脚本" && exit 1
# 锚定 HOME=/root：sudo -E / systemd / cron 下 $HOME 可能不是 /root，
# 依赖 $HOME 的第三方安装器会装到别处，导致路径不一致。
export HOME=/root
command -v systemctl >/dev/null 2>&1 || { red "本脚本仅支持 systemd 系统（Ubuntu/Debian）"; exit 1; }

command_exists() { command -v "$1" >/dev/null 2>&1; }

# ── 架构检测 ──────────────────────────────────────
# 用法：detect_arch  →  echo 出 amd64/arm64，失败时打印错误并 return 1
detect_arch() {
    local arch_raw
    arch_raw=$(uname -m)
    case "$arch_raw" in
        x86_64|amd64)  echo amd64 ;;
        aarch64|arm64) echo arm64 ;;
        *) red "不支持的架构: ${arch_raw}"; return 1 ;;
    esac
}

# ── crontab 安全删行 ──
# 用法：_crontab_remove_matching <匹配模式>
# 必须检查 crontab -l 退出码：瞬时失败时它会输出空内容，直接 grep -v | crontab - 会把用户全部任务清空。
# 读取失败一律跳过（没删成 远好于 清空所有任务）。
_crontab_remove_matching() {
    local pattern="$1"
    local existing ret
    existing=$(crontab -l 2>/dev/null)
    ret=$?
    [ "$ret" -ne 0 ] && return 0
    grep -vF "$pattern" <<< "$existing" | crontab - 2>/dev/null
}

# ── crontab 安全追加 ──
# 用法：_crontab_append_line <新的一整行 cron 内容>
# 与删行同理：crontab -l 瞬时失败时直接追加会覆盖用户原有任务，故检查退出码。
# 例外：从未有过 crontab 时 crontab -l 也返回非 0（"no crontab"/"not found"/"cannot open"），
# 这是正常初始状态，按空列表继续追加；其他意外错误才放弃写入。
_crontab_append_line() {
    local new_line="$1" existing ret errmsg tmp_out
    tmp_out=$(mktemp 2>/dev/null) || return 1
    errmsg=$(crontab -l 2>&1 1>"$tmp_out")
    ret=$?
    existing=$(cat "$tmp_out" 2>/dev/null)
    rm -f "$tmp_out"
    if [ "$ret" -ne 0 ]; then
        if echo "$errmsg" | grep -qiE "no crontab|not found for|cannot open|no such file"; then
            existing=""
        else
            return 1
        fi
    fi
    { [ -n "$existing" ] && printf '%s\n' "$existing"; printf '%s\n' "$new_line"; } | crontab - 2>/dev/null
}

# ── 服务状态检查 ───────────────────────────────────
check_service() {
    local name="$1" binary="$2"
    [[ ! -f "$binary" ]] && { red "not installed"; return 2; }
    if systemctl is-active "$name" &>/dev/null; then
        green "running"; return 0
    else
        yellow "not running"; return 1
    fi
}

check_singbox() { check_service "sing-box" "${work_dir}/sing-box"; }
check_argo()    { check_service "argo"     "${work_dir}/argo"; }

# ── 安装失败回滚 ──
# install_singbox 中途失败时调用：删除已落盘的 sing-box/argo 二进制并清理已放行的 hy2 规则，避免卡在"半安装"状态。
# 用法：_install_singbox_rollback [hy2_port] [清理新生成的证书=true/false] [清理conf下的json=true/false]
# 证书/json 参数默认 false：证书可能来自 backup_dir 恢复、conf_dir 可能是旧安装遗留，
# 只有调用方确认"本次新生成证书后失败"/"json 写入阶段失败"才传 true。
_install_singbox_rollback() {
    local hy2_port="${1:-}" clean_cert="${2:-false}" clean_conf="${3:-false}"
    rm -f "${work_dir}/sing-box"
    rm -f "${work_dir}/argo"
    if [ "$clean_conf" = true ]; then
        rm -f "${conf_dir}"/*.json 2>/dev/null
    fi
    if [ "$clean_cert" = true ]; then
        rm -f "${work_dir}/cert.pem" "${work_dir}/private.key"
    fi
    if [ -n "$hy2_port" ] && [ "$hy2_port" != "null" ]; then
        remove_port "${hy2_port}/udp" 2>/dev/null
    fi
}

# ── 包安装 ────────────────────────────────────────
install_packages() {
    local to_install=()
    for pkg in "$@"; do
        command_exists "$pkg" && { yellow "${pkg} 已安装，跳过"; continue; }
        to_install+=("$pkg")
    done
    if [ ${#to_install[@]} -eq 0 ]; then
        return 0
    fi
    if ! apt-get update -y; then
        red "apt-get update 失败，请检查网络或软件源配置"
        return 1
    fi
    for pkg in "${to_install[@]}"; do
        yellow "正在安装 ${pkg}…"
        apt-get install -y "$pkg" || { red "${pkg} 安装失败"; return 1; }
    done
}

# ── 持久化 iptables/ip6tables 规则到磁盘 ──────────
# 用法：_persist_iptables_rules <has_iptables:0|1> <has_ip6tables:0|1>
_persist_iptables_rules() {
    local has_iptables="$1" has_ip6tables="$2"
    if [ "$has_iptables" -eq 1 ] && command_exists iptables-save; then
        mkdir -p /etc/iptables
        local _tmp4
        _tmp4=$(mktemp 2>/dev/null)
        if [ -n "$_tmp4" ] && iptables-save > "$_tmp4" 2>/dev/null; then
            mv "$_tmp4" /etc/iptables/rules.v4
        else
            rm -f "$_tmp4"
            yellow "保存 rules.v4 失败"
        fi
    fi
    if [ "$has_ip6tables" -eq 1 ] && command_exists ip6tables-save; then
        mkdir -p /etc/iptables
        local _tmp6
        _tmp6=$(mktemp 2>/dev/null)
        if [ -n "$_tmp6" ] && ip6tables-save > "$_tmp6" 2>/dev/null; then
            mv "$_tmp6" /etc/iptables/rules.v6
        else
            rm -f "$_tmp6"
            yellow "保存 rules.v6 失败"
        fi
    fi
}

# ── 防火墙放行 ────────────────────────────────────
allow_port() {
    local has_ufw=0 has_iptables=0 has_ip6tables=0
    # 仅 ufw active 才视为"由 ufw 管理"；只装未启用时不应改动 ufw 全局策略（避免隐蔽副作用）。
    command_exists ufw && ufw status 2>/dev/null | grep -q "Status: active" && has_ufw=1
    command_exists iptables  && has_iptables=1
    command_exists ip6tables && has_ip6tables=1

    [ $has_ufw -eq 1 ] && ufw --force default allow outgoing >/dev/null 2>&1

    for rule in "$@"; do
        local port="${rule%/*}" proto="${rule#*/}"
        [ $has_ufw -eq 1 ] && ufw allow in "${port}/${proto}" >/dev/null 2>&1
        if [ $has_iptables -eq 1 ]; then
            iptables  -C INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null \
                || iptables  -I INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true
        fi
        if [ $has_ip6tables -eq 1 ]; then
            ip6tables -C INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null \
                || ip6tables -I INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true
        fi
    done

    _persist_iptables_rules "$has_iptables" "$has_ip6tables"
}

# ── 防火墙删除旧规则 ──────────────────────────────
remove_port() {
    local has_ufw=0 has_iptables=0 has_ip6tables=0
    # 判断标准与 allow_port 保持一致：只有 ufw 处于 active 状态才当作
    # "这台机器由 ufw 管理"，避免两个配对函数用不同标准判定同一件事。
    command_exists ufw && ufw status 2>/dev/null | grep -q "Status: active" && has_ufw=1
    command_exists iptables  && has_iptables=1
    command_exists ip6tables && has_ip6tables=1

    for rule in "$@"; do
        local port="${rule%/*}" proto="${rule#*/}"
        [ $has_ufw -eq 1 ] && ufw delete allow "${port}/${proto}" >/dev/null 2>&1
        if [ $has_iptables -eq 1 ]; then
            iptables  -D INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true
        fi
        if [ $has_ip6tables -eq 1 ]; then
            ip6tables -D INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true
        fi
    done

    _persist_iptables_rules "$has_iptables" "$has_ip6tables"
}

# ── 节点名称 ──────────────────────────────────────
get_flag() {
    local code
    code=$(curl -sm3 -H "User-Agent: Mozilla/5.0" "https://api.ip.sb/geoip" | jq -r '.country_code // empty' 2>/dev/null)
    [ -z "$code" ] && code=$(curl -sm3 "https://ipapi.co/country_code" 2>/dev/null)
    case "$code" in
        US) echo "🇺🇸" ;; KR) echo "🇰🇷" ;; JP) echo "🇯🇵" ;;
        HK) echo "🇭🇰" ;; SG) echo "🇸🇬" ;; DE) echo "🇩🇪" ;;
        GB) echo "🇬🇧" ;; FR) echo "🇫🇷" ;; NL) echo "🇳🇱" ;;
        CA) echo "🇨🇦" ;; AU) echo "🇦🇺" ;; TW) echo "🇹🇼" ;;
        CN) echo "🇨🇳" ;; RU) echo "🇷🇺" ;; IN) echo "🇮🇳" ;;
        BR) echo "🇧🇷" ;; *)  echo "🌐" ;;
    esac
}

get_node_name() { echo "$(get_flag) $(hostname)"; }

# ── Hysteria2 指纹 ────────────────────────────────
get_hy2_fingerprint() {
    openssl x509 -noout -fingerprint -sha256 -in "${work_dir}/cert.pem" 2>/dev/null \
        | cut -d'=' -f2 | sed 's/:/%3A/g'
}

# ── 官方源下载 ────────────────────────────────────
# 优先用 releases/latest 的重定向取版本号（不走 API，避免共享 VPS IP 触发未认证限流），失败再回退 API
get_latest_sb_version() {
    local v
    v=$(curl -fsSLI -o /dev/null -w '%{url_effective}' \
        "https://github.com/SagerNet/sing-box/releases/latest" 2>/dev/null \
        | sed -n 's|.*/tag/v\([0-9][0-9.]*\)$|\1|p')
    if [ -z "$v" ]; then
        v=$(curl -fsSL "https://api.github.com/repos/SagerNet/sing-box/releases/latest" 2>/dev/null \
            | jq -r '.tag_name // empty' | tr -d 'v')
    fi
    echo "$v"
}

download_singbox() {
    local arch="$1" version="$2" dest="$3"
    local base_url="https://github.com/SagerNet/sing-box/releases/download/v${version}"
    local tarball="sing-box-${version}-linux-${arch}.tar.gz"
    local tmp_tar tmp_dir
    tmp_tar=$(mktemp)
    tmp_dir=$(mktemp -d)

    yellow "正在下载 sing-box v${version}..."
    curl -fsSLo "$tmp_tar" "${base_url}/${tarball}" \
        || { red "sing-box 下载失败"; rm -f "$tmp_tar"; rm -rf "$tmp_dir"; return 1; }

    tar -xzf "$tmp_tar" -C "$tmp_dir" \
        || { red "解压失败"; rm -f "$tmp_tar"; rm -rf "$tmp_dir"; return 1; }
    mv "${tmp_dir}/sing-box-${version}-linux-${arch}/sing-box" "$dest" \
        || { red "移动文件失败"; rm -f "$tmp_tar"; rm -rf "$tmp_dir"; return 1; }

    rm -f "$tmp_tar"; rm -rf "$tmp_dir"
    chmod +x "$dest"
    chown root:root "$dest"
}

download_cloudflared() {
    local arch="$1" dest="$2"
    local bin_name="cloudflared-linux-${arch}"
    local base_url="https://github.com/cloudflare/cloudflared/releases/latest/download"
    local tmp_file
    tmp_file=$(mktemp)

    yellow "正在下载 cloudflared..."
    curl -fsSLo "$tmp_file" "${base_url}/${bin_name}" \
        || { red "cloudflared 下载失败"; rm -f "$tmp_file"; return 1; }

    mv "$tmp_file" "$dest"
    chmod +x "$dest"
    chown root:root "$dest"
}

# ── 原子写入 JSON 配置文件 ─────────────────────────
# 用法：write_json_atomic <目标路径> <<EOF ... EOF ，调用方需检查返回值
write_json_atomic() {
    local dest="$1" tmp
    tmp=$(mktemp) || { red "创建临时文件失败：${dest}"; return 1; }
    if ! cat > "$tmp"; then
        red "写入临时文件失败：${dest}"
        rm -f "$tmp"
        return 1
    fi
    # 真实 jq 对完全空输入的 `jq empty` 返回 0，故必须先单独判断空文件，
    # 否则上游输出空流（文件损坏/过滤器出错）会被当作合法并清空目标文件。
    if [ ! -s "$tmp" ]; then
        red "生成的 JSON 内容为空，未写入：${dest}"
        rm -f "$tmp"
        return 1
    fi
    if ! jq empty "$tmp" 2>/dev/null; then
        red "生成的 JSON 格式非法，未写入：${dest}"
        rm -f "$tmp"
        return 1
    fi
    if ! mv "$tmp" "$dest"; then
        red "写入目标文件失败：${dest}"
        rm -f "$tmp"
        return 1
    fi
    return 0
}

# 检测端口是否已被占用
# 用法：_port_in_use <port> <tcp|udp>  返回 0 = 已占用，1 = 空闲
_port_in_use() {
    local port="$1" proto="$2" flag
    [ "$proto" = udp ] && flag=-ulnH || flag=-tlnH
    # 端口跳跃的 REDIRECT 会劫持跳跃段内的入站 UDP，其他 UDP 服务不能用这段端口
    if [ "$proto" = udp ]; then
        local _hop; _hop=$(_hy2_hop_range_get)
        if [ -n "$_hop" ] && [[ "$port" =~ ^[0-9]+$ ]] && (( port >= ${_hop%-*} && port <= ${_hop#*-} )); then
            return 0
        fi
    fi
    ss "$flag" 2>/dev/null | awk '{print $4}' | grep -q ":${port}$"
}

# ── 查找未被占用的端口 ────────────────────────────
# 用法：pick_free_port udp|tcp
pick_free_port() {
    local proto="$1" port attempts=0
    port=$(shuf -i 10000-65000 -n 1)
    while _port_in_use "$port" "$proto"; do
        port=$(shuf -i 10000-65000 -n 1)
        (( attempts++ > 100 )) && { echo "无法找到空闲 ${proto^^} 端口" >&2; return 1; }
    done
    echo "$port"
}
pick_free_udp_port() { pick_free_port udp; }
pick_free_tcp_port() { pick_free_port tcp; }

# ── Hysteria2 混淆 / 端口跳跃 ─────────────────────
# 混淆：sing-box ≥1.14.0 的 hysteria2 入站支持 salamander / gecko（gecko 为 Hysteria 官方的实验性实现，
#       在 salamander 之上再把 QUIC 握手包拆成随机大小的碎片）。配置写在 inbounds.json 的 hysteria2.obfs。
# 端口跳跃：服务端用 nat PREROUTING 把一段 UDP 端口 REDIRECT 到 hy2 的监听端口，客户端自己负责换端口。
#       规则放在独立的自定义链 SBOX_HY2_HOP 中，开启/关闭/改端口时整条链重建，不碰用户的其他规则。
#       跳跃段保存在 ${hy2_hop_file}（HOP_RANGE=起-止）；节点链接用 mport= 参数携带该段，
#       不认识 mport 的客户端会忽略它，仍然走 hy2 主端口，不影响连接。

# 读取 hysteria2 入站的某个字段。用法：_hy2_inbound_field '.obfs.type'（不存在则输出为空）
_hy2_inbound_field() {
    jq -r ".inbounds[] | select(.type==\"hysteria2\") | ${1} // empty" \
        "${conf_dir}/inbounds.json" 2>/dev/null
}

# 输出已配置的跳跃端口段（形如 20000-30000）；未配置或格式异常则输出为空
_hy2_hop_range_get() {
    [ -f "$hy2_hop_file" ] || return 0
    local r
    r=$(grep -E '^HOP_RANGE=' "$hy2_hop_file" 2>/dev/null | head -1 | cut -d= -f2-)
    [[ "$r" =~ ^[0-9]{1,5}-[0-9]{1,5}$ ]] && echo "$r"
    return 0
}

# 已装 sing-box 版本 ≥ 给定版本时返回 0。用法：_sb_ver_ge 1.14.0
_sb_ver_ge() {
    local cur
    cur=$("${work_dir}/sing-box" version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
    [ -n "$cur" ] || return 1
    [ "$(printf '%s\n%s\n' "$1" "$cur" | sort -V | head -1)" = "$1" ]
}

# 输出落在 [起,止] 内的、已被其他 UDP 服务占用的端口（hy2 自身端口除外）
_hy2_hop_conflicts() {
    local s="$1" e="$2" hy2_port p
    hy2_port=$(_hy2_inbound_field '.listen_port')
    {
        ss -ulnH 2>/dev/null | awk '{print $4}' | grep -oE '[0-9]+$'
        jq -r '.inbounds[] | select(.type=="tuic" or .type=="hysteria2") | .listen_port' \
            "${conf_dir}/inbounds.json" 2>/dev/null
    } | sort -un | while read -r p; do
        [ "$p" = "$hy2_port" ] && continue
        [[ "$p" =~ ^[0-9]+$ ]] && (( p >= s && p <= e )) && echo "$p"
    done
}

# 自动挑一段宽度为 ${HY2_HOP_SPAN}（可传参覆盖）的空闲端口，避开本机在用的 UDP 端口和 sing-box 配置里的 UDP 端口。
# 段落在 10000-31999 内（低于 Linux 默认临时端口范围 32768+）。成功输出 起-止；200 次内找不到则返回 1。
_hy2_hop_pick_range() {
    local span="${1:-$HY2_HOP_SPAN}" tries=0 s e hy2_port
    hy2_port=$(_hy2_inbound_field '.listen_port')
    while (( tries++ < 200 )); do
        s=$(shuf -i 10000-$((32000 - span)) -n 1)
        e=$((s + span - 1))
        # hy2 自身端口落在段内虽然无害，但为了干净也避开
        if [[ "$hy2_port" =~ ^[0-9]+$ ]] && (( hy2_port >= s && hy2_port <= e )); then continue; fi
        if [ -z "$(_hy2_hop_conflicts "$s" "$e")" ]; then
            echo "${s}-${e}"
            return 0
        fi
    done
    return 1
}

# 按 ${hy2_hop_file} 重建 REDIRECT 规则（幂等；未配置跳跃段则什么都不做）。读取的是当前 hy2 端口，
# 所以修改 hy2 端口后重新调用一次即可。仅处理 IPv4：hy2 入站监听 0.0.0.0。
hy2_hop_apply() {
    local range hy2_port dport
    range=$(_hy2_hop_range_get)
    [ -z "$range" ] && return 0
    hy2_port=$(_hy2_inbound_field '.listen_port')
    if ! [[ "$hy2_port" =~ ^[0-9]+$ ]]; then
        red "读取 Hysteria2 端口失败，无法设置端口跳跃"; return 1
    fi
    command_exists iptables || { red "未检测到 iptables，无法设置端口跳跃"; return 1; }
    dport="${range/-/:}"
    if ! { iptables -t nat -N "$HY2_HOP_CHAIN" 2>/dev/null || iptables -t nat -F "$HY2_HOP_CHAIN" 2>/dev/null; }; then
        red "无法操作 iptables nat 表（容器 / 内核可能不支持 nat）"; return 1
    fi
    if ! iptables -t nat -A "$HY2_HOP_CHAIN" -p udp --dport "$dport" -j REDIRECT --to-ports "$hy2_port" 2>/dev/null; then
        red "添加 REDIRECT 规则失败（可能缺少 xt_REDIRECT 模块）"; return 1
    fi
    if ! iptables -t nat -C PREROUTING -j "$HY2_HOP_CHAIN" 2>/dev/null; then
        iptables -t nat -I PREROUTING -j "$HY2_HOP_CHAIN" 2>/dev/null \
            || { red "挂载 PREROUTING 规则失败"; return 1; }
    fi
    # REDIRECT 发生在 INPUT 之前，INPUT 看到的目的端口已是 hy2 端口，放行 hy2 单端口即可，无需放行整个段。
    _persist_iptables_rules 1 0
    return 0
}

# 清理 REDIRECT 规则与自定义链（幂等）
hy2_hop_remove() {
    command_exists iptables || return 0
    while iptables -t nat -D PREROUTING -j "$HY2_HOP_CHAIN" 2>/dev/null; do :; done
    iptables -t nat -F "$HY2_HOP_CHAIN" 2>/dev/null
    iptables -t nat -X "$HY2_HOP_CHAIN" 2>/dev/null
    _persist_iptables_rules 1 0
    return 0
}

# 节点链接里追加的参数，形如 &obfs=salamander&obfs-password=xxx&mport=20000-30000
_hy2_link_extra() {
    local t p hop extra=""
    t=$(_hy2_inbound_field '.obfs.type')
    p=$(_hy2_inbound_field '.obfs.password')
    [ -n "$t" ] && [ -n "$p" ] && extra="&obfs=${t}&obfs-password=${p}"
    hop=$(_hy2_hop_range_get)
    [ -n "$hop" ] && extra="${extra}&mport=${hop}"
    printf '%s' "$extra"
}

# 规则靠 iptables-save 落盘，重启后能否恢复取决于 netfilter-persistent
_hy2_persist_hint() {
    systemctl is-enabled netfilter-persistent &>/dev/null && return 0
    yellow "提示：未检测到 netfilter-persistent，重启后端口跳跃规则可能丢失"
    local ans
    reading "是否现在安装 iptables-persistent？(y/N): " ans
    if [[ "$ans" == [yY] ]]; then
        if apt-get install -y iptables-persistent >/dev/null 2>&1; then
            _persist_iptables_rules 1 1
            green "iptables-persistent 已安装"
        else
            yellow "自动安装失败，请手动安装 iptables-persistent"
        fi
    fi
}

# 修改 hy2 入站的 obfs 并重启，失败自动回滚。用法：_hy2_set_obfs <salamander|gecko|off> [新密码]
# 未指定新密码时沿用现有混淆密码，没有则随机生成。
_hy2_set_obfs() {
    local mode="$1" newpw="${2:-}" f="${conf_dir}/inbounds.json" bak pw rc=0
    bak=$(mktemp) && cp "$f" "$bak" || { red "备份配置文件失败，已取消"; return 1; }

    if [ "$mode" = off ]; then
        jq '(.inbounds[] | select(.type=="hysteria2")) |= del(.obfs)' "$f" \
            | write_json_atomic "$f" || rc=1
    else
        pw="$newpw"
        [ -z "$pw" ] && pw=$(_hy2_inbound_field '.obfs.password')
        [ -z "$pw" ] && pw=$(openssl rand -hex 16)
        jq --arg t "$mode" --arg p "$pw" \
            '(.inbounds[] | select(.type=="hysteria2")) |= (.obfs = {type: $t, password: $p})' \
            "$f" | write_json_atomic "$f" || rc=1
    fi
    if [ $rc -ne 0 ]; then
        rm -f "$bak"; red "配置写入失败"; return 1
    fi

    if restart_singbox; then
        rm -f "$bak"
        return 0
    fi
    yellow "sing-box 重启失败，正在回滚混淆配置…"
    mv "$bak" "$f"
    if restart_singbox; then
        red "已回滚到修改前的配置，请排查后重试"
    else
        red "回滚后服务仍未启动，请检查：journalctl -u sing-box -n 50 --no-pager"
    fi
    return 1
}

# 开启 / 修改端口跳跃（交互）。成功返回 0，提示信息由调用方在刷新节点后输出
_hy2_hop_enable() {
    command_exists iptables || { red "未检测到 iptables，无法设置端口跳跃"; return 1; }

    local cur input range s e conflicts old_content=""
    cur=$(_hy2_hop_range_get)
    if [ -n "$cur" ]; then
        reading "\n请输入跳跃端口段（起始-结束；回车保持 ${cur}；输入 a 自动重选）: " input
    else
        reading "\n请输入跳跃端口段（起始-结束；回车自动选择一段 ${HY2_HOP_SPAN} 个的空闲端口）: " input
    fi
    input="${input//[[:space:]]/}"
    if [ -z "$input" ] && [ -n "$cur" ]; then
        range="$cur"
    elif [ -z "$input" ] || [[ "$input" == [aA] ]]; then
        range=$(_hy2_hop_pick_range) || { red "找不到不含已用 UDP 端口的空闲段，请手动指定"; return 1; }
        green "已自动选择空闲端口段：${range}"
    else
        range="${input//:/-}"
    fi
    if ! [[ "$range" =~ ^[0-9]{1,5}-[0-9]{1,5}$ ]]; then
        red "格式无效，应为 起始-结束，例如 20000-30000"; return 1
    fi
    s=$((10#${range%-*})); e=$((10#${range#*-}))
    if (( s < 1024 || e > 65535 || s >= e )); then
        red "端口段无效（要求 1024 ≤ 起始 < 结束 ≤ 65535）"; return 1
    fi

    conflicts=$(_hy2_hop_conflicts "$s" "$e")
    if [ -n "$conflicts" ]; then
        red "该端口段内已有其他 UDP 服务占用端口：$(echo $conflicts)"
        red "REDIRECT 会劫持这些端口的入站 UDP，请换一个不含它们的段"
        return 1
    fi

    [ -f "$hy2_hop_file" ] && old_content=$(cat "$hy2_hop_file")
    printf 'HOP_RANGE=%s-%s\n' "$s" "$e" > "$hy2_hop_file" && chmod 600 "$hy2_hop_file"
    if ! hy2_hop_apply; then
        red "端口跳跃规则应用失败，已回退"
        if [ -n "$old_content" ]; then
            printf '%s\n' "$old_content" > "$hy2_hop_file"
            hy2_hop_apply >/dev/null 2>&1
        else
            rm -f "$hy2_hop_file"
            hy2_hop_remove
        fi
        return 1
    fi
    _hy2_persist_hint
    return 0
}

_hy2_ext_pause() {
    read -n1 -s -r -p $'\033[1;91m按任意键返回…\033[0m' || return 1
    echo ""
}

manage_hy2_ext() {
    check_singbox &>/dev/null
    [ $? -eq 2 ] && { yellow "sing-box 尚未安装！"; sleep 1; return 0; }

    local choice obfs_t hop hy2_port mode ans
    while true; do
        obfs_t=$(_hy2_inbound_field '.obfs.type')
        hop=$(_hy2_hop_range_get)
        hy2_port=$(_hy2_inbound_field '.listen_port')

        clear; echo ""
        green "=== Hysteria2 混淆 / 端口跳跃 ===\n"
        if [ -n "$obfs_t" ]; then
            green  "混淆:     已开启（${obfs_t}）"
        else
            yellow "混淆:     未开启"
        fi
        if [ -n "$hop" ]; then
            green  "端口跳跃: 已开启（UDP ${hop} → ${hy2_port}）"
        else
            yellow "端口跳跃: 未开启"
        fi
        echo ""
        green  "1. 开启 / 切换混淆：Salamander（兼容性好）"
        green  "2. 开启 / 切换混淆：Gecko（实验性，需客户端支持）"
        green  "3. 关闭混淆"
        green  "4. 重置混淆密码"
        skyblue "————"
        green  "5. 开启 / 修改端口跳跃"
        green  "6. 关闭端口跳跃"
        purple "0. 返回主菜单"
        skyblue "————"
        reading "\n请输入选择: " choice

        case "$choice" in
            1|2)
                if [ "$choice" = 1 ]; then mode=salamander; else mode=gecko; fi
                if [ "$obfs_t" = "$mode" ]; then
                    yellow "混淆已是 ${mode}，无需修改"; sleep 1; continue
                fi
                if [ "$mode" = gecko ] && ! _sb_ver_ge 1.14.0; then
                    red "Gecko 需要 sing-box ≥ 1.14.0，请先在主菜单「8. 升级 sing-box」升级"; sleep 2; continue
                fi
                yellow "\n开启 / 切换混淆后，所有客户端必须同步更新节点链接，否则无法连接。"
                if [ "$mode" = gecko ]; then
                    yellow "Gecko 需要客户端内核支持（如 sing-box ≥ 1.14、Hysteria ≥ 2.9.2），不支持的客户端可能直接丢弃该节点。"
                fi
                reading "确认继续？(y/N): " ans
                [[ "$ans" != [yY] ]] && { purple "已取消"; sleep 1; continue; }
                if _hy2_set_obfs "$mode"; then
                    get_info
                    green "\nHysteria2 混淆已设置为：${mode}，请更新客户端节点\n"
                fi
                _hy2_ext_pause || return 0
                ;;
            3)
                [ -z "$obfs_t" ] && { yellow "混淆当前未开启"; sleep 1; continue; }
                yellow "\n关闭混淆后，仍使用混淆参数的客户端将无法连接，需更新节点链接。"
                reading "确认关闭？(y/N): " ans
                [[ "$ans" != [yY] ]] && { purple "已取消"; sleep 1; continue; }
                if _hy2_set_obfs off; then
                    get_info
                    green "\nHysteria2 混淆已关闭\n"
                fi
                _hy2_ext_pause || return 0
                ;;
            4)
                [ -z "$obfs_t" ] && { yellow "请先开启混淆"; sleep 1; continue; }
                yellow "\n重置密码后，所有客户端必须同步更新节点链接，否则无法连接。"
                reading "确认重置？(y/N): " ans
                [[ "$ans" != [yY] ]] && { purple "已取消"; sleep 1; continue; }
                if _hy2_set_obfs "$obfs_t" "$(openssl rand -hex 16)"; then
                    get_info
                    green "\n混淆密码已重置，请更新客户端节点\n"
                fi
                _hy2_ext_pause || return 0
                ;;
            5)
                if _hy2_hop_enable; then
                    get_info
                    green "\n端口跳跃已启用：UDP $(_hy2_hop_range_get) → ${hy2_port}（节点链接已带 mport 参数）\n"
                fi
                _hy2_ext_pause || return 0
                ;;
            6)
                [ -z "$hop" ] && { yellow "端口跳跃当前未开启"; sleep 1; continue; }
                hy2_hop_remove
                rm -f "$hy2_hop_file"
                get_info
                green "\n端口跳跃已关闭，服务端 REDIRECT 规则已清理；仍使用跳跃段的客户端需更新节点链接\n"
                _hy2_ext_pause || return 0
                ;;
            0) return 0 ;;
            *) red "无效选项！"; sleep 1 ;;
        esac
    done
}

# ── 安装核心 ──────────────────────────────────────
install_singbox() {
    clear
    purple "正在安装 sing-box，请稍候…"

    local sb_ver="${1:-$SB_VERSION}"

    local arch
    arch=$(detect_arch) || return 1
    if _port_in_use "$ARGO_PORT" tcp; then
        yellow "端口 ${ARGO_PORT} 已被占用，自动选用空闲 TCP 端口"
        local new_argo_port
        new_argo_port=$(pick_free_tcp_port) || { red "无法分配空闲 TCP 端口"; return 1; }
        ARGO_PORT="$new_argo_port"
        green "VLESS-Argo 端口已切换到 ${ARGO_PORT}"
    fi
    
    mkdir -p "${work_dir}" "${conf_dir}"
    chmod 700 "${work_dir}"

    download_singbox "$arch" "$sb_ver" "${work_dir}/sing-box" || { _install_singbox_rollback; return 1; }
    download_cloudflared "$arch" "${work_dir}/argo"           || { _install_singbox_rollback; return 1; }


    local hy2_port uuid vless_path argo_port="${ARGO_PORT}" hy2_password
    local restore_backup=false

    # ── 检测是否存在卸载时保留的备份配置 ──────────
    RESTORE_DECLINED=false
    if [ -f "${backup_dir}/inbounds.json" ]; then
        yellow "\n检测到上次卸载时保留的节点配置备份"
        local restore_choice
        reading "是否恢复备份中的 UUID / 端口 / 隧道配置？(y/n，回车默认 y): " restore_choice
        if [[ -z "$restore_choice" || "$restore_choice" == [yY] ]]; then
            restore_backup=true
        else
            RESTORE_DECLINED=true
        fi
    fi

    if $restore_backup; then
        uuid=$(jq -r '.inbounds[] | select(.tag=="vless-ws") | .users[0].uuid' "${backup_dir}/inbounds.json")
        vless_path=$(jq -r '.inbounds[] | select(.tag=="vless-ws") | .transport.path' "${backup_dir}/inbounds.json")
        hy2_port=$(jq -r '.inbounds[] | select(.type=="hysteria2") | .listen_port' "${backup_dir}/inbounds.json")
        argo_port=$(jq -r '.inbounds[] | select(.tag=="vless-ws") | .listen_port' "${backup_dir}/inbounds.json")
        hy2_password=$(jq -r '.inbounds[] | select(.type=="hysteria2") | .users[0].password' "${backup_dir}/inbounds.json")
        # 兼容旧备份（密码与UUID相同的历史配置）：若读取失败则回退使用 uuid
        if [ -z "$hy2_password" ] || [ "$hy2_password" = "null" ]; then
            hy2_password="$uuid"
        fi

        # 端口统一走 _creds_field_valid ... port（数字 + 1-65535），避免损坏备份里的越界端口被写进防火墙/配置。
        if [ -z "$uuid" ] || [ "$uuid" = "null" ] \
           || [ -z "$vless_path" ] || [ "$vless_path" = "null" ] \
           || ! _creds_field_valid "$hy2_port" port \
           || ! _creds_field_valid "$argo_port" port; then
            yellow "备份配置内容异常，已忽略备份，将生成全新配置"
            restore_backup=false
        else
            if _port_in_use "$hy2_port" udp; then
                yellow "备份中的 Hysteria2 端口 ${hy2_port} 已被占用，将重新分配"
                hy2_port=$(pick_free_udp_port) || { _install_singbox_rollback; return 1; }
            fi
            if _port_in_use "$argo_port" tcp; then
                yellow "备份中的 VLESS-Argo 端口 ${argo_port} 已被占用，正在重新分配 TCP 端口"
                # 不回退固定的 ${ARGO_PORT}（不保证空闲），与 Hy2 分支一致动态挑选空闲 TCP 端口。
                argo_port=$(pick_free_tcp_port) || { _install_singbox_rollback; return 1; }
            fi
            green "已从备份恢复 UUID 与端口配置"
        fi
    fi

    if ! $restore_backup; then
        hy2_port=$(pick_free_udp_port) || { _install_singbox_rollback; return 1; }
        uuid=$(cat /proc/sys/kernel/random/uuid)
        vless_path="/${uuid}-vless"
        hy2_password=$(openssl rand -hex 16)
    fi

    allow_port "${hy2_port}/udp"

    # ── 证书：优先从备份恢复，保持 pinSHA256 不变 ─
    # 除校验 cert.pem 格式外，还须确认 private.key 与其配对（公钥指纹一致），避免错配导致全部握手失败。
    local cert_restored=false
    if $restore_backup \
       && [ -f "${backup_dir}/cert.pem" ] \
       && [ -f "${backup_dir}/private.key" ] \
       && openssl x509 -noout -in "${backup_dir}/cert.pem" 2>/dev/null; then
        local _cert_pub _key_pub
        _cert_pub=$(openssl x509 -noout -pubkey -in "${backup_dir}/cert.pem" 2>/dev/null | sha256sum | cut -d' ' -f1)
        _key_pub=$(openssl pkey -pubout -in "${backup_dir}/private.key" 2>/dev/null | sha256sum | cut -d' ' -f1)
        if [ -n "$_cert_pub" ] && [ "$_cert_pub" = "$_key_pub" ]; then
            cp "${backup_dir}/cert.pem"    "${work_dir}/cert.pem"
            cp "${backup_dir}/private.key" "${work_dir}/private.key"
            chmod 600 "${work_dir}/private.key"
            green "已从备份恢复 TLS 证书（pinSHA256 不变）"
            cert_restored=true
        else
            yellow "备份证书与私钥不配对，改为生成新证书"
        fi
    fi

    if ! $cert_restored; then
        yellow "正在生成新 TLS 证书..."
        if ! openssl ecparam -genkey -name prime256v1 -out "${work_dir}/private.key" 2>/dev/null; then
            red "生成私钥失败（磁盘空间/权限/OpenSSL异常），已中止"
            _install_singbox_rollback "$hy2_port" true; return 1
        fi
        if ! openssl req -new -x509 -days 3650 \
            -key "${work_dir}/private.key" \
            -out "${work_dir}/cert.pem" \
            -subj "/CN=bing.com" 2>/dev/null; then
            red "生成自签证书失败，已中止"
            _install_singbox_rollback "$hy2_port" true; return 1
        fi
        if [ ! -s "${work_dir}/private.key" ] || [ ! -s "${work_dir}/cert.pem" ]; then
            red "TLS 证书或私钥文件为空，生成异常，已中止"
            _install_singbox_rollback "$hy2_port" true; return 1
        fi
        chmod 600 "${work_dir}/private.key"
    fi

    write_json_atomic "${conf_dir}/log.json" << EOF
{
  "log": {
    "disabled": false,
    "level": "error",
    "output": "${work_dir}/sb.log",
    "timestamp": true
  }
}
EOF
    [ $? -eq 0 ] || { _install_singbox_rollback "$hy2_port" false true; return 1; }

    write_json_atomic "${conf_dir}/ntp.json" << 'EOF'
{
  "ntp": {
    "enabled": true,
    "server": "time.apple.com",
    "server_port": 123,
    "interval": "60m"
  }
}
EOF
    [ $? -eq 0 ] || { _install_singbox_rollback "$hy2_port" false true; return 1; }

    write_json_atomic "${conf_dir}/dns.json" << 'EOF'
{
  "dns": {
    "servers": [{"tag": "local", "type": "local"}],
    "strategy": "ipv4_only"
  }
}
EOF
    [ $? -eq 0 ] || { _install_singbox_rollback "$hy2_port" false true; return 1; }

    write_json_atomic "${conf_dir}/inbounds.json" << EOF
{
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-ws",
      "listen": "127.0.0.1",
      "listen_port": ${argo_port},
      "users": [
        {
          "uuid": "${uuid}"
        }
      ],
      "transport": {
        "type": "ws",
        "path": "${vless_path}",
        "max_early_data": 2560,
        "early_data_header_name": "Sec-WebSocket-Protocol"
      }
    },
    {
      "type": "hysteria2",
      "tag": "hysteria2",
      "listen": "0.0.0.0",
      "listen_port": ${hy2_port},
      "users": [{"password": "${hy2_password}"}],
      "ignore_client_bandwidth": false,
      "masquerade": "https://bing.com",
      "tls": {
        "enabled": true,
        "alpn": ["h3"],
        "min_version": "1.3",
        "max_version": "1.3",
        "certificate_path": "${work_dir}/cert.pem",
        "key_path": "${work_dir}/private.key"
      }
    }
  ]
}
EOF
    [ $? -eq 0 ] || { _install_singbox_rollback "$hy2_port" false true; return 1; }

    write_json_atomic "${conf_dir}/outbounds.json" << 'EOF'
{
  "outbounds": [
    {"type": "direct", "tag": "direct"},
    {"type": "block",  "tag": "block"}
  ]
}
EOF
    [ $? -eq 0 ] || { _install_singbox_rollback "$hy2_port" false true; return 1; }

    write_json_atomic "${conf_dir}/route.json" << 'EOF'
{
  "route": {
    "rule_set": [],
    "rules": [],
    "final": "direct"
  }
}
EOF
    [ $? -eq 0 ] || { _install_singbox_rollback "$hy2_port" false true; return 1; }

    write_json_atomic "${conf_dir}/experimental.json" << EOF
{
  "experimental": {
    "cache_file": {
      "enabled": true,
      "path": "${work_dir}/cache.db"
    }
  }
}
EOF
    [ $? -eq 0 ] || { _install_singbox_rollback "$hy2_port" false true; return 1; }

    # ── 恢复 Argo 隧道与 CF 优选配置（若有备份）──
    if $restore_backup; then
        if [ -f "${backup_dir}/tunnel.yml" ]; then
            cp "${backup_dir}/tunnel.yml" "${work_dir}/tunnel.yml"
        fi
        if [ -f "${backup_dir}/argo_token" ]; then
            cp "${backup_dir}/argo_token" "${work_dir}/argo_token"
            chmod 600 "${work_dir}/argo_token"
            if [ -s "${work_dir}/argo_token" ]; then
                ARGO_TOKEN_RESTORED=true
            else
                yellow "警告：argo_token 备份文件为空，恢复失败"
            fi
        fi
        if [ -f "${backup_dir}/cf.env" ]; then
            cp "${backup_dir}/cf.env" "${work_dir}/cf.env"
            chmod 600 "${work_dir}/cf.env"
        fi
        [ -f "${backup_dir}/argo_proto" ] && cp "${backup_dir}/argo_proto" "${argo_proto_file}"
        # Hysteria2 混淆：inbounds.json 按模板重新生成，obfs 段需单独从备份取回
        local _bk_obfs
        _bk_obfs=$(jq -c '.inbounds[] | select(.type=="hysteria2") | .obfs // empty' "${backup_dir}/inbounds.json" 2>/dev/null)
        if [ -n "$_bk_obfs" ]; then
            if jq --argjson o "$_bk_obfs" '(.inbounds[] | select(.type=="hysteria2")) |= (.obfs = $o)' \
                "${conf_dir}/inbounds.json" | write_json_atomic "${conf_dir}/inbounds.json"; then
                green "已恢复 Hysteria2 混淆配置"
            else
                yellow "Hysteria2 混淆配置恢复失败，可安装后到菜单 6 → 5 重新开启"
            fi
        fi
        # Hysteria2 端口跳跃：只恢复跳跃段，REDIRECT 规则在 do_install 末尾（防火墙配置之后）重建
        if [ -f "${backup_dir}/hy2_hop.env" ]; then
            cp "${backup_dir}/hy2_hop.env" "$hy2_hop_file" && chmod 600 "$hy2_hop_file"
        fi
        # XHTTP-Argo（xray）：只恢复配置（端口/UUID/path），二进制与服务由 do_install 中的 restore_xhttp_argo 重建
        if [ -s "${backup_dir}/xray-config.json" ]; then
            mkdir -p "$xray_dir" && chmod 700 "$xray_dir"
            cp "${backup_dir}/xray-config.json" "$xray_conf" && chmod 600 "$xray_conf"
        fi
        # 恢复 autofix 日志，使其在将来"彻底卸载"时仍能定位到被自动
        # 注释过的系统配置行并恢复；否则这条恢复链路会在这次重装后失效。
        [ -f "${backup_dir}/bbr-autofix.log" ]  && cp "${backup_dir}/bbr-autofix.log"  "$BBR_AUTOFIX_LOG"
        [ -f "${backup_dir}/ipv6-autofix.log" ] && cp "${backup_dir}/ipv6-autofix.log" "$IPV6_AUTOFIX_LOG"
        [ -f "${backup_dir}/sshd_af_added.flag" ] && cp "${backup_dir}/sshd_af_added.flag" "${work_dir}/sshd_af_added.flag"

        # ── 恢复备用协议（TUIC / Reality / AnyTLS）──
        # inbounds.json 是按固定模板重新生成的（不是整体复制备份），
        # 所以备用协议的 inbound 段需要从备份的 inbounds.json 里单独取出合并回来
        if [ -f "${backup_dir}/protocols.list" ]; then
            [ -f "${backup_dir}/reality.key" ]     && cp "${backup_dir}/reality.key" "${work_dir}/reality.key" && chmod 600 "${work_dir}/reality.key"
            [ -f "${backup_dir}/reality.shortid" ] && cp "${backup_dir}/reality.shortid" "${work_dir}/reality.shortid" && chmod 600 "${work_dir}/reality.shortid"
            # acme/ 与 .acme.sh/：inbound 的证书路径指向 acme/<domain>/，不恢复会导致启动失败。
            [ -d "${backup_dir}/acme" ]     && cp -r "${backup_dir}/acme" "${work_dir}/acme"
            [ -d "${backup_dir}/.acme.sh" ] && cp -r "${backup_dir}/.acme.sh" "${work_dir}/.acme.sh"
            [ -d "${backup_dir}/protocol_creds" ] && cp -r "${backup_dir}/protocol_creds" "${work_dir}/protocol_creds"

            local _ep_tag _ep_inbound _ep_port _ep_proto _tmp_merge
            while IFS= read -r _ep_tag; do
                [ -z "$_ep_tag" ] && continue
                _ep_inbound=$(jq -c --arg t "$_ep_tag" \
                    '.inbounds[] | select(.tag == $t)' "${backup_dir}/inbounds.json" 2>/dev/null)
                [ -z "$_ep_inbound" ] && { yellow "备份中未找到 ${_ep_tag} 的配置，跳过恢复"; continue; }

                _ep_port=$(jq -r '.listen_port' <<< "$_ep_inbound")
                case "$_ep_tag" in tuic) _ep_proto="udp" ;; *) _ep_proto="tcp" ;; esac
                if _port_in_use "$_ep_port" "$_ep_proto"; then
                    yellow "备份中 ${_ep_tag} 端口 ${_ep_port} 已被占用，跳过恢复该协议（可安装后手动重新添加）"
                    continue
                fi

                _tmp_merge=$(mktemp)
                jq --argjson nb "$_ep_inbound" '.inbounds += [$nb]' \
                    "${conf_dir}/inbounds.json" > "$_tmp_merge"
                if [ $? -eq 0 ] && [ -s "$_tmp_merge" ]; then
                    mv "$_tmp_merge" "${conf_dir}/inbounds.json"
                    allow_port "${_ep_port}/${_ep_proto}"
                    echo "$_ep_tag" >> "${work_dir}/protocols.list"
                    if [ -f "${backup_dir}/protocols_acme.list" ] && grep -qxF "$_ep_tag" "${backup_dir}/protocols_acme.list"; then
                        echo "$_ep_tag" >> "${work_dir}/protocols_acme.list"
                        green "已恢复备用协议：${_ep_tag}（端口 ${_ep_port}，acme 证书）"
                    else
                        green "已恢复备用协议：${_ep_tag}（端口 ${_ep_port}，自签证书）"
                    fi
                else
                    rm -f "$_tmp_merge"
                    yellow "恢复 ${_ep_tag} 配置写入失败"
                fi
            done < "${backup_dir}/protocols.list"
        fi
    fi

    green "sing-box 核心安装完成"
}

# ── systemd 服务 ──────────────────────────────────
setup_services() {
    cat > /etc/systemd/system/sing-box.service << 'EOF'
[Unit]
Description=sing-box service
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target
StartLimitIntervalSec=600
StartLimitBurst=5

[Service]
User=root
WorkingDirectory=/etc/sing-box
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
ExecStart=/etc/sing-box/sing-box run -C /etc/sing-box/conf
ExecReload=/bin/kill -HUP $MAINPID
Restart=on-failure
RestartSec=15
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF

    cat > /etc/systemd/system/argo.service << 'EOF'
[Unit]
Description=Cloudflare Tunnel
After=network.target

[Service]
Type=simple
NoNewPrivileges=yes
TimeoutStartSec=0
ExecStart=/bin/true
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    if ! systemctl enable sing-box; then
        yellow "\n⚠ sing-box 设置开机自启失败，重启 VPS 后可能不会自动拉起服务，请检查：systemctl status sing-box\n"
    fi
    local sb_start_ok=true
    if ! systemctl start sing-box; then
        red "\n⚠ sing-box 服务启动命令执行失败，请检查：journalctl -u sing-box -n 50 --no-pager\n"
        sb_start_ok=false
    elif ! systemctl is-active sing-box &>/dev/null; then
        red "\n⚠ sing-box 服务未能进入运行状态，请检查：journalctl -u sing-box -n 50 --no-pager\n"
        sb_start_ok=false
    fi

    TUNNEL_FULLY_RESTORED=false

    if [ -f "${work_dir}/tunnel.yml" ]; then
        # 仅已配置固定隧道才 enable 开机自启；未配置时保留 /bin/true 占位 unit（不 enable/start），
        # 且 enable 必须在 rebuild 成功之后，否则重启后会拉起一个假服务。
        if _rebuild_argo_service_from_tunnel_yml; then
            if ! systemctl enable argo; then
                yellow "\n⚠ argo 设置开机自启失败，重启 VPS 后可能不会自动拉起隧道，请检查：systemctl status argo\n"
            fi
            systemctl daemon-reload
            systemctl restart argo
        fi
    fi

    $sb_start_ok && return 0
    return 1
}

# ── 根据 tunnel.yml 重建 argo.service（用于恢复备份场景）──
_rebuild_argo_service_from_tunnel_yml() {
    # 旧版 JSON 凭据模式（tunnel.yml 含 credentials-file）已不再支持
    if grep -q '^credentials-file:' "${work_dir}/tunnel.yml" 2>/dev/null; then
        yellow "检测到旧版 JSON 凭据模式的隧道配置，该模式已不再支持"
        yellow "请进入「Argo 隧道管理 → 配置固定隧道」改用 Token"
        TUNNEL_TOKEN_MODE=true
        return 1
    fi

    if [ ! -f "${work_dir}/argo_token" ]; then
        local argo_domain
        argo_domain=$(get_fixed_domain)
        yellow "检测到 Token 模式的隧道备份，域名：${argo_domain}"
        yellow "Token 文件缺失，请重新执行「Argo 隧道管理 → 配置固定隧道」输入 Token"
        TUNNEL_TOKEN_MODE=true
        return 1
    fi

    local argo_token
    argo_token=$(cat "${work_dir}/argo_token")
    cat > /etc/systemd/system/argo.service << EOF
[Unit]
Description=Cloudflare Tunnel
After=network.target

[Service]
Type=simple
NoNewPrivileges=yes
TimeoutStartSec=0
ExecStart=/etc/sing-box/argo tunnel --edge-ip-version auto --no-autoupdate --protocol $(get_argo_proto) run --token ${argo_token}
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
    TUNNEL_FULLY_RESTORED=true
    return 0
}

# ── 服务管理 ──────────────────────────────────────
manage_service() {
    local name="$1" action="$2"
    case "$action" in
        start)
            yellow "正在启动 ${name}…"
            systemctl daemon-reload
            systemctl start "$name"
            if systemctl is-active "$name" &>/dev/null; then
                green "${name} 已启动"
                return 0
            else
                red "${name} 启动失败"
                return 1
            fi
            ;;
        stop)
            yellow "正在停止 ${name}…"
            systemctl stop "$name"
            if ! systemctl is-active "$name" &>/dev/null; then
                green "${name} 已停止"
                return 0
            else
                red "${name} 停止失败"
                return 1
            fi
            ;;
        restart)
            yellow "正在重启 ${name}…"
            systemctl daemon-reload
            systemctl restart "$name"
            if systemctl is-active "$name" &>/dev/null; then
                green "${name} 已重启"
                return 0
            else
                red "${name} 重启失败"
                return 1
            fi
            ;;
    esac
}

start_singbox()  { manage_service "sing-box" "start"; }
stop_singbox()   { manage_service "sing-box" "stop";  }
restart_singbox(){ manage_service "sing-box" "restart"; }
start_argo()     { manage_service "argo" "start"; }
stop_argo()      { manage_service "argo" "stop";  }
restart_argo()   { manage_service "argo" "restart"; }

# ── 隧道工具 ──────────────────────────────────────
get_fixed_domain() {
    grep 'hostname:' "${work_dir}/tunnel.yml" 2>/dev/null \
        | head -1 | sed 's/.*hostname:[[:space:]]*//' | tr -d '[:space:]'
}

is_fixed_tunnel_configured() { [ -f "${work_dir}/tunnel.yml" ]; }

# cloudflared → CF 边缘的传输协议。文件缺失或内容非法时回落到 http2（即原有行为）
get_argo_proto() {
    local p
    p=$(cat "$argo_proto_file" 2>/dev/null)
    case "$p" in
        quic|http2|auto) echo "$p" ;;
        *) echo "http2" ;;
    esac
}

# ── 节点信息生成 ──────────────────────────────────
get_info() {
    yellow "\nIP 检测中，请稍候…\n"
    local server_ip node_prefix
    server_ip=$(curl -4 -sm3 ip.sb 2>/dev/null)
    [ -z "$server_ip" ] && server_ip=$(curl -4 -sm3 api.ipify.org 2>/dev/null)
    [ -z "$server_ip" ] && server_ip=$(curl -4 -sm3 ifconfig.me 2>/dev/null)
    [ -z "$server_ip" ] && { red "获取 IP 失败"; return 1; }
    node_prefix=$(get_node_name)

    if [ -f "${work_dir}/cf.env" ]; then
        local _cfip _cfport
        _cfip=$(grep  '^CFIP='   "${work_dir}/cf.env" | cut -d'=' -f2-)
        _cfport=$(grep '^CFPORT=' "${work_dir}/cf.env" | cut -d'=' -f2-)
        [ -n "$_cfip" ]   && CFIP="$_cfip"
        [ -n "$_cfport" ] && CFPORT="$_cfport"
    fi

    clear

    local hy2_port uuid hy2_password fingerprint
    hy2_port=$(jq -r '.inbounds[] | select(.type=="hysteria2") | .listen_port' "${conf_dir}/inbounds.json")
    uuid=$(jq -r '.inbounds[] | select(.tag=="vless-ws") | .users[0].uuid' "${conf_dir}/inbounds.json")
    hy2_password=$(jq -r '.inbounds[] | select(.type=="hysteria2") | .users[0].password' "${conf_dir}/inbounds.json")
    # 兼容旧配置（密码与UUID相同的历史配置）：若读取失败则回退使用 uuid
    if [ -z "$hy2_password" ] || [ "$hy2_password" = "null" ]; then
        hy2_password="$uuid"
    fi

    local hy2_extra
    hy2_extra=$(_hy2_link_extra)

    fingerprint=$(get_hy2_fingerprint)
    if [ -z "$fingerprint" ]; then
        red "证书读取失败，无法生成节点信息（请检查 ${work_dir}/cert.pem 是否存在）"
        return 1
    fi

    local vless_path
    vless_path=$(jq -r '.inbounds[] | select(.tag=="vless-ws") | .transport.path' "${conf_dir}/inbounds.json" \
        | sed 's|^/||')

    local argodomain=""
    is_fixed_tunnel_configured && argodomain=$(get_fixed_domain)

    if [ -z "$argodomain" ]; then
        yellow "未检测到固定隧道域名，VLESS 节点暂不可用，请先配置 Argo 固定隧道\n"
        cat > "${client_dir}" << EOF
hysteria2://${hy2_password}@${server_ip}:${hy2_port}?sni=bing.com&pinSHA256=${fingerprint}&alpn=h3${hy2_extra}#${node_prefix} hy2
EOF
    else
        green "\nArgo 域名：${argodomain}\n"

        local _port="${CFPORT:-443}"
        [[ "$_port" =~ ^[0-9]+$ ]] || _port="443"

        local encoded_path
        encoded_path="%2F${vless_path}%3Fed%3D2560"

        cat > "${client_dir}" << EOF
vless://${uuid}@${CFIP}:${_port}?encryption=none&security=tls&sni=${argodomain}&fp=chrome&type=ws&host=${argodomain}&path=${encoded_path}#${node_prefix} argo

hysteria2://${hy2_password}@${server_ip}:${hy2_port}?sni=bing.com&pinSHA256=${fingerprint}&alpn=h3${hy2_extra}#${node_prefix} hy2
EOF
    fi

    # 追加备用协议链接（TUIC / Reality / AnyTLS，未安装则跳过）
    append_extra_protocol_links "$server_ip" "$node_prefix"
    append_xhttp_argo_links "$node_prefix"

    echo ""
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        echo -e "\e[1;35m${line}\033[0m"
    done < "${client_dir}"
}

# ── 查看节点 ──────────────────────────────────────
check_nodes() {
    [ ! -f "${client_dir}" ] && { red "节点信息不存在，请先安装 sing-box"; return 1; }
    clear; echo ""
    green "=== 当前节点信息 ===\n"
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        echo -e "\e[1;35m${line}\033[0m\n"
        echo ""
    done < "${client_dir}"
}

# ── 大陆拦截 ──────────────────────────────────────
cn_block_manage() {
    check_singbox &>/dev/null
    [ $? -eq 2 ] && { yellow "sing-box 尚未安装！"; sleep 1; return 0; }

    local route_file="${conf_dir}/route.json"
    jq empty "$route_file" 2>/dev/null || { red "route.json 格式异常，请检查文件内容"; sleep 2; return 1; }
    local block_enabled=false
    jq -e '.route.rules[] | select(.rule_set[]? == "geosite-cn")' \
        "$route_file" >/dev/null 2>&1 && block_enabled=true

    clear; echo ""
    green "=== 大陆域名拦截管理 ===\n"
    $block_enabled && green "当前状态：已开启\n" || yellow "当前状态：未开启\n"
    green  "1. 开启大陆拦截"
    skyblue "---------------"
    red    "2. 关闭大陆拦截"
    skyblue "---------------"
    purple "0. 返回主菜单"
    skyblue "---------------"
    reading "请输入选择: " choice

    case "$choice" in
        1)
            if $block_enabled; then
                yellow "大陆拦截已开启，无需重复操作\n"; sleep 1; return 1
            fi
            if ! jq '
              del(.route.rules[] | select(.rule_set[]? == "geosite-cn")) |
              del(.route.rules[] | select(
                  .domain_regex? and .outbound == "direct" and
                  (.domain_regex[] | test("googleapis"))
              )) |
              del(.route.rule_set[] | select(.tag == "geosite-cn")) |
              .route.rule_set += [{"type":"remote","tag":"geosite-cn","format":"binary",
                "url":"https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-cn.srs",
                "download_detour":"direct"}] |
              .route.rules = [
                {"domain_regex":["^([a-zA-Z0-9_-]+\\.)*googleapis\\.cn$",
                  "^([a-zA-Z0-9_-]+\\.)*googleapis\\.com$",
                  "^([a-zA-Z0-9_-]+\\.)*gstatic\\.com$",
                  "^([a-zA-Z0-9_-]+\\.)*xn--ngstr-lra8j\\.com$"],
                 "outbound":"direct"},
                {"rule_set":["geosite-cn"],"outbound":"block"}
              ] + .route.rules
            ' "$route_file" | write_json_atomic "$route_file"; then
                red "配置写入失败"; sleep 2; return 0
            fi
            if restart_singbox; then
                green "\n大陆域名拦截已开启\n"
            else
                red "\n路由规则已写入，但 sing-box 重启失败，拦截可能未生效"
                red "请检查：journalctl -u sing-box -n 50 --no-pager\n"
            fi
            ;;
        2)
            if ! $block_enabled; then
                yellow "大陆拦截未开启\n"; sleep 1; return 1
            fi
            if ! jq '
              del(.route.rules[] | select(.rule_set[]? == "geosite-cn")) |
              del(.route.rules[] | select(
                  .domain_regex? and .outbound == "direct" and
                  (.domain_regex[] | test("googleapis"))
              )) |
              del(.route.rule_set[] | select(.tag == "geosite-cn"))
            ' "$route_file" | write_json_atomic "$route_file"; then
                red "配置写入失败"; sleep 2; return 0
            fi
            if restart_singbox; then
                green "\n大陆域名拦截已关闭\n"
            else
                red "\n路由规则已写入，但 sing-box 重启失败，请检查：journalctl -u sing-box -n 50 --no-pager\n"
            fi
            ;;
        0) return 1 ;;
        *) red "无效选项"; return 0 ;;
    esac
}

# ── 修改节点配置 ──────────────────────────────────
change_config() {
    check_singbox &>/dev/null
    [ $? -eq 2 ] && { yellow "sing-box 尚未安装！"; sleep 1; return 0; }

    local inbounds_file="${conf_dir}/inbounds.json"
    local sb_status
    sb_status=$(check_singbox 2>&1)

    clear; echo ""
    green "=== 修改节点配置 === sing-box: ${sb_status}\n"
    green  "1. 修改 UUID"
    green  "2. 修改 Hysteria2 端口"
    green  "3. 修改 VLESS-Argo 端口"
    green  "4. 修改 CF 优选域名/IP"
    green  "5. Hysteria2 混淆 / 端口跳跃"
    purple "0. 返回主菜单"
    skyblue "------------"
    reading "请输入选择: " choice

    case "$choice" in
        1)
            reading "\n请输入新的 UUID（回车随机生成）: " new_uuid
            [ -z "$new_uuid" ] && new_uuid=$(cat /proc/sys/kernel/random/uuid)
            if [[ -n "$new_uuid" ]] && \
               ! [[ "$new_uuid" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
                red "UUID 格式不合法"; sleep 1; return 0
            fi
            # 仅修改 Argo VLESS 的 UUID 和 path（按 tag 精确匹配，避免误改 Reality 的 vless inbound）
            local _uuid_bak
            _uuid_bak=$(mktemp) && cp "$inbounds_file" "$_uuid_bak" || { red "备份配置文件失败，已取消"; sleep 2; return 0; }
            if ! jq --arg u "$new_uuid" --arg p "/${new_uuid}-vless" '
                (.inbounds[] | select(.tag=="vless-ws") | .users[] | .uuid) = $u |
                (.inbounds[] | select(.tag=="vless-ws") | .transport.path) = $p
            ' "$inbounds_file" | write_json_atomic "$inbounds_file"; then
                rm -f "$_uuid_bak"
                red "配置文件写入失败，请检查！"; sleep 2; return 0
            fi
            if restart_singbox; then
                rm -f "$_uuid_bak"
                get_info
                green "\nUUID 已修改为：${new_uuid}\n"
            else
                yellow "sing-box 重启失败，正在回滚 UUID 配置…"
                mv "$_uuid_bak" "$inbounds_file"
                if restart_singbox; then
                    red "\n已回滚到修改前的 UUID，请排查后重试\n"
                else
                    red "\n回滚后服务仍未启动，请检查：journalctl -u sing-box -n 50 --no-pager\n"
                fi
            fi
            ;;

       2)
            local old_port
            old_port=$(jq -r '.inbounds[] | select(.type=="hysteria2") | .listen_port' "$inbounds_file")
            reading "\n请输入新的 Hysteria2 端口（回车随机生成）: " new_port
            if [ -z "$new_port" ]; then
                new_port=$(pick_free_udp_port)
            else
                if ! [[ "$new_port" =~ ^[1-9][0-9]*$ ]] || (( new_port < 1 || new_port > 65535 )); then
                    red "端口无效（1-65535，不含前导零）"; sleep 1; return 0
                fi
                # 端口和当前自己正在用的端口相同时跳过占用检查，否则用户想
                # 确认/改回原端口会被自己服务正在监听的端口挡住
                if [ "$new_port" != "$old_port" ] && _port_in_use "$new_port" udp; then
                    red "端口 ${new_port} 已被占用，请换一个"; sleep 1; return 0
                fi
            fi
            local _hy2_bak
            _hy2_bak=$(mktemp) && cp "$inbounds_file" "$_hy2_bak" || { red "备份配置文件失败，已取消"; sleep 2; return 0; }
            if ! jq --argjson p "$new_port" \
                '(.inbounds[] | select(.type=="hysteria2") | .listen_port) = $p' \
                "$inbounds_file" | write_json_atomic "$inbounds_file"; then
                rm -f "$_hy2_bak"
                red "配置写入失败"; sleep 1; return 0
            fi
            # 用统一的 remove_port/allow_port（而非手动摘 DROP 再插回），
            # 天然兼容 ufw 场景，且自带持久化，避免和防火墙状态不一致
            if [ -n "$old_port" ] && [ "$old_port" != "null" ] && [ "$old_port" != "$new_port" ]; then
                remove_port "${old_port}/udp"
            fi
            allow_port "${new_port}/udp"

            if restart_singbox; then
                rm -f "$_hy2_bak"
                # 端口跳跃的 REDIRECT 目标是 hy2 端口，端口变了必须重建
                [ -f "$hy2_hop_file" ] && hy2_hop_apply
                get_info
                green "\nHysteria2 端口已修改为：${new_port}\n"
            else
                yellow "sing-box 重启失败，正在回滚端口配置…"
                mv "$_hy2_bak" "$inbounds_file"
                # 恢复防火墙规则
                remove_port "${new_port}/udp"
                [ -n "$old_port" ] && [ "$old_port" != "null" ] && [ "$old_port" != "$new_port" ] && allow_port "${old_port}/udp"
                if restart_singbox; then
                    red "\n已回滚到端口 ${old_port}，请排查后重试\n"
                else
                    red "\n回滚后服务仍未启动，请检查：journalctl -u sing-box -n 50 --no-pager\n"
                fi
            fi
            ;;
        3)
            local old_port
            old_port=$(jq -r '.inbounds[] | select(.tag=="vless-ws") | .listen_port' "$inbounds_file")
            reading "\n请输入新的 VLESS-Argo 端口（回车随机生成）: " new_port
            [ -z "$new_port" ] && new_port=$(pick_free_tcp_port)
            if ! [[ "$new_port" =~ ^[1-9][0-9]*$ ]] || (( new_port < 1 || new_port > 65535 )); then
                red "端口无效（1-65535，不含前导零）"; sleep 1; return 0
            fi
            # 端口和当前自己正在用的端口相同时跳过占用检查，否则用户想
            # 确认/改回原端口会被自己服务正在监听的端口挡住
            if [ "$new_port" != "$old_port" ] && _port_in_use "$new_port" tcp; then
                red "端口 ${new_port} 已被占用，请换一个"; sleep 1; return 0
            fi

            # Token 模式下，本地端口和 Cloudflare 面板里的后端配置是分离的，
            # 脚本无法同步修改面板侧，必须用户手动去面板改，
            # 因此这里在写入配置前先强制确认，避免节点静默失效。
            local _has_tunnel=false
            is_fixed_tunnel_configured && _has_tunnel=true

            if $_has_tunnel; then
                yellow "\n⚠ 本地端口修改后，还需要手动前往 Cloudflare 面板"
                yellow "将该隧道 WS 规则的后端端口（Public Hostname → Service）改为 ${new_port}"
                yellow "在改完面板配置之前，VLESS 节点会连接失败\n"
                reading "是否已确认要继续修改本地端口？(y/n): " confirm_token
                if [[ "$confirm_token" != [yY] ]]; then
                    purple "已取消端口修改\n"; sleep 1; return 0
                fi
            fi

            local _vless_bak
            _vless_bak=$(mktemp) && cp "$inbounds_file" "$_vless_bak" || { red "备份配置文件失败，已取消"; sleep 2; return 0; }

            if ! jq --argjson p "$new_port" \
                '(.inbounds[] | select(.tag=="vless-ws") | .listen_port) = $p' \
                "$inbounds_file" | write_json_atomic "$inbounds_file"; then
                rm -f "$_vless_bak"
                red "配置写入失败"; sleep 1; return 0
            fi

            $_has_tunnel && yellow "⚠ 请立即前往 Cloudflare 面板将后端端口改为 ${new_port}，否则节点无法连接"
            if restart_singbox; then
                if restart_argo; then
                    rm -f "$_vless_bak"
                    get_info
                    green "\nVLESS-Argo 端口已修改为：${new_port}\n"
                else
                    # sing-box 重启成功但 argo 隧道重启失败：新端口对隧道来说是"半生效"状态，
                    # 节点立即不可用，这里把 inbounds.json 恢复到旧端口并重启，尽量拉回改动前的可用状态。
                    yellow "sing-box 已重启，但 argo 隧道重启失败，正在回滚端口配置…"
                    mv "$_vless_bak" "$inbounds_file"
                    if restart_singbox; then
                        if restart_argo; then
                            red "\n已回滚到端口 ${old_port}，argo 隧道已恢复，请排查后重试\n"
                        else
                            red "\n已回滚到端口 ${old_port}，但 argo 隧道仍未能重启，请检查：journalctl -u argo -n 50 --no-pager\n"
                        fi
                    else
                        red "\n回滚后 sing-box 仍未启动，请检查：journalctl -u sing-box -n 50 --no-pager\n"
                    fi
                fi
            else
                yellow "sing-box 重启失败，正在回滚端口配置…"
                mv "$_vless_bak" "$inbounds_file"
                if restart_singbox; then
                    red "\n已回滚到端口 ${old_port}，请排查后重试\n"
                else
                    red "\n回滚后服务仍未启动，请检查：journalctl -u sing-box -n 50 --no-pager\n"
                fi
            fi
            ;;

        4)
            clear
            green "1: ct.877774.xyz  2: cf.877774.xyz  3: cloudflare-ech.com  4: www.visa.com.sg\n"
            reading "请输入优选域名或 IP[:端口]（回车默认 cloudflare-ech.com）: " input
            local cfip cfport
            case "$input" in
                ""|"3") cfip="cloudflare-ech.com"; cfport="443" ;;
                "1")    cfip="ct.877774.xyz";      cfport="443" ;;
                "2")    cfip="cf.877774.xyz";      cfport="443" ;;
                "4")    cfip="www.visa.com.sg";    cfport="443" ;;
                *)
                    if [[ "$input" =~ : ]]; then
                        cfip="${input%%:*}"; cfport="${input##*:}"
                        if ! [[ "$cfport" =~ ^[1-9][0-9]*$ ]] || (( cfport > 65535 )); then
                            cfport="443"
                        fi
                        # 若用户输入类似 ":8080" 这种，冒号前为空，cfip 会被解析成空字符串，
                        # 写入 CFIP= 空值会破坏 Argo 域名/IP 解析配置，此处兜底回退默认值
                        [ -z "$cfip" ] && cfip="cloudflare-ech.com"
                    else
                        cfip="$input"; cfport="443"
                    fi
                    ;;
            esac
            if ! _write_cf_env_key CFIP "$cfip" || ! _write_cf_env_key CFPORT "$cfport"; then
                red "\nCF 优选写入失败，请检查 ${work_dir}/cf.env 权限或磁盘空间\n"
                return 0
            fi
            get_info
            green "\nCF 优选已更新为：${cfip}:${cfport}\n"
            ;;

        5) manage_hy2_ext; return 1 ;;
        0) return 1 ;;
        *) red "无效选项！"; return 0 ;;
    esac
}
# =========================================================
# 备用协议模块：TUIC v5 / VLESS-Reality / AnyTLS
# 依赖主脚本已定义：work_dir conf_dir client_dir backup_dir
#                    red/green/yellow/purple/skyblue/reading
#                    command_exists allow_port remove_port
#                    pick_free_udp_port pick_free_tcp_port
#                    get_node_name restart_singbox check_singbox
# =========================================================

protocols_list="${work_dir}/protocols.list"
reality_key_file="${work_dir}/reality.key"

# 协议元信息：tag → 中文名 / 传输层
declare -A EXTRA_PROTO_NAME=(
    [tuic]="TUIC v5"
    [reality]="VLESS-Reality"
    [anytls]="AnyTLS"
)
declare -A EXTRA_PROTO_TRANSPORT=(
    [tuic]="udp"
    [reality]="tcp"
    [anytls]="tcp"
)
# 固定展示顺序（bash 关联数组无序，遍历要用这个）
EXTRA_PROTO_ORDER=(tuic reality anytls)

# ── 协议清单读写 ──────────────────────────────────
_ensure_protocols_list() {
    mkdir -p "${work_dir}"
    [ -f "$protocols_list" ] || touch "$protocols_list"
}

is_protocol_installed() {
    local tag="$1"
    _ensure_protocols_list
    grep -qxF "$tag" "$protocols_list" 2>/dev/null
}

_mark_protocol_installed() {
    local tag="$1"
    _ensure_protocols_list
    is_protocol_installed "$tag" || echo "$tag" >> "$protocols_list"
}

# 从文件里删除与给定字符串完全匹配的行（原子写入，mktemp 失败则静默跳过）
# 用法：_remove_line_from_file <file> <line>
_remove_line_from_file() {
    local file="$1" line="$2" tmp
    tmp=$(mktemp) || return 1
    grep -vxF "$line" "$file" > "$tmp" 2>/dev/null
    mv "$tmp" "$file"
}

_mark_protocol_removed() {
    local tag="$1"
    _ensure_protocols_list
    _remove_line_from_file "$protocols_list" "$tag"
}

# ── inbounds.json 读写工具（复用主脚本 jq 风格） ──
_add_inbound_json() {
    # $1 = 新 inbound 的 JSON 字符串
    local new_inbound="$1"
    jq --argjson nb "$new_inbound" '.inbounds += [$nb]' \
        "${conf_dir}/inbounds.json" | write_json_atomic "${conf_dir}/inbounds.json"
}

_remove_inbound_json() {
    local tag="$1"
    jq --arg t "$tag" '.inbounds |= map(select(.tag != $t))' \
        "${conf_dir}/inbounds.json" | write_json_atomic "${conf_dir}/inbounds.json"
}

# ── Reality 密钥对：生成一次、持久化，重装时复用 ──
_ensure_reality_keypair() {
    if [ -s "$reality_key_file" ]; then
        return 0
    fi
    if [ ! -x "${work_dir}/sing-box" ]; then
        red "sing-box 二进制不存在，无法生成 Reality 密钥对"
        return 1
    fi
    local out priv pub
    out=$("${work_dir}/sing-box" generate reality-keypair 2>/dev/null)
    priv=$(awk -F': ' '/PrivateKey/{print $2}' <<< "$out")
    pub=$(awk -F': ' '/PublicKey/{print $2}'  <<< "$out")
    if [ -z "$priv" ] || [ -z "$pub" ]; then
        red "生成 Reality 密钥对失败"
        return 1
    fi
    printf '%s\n%s\n' "$priv" "$pub" > "$reality_key_file"
    chmod 600 "$reality_key_file"
}

_reality_private_key() { sed -n '1p' "$reality_key_file" 2>/dev/null; }
_reality_public_key()  { sed -n '2p' "$reality_key_file" 2>/dev/null; }

# ── short_id：8 位十六进制，生成一次持久化到清单同目录 ──
_reality_short_id_file="${work_dir}/reality.shortid"
_ensure_reality_shortid() {
    if [ -s "$_reality_short_id_file" ]; then
        return 0
    fi
    openssl rand -hex 4 > "$_reality_short_id_file"
    chmod 600 "$_reality_short_id_file"
}
_reality_short_id() { cat "$_reality_short_id_file" 2>/dev/null; }

# =========================================================
# acme 证书配置：TUIC / AnyTLS 共用
# 优先用 cf.env 里已保存的 CF_ACME_TOKEN / CF_ACME_DOMAIN；
# 没有则询问一次是否设置；用户选择跳过则回退自签证书 + insecure
# =========================================================
_read_cf_env_key() {
    local key="$1"
    [ -f "${work_dir}/cf.env" ] || return 1
    grep "^${key}=" "${work_dir}/cf.env" | cut -d'=' -f2-
}

_write_cf_env_key() {
    local key="$1" val="$2"
    _ensure_protocols_list  # 顺带确保 work_dir 存在
    touch "${work_dir}/cf.env"
    # 不用 sed 行内替换：Token 含 & 或 | 时会损坏写入；改用 grep 过滤旧行 + 追加新行，任意字符都安全。
    local tmp
    tmp=$(mktemp)
    if [ -z "$tmp" ]; then
        red "临时文件创建失败（如 /tmp 空间不足），${key} 未写入"
        return 1
    fi
    grep -v "^${key}=" "${work_dir}/cf.env" > "$tmp" 2>/dev/null
    echo "${key}=${val}" >> "$tmp"
    if ! mv "$tmp" "${work_dir}/cf.env"; then
        red "写入 ${work_dir}/cf.env 失败，${key} 未生效"
        rm -f "$tmp"
        return 1
    fi
    chmod 600 "${work_dir}/cf.env"
}

# 返回值：0 = 已配置 acme（供调用方读取 CF_ACME_TOKEN/CF_ACME_DOMAIN）
#         1 = 用户选择跳过，使用自签证书
ensure_acme_config() {
    local token zone_id domain acme_choice
    token=$(_read_cf_env_key CF_ACME_TOKEN)
    domain=$(_read_cf_env_key CF_ACME_DOMAIN)
    zone_id=$(_read_cf_env_key CF_ACME_ZONE_ID)
    # 三项（token/domain/zone_id）齐全才算"已保存完整配置"（旧版本只存两项）。
    # 即便齐全也不静默 return："是否用 acme"与"是否复用凭证"是两件事，先让用户在 1/2 选，选 acme 后再问是否复用。
    local has_saved_cfg=false
    [ -n "$token" ] && [ -n "$domain" ] && [ -n "$zone_id" ] && has_saved_cfg=true

    # 本函数在 _resolve_protocol_cert 的 $(...) 中被调用，stdout 会被当作返回值捕获，
    # 所以所有给人看的提示一律 >&2（reading 系列自行捕获，不受影响）。
    echo "" >&2
    purple "该协议需要 TLS 证书。可选择：\n" >&2
    skyblue "1. 使用 acme 自动申请真实证书（需域名 + Cloudflare API Token/Zone ID，DNS 记录须为“仅 DNS”不走代理）" >&2
    skyblue "2. 使用自签证书（客户端需 insecure=1 跳过验证，配置更快）" >&2
    reading "请选择 (1/2，回车默认 2): " acme_choice

    if [ "$acme_choice" != "1" ]; then
        return 1
    fi

    if $has_saved_cfg; then
        # 已保存完整配置时静默复用；如需换域名/Token，用管理菜单"e. 清除 acme 配置"后重新添加。
        green "检测到已保存的 acme 配置（域名：${domain}），自动复用" >&2
        return 0
    fi

    reading "请输入用于该协议的子域名（如 node1.yourdomain.com，需已在 Cloudflare 解析到本机 IP 且为“仅 DNS”）: " domain
    if [ -z "$domain" ]; then
        yellow "域名为空，回退使用自签证书" >&2
        return 1
    fi
    if ! [[ "$domain" =~ ^[A-Za-z0-9._-]+\.[A-Za-z]{2,}$ ]]; then
        yellow "域名格式不合法，回退使用自签证书" >&2
        return 1
    fi
    reading "请输入 Cloudflare API Token（Zone:DNS:Edit 权限，仅作用于该域名）: " token
    if [ -z "$token" ]; then
        yellow "Token 为空，回退使用自签证书" >&2
        return 1
    fi
    echo "" >&2
    yellow "acme.sh 需要 Zone ID 才能定位到具体域名（Cloudflare 后台该域名的 Overview 页面右侧“API”栏可查看）" >&2
    reading "请输入 Cloudflare Zone ID: " zone_id
    if [ -z "$zone_id" ]; then
        yellow "Zone ID 为空，回退使用自签证书" >&2
        return 1
    fi

    if ! _write_cf_env_key CF_ACME_TOKEN "$token" || \
       ! _write_cf_env_key CF_ACME_DOMAIN "$domain" || \
       ! _write_cf_env_key CF_ACME_ZONE_ID "$zone_id"; then
        red "acme 配置写入失败，回退使用自签证书" >&2
        return 1
    fi
    green "acme 配置已保存（${work_dir}/cf.env，权限 600）" >&2
    return 0
}

# =========================================================
# acme.sh 证书申请：TUIC / AnyTLS 共用
# 不用 sing-box 内置 ACME：当时 1.13 的 DNS-01 传播检测在纯 IPv4 环境下会失败。
# 证书以 certificate_path/key_path 接入，文件变化时 sing-box 自动重载，续期无需重启。
# =========================================================
# 写死 /root 路径（脚本已强制 root），不依赖 $HOME，避免拼出错误路径。
_acme_sh_bin="/root/.acme.sh/acme.sh"

_ensure_acme_sh_installed() {
    # 标记文件：记录"默认 cron 清理"是否做过。不能只看 acme.sh 可执行文件是否存在——
    # 它可能是旧版本脚本或其他项目装的，从未清理过默认 cron。
    local _acme_cron_cleaned_flag="${work_dir}/.acme_default_cron_cleaned"

    if [ -x "$_acme_sh_bin" ]; then
        if [ ! -f "$_acme_cron_cleaned_flag" ]; then
            _acme_sh_clean_default_cron
            touch "$_acme_cron_cleaned_flag" 2>/dev/null
        fi
        return 0
    fi
    yellow "首次使用 acme.sh，正在安装…" >&2
    # 不传 email：官方默认即为空；用 hostname -f 拼的邮箱常不合法（如 acme@74），CA 可能拒绝注册。
    local _acme_installer _acme_install_log
    _acme_installer=$(mktemp)
    _acme_install_log=$(mktemp)
    if ! curl -fsSL https://get.acme.sh -o "$_acme_installer" 2>/dev/null; then
        red "acme.sh 安装脚本下载失败，请检查网络" >&2
        rm -f "$_acme_installer" "$_acme_install_log"
        return 1
    fi
    # HOME=/root：安装器按 $HOME 决定安装目录，须与脚本写死的 /root/.acme.sh 一致。
    # 不传 --nocron：install.sh 对长参数有已知解析 bug（"--nocron" 变 "----nocron"，acme.sh issue #3683），
    # 故不传任何长参数，装完后手动删除其自动创建的系统级 crontab，效果等价。
    if ! HOME=/root sh "$_acme_installer" >"$_acme_install_log" 2>&1; then
        red "acme.sh 安装失败，详情：" >&2
        tail -n 20 "$_acme_install_log" >&2
        rm -f "$_acme_installer" "$_acme_install_log"
        return 1
    fi
    rm -f "$_acme_installer"
    if [ ! -x "$_acme_sh_bin" ]; then
        red "acme.sh 安装后未找到可执行文件：${_acme_sh_bin}" >&2
        red "安装脚本输出（可能提示了实际安装位置）：" >&2
        tail -n 20 "$_acme_install_log" >&2
        rm -f "$_acme_install_log"
        return 1
    fi
    rm -f "$_acme_install_log"
    _acme_sh_clean_default_cron
    touch "$_acme_cron_cleaned_flag" 2>/dev/null
    green "acme.sh 安装完成" >&2
    return 0
}

# install.sh 默认写入的系统级 crontab 使用默认 --home，读不到本脚本的自定义 --home（${work_dir}/.acme.sh），属无效任务，装完后清掉。
# 必须用 _crontab_remove_matching（安全函数，原因见其注释），不能直接 crontab -l | grep -v | crontab -。
# 匹配串用 acme.sh 的完整路径（$_acme_sh_bin --cron），不用粗粒度的 "acme.sh --cron"，以免误删机器上其他 acme.sh 实例的续期任务。
_acme_sh_clean_default_cron() {
    command -v crontab >/dev/null 2>&1 || return 0
    _crontab_remove_matching "$_acme_sh_bin --cron"
}

# 为指定域名申请证书，成功后把证书/私钥安装到 ${work_dir}/acme/<domain>/{cert.pem,key.pem}
# 供 inbound 的 certificate_path/key_path 直接引用。
# 用法：_acme_sh_issue_cert <domain>
_acme_sh_issue_cert() {
    local domain="$1"
    local token zone_id
    token=$(_read_cf_env_key CF_ACME_TOKEN)
    zone_id=$(_read_cf_env_key CF_ACME_ZONE_ID)
    if [ -z "$token" ] || [ -z "$zone_id" ]; then
        red "未找到 acme Cloudflare Token/Zone ID 配置" >&2
        return 1
    fi

    _ensure_acme_sh_installed || return 1

    local cert_dir="${work_dir}/acme/${domain}"
    mkdir -p "$cert_dir"

    # 每次签发前显式 --set-default-ca letsencrypt（幂等）：account.conf 一旦存在，命令行 --server 不再覆盖其中记录的 CA，
    # 新版 acme.sh 可能仍先走默认的 ZeroSSL。
    "$_acme_sh_bin" --set-default-ca --server letsencrypt \
        --home "${work_dir}/.acme.sh" >>"${work_dir}/acme.log" 2>&1

    # 已有证书且未接近过期（acme.sh --issue 对已存在且未到期的证书会直接跳过重复申请，
    # 幂等，可放心重复调用）
    if CF_Token="$token" CF_Zone_ID="$zone_id" \
        "$_acme_sh_bin" --issue --dns dns_cf -d "$domain" --server letsencrypt \
        --home "${work_dir}/.acme.sh" >>"${work_dir}/acme.log" 2>&1; then
        : # 申请成功或证书仍在有效期内被跳过，均视为成功
    else
        local ret=$?
        # acme.sh 对"证书未到期无需续期"返回码为 2，不是失败
        if [ "$ret" -ne 2 ]; then
            red "acme.sh 证书申请失败，详情见 ${work_dir}/acme.log" >&2
            return 1
        fi
    fi

    if ! CF_Token="$token" CF_Zone_ID="$zone_id" \
        "$_acme_sh_bin" --install-cert -d "$domain" \
        --home "${work_dir}/.acme.sh" \
        --key-file "${cert_dir}/key.pem" \
        --fullchain-file "${cert_dir}/cert.pem" \
        --reloadcmd "true" >>"${work_dir}/acme.log" 2>&1; then
        red "acme.sh 证书安装失败，详情见 ${work_dir}/acme.log" >&2
        return 1
    fi

    if [ ! -s "${cert_dir}/cert.pem" ] || [ ! -s "${cert_dir}/key.pem" ]; then
        red "证书文件未正确生成：${cert_dir}" >&2
        return 1
    fi

    green "acme.sh 证书已就绪：${cert_dir}（自动续期由 acme.sh 自带 cron 处理）" >&2

    _ensure_acme_sync_cron "$domain"
    return 0
}

# 在 acme.sh 自带 reloadcmd 之外加两道保险：
# 1) 续期检查：安装脚本默认生成的 --cron 指向默认 --home，读不到本脚本的自定义 --home，实际不会续期；
#    装完后已清掉那条无效任务，所以仍需另注册一条指向正确 --home 的 --cron。
# 2) 证书同步：部分环境下续期后不会重新执行 install-cert，导致 sing-box 一直用旧证书；
#    每天主动 install-cert 一次，强制同步到 certificate_path。
_ensure_acme_sync_cron() {
    local domain="$1"

    # 1) 续期检查任务：--home 目录级别只注册一次，覆盖所有域名。
    #    两条 cron 都带 [ -d work_dir ] || exit 0 守卫：keep 模式卸载会保留 cron，若用户不重装则避免永久每天报错。
    local renew_marker="# sing-box-extra-protocols acme renew-check"
    if ! crontab -l 2>/dev/null | grep -qF "$renew_marker"; then
        local renew_cmd="[ -d '${work_dir}' ] || exit 0; '${_acme_sh_bin}' --cron --home '${work_dir}/.acme.sh' >>'${work_dir}/acme.log' 2>&1"
        _crontab_append_line "33 3 * * * ${renew_cmd} ${renew_marker}" \
            || yellow "读取现有 crontab 失败，已跳过本次续期检查任务注册（不会清空现有任务，可稍后重试）"
    fi

    # 2) 证书同步任务：按域名单独注册（不同协议若共用同一域名，第二次调用会因 marker 已存在而跳过）
    local sync_marker="# sing-box-extra-protocols acme sync: ${domain}"
    if crontab -l 2>/dev/null | grep -qF "$sync_marker"; then
        return 0
    fi
    local cert_dir="${work_dir}/acme/${domain}"
    local sync_cmd="[ -d '${work_dir}' ] || exit 0; CF_Token=\$(grep '^CF_ACME_TOKEN=' '${work_dir}/cf.env' | cut -d'=' -f2-) CF_Zone_ID=\$(grep '^CF_ACME_ZONE_ID=' '${work_dir}/cf.env' | cut -d'=' -f2-) '${_acme_sh_bin}' --install-cert -d '${domain}' --home '${work_dir}/.acme.sh' --key-file '${cert_dir}/key.pem' --fullchain-file '${cert_dir}/cert.pem' --reloadcmd true >>'${work_dir}/acme.log' 2>&1"
    _crontab_append_line "17 4 * * * ${sync_cmd} ${sync_marker}" \
        || yellow "读取现有 crontab 失败，已跳过本次证书同步任务注册（不会清空现有任务，可稍后重试）"
}

# =========================================================
# 协议凭证存档：删除协议时不清除，重新添加时可选择复用，
# 避免每次删除+重装都要在客户端重新导入链接（UUID/密码/端口全变）。
# 存档路径：${work_dir}/protocol_creds/<tag>.json
# =========================================================
_creds_dir="${work_dir}/protocol_creds"

_ensure_creds_dir() {
    mkdir -p "$_creds_dir"
}

# 用法：_save_protocol_creds <tag> <json字符串>
_save_protocol_creds() {
    local tag="$1" json="$2"
    _ensure_creds_dir
    echo "$json" > "${_creds_dir}/${tag}.json"
    chmod 600 "${_creds_dir}/${tag}.json"
}

# 用法：_read_protocol_creds <tag>；无存档时输出为空，调用方需自行判断
_read_protocol_creds() {
    local tag="$1"
    [ -s "${_creds_dir}/${tag}.json" ] && cat "${_creds_dir}/${tag}.json"
}

# 询问是否复用旧凭证；仅存档存在时才问，否则静默返回 1（走新生成分支）
# 返回 0 = 复用（调用方自行 _read_protocol_creds），1 = 重新生成
# 批量添加时存档存在即静默复用（有存档说明用户要保留节点身份）；要重新生成，用管理菜单"c. 清除旧配置存档"。
_ask_reuse_creds() {
    local tag="$1" proto_name="$2"
    local old_json
    old_json=$(_read_protocol_creds "$tag")
    [ -z "$old_json" ] && return 1
    green "检测到 ${proto_name} 之前的配置（UUID/密码/端口），自动复用" >&2
    return 0
}

# 校验旧凭证存档字段是否合法：非空、非 JSON null 字面量
# 用法：_creds_field_valid "$val" 或 _creds_field_valid "$val" port（端口额外校验数字范围）
# 返回 0 = 合法，1 = 非法（调用方应回退为重新生成）
_creds_field_valid() {
    local val="$1" kind="$2"
    [ -z "$val" ] && return 1
    [ "$val" = "null" ] && return 1
    if [ "$kind" = "port" ]; then
        [[ "$val" =~ ^[0-9]+$ ]] || return 1
        (( val >= 1 && val <= 65535 )) || return 1
    fi
    return 0
}

# =========================================================
# _resolve_protocol_cert：TUIC/AnyTLS 共用的证书获取逻辑
# 优先 acme.sh 申请真实证书；失败或未配置则回退复用自签 cert.pem / private.key
# 用法：acme_domain=$(_resolve_protocol_cert)
#   返回 0 → acme 可用，stdout 为证书域名；1 → 回退自签（stdout 为空）；2 → 都不可用，调用方应报错 return 1
# 批量添加（如勾选 "13"）时两个协议的 acme/自签选择必然相同，结果缓存到 _protocol_cert_cache_file；
# 必须用文件而非变量：本函数经 $(...) 调用，子 shell 里的变量赋值传不回父 shell。
# select_extra_protocols 每次进入批量循环前删除该文件。
# =========================================================
_resolve_protocol_cert() {
    if [ -n "$_protocol_cert_cache_file" ] && [ -f "$_protocol_cert_cache_file" ]; then
        local cached_rc cached_domain
        cached_rc=$(sed -n '1p' "$_protocol_cert_cache_file")
        cached_domain=$(sed -n '2p' "$_protocol_cert_cache_file")
        [ -n "$cached_domain" ] && echo "$cached_domain"
        return "$cached_rc"
    fi
    local acme_domain
    if ensure_acme_config; then
        acme_domain=$(_read_cf_env_key CF_ACME_DOMAIN)
        # 先于 inbound 写入就申请证书，失败直接中止，避免 sing-box 启动时才发现拿不到证书而反复重启（并触发 CA 限流）。
        if _acme_sh_issue_cert "$acme_domain"; then
            echo "$acme_domain"
            [ -n "$_protocol_cert_cache_file" ] && printf '0\n%s\n' "$acme_domain" > "$_protocol_cert_cache_file"
            return 0
        fi
        yellow "acme 证书申请失败，回退使用自签证书" >&2
    fi
    if [ -f "${work_dir}/cert.pem" ] && [ -f "${work_dir}/private.key" ]; then
        [ -n "$_protocol_cert_cache_file" ] && printf '1\n\n' > "$_protocol_cert_cache_file"
        return 1
    fi
    [ -n "$_protocol_cert_cache_file" ] && printf '2\n\n' > "$_protocol_cert_cache_file"
    return 2
}

# =========================================================
# add_protocol_tuic：生成 TUIC v5 inbound
# 优先 acme.sh 申请真实证书；否则回退复用现有自签 cert.pem / private.key
# =========================================================
add_protocol_tuic() {
    if is_protocol_installed tuic; then
        yellow "TUIC 已安装，跳过"
        return 0
    fi

    local use_acme=false acme_domain
    acme_domain=$(_resolve_protocol_cert)
    case $? in
        0) use_acme=true ;;
        1) : ;;
        *) red "未找到证书文件，请先安装 sing-box 主体（VLESS+Hysteria2）"; return 1 ;;
    esac

    local port uuid password
    if _ask_reuse_creds tuic "TUIC v5"; then
        local old_json
        old_json=$(_read_protocol_creds tuic)
        uuid=$(jq -r '.uuid' <<< "$old_json")
        password=$(jq -r '.password' <<< "$old_json")
        port=$(jq -r '.port' <<< "$old_json")
        if ! _creds_field_valid "$uuid" \
           || ! _creds_field_valid "$password" \
           || ! _creds_field_valid "$port" port; then
            yellow "旧配置存档已损坏，改为生成全新配置"
            port=$(pick_free_udp_port) || { red "无法分配空闲 UDP 端口"; return 1; }
            uuid=$(cat /proc/sys/kernel/random/uuid)
            password=$(openssl rand -hex 16)
        else
            # 旧端口若已被占用（比如期间装了别的服务），自动换新端口，不阻塞流程
            if _port_in_use "$port" udp; then
                yellow "旧端口 ${port} 已被占用，自动分配新端口"
                port=$(pick_free_udp_port) || { red "无法分配空闲 UDP 端口"; return 1; }
            fi
            green "已复用 TUIC 旧配置（UUID/密码不变，客户端链接可能仅端口变化）"
        fi
    else
        port=$(pick_free_udp_port) || { red "无法分配空闲 UDP 端口"; return 1; }
        uuid=$(cat /proc/sys/kernel/random/uuid)
        password=$(openssl rand -hex 16)
    fi

    local inbound
    if $use_acme; then
        inbound=$(jq -n \
            --argjson port "$port" \
            --arg uuid "$uuid" \
            --arg pass "$password" \
            --arg domain "$acme_domain" \
            --arg cert "${work_dir}/acme/${acme_domain}/cert.pem" \
            --arg key  "${work_dir}/acme/${acme_domain}/key.pem" \
            '{
                type: "tuic",
                tag: "tuic",
                listen: "0.0.0.0",
                listen_port: $port,
                users: [{uuid: $uuid, password: $pass}],
                congestion_control: "bbr",
                tls: {
                    enabled: true,
                    server_name: $domain,
                    alpn: ["h3"],
                    certificate_path: $cert,
                    key_path: $key
                }
            }')
    else
        inbound=$(jq -n \
            --argjson port "$port" \
            --arg uuid "$uuid" \
            --arg pass "$password" \
            --arg cert "${work_dir}/cert.pem" \
            --arg key  "${work_dir}/private.key" \
            '{
                type: "tuic",
                tag: "tuic",
                listen: "0.0.0.0",
                listen_port: $port,
                users: [{uuid: $uuid, password: $pass}],
                congestion_control: "bbr",
                tls: {
                    enabled: true,
                    alpn: ["h3"],
                    certificate_path: $cert,
                    key_path: $key
                }
            }')
    fi

    _add_inbound_json "$inbound" || { red "写入 TUIC 配置失败"; return 1; }
    allow_port "${port}/udp"
    _mark_protocol_installed tuic
    _save_protocol_creds tuic "$(jq -n --arg u "$uuid" --arg p "$password" --argjson port "$port" \
        '{uuid: $u, password: $p, port: $port}')"
    if $use_acme; then
        echo "tuic" >> "${work_dir}/protocols_acme.list"
        green "TUIC v5 已添加，端口：${port}（acme 证书：${acme_domain}）"
    else
        green "TUIC v5 已添加，端口：${port}（自签证书）"
    fi
}

# =========================================================
# add_protocol_reality：生成 VLESS-Reality inbound（不走 Argo，直连）
# =========================================================
add_protocol_reality() {
    if is_protocol_installed reality; then
        yellow "Reality 已安装，跳过"
        return 0
    fi

    _ensure_reality_keypair || return 1
    _ensure_reality_shortid || return 1

    local port uuid sni
    # www.microsoft.com 实测在部分客户端（v2rayN）握手失败，改用 apple.com（已实测多端可连）
    sni="www.apple.com"

    if _ask_reuse_creds reality "VLESS-Reality"; then
        local old_json
        old_json=$(_read_protocol_creds reality)
        uuid=$(jq -r '.uuid' <<< "$old_json")
        port=$(jq -r '.port' <<< "$old_json")
        if ! _creds_field_valid "$uuid" || ! _creds_field_valid "$port" port; then
            yellow "旧配置存档已损坏，改为生成全新配置"
            port=$(pick_free_tcp_port) || { red "无法分配空闲 TCP 端口"; return 1; }
            uuid=$(cat /proc/sys/kernel/random/uuid)
        else
            if _port_in_use "$port" tcp; then
                yellow "旧端口 ${port} 已被占用，自动分配新端口"
                port=$(pick_free_tcp_port) || { red "无法分配空闲 TCP 端口"; return 1; }
            fi
            green "已复用 Reality 旧配置（UUID/密钥对不变，客户端链接可能仅端口变化）"
        fi
    else
        port=$(pick_free_tcp_port) || { red "无法分配空闲 TCP 端口"; return 1; }
        uuid=$(cat /proc/sys/kernel/random/uuid)
    fi

    local priv short_id
    priv=$(_reality_private_key)
    short_id=$(_reality_short_id)

    local inbound
    inbound=$(jq -n \
        --argjson port "$port" \
        --arg uuid "$uuid" \
        --arg sni "$sni" \
        --arg priv "$priv" \
        --arg sid "$short_id" \
        '{
            type: "vless",
            tag: "reality",
            listen: "0.0.0.0",
            listen_port: $port,
            users: [{uuid: $uuid, flow: "xtls-rprx-vision"}],
            tls: {
                enabled: true,
                server_name: $sni,
                reality: {
                    enabled: true,
                    handshake: {server: $sni, server_port: 443},
                    private_key: $priv,
                    short_id: [$sid]
                }
            }
        }')

    _add_inbound_json "$inbound" || { red "写入 Reality 配置失败"; return 1; }
    allow_port "${port}/tcp"
    _mark_protocol_installed reality
    _save_protocol_creds reality "$(jq -n --arg u "$uuid" --argjson port "$port" \
        '{uuid: $u, port: $port}')"
    green "VLESS-Reality 已添加，端口：${port}（直连，不走 Argo）"
}

# =========================================================
# add_protocol_anytls：生成 AnyTLS inbound
# 优先 acme 真实证书；否则回退复用现有自签证书
# =========================================================
add_protocol_anytls() {
    if is_protocol_installed anytls; then
        yellow "AnyTLS 已安装，跳过"
        return 0
    fi

    local use_acme=false acme_domain
    # 同 TUIC：先申请证书，成功了再生成 inbound，避免证书问题拖垮整个服务
    acme_domain=$(_resolve_protocol_cert)
    case $? in
        0) use_acme=true ;;
        1) : ;;
        *) red "未找到证书文件，请先安装 sing-box 主体（VLESS+Hysteria2）"; return 1 ;;
    esac

    local port password
    if _ask_reuse_creds anytls "AnyTLS"; then
        local old_json
        old_json=$(_read_protocol_creds anytls)
        password=$(jq -r '.password' <<< "$old_json")
        port=$(jq -r '.port' <<< "$old_json")
        if ! _creds_field_valid "$password" || ! _creds_field_valid "$port" port; then
            yellow "旧配置存档已损坏，改为生成全新配置"
            port=$(pick_free_tcp_port) || { red "无法分配空闲 TCP 端口"; return 1; }
            password=$(openssl rand -hex 16)
        else
            if _port_in_use "$port" tcp; then
                yellow "旧端口 ${port} 已被占用，自动分配新端口"
                port=$(pick_free_tcp_port) || { red "无法分配空闲 TCP 端口"; return 1; }
            fi
            green "已复用 AnyTLS 旧配置（密码不变，客户端链接可能仅端口变化）"
        fi
    else
        port=$(pick_free_tcp_port) || { red "无法分配空闲 TCP 端口"; return 1; }
        password=$(openssl rand -hex 16)
    fi

    local inbound
    if $use_acme; then
        inbound=$(jq -n \
            --argjson port "$port" \
            --arg pass "$password" \
            --arg domain "$acme_domain" \
            --arg cert "${work_dir}/acme/${acme_domain}/cert.pem" \
            --arg key  "${work_dir}/acme/${acme_domain}/key.pem" \
            '{
                type: "anytls",
                tag: "anytls",
                listen: "0.0.0.0",
                listen_port: $port,
                users: [{name: "user1", password: $pass}],
                tls: {
                    enabled: true,
                    server_name: $domain,
                    certificate_path: $cert,
                    key_path: $key
                }
            }')
    else
        inbound=$(jq -n \
            --argjson port "$port" \
            --arg pass "$password" \
            --arg cert "${work_dir}/cert.pem" \
            --arg key  "${work_dir}/private.key" \
            '{
                type: "anytls",
                tag: "anytls",
                listen: "0.0.0.0",
                listen_port: $port,
                users: [{name: "user1", password: $pass}],
                tls: {
                    enabled: true,
                    certificate_path: $cert,
                    key_path: $key
                }
            }')
    fi

    _add_inbound_json "$inbound" || { red "写入 AnyTLS 配置失败"; return 1; }
    allow_port "${port}/tcp"
    _mark_protocol_installed anytls
    _save_protocol_creds anytls "$(jq -n --arg p "$password" --argjson port "$port" \
        '{password: $p, port: $port}')"
    if $use_acme; then
        echo "anytls" >> "${work_dir}/protocols_acme.list"
        green "AnyTLS 已添加，端口：${port}（acme 证书：${acme_domain}）"
    else
        green "AnyTLS 已添加，端口：${port}（自签证书）"
    fi
}

# =========================================================
# remove_protocol：按 tag 精确删除单个备用协议
# =========================================================
remove_protocol() {
    local tag="$1"
    if ! is_protocol_installed "$tag"; then
        yellow "${EXTRA_PROTO_NAME[$tag]:-$tag} 未安装，无需删除"
        return 0
    fi

    local port proto acme_domain
    port=$(jq -r --arg t "$tag" '.inbounds[] | select(.tag == $t) | .listen_port' \
        "${conf_dir}/inbounds.json" 2>/dev/null)
    proto="${EXTRA_PROTO_TRANSPORT[$tag]:-tcp}"
    # 必须在删除 inbound 之前读取 server_name，删除后就查不到了
    acme_domain=$(jq -r --arg t "$tag" '.inbounds[] | select(.tag == $t) | .tls.server_name' \
        "${conf_dir}/inbounds.json" 2>/dev/null)

    _remove_inbound_json "$tag" || { red "删除 ${tag} 配置失败"; return 1; }

    if [ -n "$port" ] && [ "$port" != "null" ]; then
        remove_port "${port}/${proto}"
    fi

    _mark_protocol_removed "$tag"
    local _removed_acme_domain=""
    if [ -f "${work_dir}/protocols_acme.list" ] && grep -qxF "$tag" "${work_dir}/protocols_acme.list"; then
        _removed_acme_domain="$acme_domain"
        _remove_line_from_file "${work_dir}/protocols_acme.list" "$tag"
    fi

    # 若该域名不再被任何已装协议使用，清理对应的证书同步 cron 任务，避免残留垃圾任务
    if [ -n "$_removed_acme_domain" ] && [ "$_removed_acme_domain" != "null" ]; then
        if ! jq -e --arg d "$_removed_acme_domain" \
            '.inbounds[] | select(.tls.server_name == $d)' \
            "${conf_dir}/inbounds.json" >/dev/null 2>&1; then
            _crontab_remove_matching "# sing-box-extra-protocols acme sync: ${_removed_acme_domain}"
        fi
        # 若已没有任何协议在使用 acme，续期检查任务也一并清理
        if [ ! -s "${work_dir}/protocols_acme.list" ]; then
            _crontab_remove_matching "# sing-box-extra-protocols acme renew-check"
        fi
    fi

    green "${EXTRA_PROTO_NAME[$tag]:-$tag} 已删除（UUID/密码/端口配置已保留，重新添加时可选择复用）"
}

# =========================================================
# 选择菜单：安装时或单独调用，多选（空格分隔）
# =========================================================
select_extra_protocols() {
    clear; echo ""
    purple "=== 选择要添加的备用协议 ===\n"
    local i=1 tag
    for tag in "${EXTRA_PROTO_ORDER[@]}"; do
        if is_protocol_installed "$tag"; then
            green  "${i}. ${EXTRA_PROTO_NAME[$tag]}  [已安装]"
        else
            skyblue "${i}. ${EXTRA_PROTO_NAME[$tag]}"
        fi
        (( i++ ))
    done
    echo ""
    reading "请输入序号（直接连写数字，如 13，回车取消）: " choices

    [ -z "$choices" ] && { purple "已跳过\n"; return 1; }

    # 协议数量固定为个位数，序号直接连写即可（如 "13"），仍兼容空格分隔（如 "1 3"）
    local compact="${choices// /}"
    local c idx j
    # acme 选择的批量会话缓存（见 _resolve_protocol_cert 顶部注释）：同轮内后续协议复用第一次的 1/2 选择。
    _protocol_cert_cache_file=$(mktemp)
    rm -f "$_protocol_cert_cache_file"  # 只借用一个不会重名的临时路径，文件本身按需生成
    # 记录本轮新增（非已装好）的协议 tag：add_protocol_* 只写 inbound/放行端口/标记列表，
    # 不各自重启 sing-box，统一在本函数末尾重启；重启失败时据此只撤回本轮新增的协议。
    local _added_this_batch=()
    for (( j=0; j<${#compact}; j++ )); do
        c="${compact:$j:1}"
        if ! [[ "$c" =~ ^[0-9]$ ]]; then
            yellow "忽略无效输入：${c}"
            continue
        fi
        idx=$((c - 1))
        if [ "$idx" -lt 0 ] || [ "$idx" -ge "${#EXTRA_PROTO_ORDER[@]}" ]; then
            yellow "忽略无效序号：${c}"
            continue
        fi
        tag="${EXTRA_PROTO_ORDER[$idx]}"
        local _already_installed=false
        is_protocol_installed "$tag" && _already_installed=true
        case "$tag" in
            tuic)    add_protocol_tuic ;;
            reality) add_protocol_reality ;;
            anytls)  add_protocol_anytls ;;
        esac
        # 只把"这轮新装成功"的协议记入回滚列表；已安装而被跳过的不能记，否则重启失败会误删用户在用的协议。
        if ! $_already_installed && is_protocol_installed "$tag"; then
            _added_this_batch+=("$tag")
        fi
    done
    rm -f "$_protocol_cert_cache_file"
    unset _protocol_cert_cache_file

    if [ ${#_added_this_batch[@]} -eq 0 ]; then
        # 本轮没有新增任何协议（全部已安装跳过或失败），无需重启，避免无意义地打断运行中的服务。
        return 0
    fi

    check_singbox &>/dev/null
    if [ $? -eq 2 ]; then
        # sing-box 主体尚未安装：此时重启没有意义，交由后续 do_install 统一处理。
        return 0
    fi
    if restart_singbox; then
        green "\n已应用新增协议配置\n"
        get_info
    else
        red "\n协议已写入配置，但 sing-box 重启失败，正在回滚本轮新增的协议…"
        local _rb_tag
        for _rb_tag in "${_added_this_batch[@]}"; do
            remove_protocol "$_rb_tag"
        done
        if restart_singbox; then
            red "已回滚本轮新增协议，服务已恢复到添加前状态，请排查后重试\n"
        else
            red "回滚后服务仍未启动，请检查：journalctl -u sing-box -n 50 --no-pager\n"
        fi
    fi
    return 0
}

# =========================================================
# 管理菜单：查看 / 增加 / 删除
# =========================================================
manage_extra_protocols() {
    check_singbox &>/dev/null
    [ $? -eq 2 ] && { yellow "sing-box 尚未安装！"; sleep 1; return 0; }

    while true; do
        clear; echo ""
        purple "=== 备用协议管理（TUIC / Reality / AnyTLS）===\n"
        local i=1 tag any_installed=false
        for tag in "${EXTRA_PROTO_ORDER[@]}"; do
            if is_protocol_installed "$tag"; then
                green  "${i}. ${EXTRA_PROTO_NAME[$tag]}  [已安装]"
                any_installed=true
            else
                skyblue "${i}. ${EXTRA_PROTO_NAME[$tag]}  [未安装]"
            fi
            (( i++ ))
        done
        echo ""
        green  "a. 增加协议"
        $any_installed && red "d. 删除协议"
        local has_creds=false
        [ -d "${work_dir}/protocol_creds" ] && [ -n "$(ls -A "${work_dir}/protocol_creds" 2>/dev/null)" ] && has_creds=true
        $has_creds && yellow "c. 清除旧配置存档（清除后重新添加将不再提示复用）"
        # acme 配置与协议身份存档分开清除：c 只清 UUID/密码/端口，不动 acme 凭证。
        local has_acme_cfg=false
        if [ -f "${work_dir}/cf.env" ]; then
            local _e_tok _e_dom _e_zid
            _e_tok=$(_read_cf_env_key CF_ACME_TOKEN)
            _e_dom=$(_read_cf_env_key CF_ACME_DOMAIN)
            _e_zid=$(_read_cf_env_key CF_ACME_ZONE_ID)
            [ -n "$_e_tok" ] || [ -n "$_e_dom" ] || [ -n "$_e_zid" ] && has_acme_cfg=true
        fi
        $has_acme_cfg && yellow "e. 清除 acme 配置（Cloudflare Token/域名/Zone ID，清除后重新添加将改为询问证书类型）"
        purple "0. 返回主菜单"
        skyblue "------------"
        reading "请输入选择: " choice

        case "$choice" in
            a|A)
                select_extra_protocols
                ;;
            d|D)
                if ! $any_installed; then
                    yellow "当前没有已安装的备用协议"; sleep 1; continue
                fi
                reading "请输入要删除的序号（直接连写数字，如 13，回车取消）: " del_choices
                [ -z "$del_choices" ] && continue
                # 协议数量固定为个位数，序号直接连写即可，仍兼容空格分隔
                local del_compact="${del_choices// /}"
                local c idx dtag j
                # 删除前备份 inbounds.json 和 protocols.list，供 restart 失败时事务回滚。
                # restart 发生在所有删除动作完成后（批量），必须在循环前备份原始状态。
                local _del_proto_bak _del_plist_bak
                _del_proto_bak=$(mktemp) && cp "${conf_dir}/inbounds.json" "$_del_proto_bak" \
                    || { red "备份配置文件失败，已取消删除"; continue; }
                _del_plist_bak=$(mktemp) && cp "${work_dir}/protocols.list" "$_del_plist_bak" \
                    || { rm -f "$_del_proto_bak"; red "备份协议列表失败，已取消删除"; continue; }
                # protocols_acme.list 也要纳入事务：remove_protocol() 会修改它，不回滚会出现"协议已恢复但 acme 列表缺失"。
                # 该文件可能不存在（空值=删除前不存在），回滚时据此决定恢复内容还是删除新建出来的文件。
                local _del_acme_bak=""
                if [ -f "${work_dir}/protocols_acme.list" ]; then
                    _del_acme_bak=$(mktemp) && cp "${work_dir}/protocols_acme.list" "$_del_acme_bak" \
                        || { rm -f "$_del_proto_bak" "$_del_plist_bak"; red "备份 ACME 协议列表失败，已取消删除"; continue; }
                fi
                local _del_ports=()  # 记录被删的端口/协议，回滚时重新放行
                for (( j=0; j<${#del_compact}; j++ )); do
                    c="${del_compact:$j:1}"
                    [[ "$c" =~ ^[0-9]$ ]] || continue
                    idx=$((c - 1))
                    [ "$idx" -lt 0 ] || [ "$idx" -ge "${#EXTRA_PROTO_ORDER[@]}" ] && continue
                    dtag="${EXTRA_PROTO_ORDER[$idx]}"
                    local _dp _dproto
                    _dp=$(jq -r --arg t "$dtag" '.inbounds[] | select(.tag==$t) | .listen_port' \
                        "${conf_dir}/inbounds.json" 2>/dev/null)
                    _dproto="${EXTRA_PROTO_TRANSPORT[$dtag]:-tcp}"
                    remove_protocol "$dtag"
                    [ -n "$_dp" ] && [ "$_dp" != "null" ] && _del_ports+=("${_dp}/${_dproto}")
                done
                if restart_singbox; then
                    rm -f "$_del_proto_bak" "$_del_plist_bak" "$_del_acme_bak"
                    get_info
                else
                    red "\n协议删除后 sing-box 重启失败，正在回滚…"
                    mv "$_del_proto_bak" "${conf_dir}/inbounds.json"
                    mv "$_del_plist_bak" "${work_dir}/protocols.list"
                    if [ -n "$_del_acme_bak" ]; then
                        mv "$_del_acme_bak" "${work_dir}/protocols_acme.list"
                    else
                        # 备份为空 = 流程开始前文件不存在；若过程中被隐式新建，回滚时一并删除。
                        rm -f "${work_dir}/protocols_acme.list"
                    fi
                    # remove_protocol() 还会直接操作 crontab（删 acme 续期/同步 cron），不在文件回滚范围内；
                    # 文件回滚后按恢复后的 protocols_acme.list + inbounds.json 重新推导，
                    # 对仍用 acme 的域名重调 _ensure_acme_sync_cron（幂等，靠 marker 判重，不碰其他 crontab 内容）。
                    if [ -s "${work_dir}/protocols_acme.list" ]; then
                        local _rb_tag _rb_domain
                        while IFS= read -r _rb_tag; do
                            [ -z "$_rb_tag" ] && continue
                            _rb_domain=$(jq -r --arg t "$_rb_tag" \
                                '.inbounds[] | select(.tag == $t) | .tls.server_name' \
                                "${conf_dir}/inbounds.json" 2>/dev/null)
                            [ -n "$_rb_domain" ] && [ "$_rb_domain" != "null" ] \
                                && _ensure_acme_sync_cron "$_rb_domain"
                        done < "${work_dir}/protocols_acme.list"
                    fi
                    # 恢复防火墙：重新放行被删掉的端口
                    for _rp in "${_del_ports[@]}"; do
                        allow_port "$_rp"
                    done
                    if restart_singbox; then
                        red "已回滚到删除前状态，请排查后重试\n"
                    else
                        red "回滚后服务仍未启动，请检查：journalctl -u sing-box -n 50 --no-pager\n"
                    fi
                fi
                ;;
            c|C)
                if ! $has_creds; then
                    yellow "当前没有可清除的存档"; sleep 1; continue
                fi
                reading "确定清除所有旧配置存档？此操作不可恢复 (y/N): " confirm_clear
                if [[ "$confirm_clear" =~ ^[yY]$ ]]; then
                    rm -rf "${work_dir}/protocol_creds"
                    green "存档已清除"
                fi
                sleep 1
                ;;
            e|E)
                if ! $has_acme_cfg; then
                    yellow "当前没有可清除的 acme 配置"; sleep 1; continue
                fi
                yellow "将清除已保存的 Cloudflare Token / 域名 / Zone ID，仅影响以后新证书申请，不影响已签发证书的现有有效期"
                reading "确定清除 acme 配置？此操作不可恢复 (y/N): " confirm_clear_acme
                if [[ "$confirm_clear_acme" =~ ^[yY]$ ]]; then
                    if [ -f "${work_dir}/cf.env" ]; then
                        sed -i '/^CF_ACME_TOKEN=/d;/^CF_ACME_DOMAIN=/d;/^CF_ACME_ZONE_ID=/d' "${work_dir}/cf.env"
                    fi
                    green "acme 配置已清除，下次添加需 acme 证书的协议时将重新询问"
                fi
                sleep 1
                ;;
            0) return 1 ;;
            *) red "无效选项"; sleep 1 ;;
        esac
    done
}

# =========================================================
# 生成订阅链接：追加进 client_dir（由 get_info 调用）
# =========================================================
_protocol_uses_acme() {
    [ -f "${work_dir}/protocols_acme.list" ] && grep -qxF "$1" "${work_dir}/protocols_acme.list" 2>/dev/null
}

append_extra_protocol_links() {
    [ ! -f "${conf_dir}/inbounds.json" ] && return 0

    local server_ip="$1"
    local node_prefix="$2"
    local ip_links="" domain_links=""

    if is_protocol_installed tuic; then
        local port uuid pass sni
        port=$(jq -r '.inbounds[] | select(.tag=="tuic") | .listen_port' "${conf_dir}/inbounds.json")
        uuid=$(jq -r '.inbounds[] | select(.tag=="tuic") | .users[0].uuid' "${conf_dir}/inbounds.json")
        pass=$(jq -r '.inbounds[] | select(.tag=="tuic") | .users[0].password' "${conf_dir}/inbounds.json")
        if ! _creds_field_valid "$uuid" || ! _creds_field_valid "$pass" || ! _creds_field_valid "$port" port; then
            yellow "TUIC 配置字段异常（inbounds.json 可能已损坏），跳过生成该节点链接"
        elif _protocol_uses_acme tuic; then
            sni=$(jq -r '.inbounds[] | select(.tag=="tuic") | .tls.server_name' "${conf_dir}/inbounds.json")
            if ! _creds_field_valid "$sni"; then
                yellow "TUIC 证书域名字段异常（inbounds.json 可能已损坏），跳过生成该节点链接"
            else
                # acme 真实证书，标准 TLS 验证。显式写 insecure=0（而非省略该字段），
                # 避免依赖客户端在字段缺省时的隐含默认行为（勇哥/fscarmen 脚本同样显式写 0，已验证更可靠）。
                ip_links+=$'\n'"tuic://${uuid}:${pass}@${server_ip}:${port}?sni=${sni}&alpn=h3&congestion_control=bbr&insecure=0&allowInsecure=0&allow_insecure=0#${node_prefix} tuic-ip"
                domain_links+=$'\n'"tuic://${uuid}:${pass}@${sni}:${port}?sni=${sni}&alpn=h3&congestion_control=bbr&insecure=0&allowInsecure=0&allow_insecure=0#${node_prefix} tuic-domain"
            fi
        else
            # pinSHA256 在 Egern / v2rayN 的 TUIC 解析器里不生效，自签证书必须显式 insecure=1（三个字段名同写以兼容不同客户端）。
            # 如需指纹校验，请在客户端内手动填写证书指纹并关闭"跳过验证"（指纹见菜单"5. 刷新节点信息"，与 hy2/anytls 共用同一证书）。
            ip_links+=$'\n'"tuic://${uuid}:${pass}@${server_ip}:${port}?sni=bing.com&alpn=h3&congestion_control=bbr&insecure=1&allowInsecure=1&allow_insecure=1#${node_prefix} tuic"
        fi
    fi

    if is_protocol_installed reality; then
        local port uuid pub sid sni
        port=$(jq -r '.inbounds[] | select(.tag=="reality") | .listen_port' "${conf_dir}/inbounds.json")
        uuid=$(jq -r '.inbounds[] | select(.tag=="reality") | .users[0].uuid' "${conf_dir}/inbounds.json")
        sni=$(jq -r '.inbounds[] | select(.tag=="reality") | .tls.server_name' "${conf_dir}/inbounds.json")
        pub=$(_reality_public_key)
        sid=$(_reality_short_id)
        if ! _creds_field_valid "$uuid" || ! _creds_field_valid "$port" port \
           || ! _creds_field_valid "$sni" || ! _creds_field_valid "$pub" || ! _creds_field_valid "$sid"; then
            yellow "Reality 配置字段异常（inbounds.json 可能已损坏），跳过生成该节点链接"
        else
            # Reality 走伪装握手，本身不依赖真实域名解析，始终只用 IP 直连
            ip_links+=$'\n'"vless://${uuid}@${server_ip}:${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${sni}&fp=chrome&pbk=${pub}&sid=${sid}&type=tcp&headerType=none#${node_prefix} reality"
        fi
    fi

    if is_protocol_installed anytls; then
        local port pass sni
        port=$(jq -r '.inbounds[] | select(.tag=="anytls") | .listen_port' "${conf_dir}/inbounds.json")
        pass=$(jq -r '.inbounds[] | select(.tag=="anytls") | .users[0].password' "${conf_dir}/inbounds.json")
        if ! _creds_field_valid "$pass" || ! _creds_field_valid "$port" port; then
            yellow "AnyTLS 配置字段异常（inbounds.json 可能已损坏），跳过生成该节点链接"
        elif _protocol_uses_acme anytls; then
            sni=$(jq -r '.inbounds[] | select(.tag=="anytls") | .tls.server_name' "${conf_dir}/inbounds.json")
            if ! _creds_field_valid "$sni"; then
                yellow "AnyTLS 证书域名字段异常（inbounds.json 可能已损坏），跳过生成该节点链接"
            else
                # acme 真实证书走标准校验；显式写 insecure=0（Egern 对缺省的 anytls 链接会显示"跳过验证=开"）。
                ip_links+=$'\n'"anytls://${pass}@${server_ip}:${port}?sni=${sni}&insecure=0&allowInsecure=0#${node_prefix} anytls-ip"
                domain_links+=$'\n'"anytls://${pass}@${sni}:${port}?sni=${sni}&insecure=0&allowInsecure=0#${node_prefix} anytls-domain"
            fi
        else
            # 指纹字段在 Egern / v2rayN 的 AnyTLS 解析器里不生效，自签证书必须显式 insecure=1（两个字段名同写）。
            # 如需指纹校验，请在客户端内手动填写并关闭"跳过验证"（指纹见菜单"5. 刷新节点信息"，与 hy2/tuic 共用同一证书）。
            ip_links+=$'\n'"anytls://${pass}@${server_ip}:${port}?sni=bing.com&insecure=1&allowInsecure=1#${node_prefix} anytls"
        fi
    fi

    if [ -n "$ip_links" ]; then
        {
            echo ""
            echo "───── IP 直连（推荐，不依赖 DNS）─────"
            echo "$ip_links"
        } >> "${client_dir}"
    fi

    if [ -n "$domain_links" ]; then
        {
            echo ""
            echo "───── 域名连接（IP 变更后仅需改 DNS，无需重发链接）─────"
            echo "$domain_links"
        } >> "${client_dir}"
    fi
}

# =========================================================
# XHTTP-Argo（xray）
# 只为「Argo 隧道后的 VLESS+XHTTP 入站」引入 xray：
#   - sing-box 上游没有 XHTTP transport，所以这一个入站交给 xray；
#   - 其余协议（WS / hy2 / TUIC / Reality / AnyTLS）仍由 sing-box 负责，互不影响；
#   - xray 只监听 127.0.0.1，经现有 cloudflared 隧道接入，无需放行防火墙端口；
#   - 配置独立放在 ${xray_dir}，不能放进 conf_dir：sing-box 以 -C 加载整个目录，
#     xray 的 json 混进去会被当成 sing-box 配置读取而导致启动失败。
# =========================================================
check_xray()   { check_service "xray" "${xray_bin}"; }
start_xray()   { manage_service "xray" "start"; }
stop_xray()    { manage_service "xray" "stop"; }
restart_xray() { manage_service "xray" "restart"; }

# detect_arch 的 amd64/arm64 → xray 发布包的架构命名
_xray_arch() {
    local a
    a=$(detect_arch) || return 1
    case "$a" in
        amd64) echo 64 ;;
        arm64) echo arm64-v8a ;;
        *)     return 1 ;;
    esac
}

# 通过 releases/latest 的重定向取最新版本号（不走 API，避免未认证限流；无需 jq）
get_latest_xray_version() {
    curl -fsSLI -o /dev/null -w '%{url_effective}' \
        "https://github.com/XTLS/Xray-core/releases/latest" 2>/dev/null \
        | sed -n 's|.*/tag/v\([0-9][0-9.]*\)$|\1|p'
}

# 用法：download_xray <version> <dest>   下载 → SHA256 校验 → 解压出 xray 二进制到 dest
download_xray() {
    local version="$1" dest="$2"
    local xarch zipname base_url tmp_dir expect actual
    xarch=$(_xray_arch) || return 1
    zipname="Xray-linux-${xarch}.zip"
    base_url="https://github.com/XTLS/Xray-core/releases/download/v${version}"
    tmp_dir=$(mktemp -d) || { red "创建临时目录失败"; return 1; }

    yellow "正在下载 xray v${version}..."
    curl -fsSLo "${tmp_dir}/${zipname}" "${base_url}/${zipname}" \
        || { red "xray 下载失败"; rm -rf "$tmp_dir"; return 1; }

    expect=$(curl -fsSL "${base_url}/${zipname}.dgst" 2>/dev/null \
        | awk -F'= *' '/^SHA2-256/{print $2}' | tr -d '[:space:]')
    if [ -z "$expect" ]; then
        yellow "未能获取官方校验文件，跳过 SHA256 校验"
    else
        actual=$(sha256sum "${tmp_dir}/${zipname}" | awk '{print $1}')
        if [ "$expect" != "$actual" ]; then
            red "xray 校验失败（SHA256 不一致），已取消"
            rm -rf "$tmp_dir"; return 1
        fi
    fi

    unzip -o -q "${tmp_dir}/${zipname}" xray -d "$tmp_dir" \
        || { red "解压失败"; rm -rf "$tmp_dir"; return 1; }
    mv "${tmp_dir}/xray" "$dest" \
        || { red "移动文件失败"; rm -rf "$tmp_dir"; return 1; }
    rm -rf "$tmp_dir"
    chmod +x "$dest"
    chown root:root "$dest"
}

# 用法：_xray_write_config <port> <uuid> <path>
_xray_write_config() {
    local port="$1" uuid="$2" path="$3"
    jq -n --argjson port "$port" --arg uuid "$uuid" --arg path "$path" '{
        log: {loglevel: "warning"},
        inbounds: [{
            tag: "xhttp-argo",
            listen: "127.0.0.1",
            port: $port,
            protocol: "vless",
            settings: {clients: [{id: $uuid}], decryption: "none"},
            streamSettings: {
                network: "xhttp",
                security: "none",
                xhttpSettings: {path: $path, mode: "auto"}
            }
        }],
        outbounds: [{tag: "direct", protocol: "freedom"}]
    }' | write_json_atomic "$xray_conf"
}

_xray_port() { jq -r '.inbounds[0].port // empty' "$xray_conf" 2>/dev/null; }
_xray_path() { jq -r '.inbounds[0].streamSettings.xhttpSettings.path // empty' "$xray_conf" 2>/dev/null; }
_xray_uuid() { jq -r '.inbounds[0].settings.clients[0].id // empty' "$xray_conf" 2>/dev/null; }

_xray_write_service() {
    cat > /etc/systemd/system/xray.service << EOF
[Unit]
Description=Xray (XHTTP-Argo)
After=network.target

[Service]
Type=simple
NoNewPrivileges=yes
ExecStart=${xray_bin} run -c ${xray_conf}
Restart=on-failure
RestartSec=5s
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF
}

_xray_cleanup() {
    systemctl stop xray 2>/dev/null
    systemctl disable xray 2>/dev/null
    rm -f /etc/systemd/system/xray.service
    systemctl daemon-reload
    rm -rf "${xray_dir}"
}

# Token 模式下 ingress 在 Cloudflare 面板里配置，脚本无法代改，这里只打印该怎么配
print_argo_dashboard_hint() {
    local domain ws_port ws_path xr_port xr_path
    domain=$(get_fixed_domain)
    [ -z "$domain" ] && return 0
    ws_port=$(jq -r '.inbounds[] | select(.tag=="vless-ws") | .listen_port' "${conf_dir}/inbounds.json" 2>/dev/null)
    ws_path=$(jq -r '.inbounds[] | select(.tag=="vless-ws") | .transport.path' "${conf_dir}/inbounds.json" 2>/dev/null)
    ws_path="/${ws_path#/}"

    yellow "\nCloudflare 面板 → Zero Trust → Networks → Tunnels → 该隧道 → Public Hostname"
    yellow "同一个域名 ${domain} 下按 Path 分流，从上到下依次匹配（Service 直接粘贴下面的 http://127.0.0.1:端口，不要写 localhost）：\n"
    if [ -s "$xray_conf" ]; then
        xr_port=$(_xray_port); xr_path=$(_xray_path)
        skyblue "  Path: ^${xr_path}   →  http://127.0.0.1:${xr_port}   （XHTTP；末尾不要加 \$，会话 ID 会追加在 path 后面）"
    fi
    skyblue "  Path: ^${ws_path}   →  http://127.0.0.1:${ws_port}   （WS）"
    echo ""
    yellow "注意事项："
    yellow "  1. 为什么不能写 localhost：cloudflared 可能先解析到 ::1（IPv6），而 xray/sing-box 只监听 IPv4，会表现为 502"
    yellow "  2. 如果 WS 那条规则没有 Path，它会吃掉所有请求，必须给它补上 Path，或把它排在 XHTTP 规则之后"
    yellow "  3. 面板列表里显示的 \"${domain}/^/xxx\" 只是主机名与 Path 的拼接显示，Path 本身仍是 ^/xxx，属正常"
    yellow "  4. 若 XHTTP 仍不通：到 Cloudflare 该域名 → Network，确认 gRPC 与 WebSockets 均已开启"
    yellow "  5. 客户端须为 xray 内核（v2rayN / v2rayNG / Shadowrocket 等新版）；sing-box 内核不支持 XHTTP"
    yellow "  6. 兼容性排查：先用 alpn=h2 的链接测试，再测 h3；仍异常可把链接里的 mode=auto 改成 mode=packet-up\n"
}

# 追加 XHTTP-Argo 的 H3 / H2 两条客户端链接（同一入站，仅 alpn 不同）
# 用法：append_xhttp_argo_links <node_prefix>
append_xhttp_argo_links() {
    local node_prefix="$1"
    [ -s "$xray_conf" ] || return 0
    is_fixed_tunnel_configured || return 0

    local domain uuid xpath _port enc_path
    domain=$(get_fixed_domain)
    uuid=$(_xray_uuid)
    xpath=$(_xray_path)
    if [ -z "$domain" ] || [ -z "$uuid" ] || [ -z "$xpath" ]; then
        yellow "XHTTP-Argo 配置字段缺失，跳过生成该节点链接"
        return 0
    fi

    _port="${CFPORT:-443}"
    [[ "$_port" =~ ^[0-9]+$ ]] || _port="443"
    enc_path="${xpath//\//%2F}"

    {
        echo ""
        echo "───── XHTTP-Argo（xray，经 Cloudflare 隧道）─────"
        echo "vless://${uuid}@${CFIP}:${_port}?encryption=none&security=tls&alpn=h3&sni=${domain}&fp=chrome&type=xhttp&mode=auto&host=${domain}&path=${enc_path}#${node_prefix} argo-xhttp-h3"
        echo "vless://${uuid}@${CFIP}:${_port}?encryption=none&security=tls&alpn=h2&sni=${domain}&fp=chrome&type=xhttp&mode=auto&host=${domain}&path=${enc_path}#${node_prefix} argo-xhttp-h2"
    } >> "${client_dir}"
}

add_xhttp_argo() {
    if [ -f "$xray_bin" ] && [ -s "$xray_conf" ]; then
        yellow "XHTTP-Argo 已安装"; return 0
    fi
    [ -s "${conf_dir}/inbounds.json" ] || { yellow "请先安装 sing-box"; return 0; }
    is_fixed_tunnel_configured || { yellow "请先到「Argo 隧道管理 → 配置固定隧道」配置 Token 隧道"; return 0; }

    install_packages unzip || { red "unzip 安装失败，请检查网络或软件源"; return 1; }

    local uuid port xpath ver
    uuid=$(jq -r '.inbounds[] | select(.tag=="vless-ws") | .users[0].uuid' "${conf_dir}/inbounds.json" 2>/dev/null)
    if ! [[ "$uuid" =~ ^[0-9a-fA-F-]{36}$ ]]; then
        red "无法从 inbounds.json 读取 UUID，已取消"; return 1
    fi

    mkdir -p "$xray_dir" && chmod 700 "$xray_dir"

    yellow "正在查询 xray 最新版本…"
    ver=$(get_latest_xray_version)
    if [ -z "$ver" ]; then
        yellow "无法获取最新版本，使用脚本内置版本 ${XRAY_VERSION}"
        ver="$XRAY_VERSION"
    fi
    download_xray "$ver" "$xray_bin" || { rm -rf "$xray_dir"; return 1; }

    port=$(pick_free_tcp_port) || { red "无法分配空闲 TCP 端口"; rm -rf "$xray_dir"; return 1; }
    xpath="/${uuid}-xhttp"

    _xray_write_config "$port" "$uuid" "$xpath" || { red "写入 xray 配置失败"; rm -rf "$xray_dir"; return 1; }
    if ! "$xray_bin" run -test -c "$xray_conf" >/dev/null 2>&1; then
        red "xray 配置校验未通过，已取消"; rm -rf "$xray_dir"; return 1
    fi

    _xray_write_service
    systemctl daemon-reload
    systemctl enable xray >/dev/null 2>&1 \
        || yellow "⚠ xray 设置开机自启失败，请检查：systemctl status xray"
    if ! start_xray; then
        red "xray 启动失败，已回滚，请检查网络/端口后重试"
        _xray_cleanup
        return 1
    fi

    get_info
    green "\nXHTTP-Argo 已安装（xray v${ver}，本地端口 ${port}，仅监听 127.0.0.1）"
    print_argo_dashboard_hint
}

# 重装 sing-box 并恢复备份后调用：备份里只有 xray 配置（端口/UUID/path 保持不变，CF 面板规则无需修改），
# 这里重新下载 xray 二进制并重建服务。失败则清理，避免残留配置让 get_info 输出不可用的 XHTTP 链接。
restore_xhttp_argo() {
    [ -s "$xray_conf" ] || return 0
    [ -f "$xray_bin" ] && return 0

    yellow "正在恢复 XHTTP-Argo（xray）…"
    local uuid port xpath ver
    uuid=$(_xray_uuid); port=$(_xray_port); xpath=$(_xray_path)
    if ! [[ "$uuid" =~ ^[0-9a-fA-F-]{36}$ ]] || [ -z "$port" ] || [ -z "$xpath" ]; then
        red "备份的 xray 配置不完整，已跳过恢复，可到菜单 14 重新安装"
        rm -rf "$xray_dir"; return 1
    fi
    install_packages unzip || { red "unzip 安装失败，XHTTP-Argo 未恢复，可到菜单 14 重新安装"; rm -rf "$xray_dir"; return 1; }

    # 原端口被占用时换一个，并提醒同步修改 Cloudflare 面板
    if _port_in_use "$port" tcp; then
        local new_port
        new_port=$(pick_free_tcp_port) || { red "无法分配空闲 TCP 端口，XHTTP-Argo 未恢复"; rm -rf "$xray_dir"; return 1; }
        yellow "原端口 ${port} 已被占用，改用 ${new_port}；请同步修改 Cloudflare 面板里 XHTTP 那条规则的端口"
        port="$new_port"
        _xray_write_config "$port" "$uuid" "$xpath" || { red "写入 xray 配置失败"; rm -rf "$xray_dir"; return 1; }
    fi

    ver=$(get_latest_xray_version)
    [ -z "$ver" ] && { yellow "无法获取最新版本，使用脚本内置版本 ${XRAY_VERSION}"; ver="$XRAY_VERSION"; }
    download_xray "$ver" "$xray_bin" || { red "xray 下载失败，XHTTP-Argo 未恢复，可到菜单 14 重新安装"; rm -rf "$xray_dir"; return 1; }

    if ! "$xray_bin" run -test -c "$xray_conf" >/dev/null 2>&1; then
        red "xray 配置校验未通过，XHTTP-Argo 未恢复，可到菜单 14 重新安装"
        rm -rf "$xray_dir"; return 1
    fi

    _xray_write_service
    systemctl daemon-reload
    systemctl enable xray >/dev/null 2>&1 \
        || yellow "⚠ xray 设置开机自启失败，请检查：systemctl status xray"
    if ! start_xray; then
        red "xray 启动失败，XHTTP-Argo 未恢复，可到菜单 14 重新安装"
        _xray_cleanup
        return 1
    fi
    green "XHTTP-Argo 已恢复（xray v${ver}，本地端口 ${port}）"
}

remove_xhttp_argo() {
    if [ ! -f "$xray_bin" ] && [ ! -s "$xray_conf" ]; then
        yellow "XHTTP-Argo 未安装"; return 0
    fi
    reading "确认卸载 XHTTP-Argo（xray）？WS / hy2 等其他节点不受影响 (y/n): " confirm
    [[ "$confirm" != [yY] ]] && { purple "已取消\n"; return 0; }
    _xray_cleanup
    [ -s "${conf_dir}/inbounds.json" ] && get_info
    green "\nXHTTP-Argo 已卸载"
    yellow "请到 Cloudflare 面板删除该域名下 XHTTP 那条 Public Hostname 规则\n"
}

# ── 升级 xray（思路同 upgrade_singbox，替换前先用新二进制校验现有配置）──
upgrade_xray() {
    check_xray &>/dev/null
    [ $? -eq 2 ] && { yellow "xray 尚未安装！"; sleep 1; return 0; }

    local current_ver latest_ver confirm tmp_dest
    current_ver=$("$xray_bin" version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
    yellow "当前版本: ${current_ver:-未知}"

    yellow "正在查询最新版本…"
    latest_ver=$(get_latest_xray_version)
    if [ -z "$latest_ver" ]; then
        yellow "无法获取最新版本，将使用脚本内置版本 ${XRAY_VERSION}"
        latest_ver="$XRAY_VERSION"
    else
        green "最新版本: ${latest_ver}"
    fi

    if [ "$current_ver" = "$latest_ver" ]; then
        green "已是最新版 ${latest_ver}，无需升级\n"
        return 0
    fi

    reading "确认升级到 v${latest_ver}？(y/n): " confirm
    [[ "$confirm" != [yY] ]] && { purple "已取消\n"; return 0; }

    tmp_dest=$(mktemp)
    if ! download_xray "$latest_ver" "$tmp_dest"; then
        rm -f "$tmp_dest"
        red "下载失败，请检查网络"
        return 0
    fi

    # 先用新二进制校验现有配置，不兼容就不替换，省去一次回滚
    if ! "$tmp_dest" run -test -c "$xray_conf" >/dev/null 2>&1; then
        rm -f "$tmp_dest"
        red "新版本无法通过现有配置校验，已取消升级（服务未受影响）"
        return 0
    fi

    if ! stop_xray; then
        rm -f "$tmp_dest"
        red "xray 停止失败，已取消升级（请先检查：journalctl -u xray -n 50 --no-pager）"
        return 0
    fi

    cp "$xray_bin" "${xray_bin}.bak"
    if mv "$tmp_dest" "$xray_bin" && \
       chmod +x "$xray_bin" && \
       chown root:root "$xray_bin" && \
       "$xray_bin" version &>/dev/null; then
        if start_xray; then
            rm -f "${xray_bin}.bak"
            green "\nxray 已升级至 v${latest_ver}\n"
            "$xray_bin" version | head -1
        else
            red "\n新版本二进制已就位，但服务启动失败，正在自动回滚到升级前版本…"
            mv "${xray_bin}.bak" "$xray_bin"
            if start_xray; then
                red "已自动回滚到旧版本，请检查：journalctl -u xray -n 50 --no-pager\n"
            else
                red "回滚后服务仍无法启动，请检查：journalctl -u xray -n 50 --no-pager\n"
            fi
        fi
    else
        red "升级失败，正在回滚…"
        mv "${xray_bin}.bak" "$xray_bin"
        if start_xray; then
            red "已回滚到旧版本，请检查网络或稍后重试\n"
        else
            red "回滚后服务仍无法启动，请检查：journalctl -u xray -n 50 --no-pager\n"
        fi
    fi
    return 0
}

# ── XHTTP-Argo 管理菜单 ───────────────────────────
manage_xhttp_argo() {
    local xr_status
    while true; do
        xr_status=$(check_xray 2>&1)
        clear; echo ""
        green "=== XHTTP-Argo (xray) === 状态: ${xr_status}\n"
        green  "1. 安装 XHTTP-Argo"
        green  "2. 启动 xray"
        green  "3. 停止 xray"
        green  "4. 重启 xray"
        green  "5. 查看节点链接"
        green  "6. 升级 xray"
        green  "7. 显示 Cloudflare 面板配置说明"
        red    "8. 卸载 XHTTP-Argo"
        purple "0. 返回主菜单"
        skyblue "————"
        reading "\n请输入选择: " choice
        case "$choice" in
            1) add_xhttp_argo; read -n1 -s -r -p $'\033[1;91m按任意键返回…\033[0m' || return; echo "" ;;
            2) start_xray; sleep 1 ;;
            3) stop_xray; sleep 1 ;;
            4) restart_xray; sleep 1 ;;
            5) check_nodes; read -n1 -s -r -p $'\033[1;91m按任意键返回…\033[0m' || return; echo "" ;;
            6) upgrade_xray; read -n1 -s -r -p $'\033[1;91m按任意键返回…\033[0m' || return; echo "" ;;
            7) print_argo_dashboard_hint; read -n1 -s -r -p $'\033[1;91m按任意键返回…\033[0m' || return; echo "" ;;
            8) remove_xhttp_argo; read -n1 -s -r -p $'\033[1;91m按任意键返回…\033[0m' || return; echo "" ;;
            0) return ;;
            *) red "无效选项！"; sleep 1 ;;
        esac
    done
}

# ── 升级 sing-box ─────────────────────────────────
upgrade_singbox() {
    check_singbox &>/dev/null
    [ $? -eq 2 ] && { yellow "sing-box 尚未安装！"; sleep 1; return 0; }

    local arch
    arch=$(detect_arch) || return 0

    local current_ver
    current_ver=$("${work_dir}/sing-box" version 2>/dev/null \
        | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
    yellow "当前版本: ${current_ver:-未知}"

    yellow "正在查询最新版本…"
    local latest_ver
    latest_ver=$(get_latest_sb_version)
    if [ -z "$latest_ver" ]; then
        # 升级场景不能回退到内置版本：内置版本可能比当前已装版本更旧，会变成降级
        red "无法获取最新版本（网络或 GitHub 限流），已取消升级\n"
        return 0
    fi
    green "最新版本: ${latest_ver}"

    if [ "$current_ver" = "$latest_ver" ]; then
        green "已是最新版 ${latest_ver}，无需升级\n"
        return 0
    fi

    reading "确认升级到 v${latest_ver}？(y/n): " confirm
    [[ "$confirm" != [yY] ]] && { purple "已取消\n"; return 0; }

    local tmp_dest
    tmp_dest=$(mktemp)
    if ! download_singbox "$arch" "$latest_ver" "$tmp_dest"; then
        rm -f "$tmp_dest"
        red "下载失败，请检查网络"
        return 0
    fi

    if ! stop_singbox; then
        rm -f "$tmp_dest"
        red "sing-box 停止失败，已取消升级（服务可能处于异常状态，请先检查：journalctl -u sing-box -n 50 --no-pager）"
        return 0
    fi

    cp "${work_dir}/sing-box" "${work_dir}/sing-box.bak"

    if mv "$tmp_dest" "${work_dir}/sing-box" && \
       chmod +x "${work_dir}/sing-box" && \
       chown root:root "${work_dir}/sing-box" && \
       "${work_dir}/sing-box" version &>/dev/null; then
        if start_singbox; then
            rm -f "${work_dir}/sing-box.bak"
            green "\nsing-box 已升级至 v${latest_ver}\n"
            "${work_dir}/sing-box" version
        else
            red "\n新版本二进制已就位，但服务启动失败，正在自动回滚到升级前版本…"
            mv "${work_dir}/sing-box.bak" "${work_dir}/sing-box"
            if start_singbox; then
                red "已自动回滚到旧版本，新版本可能与当前配置不兼容，请检查：journalctl -u sing-box -n 50 --no-pager\n"
            else
                red "回滚后服务仍无法启动，请检查：journalctl -u sing-box -n 50 --no-pager\n"
            fi
        fi
    else
        red "升级失败，正在回滚…"
        mv "${work_dir}/sing-box.bak" "${work_dir}/sing-box"
        if start_singbox; then
            red "已回滚到旧版本，请检查网络或稍后重试\n"
        else
            red "回滚后服务仍无法启动，请检查：journalctl -u sing-box -n 50 --no-pager\n"
        fi
    fi
    return 0
}

# ── 配置固定 Argo 隧道 ────────────────────────────
configure_fixed_tunnel() {
    clear
    yellow "\n固定隧道仅支持 Token 方式（Cloudflare Zero Trust → Networks → Tunnels，创建隧道后复制 Token）\n"

    local argo_domain argo_auth
    reading "\n请输入 Argo 域名: " argo_domain
    [ -z "$argo_domain" ] && { red "域名不能为空"; return 0; }

    if ! [[ "$argo_domain" =~ ^[A-Za-z0-9._-]+\.[A-Za-z]{2,}$ ]]; then
        red "域名格式不合法"; return 0
    fi

    reading "\n请输入 Argo Token: " argo_auth
    [ -z "$argo_auth" ] && { red "Token 不能为空"; return 0; }

    if [[ "$argo_auth" =~ TunnelSecret ]]; then
        red "JSON 凭据模式已不再支持，请在 Cloudflare 面板里使用 Token 方式"; return 0
    fi
    if ! [[ "$argo_auth" =~ ^[A-Za-z0-9+/=._-]{30,500}$ ]]; then
        red "Token 格式不匹配（请确认是有效 Token）"; return 0
    fi

    # 清掉旧版 JSON 模式可能残留的凭据文件
    rm -f "${work_dir}/tunnel.json"
    printf '# token mode\nhostname: %s\n' "$argo_domain" > "${work_dir}/tunnel.yml"
    echo "$argo_auth" > "${work_dir}/argo_token"
    chmod 600 "${work_dir}/argo_token"
    cat > /etc/systemd/system/argo.service << EOF
[Unit]
Description=Cloudflare Tunnel
After=network.target

[Service]
Type=simple
NoNewPrivileges=yes
TimeoutStartSec=0
ExecStart=/etc/sing-box/argo tunnel --edge-ip-version auto --no-autoupdate --protocol $(get_argo_proto) run --token ${argo_auth}
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    if ! systemctl enable argo; then
        yellow "⚠ argo 设置开机自启失败，重启 VPS 后可能不会自动拉起隧道，请检查：systemctl status argo"
    fi
    if restart_argo; then
        sleep 2
        get_info
        green "\n固定隧道配置完成，域名：${argo_domain}\n"
        print_argo_dashboard_hint
        return 0
    else
        red "\n隧道配置已写入，但 argo 服务重启失败，节点当前不可用"
        red "请检查：journalctl -u argo -n 50 --no-pager\n"
        return 1
    fi
}

# ── 切换 cloudflared 回源协议 ─────────────────────
# 直接修改现有 argo.service 的 --protocol 参数，不重建 unit、不读取 Token 文件，
# 所以即使 argo_token 文件缺失（Token 只存在于 unit 里）也能正常切换。
set_argo_protocol() {
    is_fixed_tunnel_configured || { yellow "尚未配置固定隧道，请先选择 4 配置"; return 0; }
    local unit="/etc/systemd/system/argo.service"
    local cur new choice unit_bak
    # 当前协议以 unit 里实际生效的为准，读不到再回落到记录文件
    cur=$(grep -E '^ExecStart=' "$unit" 2>/dev/null | grep -oE -- '--protocol [A-Za-z0-9]+' | head -1 | awk '{print $2}')
    [ -z "$cur" ] && cur=$(get_argo_proto)
    clear; echo ""
    green "=== Argo 回源协议（cloudflared → Cloudflare 边缘）===\n"
    yellow "当前：${cur}\n"
    green  "1. http2  (TCP，默认)"
    green  "2. quic   (UDP，需出站 UDP 7844 可通)"
    green  "3. auto   (由 cloudflared 自动选择并回退)"
    purple "0. 返回"
    reading "\n请输入选择: " choice
    case "$choice" in
        1) new="http2" ;;
        2) new="quic" ;;
        3) new="auto" ;;
        *) return 0 ;;
    esac
    [ "$new" = "$cur" ] && { yellow "协议未变化"; return 0; }

    # unit 还是占位的 /bin/true（隧道凭据未就绪）：只记录偏好，下次配置固定隧道时生效
    if ! grep -q '^ExecStart=/etc/sing-box/argo tunnel' "$unit" 2>/dev/null; then
        echo "$new" > "$argo_proto_file"
        chmod 600 "$argo_proto_file"
        yellow "argo 服务尚未生成有效配置，已记录协议 ${new}，将在下次「配置固定隧道」时生效"
        return 0
    fi

    # unit 里可能含 Token，备份文件由 mktemp 创建（权限 600），所有分支都要清理
    unit_bak=$(mktemp) && cp "$unit" "$unit_bak" || { rm -f "$unit_bak"; red "备份 argo.service 失败，已取消"; return 1; }
    if grep -E '^ExecStart=' "$unit" | grep -q -- '--protocol '; then
        sed -i -E "/^ExecStart=/s/--protocol [A-Za-z0-9]+/--protocol ${new}/" "$unit"
    else
        sed -i -E "/^ExecStart=/s|(argo tunnel)|\\1 --protocol ${new}|" "$unit"
    fi
    if ! grep -E '^ExecStart=' "$unit" | grep -q -- "--protocol ${new}"; then
        cp "$unit_bak" "$unit"; rm -f "$unit_bak"
        red "修改 argo.service 失败，已恢复原配置"
        return 1
    fi

    echo "$new" > "$argo_proto_file"
    chmod 600 "$argo_proto_file"
    systemctl daemon-reload
    if restart_argo; then
        rm -f "$unit_bak"
        green "已切换到 ${new}，请测试节点；若不通可切回 http2"
        return 0
    fi

    # 重启失败：回滚 unit / 记录文件 / yml，再拉起一次
    yellow "argo 重启失败，正在回滚到 ${cur}…"
    cp "$unit_bak" "$unit"; rm -f "$unit_bak"
    echo "$cur" > "$argo_proto_file"
    systemctl daemon-reload
    if restart_argo; then
        red "已回滚到 ${cur}，请检查：journalctl -u argo -n 50 --no-pager"
    else
        red "回滚后 argo 仍未能启动，请检查：journalctl -u argo -n 50 --no-pager"
    fi
    return 1
}

# ── Argo 管理菜单 ─────────────────────────────────
manage_argo() {
    local argo_status
    argo_status=$(check_argo 2>&1)
    clear; echo ""
    green "=== Argo 隧道管理 === 状态: ${argo_status}\n"
    is_fixed_tunnel_configured && green "当前域名: $(get_fixed_domain)\n" || yellow "固定隧道尚未配置\n"
    green  "1. 启动 Argo"
    green  "2. 停止 Argo"
    green  "3. 重启 Argo"
    green  "4. 配置固定隧道"
    green  "5. 切换回源协议 (当前: $(get_argo_proto))"
    purple "0. 返回主菜单"
    skyblue "————"
    reading "\n请输入选择: " choice
    case "$choice" in
        1) is_fixed_tunnel_configured || { yellow "尚未配置固定隧道，请先选择 4 配置"; return 0; }
           start_argo;   return 0 ;;
        2) stop_argo;    return 0 ;;
        3) is_fixed_tunnel_configured || { yellow "尚未配置固定隧道，请先选择 4 配置"; return 0; }
           restart_argo; return 0 ;;
        4) configure_fixed_tunnel; return 0 ;;
        5) set_argo_protocol; return 0 ;;
        0) return 1 ;;
        *) red "无效选项！"; return 0 ;;
    esac
}

# ── sing-box 管理菜单 ─────────────────────────────
manage_singbox() {
    local sb_status
    while true; do
        sb_status=$(check_singbox 2>&1)
        clear; echo ""
        green "=== sing-box 管理 === 状态: ${sb_status}\n"
        green  "1. 启动 sing-box"
        green  "2. 停止 sing-box"
        green  "3. 重启 sing-box"
        purple "0. 返回主菜单"
        skyblue "————"
        reading "\n请输入选择: " choice
        case "$choice" in
            1) start_singbox ;;
            2) stop_singbox ;;
            3) restart_singbox ;;
            0) return ;;
            *) red "无效选项！"; sleep 1 ;;
        esac
    done
}

# ── 卸载核心逻辑（共享） ──────────────────────────
_do_uninstall_core() {
    local keep_config="${1:-false}"
    BACKUP_SUCCESS=false

    if [ "$keep_config" = true ]; then
        yellow "正在备份节点配置以便重装时恢复…"
        mkdir -p "$backup_dir"
        chmod 700 "$backup_dir"
        # rm -f "${backup_dir}"/* 对子目录报错且漏掉隐藏文件（acme/.acme.sh/protocol_creds），
        # 用 find 逐项清空才能处理隐藏文件和子目录。
        find "$backup_dir" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null

        [ -f "${conf_dir}/inbounds.json" ]  && cp "${conf_dir}/inbounds.json"  "${backup_dir}/inbounds.json"
        [ -f "${work_dir}/cert.pem" ]        && cp "${work_dir}/cert.pem"        "${backup_dir}/cert.pem"
        [ -f "${work_dir}/private.key" ]     && cp "${work_dir}/private.key"     "${backup_dir}/private.key"
        [ -f "${work_dir}/tunnel.yml" ]      && cp "${work_dir}/tunnel.yml"      "${backup_dir}/tunnel.yml"
        [ -f "${work_dir}/cf.env" ]          && cp "${work_dir}/cf.env"          "${backup_dir}/cf.env"
        [ -f "${work_dir}/argo_token" ]      && cp "${work_dir}/argo_token"      "${backup_dir}/argo_token"
        [ -f "${work_dir}/argo_proto" ]      && cp "${work_dir}/argo_proto"      "${backup_dir}/argo_proto"
        [ -f "${work_dir}/protocols.list" ]  && cp "${work_dir}/protocols.list"  "${backup_dir}/protocols.list"
        [ -f "$hy2_hop_file" ]               && cp "$hy2_hop_file"               "${backup_dir}/hy2_hop.env"
        [ -f "${work_dir}/protocols_acme.list" ] && cp "${work_dir}/protocols_acme.list" "${backup_dir}/protocols_acme.list"
        [ -d "${work_dir}/acme" ]      && cp -r "${work_dir}/acme"      "${backup_dir}/acme"
        [ -d "${work_dir}/.acme.sh" ]  && cp -r "${work_dir}/.acme.sh"  "${backup_dir}/.acme.sh"
        [ -f "${work_dir}/reality.key" ]     && cp "${work_dir}/reality.key"     "${backup_dir}/reality.key"
        [ -f "${work_dir}/reality.shortid" ] && cp "${work_dir}/reality.shortid" "${backup_dir}/reality.shortid"
        [ -d "${work_dir}/protocol_creds" ]  && cp -r "${work_dir}/protocol_creds" "${backup_dir}/protocol_creds"
        [ -f "${work_dir}/sshd_af_added.flag" ] && cp "${work_dir}/sshd_af_added.flag" "${backup_dir}/sshd_af_added.flag"
        [ -s "$xray_conf" ] && cp "$xray_conf" "${backup_dir}/xray-config.json"
        # autofix 日志记录了被自动注释的系统文件及行号，须随节点配置一起备份，
        # 否则重装后日志丢失，彻底卸载时无法恢复那些被注释的系统配置行。
        [ -f "$BBR_AUTOFIX_LOG" ]  && cp "$BBR_AUTOFIX_LOG"  "${backup_dir}/bbr-autofix.log"
        [ -f "$IPV6_AUTOFIX_LOG" ] && cp "$IPV6_AUTOFIX_LOG" "${backup_dir}/ipv6-autofix.log"
        chmod -R go-rwx "$backup_dir" 2>/dev/null

        if [ -s "${backup_dir}/inbounds.json" ]; then
            # inbounds.json 才是"节点配置已备份"的判据；cert.pem 仅在用过自签证书时才有，
            # 缺失属正常场景（全部协议用 acme 证书），只提示、不判失败。
            if [ -s "${backup_dir}/cert.pem" ]; then
                green "节点配置与证书已备份至 ${backup_dir}，重装时将自动检测并询问是否恢复"
            else
                yellow "提示：未检测到自签证书（cert.pem），如协议均使用 acme 证书属正常现象"
                green "节点配置已备份至 ${backup_dir}，重装时将自动检测并询问是否恢复"
            fi
            BACKUP_SUCCESS=true
        else
            red "备份失败（inbounds.json 缺失），将按未保留配置继续卸载"
            rm -rf "$backup_dir" 2>/dev/null
        fi
    else
        rm -rf "$backup_dir" 2>/dev/null
        # 彻底卸载（不保留配置）时才清理 acme 相关的 cron 任务（续期检查 + 证书同步）；
        # 保留配置场景下这些任务在重装恢复后仍需继续运行，不能清
        _crontab_remove_matching "# sing-box-extra-protocols acme"

        # 彻底卸载时恢复系统层改动：禁用 IPv6 的 sysctl、BBR sysctl、
        # initcwnd/initrwnd（独立 systemd service + 脚本，不在 sysctl.d）、
        # sshd 的 AddressFamily inet（仅在本脚本添加时才删）。
        rm -f /etc/sysctl.d/99-disable-ipv6.conf /etc/sysctl.d/99-wot-proxy-tuning.conf
        # 只删本脚本明确创建的 .bak.* 文件，不用通配符扫全目录，避免误删其他软件/用户的备份；
        # sysctl.d 下的 .bak.* 由 bbr_clean/IPv6 autofix 生成，残留的保留不动。
        bbr_remove_initcwnd
        bbr_restore_autofixed_lines
        restore_autofixed_lines "$IPV6_AUTOFIX_LOG"
        # 仅当本脚本在 setup_firewall_base() 中添加过（标记文件 sshd_af_added.flag）才删，用户原有的该行不动。
        if [ -f "${work_dir}/sshd_af_added.flag" ]; then
            if grep -q "^AddressFamily inet" /etc/ssh/sshd_config 2>/dev/null; then
                sed -i '/^AddressFamily inet/d' /etc/ssh/sshd_config
                if sshd -t 2>/dev/null; then
                    systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null
                else
                    yellow "警告：移除 sshd AddressFamily inet 后配置测试失败，请手动检查 /etc/ssh/sshd_config"
                fi
            fi
        fi
        sysctl --system >/dev/null 2>&1
    fi

    systemctl stop    sing-box argo xray 2>/dev/null
    systemctl disable sing-box argo xray 2>/dev/null
    systemctl daemon-reload
    rm -f /etc/systemd/system/sing-box.service /etc/systemd/system/argo.service /etc/systemd/system/xray.service

    local hy2_port
    hy2_port=$(jq -r '.inbounds[] | select(.type=="hysteria2") | .listen_port' \
        "${conf_dir}/inbounds.json" 2>/dev/null)
    if [ -n "$hy2_port" ] && [ "$hy2_port" != "null" ]; then
        remove_port "${hy2_port}/udp"
    else
        yellow "警告：无法读取 Hy2 端口，防火墙规则可能未清理，请手动检查 iptables\n"
    fi

    # 清理备用协议（TUIC / Reality / AnyTLS）占用的端口
    if [ -f "${work_dir}/protocols.list" ]; then
        local _ep_tag _ep_port _ep_proto
        while IFS= read -r _ep_tag; do
            [ -z "$_ep_tag" ] && continue
            _ep_port=$(jq -r --arg t "$_ep_tag" '.inbounds[] | select(.tag == $t) | .listen_port' \
                "${conf_dir}/inbounds.json" 2>/dev/null)
            case "$_ep_tag" in
                tuic) _ep_proto="udp" ;;
                *)    _ep_proto="tcp" ;;
            esac
            if [ -n "$_ep_port" ] && [ "$_ep_port" != "null" ]; then
                remove_port "${_ep_port}/${_ep_proto}"
            fi
        done < "${work_dir}/protocols.list"
    fi

    # 清理端口跳跃的 nat 规则（无论是否保留配置：重装恢复时会重建）
    hy2_hop_remove

    rm -rf "${work_dir}"
    [ -L /usr/bin/sb ] && rm -f /usr/bin/sb
}

# ── 卸载（交互） ──────────────────────────────────
uninstall_singbox() {
    reading "确定要卸载 sing-box 吗? (y/n): " choice
    [[ "$choice" != [yY] ]] && { purple "已取消卸载\n"; return; }

    reading "是否保留节点配置与证书（UUID/端口/隧道/pinSHA256）以便重装时恢复？(y/n，回车默认 y): " keep_choice
    local keep_config=false
    [[ -z "$keep_choice" || "$keep_choice" == [yY] ]] && keep_config=true

    yellow "正在卸载…"
    _do_uninstall_core "$keep_config"

    if $keep_config && [ "${BACKUP_SUCCESS:-false}" = true ]; then
        green "\nsing-box 卸载完成，节点配置与证书已保留，下次安装时可选择恢复\n"
    else
        green "\nsing-box 卸载完成\n"
    fi
    exit 0
}

# ── 快捷指令 ──────────────────────────────────────
# 下载最新脚本到临时文件并做基本校验，成功则输出临时文件路径
_fetch_script() {
    local tmp
    tmp=$(mktemp) || return 1
    if curl -fsSL "$SCRIPT_URL" -o "$tmp" \
       && [ -s "$tmp" ] \
       && head -1 "$tmp" | grep -q '^#!.*bash' \
       && grep -q 'install_singbox' "$tmp" \
       && bash -n "$tmp" 2>/dev/null; then
        echo "$tmp"
    else
        rm -f "$tmp"
        return 1
    fi
}

# sb 始终运行本地完整脚本；需要更新时用菜单 9
create_shortcut() {
    local tmp
    tmp=$(_fetch_script) || { red "\n快捷指令创建失败：脚本下载或校验失败\n"; return 1; }
    mkdir -p "${work_dir}"
    install -m 755 "$tmp" "${work_dir}/sb.sh" && rm -f "$tmp"
    ln -sf "${work_dir}/sb.sh" /usr/bin/sb
    [ -s /usr/bin/sb ] && green "\n快捷指令 sb 创建成功\n" || red "\n快捷指令创建失败\n"
}

# ── 更新脚本 ──────────────────────────────────────
update_script() {
    yellow "正在从 GitHub 拉取最新脚本…\n"
    local tmp bak="${work_dir}/sb.sh.bak"
    tmp=$(_fetch_script) || { red "更新失败：下载内容异常，本地脚本未变动\n"; return 1; }
    mkdir -p "${work_dir}"
    [ -f "${work_dir}/sb.sh" ] && cp "${work_dir}/sb.sh" "$bak"
    if ! install -m 755 "$tmp" "${work_dir}/sb.sh"; then
        rm -f "$tmp"
        [ -f "$bak" ] && mv "$bak" "${work_dir}/sb.sh"
        red "更新失败：无法写入 ${work_dir}/sb.sh，已回滚到旧版本\n"
        return 1
    fi
    rm -f "$tmp" "$bak"
    ln -sf "${work_dir}/sb.sh" /usr/bin/sb
    green "脚本已更新，请重新运行 sb\n"
    exit 0
}

# ── 主菜单 ────────────────────────────────────────
# ── SSH 防护管理 ──────────────────────────────────
manage_fail2ban() {
    clear; echo ""
    green "=== SSH 防护 (fail2ban) ===\n"

    if ! command_exists fail2ban-client; then
        yellow "fail2ban 未安装"
        green  "1. 安装并启用 SSH 防护"
        purple "0. 返回主菜单"
        skyblue "————"
        reading "\n请输入选择: " choice
        case "$choice" in
            1)
                install_packages fail2ban || { red "安装失败"; return 0; }

                local ssh_ports
                ssh_ports=$(ss -tlnpH 2>/dev/null | awk '/sshd/{print $4}' | grep -oE '[0-9]+$' | sort -un | paste -sd, -)
                [ -z "$ssh_ports" ] && ssh_ports=$(grep -E '^[[:space:]]*Port[[:space:]]+' /etc/ssh/sshd_config 2>/dev/null | awk '{print $2}' | sort -un | paste -sd, -)
                [ -z "$ssh_ports" ] && ssh_ports=22

                cat > /etc/fail2ban/jail.local << EOF
[sshd]
enabled  = true
port     = ${ssh_ports}
backend  = systemd
maxretry = 5
bantime  = 3600
findtime = 600
EOF
                systemctl enable fail2ban
                systemctl restart fail2ban
                if systemctl is-active fail2ban &>/dev/null; then
                    green "\nfail2ban 已启用，正在保护 SSH 端口 ${ssh_ports}\n"
                else
                    red "\nfail2ban 启动失败，请检查日志: journalctl -u fail2ban\n"
                fi
                return 0
                ;;
            0) return 1 ;;
            *) red "无效选项"; return 0 ;;
        esac
    fi

    local f2b_status
    if systemctl is-active fail2ban &>/dev/null; then
        f2b_status="running"
    else
        f2b_status="not running"
    fi

    local banned_count
    banned_count=$(fail2ban-client status sshd 2>/dev/null \
        | grep "Currently banned" | grep -oE '[0-9]+$')
    [ -z "$banned_count" ] && banned_count=0

    green "状态: ${f2b_status}    当前封禁数: ${banned_count}\n"
    green  "1. 启动 fail2ban"
    green  "2. 停止 fail2ban"
    green  "3. 重启 fail2ban"
    green  "4. 查看被封禁 IP 列表"
    green  "5. 解封指定 IP"
    red    "6. 卸载 fail2ban"
    purple "0. 返回主菜单"
    skyblue "————"
    reading "\n请输入选择: " choice
    case "$choice" in
        1) systemctl start fail2ban   && green "已启动"; return 0 ;;
        2) systemctl stop fail2ban    && green "已停止"; return 0 ;;
        3) systemctl restart fail2ban && green "已重启"; return 0 ;;
        4)
            echo ""
            fail2ban-client status sshd 2>/dev/null || yellow "暂无数据"
            return 0
            ;;
        5)
            reading "请输入要解封的 IP: " unban_ip
            [ -z "$unban_ip" ] && { red "IP 不能为空"; return 0; }
            fail2ban-client set sshd unbanip "$unban_ip" \
                && green "已解封 ${unban_ip}" \
                || red "解封失败，请确认该 IP 是否在封禁列表中"
            return 0
            ;;
        6)
            reading "确定要卸载 fail2ban 吗? (y/n): " confirm
            if [[ "$confirm" == [yY] ]]; then
                systemctl stop fail2ban 2>/dev/null
                systemctl disable fail2ban 2>/dev/null
                apt-get remove -y fail2ban 2>/dev/null
                green "fail2ban 已卸载"
                return 0
            else
                purple "已取消"
                return 1
            fi
            ;;
        0) return 1 ;;
        *) red "无效选项"; return 0 ;;
    esac
}

# ── BBR 网络调优管理 ──────────────────────────────────
BBR_CONF="/etc/sysctl.d/99-wot-proxy-tuning.conf"
BBR_KEYWORDS='tcp_|rmem|wmem|conntrack|congestion_control|qdisc'
BBR_INITCWND_UNIT="/etc/systemd/system/wot-initcwnd.service"
BBR_INITCWND_SCRIPT="/usr/local/sbin/wot-initcwnd.sh"
# 自动注释冲突配置的记录（文件路径<TAB>行号），关闭调优/卸载时据此恢复原状；
# BBR 和 IPv6 各自独立，避免互相漏恢复。
BBR_AUTOFIX_LOG="/etc/sing-box/bbr-autofix.log"
IPV6_AUTOFIX_LOG="/etc/sing-box/ipv6-autofix.log"

# initcwnd/initrwnd 是路由属性（非 sysctl），需用 ip route 单独设置：调到 32（内核默认约 10）可让短连接首屏少等一个 RTT，
# 对高延迟节点有感；带宽 ≤100Mbps 的链路需谨慎（首波突发可能打穿限速器）。
# 路由重启即失效，故用开机 systemd 服务持久化，每次开机现查网关/网卡（不写死 IP，失败不中断开机）。
bbr_apply_initcwnd() {
    local gw iface
    gw=$(ip route show default 2>/dev/null | awk '{print $3; exit}')
    iface=$(ip route show default 2>/dev/null | awk '{print $5; exit}')
    if [ -z "$gw" ] || [ -z "$iface" ]; then
        yellow "未找到默认路由网关，跳过 initcwnd 设置\n"
        return 1
    fi
    if ! ip route replace default via "$gw" dev "$iface" initcwnd 32 initrwnd 32 2>/dev/null; then
        yellow "initcwnd 设置失败（部分虚拟化平台不支持），跳过\n"
        return 1
    fi
    cat > "$BBR_INITCWND_SCRIPT" << 'EOF'
#!/bin/bash
# 由 sing-box.sh 网络调优模块生成，开机时重新应用 initcwnd/initrwnd
GW=$(ip route show default 2>/dev/null | awk '{print $3; exit}')
IF=$(ip route show default 2>/dev/null | awk '{print $5; exit}')
[ -n "$GW" ] && [ -n "$IF" ] && ip route replace default via "$GW" dev "$IF" initcwnd 32 initrwnd 32
exit 0
EOF
    chmod +x "$BBR_INITCWND_SCRIPT"
    cat > "$BBR_INITCWND_UNIT" << EOF
[Unit]
Description=wot-proxy initcwnd/initrwnd tuning
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${BBR_INITCWND_SCRIPT}

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload >/dev/null 2>&1
    systemctl enable --now wot-initcwnd.service >/dev/null 2>&1
    return 0
}

bbr_remove_initcwnd() {
    local gw iface
    gw=$(ip route show default 2>/dev/null | awk '{print $3; exit}')
    iface=$(ip route show default 2>/dev/null | awk '{print $5; exit}')
    systemctl disable --now wot-initcwnd.service >/dev/null 2>&1
    rm -f "$BBR_INITCWND_UNIT" "$BBR_INITCWND_SCRIPT"
    systemctl daemon-reload >/dev/null 2>&1
    # 尝试把路由恢复成不带 initcwnd/initrwnd 的状态（去掉持久化即可防止开机重设，
    # 这里额外把当前运行时的路由也顺手清掉，避免用户不重启就一直带着旧值）。
    if [ -n "$gw" ] && [ -n "$iface" ]; then
        ip route replace default via "$gw" dev "$iface" 2>/dev/null
    fi
}

bbr_get_status() {
    local cc qdisc initcwnd_state
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null)
    if ip route show default 2>/dev/null | grep -q 'initcwnd 32'; then
        initcwnd_state="initcwnd=32"
    else
        initcwnd_state="initcwnd=默认"
    fi
    if [ -f "$BBR_CONF" ]; then
        local scenario
        scenario=$(grep -m1 "^# 场景:" "$BBR_CONF" 2>/dev/null | sed 's/^# 场景: *//')
        if [ -n "$scenario" ]; then
            echo "本脚本调优: 已启用 (${cc} + ${qdisc} + ${initcwnd_state})，当前场景: ${scenario}"
        else
            echo "本脚本调优: 已启用 (${cc} + ${qdisc} + ${initcwnd_state})"
        fi
    elif [ "$cc" = "bbr" ]; then
        echo "本脚本调优: 未启用，但检测到其他来源已开启 BBR (${cc} + ${qdisc})"
    else
        echo "本脚本调优: 未启用 (当前: ${cc} + ${qdisc})"
    fi
}

# 按机器物理内存返回 rmem/wmem 缓冲区上限的安全封顶值（字节）。
# 用于给 BDP 公式算出的值兜底，避免小内存机器被算出的大缓冲值占满内存。
bbr_mem_buffer_cap() {
    local mem_kb mem_mb
    mem_kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null)
    mem_mb=$(( ${mem_kb:-1048576} / 1024 ))
    if [ "$mem_mb" -lt 512 ]; then
        echo $((8 * 1024 * 1024))
    elif [ "$mem_mb" -lt 1024 ]; then
        echo $((16 * 1024 * 1024))
    elif [ "$mem_mb" -lt 2048 ]; then
        echo $((32 * 1024 * 1024))
    elif [ "$mem_mb" -lt 4096 ]; then
        echo $((64 * 1024 * 1024))
    else
        echo $((128 * 1024 * 1024))
    fi
}

# 只处理 BBR_CONF 里写了、且生效值与其不一致的参数键，不做模糊关键词匹配（避免像 bbr_clean 那样误伤 conntrack 等无关配置）。
# 静默执行，自动备份后注释，供 bbr_write_conf 写完配置后立即调用。
bbr_autofix_conflicts() {
    local conf="$1" key val actual line fixed_any=0
    # 同一文件在一次调用中只在首次修改前备份一次（保留最初状态），用换行分隔的字符串记录已备份文件（bash 3 兼容，不用关联数组）。
    local backed_up_files=$'\n'
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ "$line" =~ ^[[:space:]]*$ ]] && continue
        key=$(echo "$line" | sed -E 's/^([^=]+)=.*/\1/' | xargs)
        val=$(echo "$line" | sed -E 's/^[^=]+=(.*)$/\1/' | xargs)
        [ -z "$key" ] && continue
        actual=$(sysctl -n "$key" 2>/dev/null | xargs)
        [ -z "$actual" ] && continue          # 内核不支持这个参数，跳过
        [ "$actual" = "$val" ] && continue    # 生效值已经和期望一致，无需处理

        # 生效值不一致，说明有别的文件在覆盖 —— 逐个文件检查是否定义了这个 key
        # 且值不同，是的话注释掉那一行。/usr/lib/sysctl.d/ 属于系统包管理，不动。
        local f
        for f in /etc/sysctl.d/*.conf /etc/sysctl.conf; do
            [ -f "$f" ] || continue
            [ "$f" = "$conf" ] && continue
            [[ "$f" == *.bak || "$f" =~ \.bak\.[0-9]+$ ]] && continue
            grep -qE "^[[:space:]]*${key//./\\.}[[:space:]]*=" "$f" 2>/dev/null || continue
            if [[ "$backed_up_files" != *$'\n'"$f"$'\n'* ]]; then
                rm -f "${f}.bak."[0-9]*
                cp "$f" "${f}.bak.$(date +%Y%m%d%H%M%S)"
                backed_up_files="${backed_up_files}${f}"$'\n'
            fi
            local ln
            while IFS=: read -r ln; do
                [ -z "$ln" ] && continue
                mkdir -p "$(dirname "$BBR_AUTOFIX_LOG")" 2>/dev/null
                printf '%s\t%s\n' "$f" "$ln" >> "$BBR_AUTOFIX_LOG"
            done < <(grep -nE "^[[:space:]]*${key//./\\.}[[:space:]]*=" "$f" 2>/dev/null | grep -vE '^[0-9]+:[[:space:]]*#' | cut -d: -f1)
            sed -i -E "/^[[:space:]]*#/! s|^([[:space:]]*${key//./\\.}[[:space:]]*=.*)\$|# [由sing-box.sh自动清理] \1|" "$f"
            fixed_any=1
        done
        # /usr/lib/sysctl.d/ 只提示不动手
        local libf
        for libf in /usr/lib/sysctl.d/*.conf; do
            [ -f "$libf" ] || continue
            grep -qE "^[[:space:]]*${key//./\\.}[[:space:]]*=" "$libf" 2>/dev/null || continue
            yellow "提示：${libf}（系统/厂商配置）中也定义了 ${key}，脚本不会修改该文件；如仍有冲突请手动处理。"
        done
    done < <(grep -E '^net\.|^kernel\.|^vm\.|^fs\.' "$conf" 2>/dev/null)

    if [ "$fixed_any" = 1 ]; then
        sysctl --system >/dev/null 2>&1
        yellow "检测到其他配置文件覆盖了本次调优参数，已自动注释冲突行并重新加载（原文件已备份为 .bak.时间戳，仅保留最新一份）\n"
    fi
}

bbr_write_conf() {
    # $1 = rmem/wmem 上限字节数, $2 = 场景描述文字, $3 = RTT毫秒（可选，用于 notsent_lowat 分档，默认150）
    local buf="$1" desc="$2" rtt="${3:-150}" notsent_lowat
    if [ "$rtt" -ge 120 ]; then
        notsent_lowat=16384
    else
        notsent_lowat=32768
    fi
    cat > "$BBR_CONF" << EOF
# 由 sing-box.sh 网络调优模块生成
# 场景: ${desc}
# 生成时间: $(date)

# ── 拥塞控制 ──
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# ── 缓冲区 (随场景变化) ──
net.core.rmem_max = ${buf}
net.core.wmem_max = ${buf}
net.ipv4.tcp_rmem = 4096 87380 ${buf}
net.ipv4.tcp_wmem = 4096 65536 ${buf}

# ── 连接队列 ──
net.core.netdev_max_backlog = 8192
net.core.somaxconn = 4096
net.ipv4.tcp_max_syn_backlog = 4096

# ── TCP 连接优化 ──
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_sack = 1
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_slow_start_after_idle = 0

# ── 以下参数按 RTT 分档（≥120ms 用 16384，否则 32768） ──
net.ipv4.tcp_notsent_lowat = ${notsent_lowat}

# ── 以下为固定参数，与硬件规格/场景无关，任何机器统一使用 ──
net.ipv4.tcp_autocorking = 0
net.ipv4.tcp_no_metrics_save = 0
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_rfc1337 = 1
net.ipv4.tcp_timestamps = 1
net.ipv4.udp_rmem_min = 8192
net.ipv4.udp_wmem_min = 8192
EOF
    # 显式写回标准 Linux 默认值：sysctl --system 只应用文件里存在的键，仅"不写"不会让此前改过的参数复位。
    # tcp_max_tw_buckets 默认值随内存变化、无统一常量，不重置；如曾应用激进参数组，请重启恢复。
    cat >> "$BBR_CONF" << EOF

# ── 显式重置为内核默认值（避免此前激进参数组/旧版本脚本的残留）──
net.ipv4.tcp_fin_timeout = 60
net.ipv4.tcp_retries2 = 15
net.ipv4.tcp_syn_retries = 6
net.ipv4.tcp_synack_retries = 5
net.ipv4.tcp_orphan_retries = 0
net.ipv4.tcp_mtu_probing = 0
EOF
    sysctl --system >/dev/null 2>&1
    # 先自动消除冲突：BBR_CONF 与实际生效值不一致说明别的文件在覆盖它，定位并备份后注释掉对应行，无需用户再手动扫描/清理。
    bbr_autofix_conflicts "$BBR_CONF"
    local cc qdisc rmem
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null)
    rmem=$(sysctl -n net.core.rmem_max 2>/dev/null)
    if [ "$cc" = "bbr" ] && [ "$qdisc" = "fq" ] && [ "$rmem" = "$buf" ]; then
        green "\n已应用「${desc}」\n拥塞控制: ${cc}    队列: ${qdisc}    缓冲区上限: ${rmem}    notsent_lowat: ${notsent_lowat}\n"
    else
        red "\n配置已写入，但验证异常 (拥塞控制=${cc}, 队列=${qdisc}, 缓冲区=${rmem}，期望值=${buf})\n请检查是否有其他文件覆盖了此设置（可用「扫描冲突配置」查看）\n"
    fi
    local initcwnd_choice
    reading "是否同时启用 initcwnd/initrwnd=32（加快短连接首屏，低带宽/有限速的链路不建议）？(y/N): " initcwnd_choice
    if [[ "$initcwnd_choice" =~ ^[yY]$ ]]; then
        if bbr_apply_initcwnd; then
            green "initcwnd/initrwnd: 32（已设置并持久化，短连接首屏更快）\n"
        fi
    else
        bbr_remove_initcwnd >/dev/null 2>&1
    fi
    return 0
}

bbr_apply_menu() {
    clear; echo ""
    green "=== 选择调优场景 ===\n"
    green  "1. 日常场景      缓冲区 8MB  | 不追求跑满带宽，网页/聊天/一般视频够用"
    green  "2. 大文件/下载   缓冲区 32MB | 追求单连接吞吐，适合美国等高延迟节点"
    green  "3. 低延迟场景    缓冲区 4MB  | 韩国/日本等低延迟节点，游戏/实时性优先"
    green  "4. 自定义带宽    输入 Mbps，按 BDP 公式现算"
    purple "0. 返回上一级"
    skyblue "————"
    reading "\n请输入选择: " choice
    [ "$choice" = "0" ] && return 1
    case "$choice" in
        1) bbr_write_conf 8388608 "日常场景 (8MB)" 150 ;;
        2) bbr_write_conf 33554432 "大文件/下载场景 (32MB)" 200 ;;
        3) bbr_write_conf 4194304 "低延迟场景 (4MB)" 50 ;;
        4)
            reading "请输入带宽 (Mbps): " bw
            if ! [[ "$bw" =~ ^[1-9][0-9]*$ ]]; then
                red "输入无效，请输入正整数"
                return 0
            fi
            reading "请输入预估RTT毫秒 (不清楚直接回车，默认150ms): " rtt
            [ -z "$rtt" ] && rtt=150
            if ! [[ "$rtt" =~ ^[1-9][0-9]*$ ]]; then
                red "RTT 输入无效，请输入正整数"
                return 0
            fi
            local bw_bps bdp_bytes buf_bytes mem_cap
            bw_bps=$((bw * 1000000))
            bdp_bytes=$((bw_bps * rtt / 1000 / 8))
            buf_bytes=$((bdp_bytes * 2))
            [ "$buf_bytes" -lt 4194304 ] && buf_bytes=4194304
            # 先按硬性上限 128MB 截断，再用机器内存做安全封顶（小内存机器封顶更低，
            # 防止 BDP 公式在小内存实例上算出过大的值而挤占可用内存）。
            [ "$buf_bytes" -gt 134217728 ] && buf_bytes=134217728
            mem_cap=$(bbr_mem_buffer_cap)
            if [ "$buf_bytes" -gt "$mem_cap" ]; then
                yellow "\n按 BDP 公式算出的缓冲区超过本机内存安全上限，已从 $((buf_bytes / 1024 / 1024))MB 封顶至 $((mem_cap / 1024 / 1024))MB\n"
                buf_bytes="$mem_cap"
            fi
            yellow "\nBDP ≈ $((bdp_bytes / 1024 / 1024))MB，取2倍余量，最终缓冲区上限 = $((buf_bytes / 1024 / 1024))MB\n"
            bbr_write_conf "$buf_bytes" "自定义 (${bw}Mbps / ${rtt}ms RTT)" "$rtt"
            ;;
        0) return 1 ;;
        *) red "无效选项"; return 0 ;;
    esac
}

restore_autofixed_lines() {
    # $1 = 日志路径。按"文件+行号"精确恢复，不用 .bak 整份回滚。
    local log="$1"
    [ -f "$log" ] || return 0
    local file line restored=0
    while IFS=$'\t' read -r file line; do
        [ -z "$file" ] && continue
        [ -z "$line" ] && continue
        [ -f "$file" ] || continue
        if sed -n "${line}p" "$file" 2>/dev/null | grep -qE '^[[:space:]]*# \[由sing-box\.sh(自动清理|注释)\] '; then
            sed -i -E "${line}s~^([[:space:]]*)# \[由sing-box\.sh(自动清理|注释)\] ~\1~" "$file"
            restored=1
        fi
    done < "$log"
    if [ "$restored" = 1 ]; then
        sysctl --system >/dev/null 2>&1
        yellow "已恢复此前被自动注释的其他配置文件中的原始设置\n"
    fi
    rm -f "$log"
}

bbr_restore_autofixed_lines() {
    restore_autofixed_lines "$BBR_AUTOFIX_LOG"
}

bbr_disable() {
    if [ ! -f "$BBR_CONF" ] && [ ! -f "$BBR_INITCWND_UNIT" ]; then
        yellow "\n未检测到本脚本生成的调优配置，无需关闭\n"
        return 0
    fi
    reading "确定要关闭本脚本的调优配置吗? 将恢复系统默认值 (y/n): " confirm
    if [[ "$confirm" == [yY] ]]; then
        local ts
        if [ -f "$BBR_CONF" ]; then
            ts=$(date +%Y%m%d%H%M%S)
            mv "$BBR_CONF" "${BBR_CONF}.bak.${ts}"
        fi
        bbr_remove_initcwnd
        bbr_restore_autofixed_lines
        sysctl --system >/dev/null 2>&1
        if [ -n "$ts" ]; then
            green "\n已关闭，配置已备份为 ${BBR_CONF}.bak.${ts}\n"
        else
            green "\n已关闭（仅清理了 initcwnd 持久化配置，未发现 sysctl 调优文件）\n"
        fi
    else
        purple "已取消"
    fi
    return 0
}

bbr_scan() {
    clear; echo ""
    green "=== 扫描现有配置中的网络调优相关设置 ===\n"
    yellow "(只读，不会做任何修改)\n"

    declare -gA BBR_SCAN_FILES=()
    local files
    files=$(grep -rlE "$BBR_KEYWORDS" /etc/sysctl.d/ /etc/sysctl.conf /usr/lib/sysctl.d/ 2>/dev/null)
    if [ -z "$files" ]; then
        yellow "未发现相关配置文件。"
        return 0
    fi

    local idx=0
    for f in $files; do
        idx=$((idx + 1))
        BBR_SCAN_FILES[$idx]="$f"
        if [ "$f" = "$BBR_CONF" ]; then
            skyblue "[${idx}] ${f}  ← 本脚本生成的配置（用「关闭调优」处理，不在此清理）"
        elif [[ "$f" == *.bak || "$f" =~ \.bak\.[0-9]+$ ]]; then
            skyblue "[${idx}] ${f}  ← 历史备份文件，不会被系统加载"
        elif [ -z "$(grep -E "$BBR_KEYWORDS" "$f" 2>/dev/null | grep -v '^[[:space:]]*#')" ]; then
            skyblue "[${idx}] ${f}  ← 已全部处理为注释，无需再清理"
        else
            purple "[${idx}] ${f}"
        fi
        grep -nE "$BBR_KEYWORDS" "$f" 2>/dev/null | grep -v '^\s*#' | sed 's/^/      /'
        echo ""
    done

    echo "===== 重复参数检测 ====="
    local dups
    dups=$(grep -rhE '^net\.|^kernel\.|^vm\.|^fs\.' /etc/sysctl.d/*.conf /etc/sysctl.conf /usr/lib/sysctl.d/*.conf 2>/dev/null \
        | sed 's/=.*//' | sed 's/ *$//' | sort | uniq -d)
    if [ -z "$dups" ]; then
        green "未发现重复设置的参数。"
    else
        while read -r dup; do
            [ -z "$dup" ] && continue
            yellow "⚠ 参数 '${dup}' 在多个文件中重复设置，最终生效值以 sysctl --system 加载顺序中最后一次为准："
            grep -rnE "^${dup}\s*=" /etc/sysctl.d/*.conf /etc/sysctl.conf /usr/lib/sysctl.d/*.conf 2>/dev/null | sed 's/^/      /'
            echo ""
        done <<< "$dups"
    fi
    green "\n扫描完成。如需清理，请使用菜单中的「清理冲突配置」选项。\n"
    return 0
}

bbr_clean() {
    bbr_scan
    if [ -z "${BBR_SCAN_FILES[*]}" ]; then
        return 0
    fi

    echo ""
    yellow "重要提示：以上文件里可能混有 BBR 之外的其他配置（安全加固、IPv6、端口范围等），"
    yellow "本功能不会整份删除文件，只会自动注释掉扫描到的冲突网络参数那一行，其余内容保持不变。"
    yellow "本脚本自己的配置、历史备份文件（.bak）、已处理过的文件会自动跳过，无需你判断。\n"

    reading "确认自动清理以上所有冲突文件？(y/N): " confirm_clean
    if [[ ! "$confirm_clean" =~ ^[yY]$ ]]; then
        purple "已取消"
        return 0
    fi

    local n target
    for n in "${!BBR_SCAN_FILES[@]}"; do
        target="${BBR_SCAN_FILES[$n]}"

        if [ "$target" = "$BBR_CONF" ]; then
            yellow "跳过 ${target}（本脚本自己的配置，请用「关闭调优」处理）"
            continue
        fi
        # 历史备份命名为 .bak.时间戳，不会被 sysctl 加载，无需处理；判断须同时匹配 .bak 与 .bak.<数字> 两种格式。
        if [[ "$target" == *.bak || "$target" =~ \.bak\.[0-9]+$ ]]; then
            yellow "跳过 ${target}（历史备份文件，不会被系统加载，无实际影响）"
            continue
        fi
        # /usr/lib/sysctl.d/ 属于系统包管理，不修改，只提示
        if [[ "$target" == /usr/lib/sysctl.d/* ]]; then
            yellow "跳过 ${target}（系统/厂商配置，本脚本不会修改，如有冲突请手动处理）"
            continue
        fi
        # 若文件里涉及关键字的行已经全部是注释状态，说明之前处理过、当前不再生效，
        # 无需重复处理（避免产生没有意义的新备份文件）
        if ! grep -qE "$BBR_KEYWORDS" "$target" 2>/dev/null || \
           [ -z "$(grep -E "$BBR_KEYWORDS" "$target" 2>/dev/null | grep -v '^[[:space:]]*#')" ]; then
            yellow "跳过 ${target}（相关配置已全部是注释状态，无需重复处理）"
            continue
        fi

        local backup="${target}.bak.$(date +%Y%m%d%H%M%S)"
        cp "$target" "$backup"
        # 只注释掉涉及BBR/网络调优关键字的行（关键字可能出现在行中任意位置，如 net.core.rmem_max），
        # 已经是注释的行跳过，其余内容原样保留
        sed -i -E "/^[[:space:]]*#/! s/^(.*(${BBR_KEYWORDS}).*)$/# [由sing-box.sh注释] \1/" "$target"
        green "已处理 ${target}（已备份至 ${backup}，仅注释相关行，未删除文件）"
    done

    sysctl --system >/dev/null 2>&1
    echo ""
    green "===== 处理后验证 ====="
    sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc net.core.rmem_max 2>/dev/null
    yellow "\n如发现异常，可用对应的 .bak.时间戳 文件手动恢复。\n"
    return 0
}

bbr_tune_menu() {
    clear; echo ""
    purple "=== 网络调优 (BBR) 管理 ===\n"
    bbr_get_status
    echo ""
    green  "1. 应用调优 (选择场景)"
    green  "2. 关闭调优"
    green  "3. 扫描冲突配置"
    green  "4. 清理冲突配置"
    purple "0. 返回主菜单"
    skyblue "————"
    reading "\n请输入选择: " choice
    case "$choice" in
        1) bbr_apply_menu ;;
        2) bbr_disable ;;
        3) bbr_scan ;;
        4) bbr_clean ;;
        0) return 1 ;;
        *) red "无效选项"; return 0 ;;
    esac
}

menu() {
    local sb_status argo_status
    sb_status=$(check_singbox 2>&1)
    argo_status=$(check_argo 2>&1)
    clear; echo ""
    purple "=== 自用 sing-box 脚本 ===\n"
    purple "  Argo 状态: ${argo_status}"
    purple "singbox 状态: ${sb_status}\n"
    green  "1. 安装 sing-box"
    red    "2. 卸载 sing-box"
    echo   "==============="
    green  "3. sing-box 管理"
    green  "4. Argo 隧道管理"
    echo   "==============="
    green  "5. 刷新节点信息"
    green  "6. 修改节点配置"
    echo   "==============="
    green  "7. 大陆域名拦截"
    echo   "==============="
    green  "8. 升级 sing-box"
    green  "9. 更新脚本"
    echo   "==============="
    purple "10. SSH 综合工具箱"
    purple "11. SSH 防护 (fail2ban)"
    purple "12. 网络调优 (BBR)"
    echo   "==============="
    green  "13. 备用协议管理 (TUIC/Reality/AnyTLS)"
    green  "14. XHTTP-Argo 管理 (xray)"
    echo   "==============="
    red    "0. 退出脚本"
    echo   "==========="
}

# ── 安装后防火墙收尾 ─────────────────────────────

setup_firewall_base() {
    # ── 0. 前置检查 ──
    if ! command -v iptables &>/dev/null; then
        yellow "未检测到 iptables，正在安装…"
        apt-get install -y iptables 2>/dev/null || { red "iptables 安装失败，跳过防火墙配置"; return; }
    fi
    if command_exists ufw && ufw status | grep -q "Status: active"; then
        yellow "检测到 UFW 已启用，正在卸载以统一交由 iptables 管理…"
        ufw disable 2>/dev/null || true
        apt-get remove -y ufw 2>/dev/null || true
        # 清空 UFW 残留的链，避免冲突
        iptables -F 2>/dev/null || true
        iptables -X 2>/dev/null || true
        iptables -t nat -F 2>/dev/null || true
        iptables -t nat -X 2>/dev/null || true
        green "UFW 已卸载，继续执行 iptables 防火墙配置"
    fi
    if [ "$(id -u)" -ne 0 ]; then
        yellow "警告：当前非 root，进程名将无法显示"
    fi

    # ── 1. 禁用 IPv6（内核层，使用 sysctl.d 覆盖云厂商配置）──
    yellow "本脚本按 IPv4 VPS 场景设计，正在禁用 IPv6…"
    if [ ! -f /etc/sysctl.d/99-disable-ipv6.conf ]; then
        yellow "检测到未禁用 IPv6，正在禁用…"
    fi
    cat > /etc/sysctl.d/99-disable-ipv6.conf << 'EOF'
# 禁用 IPv6（sing-box 脚本添加）
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
EOF
    sysctl --system &>/dev/null

    # 验证是否真的禁用：不一致说明其他文件（云厂商镜像的 ipv6.conf 等）在其后加载并覆盖了值，需自动定位并注释掉，不能只警告。
    if [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" = "1" ]; then
        green "IPv6 已在内核层禁用"
    else
        yellow "检测到 IPv6 禁用被其他配置文件覆盖，正在自动排查…"
        local ipv6_key ipv6_fixed=0
        for ipv6_key in net.ipv6.conf.all.disable_ipv6 net.ipv6.conf.default.disable_ipv6 net.ipv6.conf.lo.disable_ipv6; do
            [ "$(sysctl -n "$ipv6_key" 2>/dev/null)" = "1" ] && continue
            local f
            for f in /etc/sysctl.d/*.conf /etc/sysctl.conf; do
                [ -f "$f" ] || continue
                [ "$f" = "/etc/sysctl.d/99-disable-ipv6.conf" ] && continue
                [[ "$f" == *.bak || "$f" =~ \.bak\.[0-9]+$ ]] && continue
                grep -qE "^[[:space:]]*${ipv6_key//./\\.}[[:space:]]*=[[:space:]]*0" "$f" 2>/dev/null || continue
                # 使用时间戳追加备份，不删除已有的 .bak.* 文件——旧备份可能来自其他工具，
                # 删除会丢失用户之前的恢复点，且该文件此前可能已在本轮循环中被备份过了。
                cp "$f" "${f}.bak.$(date +%Y%m%d%H%M%S)"
                local ipv6_ln
                while IFS=: read -r ipv6_ln; do
                    [ -z "$ipv6_ln" ] && continue
                    mkdir -p "$(dirname "$IPV6_AUTOFIX_LOG")" 2>/dev/null
                    printf '%s\t%s\n' "$f" "$ipv6_ln" >> "$IPV6_AUTOFIX_LOG"
                done < <(grep -nE "^[[:space:]]*${ipv6_key//./\\.}[[:space:]]*=[[:space:]]*0" "$f" 2>/dev/null | grep -vE '^[0-9]+:[[:space:]]*#' | cut -d: -f1)
                sed -i -E "/^[[:space:]]*#/! s|^([[:space:]]*${ipv6_key//./\\.}[[:space:]]*=.*)\$|# [由sing-box.sh自动清理] \1|" "$f"
                ipv6_fixed=1
            done
            # /usr/lib/sysctl.d/ 属于系统包管理范围，不直接修改，只提示。
            local libf
            for libf in /usr/lib/sysctl.d/*.conf; do
                [ -f "$libf" ] || continue
                grep -qE "^[[:space:]]*${ipv6_key//./\\.}[[:space:]]*=[[:space:]]*0" "$libf" 2>/dev/null || continue
                yellow "提示：${libf}（系统/厂商配置）中也将 ${ipv6_key} 设为 0，脚本不会修改该文件。"
            done
        done
        if [ "$ipv6_fixed" = 1 ]; then
            sysctl --system &>/dev/null
        fi
        if [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" = "1" ]; then
            green "已自动清理冲突配置，IPv6 现已在内核层禁用（原文件已备份为 .bak.时间戳）"
        else
            red "自动清理后 IPv6 仍未成功禁用，请手动检查 /etc/sysctl.d/ 下的相关文件"
        fi
    fi

    # sshd 只监听 IPv4（reload 不断当前连接）
    if ! grep -q "^AddressFamily inet" /etc/ssh/sshd_config; then
        sed -i '/^AddressFamily/d' /etc/ssh/sshd_config
        echo "AddressFamily inet" >> /etc/ssh/sshd_config
        if sshd -t 2>/dev/null; then
            systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
            green "sshd 已设置为仅监听 IPv4（reload）"
            # 记录"这一行是本脚本添加的"，卸载时据此决定是否删除，
            # 避免误删用户原本就存在的 AddressFamily inet 行。
            touch "${work_dir}/sshd_af_added.flag" 2>/dev/null
        else
            yellow "sshd 配置测试失败，回滚 AddressFamily 设置"
            sed -i '/^AddressFamily inet/d' /etc/ssh/sshd_config
        fi
    fi

    # ── 2. IPv6 防火墙 ──
    ip6tables -P INPUT ACCEPT 2>/dev/null || true
    ip6tables -F INPUT 2>/dev/null || true
    ip6tables -A INPUT -i lo -j ACCEPT 2>/dev/null || true
    ip6tables -A INPUT -j DROP 2>/dev/null || true


    # ── 3. 清空 IPv4 INPUT 链，重建 ──
    iptables -P INPUT ACCEPT 2>/dev/null || true
    iptables -F INPUT 2>/dev/null || true

    # ── 4. 放行 ESTABLISHED/RELATED ──
    iptables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || true

    # ── 5. 丢弃 INVALID 包（防扫描/异常包）──
    iptables -A INPUT -m conntrack --ctstate INVALID -j DROP 2>/dev/null || true

    # ── 6. 放行 loopback ──
    iptables -A INPUT -i lo -j ACCEPT 2>/dev/null || true

    # ── 7. ICMP 限速（防 ping flood，正常 ping 不受影响）──
    iptables -A INPUT -p icmp --icmp-type echo-request \
        -m limit --limit 1/s --limit-burst 5 -j ACCEPT 2>/dev/null || true
    # destination-unreachable（含 fragmentation-needed）和 time-exceeded 必须放行，否则 PMTUD 失效，
    # UDP 协议（Hysteria2/TUIC）在小 MTU 链路（如 Argo/Cloudflare 隧道）上会大包黑洞、握手卡死
    iptables -A INPUT -p icmp --icmp-type destination-unreachable -j ACCEPT 2>/dev/null || true
    iptables -A INPUT -p icmp --icmp-type time-exceeded -j ACCEPT 2>/dev/null || true
    iptables -A INPUT -p icmp -j DROP 2>/dev/null || true

    # ── 8. 放行 SSH 端口（优先 sshd_config，兜底 ss 探测；sshd 可能配置多个 Port，全部放行）──
    local ssh_ports
    ssh_ports=$(grep -E '^[[:space:]]*Port[[:space:]]+' /etc/ssh/sshd_config 2>/dev/null \
        | awk '{print $2}' | sort -un)
    [ -z "$ssh_ports" ] && ssh_ports=$(ss -tlnpH 2>/dev/null \
        | awk '/sshd/{print $4}' | grep -oE '[0-9]+$' | sort -un)
    if [ -z "$ssh_ports" ]; then
        ssh_ports=22
        yellow "警告：未检测到 sshd 监听端口，默认放行 22"
    fi
    local _ssh_port
    while IFS= read -r _ssh_port; do
        [ -z "$_ssh_port" ] && continue
        iptables -A INPUT -p tcp --dport "$_ssh_port" -j ACCEPT 2>/dev/null || true
    done <<< "$ssh_ports"

    # ── 9. 放行 hy2 端口 ──
    local hy2_port_reapply
    hy2_port_reapply=$(jq -r '.inbounds[] | select(.type=="hysteria2") | .listen_port' \
        "${conf_dir}/inbounds.json" 2>/dev/null)
    if [ -n "$hy2_port_reapply" ] && [ "$hy2_port_reapply" != "null" ]; then
        iptables -A INPUT -p udp --dport "$hy2_port_reapply" -j ACCEPT 2>/dev/null || true
    fi

    # ── 9b. 放行备用协议端口（TUIC / Reality / AnyTLS）──
    # 本函数会清空重建整条 INPUT 链，install_singbox() 恢复备份时用 allow_port 加的规则会被冲掉，必须在重建后再放行一次。
    if [ -f "${work_dir}/protocols.list" ]; then
        local _fw_tag _fw_port _fw_proto
        while IFS= read -r _fw_tag; do
            [ -z "$_fw_tag" ] && continue
            _fw_port=$(jq -r --arg t "$_fw_tag" '.inbounds[] | select(.tag == $t) | .listen_port' \
                "${conf_dir}/inbounds.json" 2>/dev/null)
            case "$_fw_tag" in tuic) _fw_proto="udp" ;; *) _fw_proto="tcp" ;; esac
            if [ -n "$_fw_port" ] && [ "$_fw_port" != "null" ]; then
                iptables -A INPUT -p "$_fw_proto" --dport "$_fw_port" -j ACCEPT 2>/dev/null || true
            fi
        done < "${work_dir}/protocols.list"
    fi

    # ── 10. 扫描其他公网监听端口（只检测 IPv4）──
    local accepted4_tcp accepted4_udp
    accepted4_tcp=$(iptables -S INPUT 2>/dev/null \
        | grep ' -p tcp ' | grep -oE -- '--dport [0-9]+' | awk '{print $2}')
    accepted4_udp=$(iptables -S INPUT 2>/dev/null \
        | grep ' -p udp ' | grep -oE -- '--dport [0-9]+' | awk '{print $2}')

    local unknown_ports=()
    local addr port proto proc already dup_key is_dup existing
    while IFS= read -r line; do
        # 不依赖固定列号（不同 ss/iproute2 版本列宽不同），用正则抓"本地地址:端口"；
        # [^[:space:]]+ 兜住 %接口名 与 [ipv6]:port 变体，仅以冒号+纯数字端口锚定末尾。
        addr=$(echo "$line" | grep -oE '[^[:space:]]+:[0-9]+[[:space:]]+[^[:space:]]+:[0-9*]+' \
            | awk '{print $1}')
        port=$(echo "$addr"  | grep -oE '[0-9]+$')
        proto=$(echo "$line" | awk '{print $1}' | sed 's/6$//')
        proc=$(echo "$line"  | grep -oE 'users:\(\("[^"]+' \
            | grep -oE '"[^"]+' | tr -d '"')

        # 跳过 loopback（含 127.x.x.x、127.x.x.x%接口名、::1）
        echo "$addr" | grep -qE '^127\.|^\[::1\][:\[]?|^::1[:\[]' && continue
        # 跳过 IPv6 监听（反正全 DROP 了）
        echo "$addr" | grep -qE '^\[' && continue
        # 跳过 argo
        echo "$proc" | grep -qE '(cloudflared|argo)' && continue

        if [ -z "$port" ]; then
            yellow "  警告：无法解析端口，跳过：$line"
            continue
        fi

        # 端口号必须是 1-65535 的合法值，解析异常（如误取到 Send-Q 列的 0）
        # 直接跳过，避免生成 --dport 0 这种无意义的防火墙规则
        if [ "$port" -eq 0 ] || [ "$port" -gt 65535 ]; then
            yellow "  警告：解析到异常端口号 ($port)，跳过该行：$line"
            continue
        fi

        already=false
        if [ "$proto" = "tcp" ]; then
            echo "$accepted4_tcp" | grep -qx "$port" && already=true
        elif [ "$proto" = "udp" ]; then
            echo "$accepted4_udp" | grep -qx "$port" && already=true
        fi
        [[ "$already" == true ]] && continue

        dup_key="${port}|${proto}"
        is_dup=false
        for existing in "${unknown_ports[@]}"; do
            [[ "$existing" == "${dup_key}|"* ]] && is_dup=true && break
        done
        [[ "$is_dup" == true ]] && continue

        unknown_ports+=("${port}|${proto}|${proc:-unknown}")
    done < <(ss -tlunpH 2>/dev/null)

    # ── 11. 逐一询问 ──
    local ports_to_allow=()
    if [ ${#unknown_ports[@]} -gt 0 ]; then
        echo ""
        yellow "检测到以下端口有进程监听但未在防火墙放行，逐一确认是否放行："
        for entry in "${unknown_ports[@]}"; do
            local p_port p_proto p_proc reply tty_ok=false
            p_port=$(echo "$entry"  | cut -d'|' -f1)
            p_proto=$(echo "$entry" | cut -d'|' -f2)
            p_proc=$(echo "$entry"  | cut -d'|' -f3)
            echo ""
            skyblue "  端口：${p_port}/${p_proto}  进程：${p_proc}"
            printf "  是否放行？[Y/n] "
            # 无可用 /dev/tty（如 docker exec）或 read 失败（EOF）时强制按"拒绝"处理，
            # 否则会落进 [Y/n] 默认放行分支，违背"默认拒绝未知端口"；有真实输入时仍按 [Y/n] 走。
            if [ -r /dev/tty ] && read -r reply </dev/tty; then
                tty_ok=true
            fi
            if ! $tty_ok; then
                yellow "  无法读取终端输入，按默认拒绝处理，跳过 ${p_port}/${p_proto}"
                continue
            fi
            case "$reply" in
                [Nn]*) yellow "  跳过 ${p_port}/${p_proto}" ;;
                *)     ports_to_allow+=("${p_port}|${p_proto}") ;;
            esac
        done
    fi

    # ── 12. 追加放行 ──
    for entry in "${ports_to_allow[@]}"; do
        local p_port p_proto
        p_port=$(echo "$entry"  | cut -d'|' -f1)
        p_proto=$(echo "$entry" | cut -d'|' -f2)
        iptables -A INPUT -p "$p_proto" --dport "$p_port" -j ACCEPT 2>/dev/null || true
        green "  已放行 ${p_port}/${p_proto}"
    done

    # ── 13. DROP 兜底前给用户撤销窗口 ──
    echo ""
    yellow "5 秒后将启用 INPUT 链 DROP 兜底规则"
    yellow "如有异常请按 Ctrl+C 中止，然后执行："
    yellow "    iptables -P INPUT ACCEPT && iptables -F INPUT"
    sleep 5
    iptables -A INPUT -j DROP 2>/dev/null || true

    # ── 14. 设置默认策略为 DROP（更规范）──
    iptables  -P INPUT DROP 2>/dev/null || true
    ip6tables -P INPUT DROP 2>/dev/null || true

    # ── 15. 持久化 ──
    mkdir -p /etc/iptables 2>/dev/null || true
    local tmp4 tmp6
    tmp4=$(mktemp 2>/dev/null)
    if [ -n "$tmp4" ] && iptables-save > "$tmp4" 2>/dev/null; then
        mv "$tmp4" /etc/iptables/rules.v4
    else
        rm -f "$tmp4"
        yellow "保存 rules.v4 失败"
    fi
    tmp6=$(mktemp 2>/dev/null)
    if [ -n "$tmp6" ] && ip6tables-save > "$tmp6" 2>/dev/null; then
        mv "$tmp6" /etc/iptables/rules.v6
    else
        rm -f "$tmp6"
        yellow "保存 rules.v6 失败"
    fi

    # ── 16. 持久化服务检查 ──
    if command -v systemctl &>/dev/null; then
        if ! systemctl is-enabled netfilter-persistent 2>/dev/null | grep -q enabled; then
            yellow "警告：重启后规则可能不会自动恢复"
            printf "是否现在安装 iptables-persistent？[y/N] "
            local ans_persist
            read -r -t 30 ans_persist </dev/tty || ans_persist="n"
            case "$ans_persist" in
                [Yy]*)
                    apt-get install -y iptables-persistent 2>/dev/null \
                        || yellow "自动安装失败，请手动安装 iptables-persistent"
                    ;;
                *)
                    yellow "跳过，建议手动安装 iptables-persistent"
                    ;;
            esac
        fi
    fi

    # ── 17. fail2ban 兼容 ──
    if command -v systemctl &>/dev/null && systemctl is-active fail2ban &>/dev/null; then
        yellow "检测到 fail2ban 正在运行，重新加载以恢复 jump 规则…"
        systemctl reload fail2ban 2>/dev/null || systemctl restart fail2ban 2>/dev/null || \
            yellow "fail2ban reload 失败，请手动执行 systemctl restart fail2ban"
    fi

    green "防火墙规则已配置完成"
}
# ── 安装流程 ──────────────────────────────────────
do_install() {
    TUNNEL_FULLY_RESTORED=false
    BACKUP_SUCCESS=false
    TUNNEL_TOKEN_MODE=false
    ARGO_TOKEN_RESTORED=false

    install_packages jq openssl curl || { red "基础依赖安装失败，请检查网络或软件源"; return 1; }
    # iproute2 单独处理：install_packages 假定"参数名==命令名"，而 iproute2 提供的命令是 ss，
    # 混进上一行会让 command_exists 永远查不到；ss 被多处依赖，仅在缺失时才装。
    if ! command_exists ss; then
        yellow "未检测到 ss（iproute2），正在安装…"
        apt-get install -y iproute2 || { red "iproute2 安装失败，请检查网络或软件源"; return 1; }
    fi

    yellow "正在查询 sing-box 最新版本…"
    local install_ver
    install_ver=$(get_latest_sb_version)
    if [ -z "$install_ver" ]; then
        yellow "无法获取最新版本，使用内置版本 ${SB_VERSION}"
        install_ver="$SB_VERSION"
    else
        green "将安装最新版本 v${install_ver}"
    fi

    if ! install_singbox "$install_ver"; then
        red "\n核心安装步骤失败（详情见上方输出），已中止，未继续生成服务配置\n"
        return 1
    fi
    if setup_services; then
        local sb_setup_ok=true
    else
        local sb_setup_ok=false
        red "\n⚠ sing-box 核心服务未能正常启动，装机流程仍会继续完成配置文件生成，"
        red "但节点当前不可用，请先排查：journalctl -u sing-box -n 50 --no-pager\n"
        sleep 3
    fi
    sleep 2
    create_shortcut

    # 清理备份目录前，确认所有该恢复的敏感文件确实落盘，避免误删导致无法重新排查
    local backup_has_token=false
    [ -f "${backup_dir}/argo_token" ] && backup_has_token=true

    if [ -s "${conf_dir}/inbounds.json" ]; then
        if [ "${RESTORE_DECLINED:-false}" = true ]; then
            # 用户主动选择不恢复备份，不是恢复失败，无需警告，按原样保留备份目录
            [ -d "$backup_dir" ] && true
        elif $backup_has_token && [ "${ARGO_TOKEN_RESTORED:-false}" != true ]; then
            yellow "警告：备份中存在 Token 但未能成功恢复到 ${work_dir}，保留备份目录以便排查"
            yellow "请检查 ${backup_dir}/argo_token 内容，确认无误后可手动删除该目录"
        else
            [ -d "$backup_dir" ] && rm -rf "$backup_dir"
        fi
    else
        yellow "警告：inbounds.json 未落盘，保留备份目录以供重试"
    fi
# 默认开启大陆域名拦截
    local route_file="${conf_dir}/route.json"
    if jq '
      .route.rule_set += [{"type":"remote","tag":"geosite-cn","format":"binary",
        "url":"https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-cn.srs",
        "download_detour":"direct"}] |
      .route.rules = [
        {"domain_regex":["^([a-zA-Z0-9_-]+\\.)*googleapis\\.cn$",
          "^([a-zA-Z0-9_-]+\\.)*googleapis\\.com$",
          "^([a-zA-Z0-9_-]+\\.)*gstatic\\.com$",
          "^([a-zA-Z0-9_-]+\\.)*xn--ngstr-lra8j\\.com$"],
         "outbound":"direct"},
        {"rule_set":["geosite-cn"],"outbound":"block"}
      ] + .route.rules
    ' "$route_file" | write_json_atomic "$route_file"; then
        if restart_singbox; then
            green "大陆域名拦截已默认开启"
        else
            yellow "大陆域名拦截规则已写入，但 sing-box 重启失败，可能未生效（不影响后续流程，可稍后手动检查）"
        fi
    else
        yellow "大陆域名拦截配置失败，已跳过（不影响核心功能）"
    fi
    setup_firewall_base
    # 从备份恢复了端口跳跃配置时，在防火墙配置之后重建 REDIRECT 规则
    if [ -f "$hy2_hop_file" ]; then
        hy2_hop_apply && green "已恢复 Hysteria2 端口跳跃（UDP $(_hy2_hop_range_get)）"
    fi
    # 备份里带有 XHTTP-Argo 配置时，重新安装 xray（端口/UUID/path 不变）
    if [ -s "$xray_conf" ] && [ ! -f "$xray_bin" ]; then
        restore_xhttp_argo || true
    fi
    if $sb_setup_ok; then
        green "\nsing-box 安装完成！"
    else
        red "\n⚠ sing-box 安装流程已走完，但核心服务未能正常启动，节点当前不可用"
        red "请检查：journalctl -u sing-box -n 50 --no-pager，排查后可到菜单「3. sing-box 管理」手动重启\n"
    fi

    if is_fixed_tunnel_configured && [ "${TUNNEL_FULLY_RESTORED}" = true ]; then
        # 装机流程中 sing-box 被重启过，而 argo 一直在跑、连接停留在旧进程上，
        # 表现为隧道通但转发 vless-ws 失败（journalctl -u argo 见 context canceled），故显式重启 argo。
        if restart_argo; then
            green "Argo 固定隧道已完整恢复（已同步重启 argo 服务）"
            get_info
        else
            red "Argo 隧道配置已恢复，但 argo 服务重启失败，节点当前不可用"
            red "请检查：journalctl -u argo -n 50 --no-pager\n"
        fi
    elif is_fixed_tunnel_configured && [ "${TUNNEL_TOKEN_MODE}" = true ]; then
        yellow "检测到 Token 模式隧道备份，域名：$(get_fixed_domain)"
        yellow "请进入 Argo 隧道管理 → 配置固定隧道，重新输入 Token 后用 sb -c 查看节点\n"
    elif is_fixed_tunnel_configured; then
        yellow "隧道配置文件存在但缺少凭据，请重新配置固定隧道\n"
    else
        yellow "请进入 Argo 隧道管理 配置固定隧道，再用 sb -c 查看节点\n"
    fi
}

# ── 入口 ──────────────────────────────────────────
trap 'echo ""; red "强制退出"; exit 1' INT

case "$1" in
    -i|--install)
        check_singbox &>/dev/null
        [ $? -ne 2 ] && { yellow "sing-box 已安装，跳过"; exit 0; }
        do_install
        ;;
    -u|--uninstall)
        if [[ "$2" == "-y" || "$2" == "--yes" ]]; then
            yellow "正在无交互卸载 sing-box…\n"
        else
            reading "即将彻底卸载 sing-box（不保留配置备份），确认继续？(y/N): " _uninstall_confirm
            if [[ "$_uninstall_confirm" != [yY] ]]; then
                yellow "已取消卸载"
                exit 0
            fi
        fi
        _do_uninstall_core false
        green "\nsing-box 卸载完成\n"
        ;;
    -c|--check)
        check_nodes
        ;;
    -h|--help)
        echo ""
        green "用法: sb [参数]"
        green "  -i, --install         安装"
        green "  -u, --uninstall       卸载（会二次确认）"
        green "  -u, --uninstall -y    卸载（跳过确认，供脚本调用）"
        green "  -c, --check           查看节点"
        green "  -h, --help            帮助"
        green "  （无参数）            交互菜单"
        echo ""
        ;;
    "")
        while true; do
            menu
            reading "请输入选择(0-14): " choice
            echo ""
            need_pause=true
            case "$choice" in
                1)
                    check_singbox &>/dev/null
                    if [ $? -ne 2 ]; then
                        yellow "sing-box 已经安装！\n"
                    else
                        do_install
                    fi
                    ;;
                2)  uninstall_singbox;  need_pause=false ;;
                3)  manage_singbox;     need_pause=false ;;
                4)
                    if manage_argo; then need_pause=true; else need_pause=false; fi
                    ;;
                5)  get_info;           need_pause=true  ;;
                6)
                    if change_config; then need_pause=true; else need_pause=false; fi
                    ;;
                7)
                    if cn_block_manage; then need_pause=true; else need_pause=false; fi
                    ;;
                8)
                    if upgrade_singbox; then need_pause=true; else need_pause=false; fi
                    ;;
                9)  update_script;      need_pause=false ;;
                10)
                    clear
                    bash <(curl -fsSL https://ssh_tool.eooce.com)
                    need_pause=false
                    ;;
                11)
                    if manage_fail2ban; then need_pause=true; else need_pause=false; fi
                    ;;
                12)
                    if bbr_tune_menu; then need_pause=true; else need_pause=false; fi
                    ;;
                13)
                    if manage_extra_protocols; then need_pause=true; else need_pause=false; fi
                    ;;
                14)
                    manage_xhttp_argo; need_pause=false
                    ;;
                0) exit 0 ;;
                *) red "无效选项，请输入 0-14" ;;
            esac
            [ "$need_pause" = true ] && { read -n1 -s -r -p $'\033[1;91m按任意键返回…\033[0m' || exit 0; }
            echo ""
        done
        ;;
    *)
        red "未知参数: $1"
        green "用法: sb [-i|-u|-c|-h]"
        exit 1
        ;;
esac
