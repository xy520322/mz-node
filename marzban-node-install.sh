#!/bin/bash
#===============================================================================
#  Marzban Node 一键安装脚本 v1.0
#
#  功能: 安装 Marzban Node 并对接 Marzban 面板
#  架构:
#    Nginx :443  — TLS 终结, 反代 WS/gRPC 协议
#    Xray  :2053 — VLESS + REALITY (独立端口)
#    Xray  :1080 — Shadowsocks
#    Xray  :600x — WS/gRPC 后端 (Nginx反代)
#    Node  :62050 — 与面板通信 (SERVICE_PORT)
#    Node  :62051 — Xray API (XRAY_API_PORT)
#
#  对接面板版本: Marzban 安装脚本 v3.0
#  系统: Ubuntu 20.04+ / Debian 11+
#===============================================================================

#=========================== 颜色 ===========================#
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'
CYAN='\033[0;36m'; WHITE='\033[1;37m'; PURPLE='\033[0;35m'; NC='\033[0m'

#=========================== 路径 ===========================#
NODE_DIR="/opt/marzban-node"
NODE_DATA="/var/lib/marzban-node"
CERT_DIR="${NODE_DATA}/certs"
COMPOSE_FILE="${NODE_DIR}/docker-compose.yml"
NGINX_CONF="/etc/nginx/conf.d/marzban-node.conf"
LOG_FILE="/var/log/marzban-node-install.log"
INFO_FILE="/root/marzban-node-info.txt"
CLIENT_CERT="${NODE_DATA}/ssl_client_cert.pem"

#=========================== 工具 ===========================#
log()   { echo -e "${GREEN}[✓]${NC} $1"; echo "[$(date '+%H:%M:%S')] $1" >> "$LOG_FILE"; }
warn()  { echo -e "${YELLOW}[⚠]${NC} $1"; echo "[$(date '+%H:%M:%S')] WARN: $1" >> "$LOG_FILE"; }
error() { echo -e "${RED}[✗]${NC} $1"; echo "[$(date '+%H:%M:%S')] ERROR: $1" >> "$LOG_FILE"; }
info()  { echo -e "${CYAN}[ℹ]${NC} $1"; }
die()   { error "$1"; echo "查看日志: cat ${LOG_FILE}"; exit 1; }

