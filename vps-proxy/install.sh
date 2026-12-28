#!/usr/bin/env bash
# 一键部署：sing-box VLESS + Reality 代理 + 服务器安全加固
# 适用于 Debian 12 / Ubuntu 22.04+，需 root 运行。
#
#   bash install.sh           安装或修复（已有密钥会保留，客户端配置不变）
#   bash install.sh --show    重新显示客户端链接和二维码
#   bash install.sh --reset   重新生成全部密钥（旧的客户端配置会失效）
#
# 可选环境变量：
#   REALITY_SNI=www.example.com   指定 Reality 伪装站点（默认自动挑选）
#   ENABLE_HY2=1                  额外开启 Hysteria2（UDP，晚高峰丢包时通常更快；会记住，之后重跑不用再加）
#   ENABLE_HY2=0                  关掉已开启的 Hysteria2
#   HY2_PORT=8443                 Hysteria2 端口
#   NODE_NAME=Vultr-LA            客户端里显示的节点名

set -Eeuo pipefail
trap 'printf "\033[1;31m[x]\033[0m 脚本在第 %s 行出错退出：%s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

CONF_DIR=/etc/sing-box
STATE=$CONF_DIR/params.env
LINKS=/root/proxy-links.txt
CLASH_YAML=/root/flclash.yaml
VLESS_PORT=443
SNI_CANDIDATES=(www.microsoft.com www.apple.com www.amazon.com)

log()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

apt_get() {
  DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold -y "$@"
}

