#!/bin/bash
#===============================================================================
#  Marzban Node 一键安装脚本 v2.0
#
#  功能: 安装Node + 自动注册到面板 + 自动配置Host + 自定义节点名
#  架构:
#    Nginx :443  — TLS 终结, 反代 WS/gRPC
#    Xray  :2053 — VLESS + REALITY
#    Xray  :1080 — Shadowsocks
#    Node  :62050/62051 — 与面板通信
#  对接: Marzban 面板安装脚本 v3.x
#  系统: Ubuntu 20.04+ / Debian 11+
#===============================================================================

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'
CYAN='\033[0;36m'; WHITE='\033[1;37m'; PURPLE='\033[0;35m'; NC='\033[0m'

NODE_DIR="/opt/marzban-node"
NODE_DATA="/var/lib/marzban-node"
CERT_DIR="${NODE_DATA}/certs"
COMPOSE_FILE="${NODE_DIR}/docker-compose.yml"
NGINX_CONF="/etc/nginx/conf.d/marzban-node.conf"
LOG_FILE="/var/log/marzban-node-install.log"
INFO_FILE="/root/marzban-node-info.txt"
CLIENT_CERT="${NODE_DATA}/ssl_client_cert.pem"

log()   { echo -e "${GREEN}[✓]${NC} $1"; echo "[$(date '+%H:%M:%S')] $1" >> "$LOG_FILE"; }
warn()  { echo -e "${YELLOW}[⚠]${NC} $1"; echo "[$(date '+%H:%M:%S')] WARN: $1" >> "$LOG_FILE"; }
error() { echo -e "${RED}[✗]${NC} $1"; echo "[$(date '+%H:%M:%S')] ERROR: $1" >> "$LOG_FILE"; }
info()  { echo -e "${CYAN}[ℹ]${NC} $1"; }
die()   { error "$1"; echo "日志: cat ${LOG_FILE}"; exit 1; }