print_banner() {
    clear
    echo -e "${CYAN}"
    cat << 'BANNER'
 ╔═══════════════════════════════════════════════════════════════╗
 ║   __  __                 _                   _   _           ║
 ║  |  \/  | __ _ _ __ ___| |__   __ _ _ __   | \ | | ___      ║
 ║  | |\/| |/ _` | '__/_  | '_ \ / _` | '_ \  |  \| |/ _ \    ║
 ║  | |  | | (_| | |  / / | |_) | (_| | | | | | |\  | (_) |   ║
 ║  |_|  |_|\__,_|_| /___||_.__/ \__,_|_| |_| |_| \_|\___/ de ║
 ║                                                              ║
 ║          Node 一键安装脚本 v1.0 — 对接 Marzban 面板          ║
 ╚═══════════════════════════════════════════════════════════════╝
BANNER
    echo -e "${NC}"
}

#=========================== 预检 ===========================#
preflight() {
    [[ $EUID -ne 0 ]] && die "请用 root 运行: sudo bash $0"

    if [[ -f /etc/os-release ]]; then
        source /etc/os-release
        OS=$ID
    else
        die "无法检测系统"
    fi
    log "系统: ${OS} ${VERSION_ID}"

    NODE_IP=$(curl -4s --connect-timeout 5 ifconfig.me 2>/dev/null || \
              curl -4s --connect-timeout 5 icanhazip.com 2>/dev/null || \
              curl -4s --connect-timeout 5 ip.sb 2>/dev/null)
    [[ -z "$NODE_IP" ]] && die "无法获取公网IP"
    log "节点IP: ${NODE_IP}"
}

#=========================== 用户输入 ===========================#
collect_input() {
    echo ""
    echo -e "${WHITE}════════════════════ Node 配置 ════════════════════${NC}"
    echo ""

    # 节点名称
    read -rp "$(echo -e "${CYAN}节点名称 [node1]: ${NC}")" NODE_NAME
    NODE_NAME=${NODE_NAME:-node1}

    # 节点域名 (用于SSL和Nginx)
    while true; do
        read -rp "$(echo -e "${CYAN}节点域名 (例: node1.example.com): ${NC}")" NODE_DOMAIN
        if [[ -n "$NODE_DOMAIN" ]]; then
            local resolved=$(dig +short "$NODE_DOMAIN" A 2>/dev/null | head -1)
            if [[ "$resolved" == "$NODE_IP" ]]; then
                log "域名 ${NODE_DOMAIN} → ${NODE_IP} ✓"
            else
                warn "域名解析到 ${resolved:-无}，服务器是 ${NODE_IP}"
                read -rp "$(echo -e "${YELLOW}继续? (y/n): ${NC}")" yn
                [[ ! "$yn" =~ ^[Yy]$ ]] && continue
            fi
            break
        else
            error "域名不能为空"
        fi
    done

    # 面板证书
    echo ""
    echo -e "${WHITE}════════════════════ 面板对接 ════════════════════${NC}"
    echo ""
    info "请从 Marzban 面板获取证书:"
    info "  1. 登录面板 → 设置 → Node Settings"
    info "  2. 点击 'Add New Marzban Node'"
    info "  3. 点击 'Show Certificate' 复制证书内容"
    echo ""
    echo -e "${YELLOW}请粘贴面板证书 (粘贴完成后按 Ctrl+D):${NC}"
    PANEL_CERT=$(cat)
    echo ""

    if [[ -z "$PANEL_CERT" ]]; then
        die "证书不能为空"
    fi

    # 验证证书格式
    if ! echo "$PANEL_CERT" | grep -q "BEGIN CERTIFICATE"; then
        die "证书格式不正确，应包含 -----BEGIN CERTIFICATE-----"
    fi
    log "面板证书已接收"

    # 端口
    read -rp "$(echo -e "${CYAN}SERVICE_PORT [62050]: ${NC}")" SERVICE_PORT
    SERVICE_PORT=${SERVICE_PORT:-62050}

    read -rp "$(echo -e "${CYAN}XRAY_API_PORT [62051]: ${NC}")" API_PORT
    API_PORT=${API_PORT:-62051}

    # 与面板相同的协议端口
    REALITY_PORT=2053
    SS_PORT=1080
    VLESS_WS_PATH="/vlessws"
    VMESS_WS_PATH="/vmessws"
    TROJAN_WS_PATH="/trojanws"
    GRPC_SERVICE="vlessgrpc"

    echo ""
    echo -e "${WHITE}════════════════════ 配置确认 ════════════════════${NC}"
    echo -e "  节点名称:      ${GREEN}${NODE_NAME}${NC}"
    echo -e "  节点域名:      ${GREEN}${NODE_DOMAIN}${NC}"
    echo -e "  节点IP:        ${GREEN}${NODE_IP}${NC}"
    echo -e "  通信端口:      ${GREEN}${SERVICE_PORT}${NC}"
    echo -e "  API端口:       ${GREEN}${API_PORT}${NC}"
    echo ""
    echo -e "  ${WHITE}协议端口 (与面板一致):${NC}"
    echo -e "    ${CYAN}443${NC}   Nginx TLS → WS + gRPC"
    echo -e "    ${CYAN}${REALITY_PORT}${NC}  VLESS + REALITY"
    echo -e "    ${CYAN}${SS_PORT}${NC}  Shadowsocks"
    echo ""
    read -rp "$(echo -e "${YELLOW}确认安装? (y/n): ${NC}")" CONFIRM
    if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
        error "已取消"; exit 0
    fi
}

#=========================== [1] 系统优化 ===========================#
step_optimize() {
    log "[1/9] 系统优化..."
    if ! sysctl net.ipv4.tcp_congestion_control 2>/dev/null | grep -q bbr; then
        cat >> /etc/sysctl.conf << 'EOF'

# === Marzban Node 优化 ===
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.ipv4.tcp_fastopen=3
net.ipv4.ip_forward=1
net.core.somaxconn=65535
net.ipv4.tcp_max_syn_backlog=65535
net.ipv4.tcp_tw_reuse=1
net.core.rmem_max=16777216
net.core.wmem_max=16777216
EOF
        sysctl -p >> "$LOG_FILE" 2>&1 || true
        log "BBR 已启用"
    else
        log "BBR 已存在"
    fi
    grep -q "* soft nofile 65535" /etc/security/limits.conf 2>/dev/null || \
        echo -e "* soft nofile 65535\n* hard nofile 65535" >> /etc/security/limits.conf
    ulimit -n 65535 2>/dev/null || true
}

#=========================== [2] 依赖 ===========================#
step_deps() {
    log "[2/9] 安装依赖..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y >> "$LOG_FILE" 2>&1 || die "apt update 失败"
    apt-get install -y curl wget jq socat cron dnsutils \
        lsof net-tools ca-certificates gnupg >> "$LOG_FILE" 2>&1 || die "依赖安装失败"
    log "依赖完成"
}

#=========================== [3] Docker ===========================#
step_docker() {
    log "[3/9] Docker..."
    if ! command -v docker &>/dev/null; then
        curl -fsSL https://get.docker.com | bash >> "$LOG_FILE" 2>&1 || die "Docker 安装失败"
        systemctl enable --now docker >> "$LOG_FILE" 2>&1 || true
    fi
    if ! docker compose version &>/dev/null 2>&1; then
        mkdir -p /usr/local/lib/docker/cli-plugins
        local ver=$(curl -s https://api.github.com/repos/docker/compose/releases/latest 2>/dev/null | jq -r .tag_name 2>/dev/null)
        ver=${ver:-v2.29.2}
        curl -SL "https://github.com/docker/compose/releases/download/${ver}/docker-compose-$(uname -s)-$(uname -m)" \
            -o /usr/local/lib/docker/cli-plugins/docker-compose >> "$LOG_FILE" 2>&1 || die "Compose 安装失败"
        chmod +x /usr/local/lib/docker/cli-plugins/docker-compose
    fi
    log "Docker 就绪"
}

#=========================== [4] Nginx + SSL ===========================#
step_nginx_ssl() {
    log "[4/9] Nginx + SSL..."

    # Nginx
    if ! command -v nginx &>/dev/null; then
        apt-get install -y nginx >> "$LOG_FILE" 2>&1 || die "Nginx 安装失败"
    fi
    systemctl stop nginx 2>/dev/null || true
    systemctl enable nginx 2>/dev/null || true

    # SSL
    fuser -k 80/tcp 2>/dev/null || true
    sleep 1

    if [[ ! -f /root/.acme.sh/acme.sh ]]; then
        curl -sL https://get.acme.sh | sh -s email=acme@"${NODE_DOMAIN}" >> "$LOG_FILE" 2>&1 || die "acme.sh 安装失败"
    fi
    source /root/.acme.sh/acme.sh.env 2>/dev/null || true

    mkdir -p "$CERT_DIR"

    /root/.acme.sh/acme.sh --issue -d "$NODE_DOMAIN" --standalone --force --keylength ec-256 >> "$LOG_FILE" 2>&1 || {
        warn "LE 失败, 尝试 ZeroSSL..."
        /root/.acme.sh/acme.sh --issue -d "$NODE_DOMAIN" --standalone --force --keylength ec-256 --server zerossl >> "$LOG_FILE" 2>&1 || \
            die "SSL 申请失败"
    }

    /root/.acme.sh/acme.sh --install-cert -d "$NODE_DOMAIN" --ecc \
        --fullchain-file "${CERT_DIR}/fullchain.pem" \
        --key-file "${CERT_DIR}/key.pem" \
        --reloadcmd "nginx -s reload 2>/dev/null || true" >> "$LOG_FILE" 2>&1 || die "证书安装失败"

    chmod 644 "${CERT_DIR}/fullchain.pem"
    chmod 600 "${CERT_DIR}/key.pem"
    log "SSL 完成"
}

#=========================== [5] 写入证书 + Compose ===========================#
step_setup_node() {
    log "[5/9] 配置 Node..."
    mkdir -p "$NODE_DIR" "$NODE_DATA"

    # 写入面板证书
    echo "$PANEL_CERT" > "$CLIENT_CERT"
    chmod 600 "$CLIENT_CERT"
    log "面板证书已写入: ${CLIENT_CERT}"

    # Docker Compose — host 网络模式
    cat > "$COMPOSE_FILE" << DEOF
services:
  marzban-node:
    image: gozargah/marzban-node:latest
    container_name: marzban-${NODE_NAME}
    restart: always
    network_mode: host
    environment:
      SSL_CLIENT_CERT_FILE: "${CLIENT_CERT}"
      SERVICE_PORT: "${SERVICE_PORT}"
      XRAY_API_PORT: "${API_PORT}"
      SERVICE_PROTOCOL: "rest"
    volumes:
      - ${NODE_DATA}:/var/lib/marzban-node
DEOF

    log "Compose 完成"
}

#=========================== [6] Nginx 配置 ===========================#
step_nginx_config() {
    log "[6/9] Nginx 反代..."

    rm -f /etc/nginx/sites-enabled/default /etc/nginx/conf.d/default.conf 2>/dev/null || true

    # 主配置
    cat > /etc/nginx/nginx.conf << 'NEOF'
user www-data;
worker_processes auto;
pid /run/nginx.pid;
worker_rlimit_nofile 65535;

events {
    worker_connections 65535;
    multi_accept on;
}

http {
    sendfile on;
    tcp_nopush on;
    tcp_nodelay on;
    keepalive_timeout 65;
    types_hash_max_size 2048;
    server_tokens off;
    client_max_body_size 50m;

    include /etc/nginx/mime.types;
    default_type application/octet-stream;

    access_log /var/log/nginx/access.log;
    error_log /var/log/nginx/error.log;

    gzip on;
    gzip_vary on;
    gzip_proxied any;
    gzip_comp_level 6;
    gzip_types text/plain text/css application/json application/javascript text/xml application/xml;

    include /etc/nginx/conf.d/*.conf;
}
NEOF

    # 站点配置
    cat > "$NGINX_CONF" << SEOF
# HTTP → HTTPS
server {
    listen 80;
    listen [::]:80;
    server_name ${NODE_DOMAIN};
    location /.well-known/acme-challenge/ { root /var/www/html; }
    location / { return 301 https://\$host\$request_uri; }
}

# HTTPS — Nginx 443 TLS 终结
server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name ${NODE_DOMAIN};

    ssl_certificate     ${CERT_DIR}/fullchain.pem;
    ssl_certificate_key ${CERT_DIR}/key.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305;
    ssl_prefer_server_ciphers off;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 1d;
    add_header Strict-Transport-Security "max-age=63072000" always;

    # VLESS WebSocket → :6001
    location ${VLESS_WS_PATH} {
        proxy_redirect off;
        proxy_pass http://127.0.0.1:6001;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
    }

    # VMess WebSocket → :6003
    location ${VMESS_WS_PATH} {
        proxy_redirect off;
        proxy_pass http://127.0.0.1:6003;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
    }

    # Trojan WebSocket → :6004
    location ${TROJAN_WS_PATH} {
        proxy_redirect off;
        proxy_pass http://127.0.0.1:6004;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
    }

    # VLESS gRPC → :6002
    location /${GRPC_SERVICE} {
        grpc_pass grpc://127.0.0.1:6002;
        grpc_set_header Host \$host;
        grpc_read_timeout 300s;
        grpc_send_timeout 300s;
    }

    # 默认返回
    location / {
        return 200 '{"status":"marzban-node-ok","node":"${NODE_NAME}"}';
        add_header Content-Type application/json;
    }
}
SEOF

    nginx -t >> "$LOG_FILE" 2>&1 || { error "Nginx 配置错误:"; nginx -t 2>&1; die "Nginx"; }
    log "Nginx 配置完成"
}

#=========================== [7] 防火墙 ===========================#
step_firewall() {
    log "[7/9] 防火墙..."
    if command -v ufw &>/dev/null; then
        for port in 22/tcp 80/tcp 443/tcp ${REALITY_PORT}/tcp ${SS_PORT}/tcp ${SS_PORT}/udp ${SERVICE_PORT}/tcp ${API_PORT}/tcp; do
            ufw allow $port >> "$LOG_FILE" 2>&1 || true
        done
        echo "y" | ufw enable >> "$LOG_FILE" 2>&1 || true
        log "UFW 已配置"
    else
        warn "无 UFW，请手动开放: 80 443 ${REALITY_PORT} ${SS_PORT} ${SERVICE_PORT} ${API_PORT}"
    fi
}

#=========================== [8] 启动 ===========================#
step_start() {
    log "[8/9] 启动服务..."
    cd "$NODE_DIR"

    info "拉取 Node 镜像..."
    docker compose pull >> "$LOG_FILE" 2>&1 || die "镜像拉取失败"

    log "启动 Marzban Node..."
    docker compose up -d >> "$LOG_FILE" 2>&1 || die "Node 启动失败"

    # 等待启动
    info "等待 Node 服务..."
    local i=0
    while true; do
        if docker compose logs 2>/dev/null | grep -q "Uvicorn running"; then
            break
        fi
        i=$((i + 1))
        [[ $i -ge 30 ]] && { warn "Node 仍在启动..."; break; }
        sleep 2
        printf "\r  启动中... %d/30" "$i"
    done
    echo ""

    # Nginx
    log "启动 Nginx..."
    systemctl start nginx >> "$LOG_FILE" 2>&1 || { error "Nginx 启动失败"; systemctl status nginx --no-pager 2>&1; die "Nginx"; }

    log "服务启动完成"
}

#=========================== [9] 收尾 ===========================#
step_finalize() {
    log "[9/9] 收尾..."

    # 保存信息
    cat > "$INFO_FILE" << IEOF
═══════════════════════════════════════════════════
    Marzban Node 安装信息  $(date '+%Y-%m-%d %H:%M')
═══════════════════════════════════════════════════

节点名称:     ${NODE_NAME}
节点域名:     ${NODE_DOMAIN}
节点IP:       ${NODE_IP}
通信端口:     ${SERVICE_PORT}
API端口:      ${API_PORT}

面板中添加节点时填写:
  Name:       ${NODE_NAME}
  Address:    ${NODE_IP}
  Port:       ${SERVICE_PORT}
  API Port:   ${API_PORT}

协议端口 (与面板 Xray 配置一致):
  443   — Nginx TLS (WS + gRPC)
  ${REALITY_PORT}  — VLESS + REALITY
  ${SS_PORT}  — Shadowsocks

WS路径 (与面板一致):
  VLESS WS:   ${VLESS_WS_PATH}
  VMess WS:   ${VMESS_WS_PATH}
  Trojan WS:  ${TROJAN_WS_PATH}
  VLESS gRPC: ${GRPC_SERVICE}

文件:
  Compose:    ${COMPOSE_FILE}
  证书:       ${CERT_DIR}/
  面板证书:   ${CLIENT_CERT}
  Nginx:      ${NGINX_CONF}
  日志:       ${LOG_FILE}

命令: mzb-node {status|logs|restart|update|info}
IEOF
    chmod 600 "$INFO_FILE"

    # 管理脚本
    cat > /usr/local/bin/mzb-node << 'MZB'
#!/bin/bash
G='\033[0;32m'; Y='\033[0;33m'; C='\033[0;36m'; N='\033[0m'
D="/opt/marzban-node"
case "$1" in
    start)   cd $D && docker compose up -d; systemctl start nginx ;;
    stop)    cd $D && docker compose down; systemctl stop nginx ;;
    restart) cd $D && docker compose restart; systemctl reload nginx ;;
    status)
        echo -e "${C}容器:${N}"; cd $D && docker compose ps
        echo -e "\n${C}端口:${N}"; ss -tlnp | grep -E ':(80|443|2053|1080|62050|62051) '
        ;;
    logs)    cd $D && docker compose logs -f --tail=100 ;;
    update)  cd $D && docker compose pull && docker compose up -d && echo -e "${G}更新完成${N}" ;;
    cert)
        echo -e "${Y}请粘贴新的面板证书 (Ctrl+D 结束):${N}"
        cat > /var/lib/marzban-node/ssl_client_cert.pem
        cd $D && docker compose restart
        echo -e "${G}证书已更新并重启${N}"
        ;;
    info)    cat /root/marzban-node-info.txt 2>/dev/null || echo "文件不存在" ;;
    *)       echo "用法: mzb-node {start|stop|restart|status|logs|update|cert|info}" ;;
esac
MZB
    chmod +x /usr/local/bin/mzb-node

    # 端口检查
    echo ""
    info "端口监听:"
    sleep 2
    ss -tlnp 2>/dev/null | grep -E ":(80|443|${REALITY_PORT}|${SS_PORT}|${SERVICE_PORT}|${API_PORT}) " | while read line; do
        echo -e "  ${GREEN}✓${NC} $line"
    done

    # 完成
    echo ""
    echo -e "${GREEN}╔═══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${GREEN}║              ✅ Marzban Node 安装完成!                        ║${NC}"
    echo -e "${GREEN}╚═══════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    echo -e "  ${WHITE}节点:${NC}   ${GREEN}${NODE_NAME}${NC} (${NODE_IP})"
    echo -e "  ${WHITE}域名:${NC}   ${GREEN}${NODE_DOMAIN}${NC}"
    echo ""
    echo -e "${WHITE}  ════ 回到面板完成对接 ════${NC}"
    echo ""
    echo -e "  ${CYAN}1.${NC} 登录 Marzban 面板 → 设置 → Node Settings"
    echo -e "  ${CYAN}2.${NC} 点击 'Add New Marzban Node'"
    echo -e "  ${CYAN}3.${NC} 填写以下信息:"
    echo ""
    echo -e "     Name:       ${GREEN}${NODE_NAME}${NC}"
    echo -e "     Address:    ${GREEN}${NODE_IP}${NC}"
    echo -e "     Port:       ${GREEN}${SERVICE_PORT}${NC}"
    echo -e "     API Port:   ${GREEN}${API_PORT}${NC}"
    echo ""
    echo -e "  ${CYAN}4.${NC} 勾选 'Add as new host' 为每个协议添加节点域名"
    echo -e "  ${CYAN}5.${NC} 在 Host Settings 中为 WS 协议设置 Host/SNI 为: ${GREEN}${NODE_DOMAIN}${NC}"
    echo ""
    echo -e "  ${WHITE}协议端口 (与面板一致):${NC}"
    echo -e "    ${PURPLE}●${NC} VLESS+REALITY     → 端口 ${CYAN}${REALITY_PORT}${NC}"
    echo -e "    ${PURPLE}●${NC} VLESS+WS+TLS      → 端口 ${CYAN}443${NC}"
    echo -e "    ${PURPLE}●${NC} VLESS+gRPC+TLS    → 端口 ${CYAN}443${NC}"
    echo -e "    ${PURPLE}●${NC} VMess+WS+TLS      → 端口 ${CYAN}443${NC}"
    echo -e "    ${PURPLE}●${NC} Trojan+WS+TLS     → 端口 ${CYAN}443${NC}"
    echo -e "    ${PURPLE}●${NC} Shadowsocks        → 端口 ${CYAN}${SS_PORT}${NC}"
    echo ""
    echo -e "  ${WHITE}命令:${NC} mzb-node {status|logs|restart|update|cert|info}"
    echo -e "  ${WHITE}信息:${NC} cat /root/marzban-node-info.txt"
    echo ""
}

#=========================== 卸载 ===========================#
uninstall() {
    print_banner
    echo -e "${RED}⚠ 将删除全部 Marzban Node 数据!${NC}"
    read -rp "$(echo -e "${RED}输入 YES 确认: ${NC}")" c
    [[ "$c" != "YES" ]] && { echo "已取消"; exit 0; }

    cd /opt/marzban-node 2>/dev/null && docker compose down -v 2>/dev/null || true
    rm -rf /opt/marzban-node /var/lib/marzban-node
    rm -f /etc/nginx/conf.d/marzban-node.conf /usr/local/bin/mzb-node "$INFO_FILE"
    systemctl reload nginx 2>/dev/null || true
    log "Marzban Node 已卸载"
}

#=========================== 主流程 ===========================#
main() {
    mkdir -p "$(dirname "$LOG_FILE")"
    echo "=== Marzban Node Install $(date) ===" > "$LOG_FILE"

    print_banner
    preflight
    collect_input

    echo ""
    log "开始安装... (日志: ${LOG_FILE})"
    echo ""

    step_optimize
    step_deps
    step_docker
    step_nginx_ssl
    step_setup_node
    step_nginx_config
    step_firewall
    step_start
    step_finalize
}

case "${1}" in
    uninstall|remove) uninstall ;;
    *) main ;;
esac