urlencode() {
  local LC_ALL=C s=$1 out="" c i
  for ((i = 0; i < ${#s}; i++)); do
    c=${s:i:1}
    case $c in
      [a-zA-Z0-9.~_-]) out+=$c ;;
      *) printf -v c '%%%02X' "'$c"; out+=${c: -3} ;;
    esac
  done
  printf '%s' "$out"
}

show_links() {
  [[ -f $LINKS ]] || die "还没有部署过，找不到 $LINKS"
  cat "$LINKS"
  if command -v qrencode >/dev/null; then
    echo
    echo "主力节点二维码（客户端扫码导入）："
    local link
    link=$(grep -m1 '^vless://' "$LINKS" || true)
    [[ -n $link ]] && qrencode -t ANSIUTF8 <<<"$link"
  fi
  return 0
}

# 先记下命令行传入的 Hy2 设置，避免被 params.env 里的旧值覆盖
CLI_ENABLE_HY2=${ENABLE_HY2:-}
CLI_HY2_PORT=${HY2_PORT:-}

[[ $EUID -eq 0 ]] || die "请用 root 运行"
[[ ${1:-} == --show ]] && { show_links; exit 0; }
[[ ${1:-} == --reset ]] && rm -f "$STATE"
. /etc/os-release
[[ $ID == debian || $ID == ubuntu || ${ID_LIKE:-} == *debian* ]] || die "只支持 Debian / Ubuntu"

# ---------- 1. 基础软件与自动安全更新 ----------
log "更新系统并安装基础软件"
apt_get update
apt_get upgrade
apt_get install curl ca-certificates openssl ufw fail2ban unattended-upgrades qrencode

cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

# ---------- 2. BBR ----------
log "开启 BBR"
cat > /etc/sysctl.d/99-proxy.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
sysctl --system >/dev/null
CC=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
if [[ $CC == bbr ]]; then
  log "BBR 已生效"
else
  warn "BBR 没有生效（当前：${CC:-未知}），内核可能不支持；代理仍可用，只是跨洋速度会差一些"
fi

# ---------- 3. 安装 sing-box（官方 apt 源） ----------
if ! command -v sing-box >/dev/null; then
  log "安装 sing-box"
  mkdir -p /etc/apt/keyrings
  curl -fsSL https://sing-box.app/gpg.key -o /etc/apt/keyrings/sagernet.asc
  chmod a+r /etc/apt/keyrings/sagernet.asc
  cat > /etc/apt/sources.list.d/sagernet.sources <<'EOF'
Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Enabled: yes
Signed-By: /etc/apt/keyrings/sagernet.asc
EOF
  apt_get update
  apt_get install sing-box
fi
log "sing-box 版本：$(sing-box version | head -1)"

# ---------- 4. 密钥与参数（已存在则沿用） ----------
pick_sni() {
  local s
  for s in "${SNI_CANDIDATES[@]}"; do
    local out
    out=$(echo | timeout 8 openssl s_client -connect "$s:443" -servername "$s" \
            -tls1_3 -alpn h2 2>/dev/null || true)
    if grep -q 'ALPN protocol: h2' <<<"$out"; then
      echo "$s"; return
    fi
  done
  echo "${SNI_CANDIDATES[0]}"
}

mkdir -p "$CONF_DIR"
if [[ -f $STATE ]]; then
  log "沿用已有密钥（客户端配置不变）"
  . "$STATE"
else
  log "生成新密钥"
  UUID=$(sing-box generate uuid)
  KEYPAIR=$(sing-box generate reality-keypair)
  PRIVATE_KEY=$(awk '/PrivateKey/{print $2}' <<<"$KEYPAIR")
  PUBLIC_KEY=$(awk '/PublicKey/{print $2}' <<<"$KEYPAIR")
  SHORT_ID=$(sing-box generate rand 8 --hex)
  SNI=${REALITY_SNI:-$(pick_sni)}
  HY2_PASSWORD=$(sing-box generate rand 16 --hex)
  umask 077
  cat > "$STATE" <<EOF
UUID=$UUID
PRIVATE_KEY=$PRIVATE_KEY
PUBLIC_KEY=$PUBLIC_KEY
SHORT_ID=$SHORT_ID
SNI=$SNI
HY2_PASSWORD=$HY2_PASSWORD
EOF
  umask 022
fi
# Hysteria2 开关和端口记在 params.env 里：命令行给了就用命令行的，没给就沿用上次的
SAVED_HY2=${SAVED_ENABLE_HY2:-0}
SAVED_PORT=${SAVED_HY2_PORT:-8443}
ENABLE_HY2=${CLI_ENABLE_HY2:-$SAVED_HY2}
HY2_PORT=${CLI_HY2_PORT:-$SAVED_PORT}
[[ $ENABLE_HY2 == 1 ]] || ENABLE_HY2=0
[[ $HY2_PORT =~ ^[0-9]+$ ]] && ((HY2_PORT > 0 && HY2_PORT < 65536 && HY2_PORT != VLESS_PORT)) \
  || die "HY2_PORT 无效：$HY2_PORT"
# 旧版本生成的 params.env 可能没有 Hy2 密码
if [[ -z ${HY2_PASSWORD:-} ]]; then
  HY2_PASSWORD=$(sing-box generate rand 16 --hex)
fi
# 把开关写回 params.env（只改这三行，其余密钥原样保留）
sed -i '/^HY2_PASSWORD=/d; /^SAVED_ENABLE_HY2=/d; /^SAVED_HY2_PORT=/d' "$STATE"
umask 077
printf 'HY2_PASSWORD=%s\nSAVED_ENABLE_HY2=%s\nSAVED_HY2_PORT=%s\n' "$HY2_PASSWORD" "$ENABLE_HY2" "$HY2_PORT" >> "$STATE"
umask 022
[[ $ENABLE_HY2 == 1 ]] && log "Hysteria2 已开启：UDP $HY2_PORT" || log "Hysteria2 未开启（需要时：ENABLE_HY2=1 bash install.sh）"
log "Reality 伪装站点：$SNI"

# ---------- 5. 写配置并启动 ----------
HY2_INBOUND=""
if [[ $ENABLE_HY2 == 1 ]]; then
  if [[ ! -f $CONF_DIR/hy2.crt ]]; then
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
      -subj "/CN=www.bing.com" -keyout "$CONF_DIR/hy2.key" -out "$CONF_DIR/hy2.crt" 2>/dev/null
  fi
  # 减少高延迟链路上上传等待窗口更新的时间，每条流 16 MiB，每条连接共用 32 MiB。
  # 用无凭据的片段探测字段支持。旧版沿用默认值，完整配置仍须通过 check。
  HY2_WINDOWS=',
      "stream_receive_window": 16777216,
      "connection_receive_window": 33554432'
  timeout 5 sing-box format -c stdin >/dev/null 2>&1 <<EOF || HY2_WINDOWS=""
{"inbounds":[{"type":"hysteria2"$HY2_WINDOWS}]}
EOF
  HY2_INBOUND=$(cat <<EOF
,
    {
      "type": "hysteria2",
      "tag": "hy2-in",
      "listen": "::",
      "listen_port": $HY2_PORT$HY2_WINDOWS,
      "users": [{ "password": "$HY2_PASSWORD" }],
      "tls": {
        "enabled": true,
        "alpn": ["h3"],
        "certificate_path": "$CONF_DIR/hy2.crt",
        "key_path": "$CONF_DIR/hy2.key"
      }
    }
EOF
)
fi

log "写入 sing-box 配置"
cat > "$CONF_DIR/config.json" <<EOF
{
  "log": { "level": "warn", "timestamp": true },
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-in",
      "listen": "::",
      "listen_port": $VLESS_PORT,
      "users": [{ "uuid": "$UUID", "flow": "xtls-rprx-vision" }],
      "tls": {
        "enabled": true,
        "server_name": "$SNI",
        "reality": {
          "enabled": true,
          "handshake": { "server": "$SNI", "server_port": 443 },
          "private_key": "$PRIVATE_KEY",
          "short_id": ["$SHORT_ID"]
        }
      }
    }$HY2_INBOUND
  ],
  "outbounds": [{ "type": "direct", "tag": "direct" }]
}
EOF