print_banner() {
    clear
    echo -e "${CYAN}"
    cat << 'B'
 ╔═══════════════════════════════════════════════════════════════╗
 ║   __  __                 _                   _   _           ║
 ║  |  \/  | __ _ _ __ ___| |__   __ _ _ __   | \ | | ___      ║
 ║  | |\/| |/ _` | '__/_  | '_ \ / _` | '_ \  |  \| |/ _ \    ║
 ║  | |  | | (_| | |  / / | |_) | (_| | | | | | |\  | (_) |   ║
 ║  |_|  |_|\__,_|_| /___||_.__/ \__,_|_| |_| |_| \_|\___/ de ║
 ║                                                              ║
 ║     Node 一键安装 v2.0 — 自动对接 + Host配置 + 自定义名       ║
 ╚═══════════════════════════════════════════════════════════════╝
B
    echo -e "${NC}"
}

#=========================== 预检 ===========================#
preflight() {
    [[ $EUID -ne 0 ]] && die "请用 root: sudo bash $0"
    [[ -f /etc/os-release ]] && source /etc/os-release || die "无法检测系统"
    log "系统: ${ID} ${VERSION_ID}"
    NODE_IP=$(curl -4s --connect-timeout 5 ifconfig.me 2>/dev/null || curl -4s --connect-timeout 5 icanhazip.com 2>/dev/null)
    [[ -z "$NODE_IP" ]] && die "无法获取公网IP"
    log "节点IP: ${NODE_IP}"
}

#=========================== 用户输入 ===========================#
collect_input() {
    echo ""
    echo -e "${WHITE}════════════════ 节点配置 ════════════════${NC}"
    echo ""

    # 节点域名
    while true; do
        read -rp "$(echo -e "${CYAN}节点域名 (例: node1.example.com): ${NC}")" NODE_DOMAIN
        [[ -z "$NODE_DOMAIN" ]] && { error "不能为空"; continue; }
        local resolved=$(dig +short "$NODE_DOMAIN" A 2>/dev/null | head -1)
        if [[ "$resolved" == "$NODE_IP" ]]; then
            log "域名 ${NODE_DOMAIN} → ${NODE_IP} ✓"; break
        else
            warn "解析到 ${resolved:-无}，服务器是 ${NODE_IP}"
            read -rp "$(echo -e "${YELLOW}继续? (y/n): ${NC}")" yn; [[ "$yn" =~ ^[Yy]$ ]] && break
        fi
    done

    # REALITY 伪装域名
    read -rp "$(echo -e "${CYAN}REALITY伪装域名 [www.google.com]: ${NC}")" REALITY_DEST
    REALITY_DEST=${REALITY_DEST:-www.google.com}

    # 面板对接信息
    echo ""
    echo -e "${WHITE}════════════════ 面板对接 ════════════════${NC}"
    echo ""
    read -rp "$(echo -e "${CYAN}面板域名 (例: panel.example.com): ${NC}")" PANEL_DOMAIN
    [[ -z "$PANEL_DOMAIN" ]] && die "面板域名不能为空"

    read -rp "$(echo -e "${CYAN}面板端口 [443]: ${NC}")" PANEL_PORT
    PANEL_PORT=${PANEL_PORT:-443}

    read -rp "$(echo -e "${CYAN}面板管理员用户名: ${NC}")" PANEL_USER
    [[ -z "$PANEL_USER" ]] && die "用户名不能为空"

    read -rp "$(echo -e "${CYAN}面板管理员密码: ${NC}")" PANEL_PASS
    [[ -z "$PANEL_PASS" ]] && die "密码不能为空"

    # 面板证书
    echo ""
    info "请从面板获取 Node 证书:"
    info "  面板 → 设置 → Node Settings → Add Node → Show Certificate"
    echo ""
    echo -e "${YELLOW}粘贴证书内容 (完成后按 Ctrl+D):${NC}"
    PANEL_CERT=$(cat)
    echo ""
    [[ -z "$PANEL_CERT" ]] && die "证书不能为空"
    echo "$PANEL_CERT" | grep -q "BEGIN CERTIFICATE" || die "证书格式错误"
    log "面板证书已接收"

    # 通信端口
    read -rp "$(echo -e "${CYAN}SERVICE_PORT [62050]: ${NC}")" SERVICE_PORT; SERVICE_PORT=${SERVICE_PORT:-62050}
    read -rp "$(echo -e "${CYAN}XRAY_API_PORT [62051]: ${NC}")" API_PORT; API_PORT=${API_PORT:-62051}

    # 固定参数
    REALITY_PORT=2053; SS_PORT=1080
    VLESS_WS_PATH="/vlessws"; VMESS_WS_PATH="/vmessws"; TROJAN_WS_PATH="/trojanws"; GRPC_SERVICE="vlessgrpc"

    # 自定义节点名
    echo ""
    echo -e "${WHITE}════════════════ 节点命名 ════════════════${NC}"
    info "每个协议的显示名称 (客户端中看到)"
    echo ""
    read -rp "$(echo -e "${CYAN}VLESS+REALITY 名称 [${NODE_DOMAIN}-REALITY]: ${NC}")" N_REALITY
    N_REALITY=${N_REALITY:-${NODE_DOMAIN}-REALITY}
    read -rp "$(echo -e "${CYAN}VLESS+WS 名称 [${NODE_DOMAIN}-VLESS-WS]: ${NC}")" N_VWS
    N_VWS=${N_VWS:-${NODE_DOMAIN}-VLESS-WS}
    read -rp "$(echo -e "${CYAN}VLESS+gRPC 名称 [${NODE_DOMAIN}-VLESS-gRPC]: ${NC}")" N_VGRPC
    N_VGRPC=${N_VGRPC:-${NODE_DOMAIN}-VLESS-gRPC}
    read -rp "$(echo -e "${CYAN}VMess+WS 名称 [${NODE_DOMAIN}-VMess-WS]: ${NC}")" N_VMWS
    N_VMWS=${N_VMWS:-${NODE_DOMAIN}-VMess-WS}
    read -rp "$(echo -e "${CYAN}Trojan+WS 名称 [${NODE_DOMAIN}-Trojan-WS]: ${NC}")" N_TWS
    N_TWS=${N_TWS:-${NODE_DOMAIN}-Trojan-WS}
    read -rp "$(echo -e "${CYAN}Shadowsocks 名称 [${NODE_DOMAIN}-SS]: ${NC}")" N_SS
    N_SS=${N_SS:-${NODE_DOMAIN}-SS}

    # 确认
    echo ""
    echo -e "${WHITE}════════════════ 确认 ════════════════${NC}"
    echo -e "  节点域名:  ${GREEN}${NODE_DOMAIN}${NC} (${NODE_IP})"
    echo -e "  面板:      ${GREEN}https://${PANEL_DOMAIN}${NC}"
    echo -e "  通信端口:  ${GREEN}${SERVICE_PORT}/${API_PORT}${NC}"
    echo ""
    echo -e "  ${WHITE}协议 (Host自动配置):${NC}"
    echo -e "    ${PURPLE}●${NC} ${N_REALITY} → ${REALITY_PORT}"
    echo -e "    ${PURPLE}●${NC} ${N_VWS} → 443"
    echo -e "    ${PURPLE}●${NC} ${N_VGRPC} → 443"
    echo -e "    ${PURPLE}●${NC} ${N_VMWS} → 443"
    echo -e "    ${PURPLE}●${NC} ${N_TWS} → 443"
    echo -e "    ${PURPLE}●${NC} ${N_SS} → ${SS_PORT}"
    echo ""
    read -rp "$(echo -e "${YELLOW}确认安装? (y/n): ${NC}")" c
    [[ ! "$c" =~ ^[Yy]$ ]] && { error "已取消"; exit 0; }
}

#=========================== [1] 优化 ===========================#
step_optimize() {
    log "[1/10] 系统优化..."
    if ! sysctl net.ipv4.tcp_congestion_control 2>/dev/null | grep -q bbr; then
        cat >> /etc/sysctl.conf << 'EOF'

net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.ipv4.tcp_fastopen=3
net.ipv4.ip_forward=1
net.core.somaxconn=65535
net.core.rmem_max=16777216
net.core.wmem_max=16777216
EOF
        sysctl -p >> "$LOG_FILE" 2>&1 || true; log "BBR 已启用"
    else log "BBR 已存在"; fi
    ulimit -n 65535 2>/dev/null || true
}

#=========================== [2] 依赖 ===========================#
step_deps() {
    log "[2/10] 依赖..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y >> "$LOG_FILE" 2>&1 || die "apt update 失败"
    apt-get install -y curl wget jq socat cron dnsutils lsof net-tools \
        ca-certificates gnupg python3 >> "$LOG_FILE" 2>&1 || die "依赖失败"
    log "依赖完成"
}

#=========================== [3] Docker ===========================#
step_docker() {
    log "[3/10] Docker..."
    if ! command -v docker &>/dev/null; then
        curl -fsSL https://get.docker.com | bash >> "$LOG_FILE" 2>&1 || die "Docker 失败"
        systemctl enable --now docker >> "$LOG_FILE" 2>&1 || true
    fi
    if ! docker compose version &>/dev/null 2>&1; then
        mkdir -p /usr/local/lib/docker/cli-plugins
        local ver=$(curl -s https://api.github.com/repos/docker/compose/releases/latest 2>/dev/null | jq -r .tag_name 2>/dev/null); ver=${ver:-v2.29.2}
        curl -SL "https://github.com/docker/compose/releases/download/${ver}/docker-compose-$(uname -s)-$(uname -m)" \
            -o /usr/local/lib/docker/cli-plugins/docker-compose >> "$LOG_FILE" 2>&1 || die "Compose 失败"
        chmod +x /usr/local/lib/docker/cli-plugins/docker-compose
    fi
    log "Docker 就绪"
}

#=========================== [4] Nginx + SSL ===========================#
step_nginx_ssl() {
    log "[4/10] Nginx + SSL..."
    command -v nginx &>/dev/null || apt-get install -y nginx >> "$LOG_FILE" 2>&1 || die "Nginx 失败"
    systemctl stop nginx 2>/dev/null || true; systemctl enable nginx 2>/dev/null || true
    fuser -k 80/tcp 2>/dev/null || true; sleep 1

    [[ ! -f /root/.acme.sh/acme.sh ]] && { curl -sL https://get.acme.sh | sh -s email=acme@"${NODE_DOMAIN}" >> "$LOG_FILE" 2>&1 || die "acme.sh 失败"; }
    source /root/.acme.sh/acme.sh.env 2>/dev/null || true
    mkdir -p "$CERT_DIR"

    /root/.acme.sh/acme.sh --issue -d "$NODE_DOMAIN" --standalone --force --keylength ec-256 >> "$LOG_FILE" 2>&1 || {
        warn "LE 失败, 试 ZeroSSL..."
        /root/.acme.sh/acme.sh --issue -d "$NODE_DOMAIN" --standalone --force --keylength ec-256 --server zerossl >> "$LOG_FILE" 2>&1 || die "SSL 失败"
    }
    /root/.acme.sh/acme.sh --install-cert -d "$NODE_DOMAIN" --ecc \
        --fullchain-file "${CERT_DIR}/fullchain.pem" --key-file "${CERT_DIR}/key.pem" \
        --reloadcmd "nginx -s reload 2>/dev/null || true" >> "$LOG_FILE" 2>&1 || die "证书安装失败"
    chmod 644 "${CERT_DIR}/fullchain.pem"; chmod 600 "${CERT_DIR}/key.pem"
    log "SSL 完成"
}

#=========================== [5] Node 配置 ===========================#
step_setup_node() {
    log "[5/10] Node 配置..."
    mkdir -p "$NODE_DIR" "$NODE_DATA"
    echo "$PANEL_CERT" > "$CLIENT_CERT"; chmod 600 "$CLIENT_CERT"

    cat > "$COMPOSE_FILE" << DEOF
services:
  marzban-node:
    image: gozargah/marzban-node:latest
    container_name: marzban-node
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

#=========================== [6] Nginx ===========================#
step_nginx_config() {
    log "[6/10] Nginx 反代..."
    rm -f /etc/nginx/sites-enabled/default /etc/nginx/conf.d/default.conf 2>/dev/null || true

    cat > /etc/nginx/nginx.conf << 'N'
user www-data;
worker_processes auto;
pid /run/nginx.pid;
worker_rlimit_nofile 65535;
events { worker_connections 65535; multi_accept on; }
http {
    sendfile on; tcp_nopush on; tcp_nodelay on;
    keepalive_timeout 65; types_hash_max_size 2048;
    server_tokens off; client_max_body_size 50m;
    include /etc/nginx/mime.types; default_type application/octet-stream;
    access_log /var/log/nginx/access.log; error_log /var/log/nginx/error.log;
    gzip on; gzip_vary on; gzip_proxied any; gzip_comp_level 6;
    gzip_types text/plain text/css application/json application/javascript text/xml application/xml;
    include /etc/nginx/conf.d/*.conf;
}
N

    cat > "$NGINX_CONF" << SEOF
server {
    listen 80; listen [::]:80; server_name ${NODE_DOMAIN};
    location /.well-known/acme-challenge/ { root /var/www/html; }
    location / { return 301 https://\$host\$request_uri; }
}
server {
    listen 443 ssl http2; listen [::]:443 ssl http2; server_name ${NODE_DOMAIN};
    ssl_certificate ${CERT_DIR}/fullchain.pem;
    ssl_certificate_key ${CERT_DIR}/key.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305;
    ssl_prefer_server_ciphers off;
    ssl_session_cache shared:SSL:10m; ssl_session_timeout 1d;
    add_header Strict-Transport-Security "max-age=63072000" always;

    location ${VLESS_WS_PATH} {
        proxy_redirect off; proxy_pass http://127.0.0.1:6001;
        proxy_http_version 1.1; proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade"; proxy_set_header Host \$host;
        proxy_read_timeout 300s; proxy_send_timeout 300s;
    }
    location ${VMESS_WS_PATH} {
        proxy_redirect off; proxy_pass http://127.0.0.1:6003;
        proxy_http_version 1.1; proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade"; proxy_set_header Host \$host;
        proxy_read_timeout 300s; proxy_send_timeout 300s;
    }
    location ${TROJAN_WS_PATH} {
        proxy_redirect off; proxy_pass http://127.0.0.1:6004;
        proxy_http_version 1.1; proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade"; proxy_set_header Host \$host;
        proxy_read_timeout 300s; proxy_send_timeout 300s;
    }
    location /${GRPC_SERVICE} {
        grpc_pass grpc://127.0.0.1:6002; grpc_set_header Host \$host;
        grpc_read_timeout 300s; grpc_send_timeout 300s;
    }
    location / {
        return 200 '{"node":"ok"}';
        add_header Content-Type application/json;
    }
}
SEOF
    nginx -t >> "$LOG_FILE" 2>&1 || { nginx -t 2>&1; die "Nginx 配置错误"; }
    log "Nginx 完成"
}

#=========================== [7] 防火墙 ===========================#
step_firewall() {
    log "[7/10] 防火墙..."
    if command -v ufw &>/dev/null; then
        for p in 22/tcp 80/tcp 443/tcp ${REALITY_PORT}/tcp ${SS_PORT}/tcp ${SS_PORT}/udp ${SERVICE_PORT}/tcp ${API_PORT}/tcp; do
            ufw allow $p >> "$LOG_FILE" 2>&1 || true
        done
        echo "y" | ufw enable >> "$LOG_FILE" 2>&1 || true; log "UFW 已配置"
    else warn "无 UFW"; fi
}

#=========================== [8] 启动 ===========================#
step_start() {
    log "[8/10] 启动..."
    cd "$NODE_DIR"
    info "拉取镜像..."
    docker compose pull >> "$LOG_FILE" 2>&1 || die "镜像失败"
    docker compose up -d >> "$LOG_FILE" 2>&1 || die "启动失败"

    info "等待 Node..."
    for i in $(seq 1 20); do
        docker compose logs 2>/dev/null | grep -q "Uvicorn running" && break
        sleep 2; printf "\r  启动中... %d/20" "$i"
    done; echo ""

    systemctl start nginx >> "$LOG_FILE" 2>&1 || die "Nginx 启动失败"
    log "服务已启动"
}

#=========================== [9] API 自动注册+配置Host ===========================#
step_api_setup() {
    log "[9/10] API 自动注册节点 + 配置 Host..."

    # 确定面板 API 地址
    local PANEL_API=""
    if [[ "$PANEL_PORT" == "443" ]]; then
        PANEL_API="https://${PANEL_DOMAIN}"
    else
        PANEL_API="https://${PANEL_DOMAIN}:${PANEL_PORT}"
    fi

    # 获取 Token
    info "获取面板 API Token..."
    local token=""
    for i in $(seq 1 10); do
        local resp=$(curl -sk "${PANEL_API}/api/admin/token" \
            -H "Content-Type: application/x-www-form-urlencoded" \
            -d "username=${PANEL_USER}&password=${PANEL_PASS}" 2>/dev/null)
        token=$(echo "$resp" | python3 -c "import sys,json;print(json.load(sys.stdin).get('access_token',''))" 2>/dev/null) || true
        [[ -n "$token" ]] && break
        sleep 2; printf "\r  获取Token... %d/10" "$i"
    done; echo ""

    if [[ -z "$token" ]]; then
        warn "面板 Token 获取失败，跳过自动配置"
        warn "请手动在面板中添加节点和配置 Host"
        return 0
    fi
    log "Token 获取成功"

    # 注册节点到面板
    info "注册节点到面板..."
    local node_resp=$(curl -sk "${PANEL_API}/api/node" \
        -X POST \
        -H "Authorization: Bearer ${token}" \
        -H "Content-Type: application/json" \
        -d '{
        "name": "'"${NODE_DOMAIN}"'",
        "address": "'"${NODE_IP}"'",
        "port": '"${SERVICE_PORT}"',
        "api_port": '"${API_PORT}"',
        "add_as_new_host": false,
        "usage_coefficient": 1
    }' 2>/dev/null)

    local node_id=$(echo "$node_resp" | python3 -c "import sys,json;print(json.load(sys.stdin).get('id',''))" 2>/dev/null) || true

    if [[ -n "$node_id" && "$node_id" != "" ]]; then
        log "节点注册成功! ID: ${node_id}"
    else
        local err_msg=$(echo "$node_resp" | python3 -c "import sys,json;print(json.load(sys.stdin).get('detail',''))" 2>/dev/null) || true
        if echo "$err_msg" | grep -qi "already"; then
            warn "节点可能已存在，继续配置 Host"
        else
            warn "节点注册返回: ${node_resp:0:200}"
            warn "可能需要手动在面板中添加节点"
        fi
    fi

    # 获取当前 Host 配置
    info "获取当前 Host 配置..."
    local current_hosts=$(curl -sk "${PANEL_API}/api/hosts" \
        -H "Authorization: Bearer ${token}" 2>/dev/null)

    # 合并新节点的 Host 到现有配置
    info "配置节点 Host..."
    local new_hosts=$(python3 << PYEOF
import json, sys

try:
    current = json.loads('''${current_hosts}''')
except:
    current = {}

# 节点的 Host 配置
node_hosts = {
    "VLESS-TCP-REALITY": {
        "remark": "${N_REALITY}", "address": "${NODE_IP}", "port": ${REALITY_PORT},
        "sni": "${REALITY_DEST}", "host": "", "path": "",
        "security": "inbound_default", "alpn": "", "fingerprint": "",
        "is_disabled": False, "mux_enable": False,
        "fragment_setting": "", "noise_setting": "", "random_user_agent": False
    },
    "VLESS-WS": {
        "remark": "${N_VWS}", "address": "${NODE_DOMAIN}", "port": 443,
        "sni": "${NODE_DOMAIN}", "host": "${NODE_DOMAIN}", "path": "${VLESS_WS_PATH}",
        "security": "tls", "alpn": "", "fingerprint": "",
        "is_disabled": False, "mux_enable": False,
        "fragment_setting": "", "noise_setting": "", "random_user_agent": False
    },
    "VLESS-GRPC": {
        "remark": "${N_VGRPC}", "address": "${NODE_DOMAIN}", "port": 443,
        "sni": "${NODE_DOMAIN}", "host": "${NODE_DOMAIN}", "path": "${GRPC_SERVICE}",
        "security": "tls", "alpn": "", "fingerprint": "",
        "is_disabled": False, "mux_enable": False,
        "fragment_setting": "", "noise_setting": "", "random_user_agent": False
    },
    "VMESS-WS": {
        "remark": "${N_VMWS}", "address": "${NODE_DOMAIN}", "port": 443,
        "sni": "${NODE_DOMAIN}", "host": "${NODE_DOMAIN}", "path": "${VMESS_WS_PATH}",
        "security": "tls", "alpn": "", "fingerprint": "",
        "is_disabled": False, "mux_enable": False,
        "fragment_setting": "", "noise_setting": "", "random_user_agent": False
    },
    "TROJAN-WS": {
        "remark": "${N_TWS}", "address": "${NODE_DOMAIN}", "port": 443,
        "sni": "${NODE_DOMAIN}", "host": "${NODE_DOMAIN}", "path": "${TROJAN_WS_PATH}",
        "security": "tls", "alpn": "", "fingerprint": "",
        "is_disabled": False, "mux_enable": False,
        "fragment_setting": "", "noise_setting": "", "random_user_agent": False
    },
    "SHADOWSOCKS": {
        "remark": "${N_SS}", "address": "${NODE_IP}", "port": ${SS_PORT},
        "sni": "", "host": "", "path": "",
        "security": "inbound_default", "alpn": "", "fingerprint": "",
        "is_disabled": False, "mux_enable": False,
        "fragment_setting": "", "noise_setting": "", "random_user_agent": False
    }
}

# 追加到现有配置 (不覆盖面板自身的 Host)
for tag, host_cfg in node_hosts.items():
    if tag not in current:
        current[tag] = []
    # 检查是否已存在同名 host
    exists = any(h.get("remark") == host_cfg["remark"] for h in current[tag])
    if not exists:
        current[tag].append(host_cfg)

print(json.dumps(current))
PYEOF
)

    if [[ -z "$new_hosts" || "$new_hosts" == "null" ]]; then
        warn "Host 合并失败，使用直接覆盖方式..."
        # 降级: 直接用 curl JSON
        curl -sk "${PANEL_API}/api/hosts" -X PUT \
            -H "Authorization: Bearer ${token}" \
            -H "Content-Type: application/json" \
            -d '{
  "VLESS-TCP-REALITY": [{"remark":"'"${N_REALITY}"'","address":"'"${NODE_IP}"'","port":'"${REALITY_PORT}"',"sni":"'"${REALITY_DEST}"'","host":"","path":"","security":"inbound_default","alpn":"","fingerprint":"","is_disabled":false,"mux_enable":false,"fragment_setting":"","noise_setting":"","random_user_agent":false}],
  "VLESS-WS": [{"remark":"'"${N_VWS}"'","address":"'"${NODE_DOMAIN}"'","port":443,"sni":"'"${NODE_DOMAIN}"'","host":"'"${NODE_DOMAIN}"'","path":"'"${VLESS_WS_PATH}"'","security":"tls","alpn":"","fingerprint":"","is_disabled":false,"mux_enable":false,"fragment_setting":"","noise_setting":"","random_user_agent":false}],
  "VLESS-GRPC": [{"remark":"'"${N_VGRPC}"'","address":"'"${NODE_DOMAIN}"'","port":443,"sni":"'"${NODE_DOMAIN}"'","host":"'"${NODE_DOMAIN}"'","path":"'"${GRPC_SERVICE}"'","security":"tls","alpn":"","fingerprint":"","is_disabled":false,"mux_enable":false,"fragment_setting":"","noise_setting":"","random_user_agent":false}],
  "VMESS-WS": [{"remark":"'"${N_VMWS}"'","address":"'"${NODE_DOMAIN}"'","port":443,"sni":"'"${NODE_DOMAIN}"'","host":"'"${NODE_DOMAIN}"'","path":"'"${VMESS_WS_PATH}"'","security":"tls","alpn":"","fingerprint":"","is_disabled":false,"mux_enable":false,"fragment_setting":"","noise_setting":"","random_user_agent":false}],
  "TROJAN-WS": [{"remark":"'"${N_TWS}"'","address":"'"${NODE_DOMAIN}"'","port":443,"sni":"'"${NODE_DOMAIN}"'","host":"'"${NODE_DOMAIN}"'","path":"'"${TROJAN_WS_PATH}"'","security":"tls","alpn":"","fingerprint":"","is_disabled":false,"mux_enable":false,"fragment_setting":"","noise_setting":"","random_user_agent":false}],
  "SHADOWSOCKS": [{"remark":"'"${N_SS}"'","address":"'"${NODE_IP}"'","port":'"${SS_PORT}"',"sni":"","host":"","path":"","security":"inbound_default","alpn":"","fingerprint":"","is_disabled":false,"mux_enable":false,"fragment_setting":"","noise_setting":"","random_user_agent":false}]
}' >> "$LOG_FILE" 2>&1
        log "Host 已配置 (降级模式)"
        return 0
    fi

    # 提交合并后的 Host
    local resp=$(curl -sk "${PANEL_API}/api/hosts" -X PUT \
        -H "Authorization: Bearer ${token}" \
        -H "Content-Type: application/json" \
        -d "$new_hosts" 2>/dev/null)

    if echo "$resp" | python3 -c "import sys,json;d=json.load(sys.stdin);assert 'VLESS-WS' in d" 2>/dev/null; then
        log "Host 配置成功! (追加模式，保留面板原有配置)"
        log "  ${N_REALITY} → ${NODE_IP}:${REALITY_PORT}"
        log "  ${N_VWS} → ${NODE_DOMAIN}:443"
        log "  ${N_VGRPC} → ${NODE_DOMAIN}:443"
        log "  ${N_VMWS} → ${NODE_DOMAIN}:443"
        log "  ${N_TWS} → ${NODE_DOMAIN}:443"
        log "  ${N_SS} → ${NODE_IP}:${SS_PORT}"
    else
        warn "Host 配置返回异常: $(echo "$resp" | head -c 200)"
    fi
}

#=========================== [10] 收尾 ===========================#
step_finalize() {
    log "[10/10] 收尾..."

    cat > "$INFO_FILE" << IEOF
═══════════════════════════════════════════════
    Marzban Node 信息  $(date '+%Y-%m-%d %H:%M')
═══════════════════════════════════════════════
节点域名:     ${NODE_DOMAIN}
节点IP:       ${NODE_IP}
面板:         https://${PANEL_DOMAIN}
通信端口:     ${SERVICE_PORT} / ${API_PORT}

协议:
  ${N_REALITY}    → ${NODE_IP}:${REALITY_PORT} (REALITY, 伪装:${REALITY_DEST})
  ${N_VWS}        → ${NODE_DOMAIN}:443 (WS+TLS)
  ${N_VGRPC}      → ${NODE_DOMAIN}:443 (gRPC+TLS)
  ${N_VMWS}       → ${NODE_DOMAIN}:443 (WS+TLS)
  ${N_TWS}        → ${NODE_DOMAIN}:443 (WS+TLS)
  ${N_SS}         → ${NODE_IP}:${SS_PORT}

命令: mzb-node {status|logs|restart|update|cert|info}
IEOF
    chmod 600 "$INFO_FILE"

    cat > /usr/local/bin/mzb-node << 'M'
#!/bin/bash
G='\033[0;32m';C='\033[0;36m';Y='\033[0;33m';N='\033[0m';D="/opt/marzban-node"
case "$1" in
start)cd $D&&docker compose up -d;systemctl start nginx;;
stop)cd $D&&docker compose down;systemctl stop nginx;;
restart)cd $D&&docker compose restart;systemctl reload nginx;;
status)echo -e "${C}容器:${N}";cd $D&&docker compose ps;echo -e "\n${C}端口:${N}";ss -tlnp|grep -E ':(80|443|2053|1080|62050|62051) ';;
logs)cd $D&&docker compose logs -f --tail=100;;
update)cd $D&&docker compose pull&&docker compose up -d;;
cert)echo -e "${Y}粘贴新证书(Ctrl+D):${N}";cat>/var/lib/marzban-node/ssl_client_cert.pem;cd $D&&docker compose restart;echo -e "${G}已更新${N}";;
info)cat /root/marzban-node-info.txt 2>/dev/null||echo "无";;
*)echo "用法: mzb-node {start|stop|restart|status|logs|update|cert|info}";;
esac
M
    chmod +x /usr/local/bin/mzb-node

    echo ""; info "端口:"; sleep 2
    ss -tlnp 2>/dev/null | grep -E ":(80|443|${REALITY_PORT}|${SS_PORT}|${SERVICE_PORT}|${API_PORT}) " | while read l; do echo -e "  ${GREEN}✓${NC} $l"; done

    echo ""
    echo -e "${GREEN}╔═══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${GREEN}║              ✅ Marzban Node 安装完成!                        ║${NC}"
    echo -e "${GREEN}╚═══════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    echo -e "  ${WHITE}节点:${NC} ${GREEN}${NODE_DOMAIN}${NC} (${NODE_IP})"
    echo -e "  ${WHITE}面板:${NC} ${GREEN}https://${PANEL_DOMAIN}${NC}"
    echo ""
    echo -e "  ${WHITE}协议 (Host已自动配置):${NC}"
    echo -e "    ${PURPLE}●${NC} ${N_REALITY} → ${CYAN}${REALITY_PORT}${NC}"
    echo -e "    ${PURPLE}●${NC} ${N_VWS} → ${CYAN}443${NC}"
    echo -e "    ${PURPLE}●${NC} ${N_VGRPC} → ${CYAN}443${NC}"
    echo -e "    ${PURPLE}●${NC} ${N_VMWS} → ${CYAN}443${NC}"
    echo -e "    ${PURPLE}●${NC} ${N_TWS} → ${CYAN}443${NC}"
    echo -e "    ${PURPLE}●${NC} ${N_SS} → ${CYAN}${SS_PORT}${NC}"
    echo ""
    echo -e "  ${WHITE}命令:${NC} mzb-node {status|logs|restart|update|cert|info}"
    echo ""
}

#=========================== 卸载 ===========================#
uninstall() {
    print_banner
    echo -e "${RED}⚠ 删除全部 Node 数据!${NC}"
    read -rp "$(echo -e "${RED}输入 YES: ${NC}")" c; [[ "$c" != "YES" ]] && { echo "取消"; exit 0; }
    cd /opt/marzban-node 2>/dev/null && docker compose down -v 2>/dev/null || true
    rm -rf /opt/marzban-node /var/lib/marzban-node
    rm -f /etc/nginx/conf.d/marzban-node.conf /usr/local/bin/mzb-node "$INFO_FILE"
    systemctl reload nginx 2>/dev/null || true
    log "已卸载"
}

#=========================== 主流程 ===========================#
main() {
    mkdir -p "$(dirname "$LOG_FILE")"; echo "=== Node v2.0 $(date) ===" > "$LOG_FILE"
    print_banner; preflight; collect_input
    echo ""; log "开始安装..."; echo ""
    step_optimize; step_deps; step_docker; step_nginx_ssl
    step_setup_node; step_nginx_config; step_firewall
    step_start; step_api_setup; step_finalize
}

case "${1}" in uninstall|remove) uninstall ;; *) main ;; esac