# Lotus Agent Lab 部署的机器有一条隧道状态路由（lotus-status.internal → 本机状态端口），重写配置后要补回去，
# 否则 Lab 读不到服务器状态。按 sing-box 版本先试 route-options 写法，不通过再用旧写法。
restore_lab_route() {
  local unit=/etc/systemd/system/lotus-status.service port style
  [[ -f $unit ]] || return 0
  port=$(sed -nE 's#^ExecStart=/usr/local/bin/lotus-status ([0-9]+)$#\1#p' "$unit" | head -1)
  [[ $port =~ ^[0-9]+$ ]] || { warn "找不到 Lab 状态端口，未恢复隧道状态路由"; return 0; }
  cp -p "$CONF_DIR/config.json" "$CONF_DIR/config.json.before-route"
  for style in action legacy; do
    cp -p "$CONF_DIR/config.json.before-route" "$CONF_DIR/config.json"
    STYLE=$style PORT=$port python3 -I - "$CONF_DIR/config.json" <<'PYEOF'
import json, os, sys
path = sys.argv[1]
with open(path) as f: c = json.load(f)
port = int(os.environ['PORT']); rules = c.setdefault('route', {}).setdefault('rules', [])
rules[:] = [r for r in rules if r.get('domain') != ['lotus-status.internal']]
if os.environ['STYLE'] == 'action':
    rules.insert(0, {'domain': ['lotus-status.internal'], 'action': 'route-options',
                     'override_address': '127.0.0.1', 'override_port': port})
else:
    c['outbounds'] = [o for o in c.get('outbounds', []) if o.get('tag') != 'lotus-status']
    c['outbounds'].append({'type': 'direct', 'tag': 'lotus-status', 'override_address': '127.0.0.1', 'override_port': port})
    rules.insert(0, {'domain': ['lotus-status.internal'], 'outbound': 'lotus-status'})
with open(path, 'w') as f: json.dump(c, f, indent=2)
PYEOF
    if sing-box check -c "$CONF_DIR/config.json" >/dev/null 2>&1; then
      rm -f "$CONF_DIR/config.json.before-route"
      log "已保留 Lab 隧道状态路由（$style，端口 $port）"
      return 0
    fi
  done
  cp -p "$CONF_DIR/config.json.before-route" "$CONF_DIR/config.json"
  rm -f "$CONF_DIR/config.json.before-route"
  warn "Lab 隧道状态路由没能通过校验，已跳过（代理本身不受影响）"
}
restore_lab_route

sing-box check -c "$CONF_DIR/config.json" || die "配置校验失败"

# 配置文件里有私钥：只让 root 和 sing-box 服务用户能读
SB_USER=$(systemctl show -p User --value sing-box 2>/dev/null || true)
chmod 600 "$CONF_DIR/config.json" "$STATE"
[[ -f $CONF_DIR/hy2.key ]] && chmod 600 "$CONF_DIR/hy2.key"
if [[ -n $SB_USER && $SB_USER != root ]]; then
  chgrp "$SB_USER" "$CONF_DIR/config.json" "$CONF_DIR"/hy2.* 2>/dev/null || true
  chmod 640 "$CONF_DIR/config.json"
  [[ -f $CONF_DIR/hy2.key ]] && chmod 640 "$CONF_DIR/hy2.key"
fi

systemctl enable sing-box >/dev/null 2>&1
systemctl restart sing-box
sleep 2
systemctl is-active --quiet sing-box || { journalctl -u sing-box -n 30 --no-pager; die "sing-box 启动失败"; }
log "sing-box 已运行"

# ---------- 6. 防火墙 ----------
# Ubuntu 24.04 的 ssh 是 socket 激活，/run/sshd 可能不存在，sshd -T/-t 会因此报错
mkdir -p /run/sshd
# 先完整取输出再解析：直接管道给 awk 提前退出会让 sshd 收到 SIGPIPE，在 pipefail 下中断脚本
SSHD_CONF=$(sshd -T 2>/dev/null || true)
SSH_PORT=$(awk '/^port /{print $2; exit}' <<<"$SSHD_CONF")
SSH_PORT=${SSH_PORT:-22}
log "配置防火墙（放行 SSH $SSH_PORT/tcp、代理 $VLESS_PORT/tcp）"
ufw allow "$SSH_PORT/tcp" >/dev/null
ufw allow "$VLESS_PORT/tcp" >/dev/null
# 先删掉以前放行过的 Hy2 端口（关掉或换端口时不留口子），再按当前设置放行
while read -r n; do
  ufw --force delete "$n" >/dev/null 2>&1 || true
done < <(ufw status numbered 2>/dev/null | { grep '# lotus-hy2' || true; } | sed -E 's/^\[ *([0-9]+)\].*/\1/' | sort -rn)
if [[ $ENABLE_HY2 == 1 ]]; then
  log "放行 Hysteria2 $HY2_PORT/udp"
  ufw allow "$HY2_PORT/udp" comment lotus-hy2 >/dev/null
fi
ufw --force enable >/dev/null

# ---------- 7. SSH 加固（必须已有密钥，避免把自己锁在外面） ----------
if [[ -s /root/.ssh/authorized_keys ]]; then
  log "关闭 SSH 密码登录，只允许密钥"
  # 00- 前缀：sshd 取第一个匹配值，保证优先于 50-cloud-init.conf
  cat > /etc/ssh/sshd_config.d/00-hardening.conf <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
EOF
  if sshd -t; then
    systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
  else
    rm -f /etc/ssh/sshd_config.d/00-hardening.conf
    warn "SSH 配置校验失败，已撤销加固"
  fi
else
  warn "root 没有配置 SSH 密钥，暂不关闭密码登录。建议在 Vultr 添加 SSH Key 后重跑本脚本。"
fi

# Ubuntu 22.10+ 默认用 ssh.socket 替 sshd 开 22 端口。内核关了 IPv6 时它以 'resources' 失败，22 端口就没人接
# （2026-11-06：149.28.95.214 的 SSH 因此停了两天，见 RUNBOOK-IP-BLOCKED.md 1.5）。改用常驻的 ssh.service：
# sshd 自己开端口，没有 IPv6 也能只开 IPv4。disable 先删掉 ssh.service 对 socket 的依赖，正在用的 SSH 会话不受影响。
if systemctl is-enabled ssh.socket >/dev/null 2>&1; then
  log "SSH 改用常驻的 ssh.service（不用 ssh.socket）"
  systemctl disable --now ssh.socket >/dev/null 2>&1 || true
  systemctl enable --now ssh >/dev/null 2>&1 || warn "ssh.service 启动失败：请用 Vultr 网页控制台检查（RUNBOOK-IP-BLOCKED.md 1.5）"
  systemctl is-active --quiet ssh || warn "ssh.service 没在运行：请用 Vultr 网页控制台检查（RUNBOOK-IP-BLOCKED.md 1.5）"
fi

log "启用 fail2ban（防 SSH 暴力破解）"
systemctl enable --now fail2ban >/dev/null 2>&1 || warn "fail2ban 启动失败"

# ---------- 8. 生成客户端配置 ----------
SERVER_IP=$(curl -4 -fsS --max-time 8 https://api.ipify.org 2>/dev/null \
  || ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' \
  || true)
[[ -n $SERVER_IP ]] || die "获取服务器公网 IP 失败"
NODE_NAME=${NODE_NAME:-Vultr-$(hostname -s)}

HY2_CLASH=""
HY2_GROUP=""
if [[ $ENABLE_HY2 == 1 ]]; then
  PIN=$(openssl x509 -noout -fingerprint -sha256 -in "$CONF_DIR/hy2.crt" | cut -d= -f2)
  PIN_HEX=$(tr -d ':' <<<"$PIN" | tr 'A-F' 'a-f')
  # 只写 fingerprint、不写 skip-cert-verify：mihomo 见到 fingerprint 会跳过 CA 校验、改为强制比对证书指纹，
  # 指纹不对就握手失败（自签证书照样能连）。见 Lotus-Agent-Lab docs/REPORT_LAB_4_2_9.md §5。
  HY2_CLASH=$(cat <<EOF
- name: "$NODE_NAME-Hy2"
  type: hysteria2
  server: $SERVER_IP
  port: $HY2_PORT
  password: $HY2_PASSWORD
  sni: www.bing.com
  alpn: [h3]
  fingerprint: $PIN_HEX
EOF
)
  HY2_GROUP="      - \"$NODE_NAME-Hy2\""
fi

VLESS_LINK="vless://$UUID@$SERVER_IP:$VLESS_PORT?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$SNI&fp=chrome&pbk=$PUBLIC_KEY&sid=$SHORT_ID&type=tcp#$(urlencode "$NODE_NAME-Reality")"

umask 077
{
  echo "# 服务器 $SERVER_IP 的客户端配置（$(date '+%F %T')）"
  echo "# 这些链接等同于密码，不要发给别人。"
  echo
  echo "## 主力：VLESS + Reality（复制整行导入 v2rayNG / NekoBox / Shadowrocket 等）"
  echo "$VLESS_LINK"
  if [[ $ENABLE_HY2 == 1 ]]; then
    echo
    echo "## 提速：Hysteria2（UDP；自签证书，已附证书指纹）"
    echo "hysteria2://$HY2_PASSWORD@$SERVER_IP:$HY2_PORT?sni=www.bing.com&insecure=1&pinSHA256=$PIN#$NODE_NAME-Hy2"
  fi
  echo
  echo "## Clash Meta / mihomo（FlClash、Clash Verge 等）proxies 条目"
  [[ $ENABLE_HY2 == 1 ]] && printf '%s\n' "$HY2_CLASH"
  cat <<EOF
- name: "$NODE_NAME-Reality"
  type: vless
  server: $SERVER_IP
  port: $VLESS_PORT
  uuid: $UUID
  network: tcp
  tls: true
  udp: true
  flow: xtls-rprx-vision
  servername: $SNI
  reality-opts:
    public-key: $PUBLIC_KEY
    short-id: $SHORT_ID
  client-fingerprint: chrome
EOF
} > "$LINKS"

# FlClash / Clash Meta 完整配置：国内直连，其余走代理
cat > "$CLASH_YAML" <<EOF
mixed-port: 7890
allow-lan: false
mode: rule
log-level: warning
ipv6: false
geox-url:
  geoip: "https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.dat"
  geosite: "https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geosite.dat"
  mmdb: "https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/country.mmdb"
dns:
  enable: true
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  nameserver:
    - https://223.5.5.5/dns-query
    - https://doh.pub/dns-query

proxies:
$(sed 's/^/  /' <<<"$HY2_CLASH")
  - name: "$NODE_NAME-Reality"
    type: vless
    server: $SERVER_IP
    port: $VLESS_PORT
    uuid: $UUID
    network: tcp
    tls: true
    udp: true
    flow: xtls-rprx-vision
    servername: $SNI
    reality-opts:
      public-key: $PUBLIC_KEY
      short-id: $SHORT_ID
    client-fingerprint: chrome

proxy-groups:
  - name: PROXY
    type: select
    proxies:
$HY2_GROUP
      - "$NODE_NAME-Reality"
      - DIRECT

rules:
  - IP-CIDR,$SERVER_IP/32,DIRECT,no-resolve
  - DOMAIN-SUFFIX,claude.ai,PROXY
  - DOMAIN-SUFFIX,anthropic.com,PROXY
  - GEOSITE,private,DIRECT
  - GEOSITE,cn,DIRECT
  - GEOIP,CN,DIRECT
  - MATCH,PROXY
EOF
umask 022

echo
log "部署完成！"
echo
show_links
echo
echo "FlClash / Clash Meta 完整配置文件：$CLASH_YAML"
echo "以后随时运行 'bash install.sh --show' 可再次查看。"
