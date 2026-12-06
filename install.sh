#!/usr/bin/env bash
# ==============================================================================
# FIREICE · 订阅反代管理脚本 (install.sh)
# 仓库地址：https://github.com/VFLX/fireice-sub-proxy
# 适用系统：Debian / Ubuntu
#
# 核心能力：
#   1. 公网 IP 免域名自动签发 Let's Encrypt shortlived 短周期 SSL 证书（EC-256）
#   2. 每 12 小时自动续签并热重载 Nginx，支持自定义对外 HTTPS 端口
#   3. Nginx default_server 解决裸 IP 无 SNI 握手失败问题，支持自定义 HTML 主页
#   4. 透传 X-Sub-Proxy-Secret / X-Sub-Real-IP / X-Sub-Origin-Host，
#      与 Xboard / FIREICE 订阅网关 (>= 5.2.8) 双轨共存、互不冲突
#
# 快速用法：
#   交互菜单：sudo bash install.sh
#   静默部署：sudo bash install.sh --install \
#               --upstream sub.example.com \
#               --sub-path s \
#               --secret <密钥> \
#               [--ip 203.0.113.10] \
#               [--ipv6 2001:db8::1] \
#               [--https-port 443] \
#               [--homepage | --html-file /root/index.html]
# ==============================================================================

set -euo pipefail

SCRIPT_VERSION="1.1.0"
APP_NAME="fireice-sub-proxy"
LEGACY_APP_NAME="sub-ip-proxy"

CONF_DIR="/etc/${APP_NAME}"
STATE_FILE="${CONF_DIR}/config.env"
SSL_DIR="/etc/nginx/ssl/${APP_NAME}"
WEBROOT_DIR="/var/www/${APP_NAME}-acme"
HTML_DIR="/var/www/${APP_NAME}-html"
NGINX_SITE_AVAIL="/etc/nginx/sites-available/${APP_NAME}.conf"
NGINX_SITE_ENABLED="/etc/nginx/sites-enabled/${APP_NAME}.conf"
NGINX_DEFAULT_ENABLED="/etc/nginx/sites-enabled/default"
NGINX_DEFAULT_BACKUP="${CONF_DIR}/default.nginx.bak"
SYSTEMD_SERVICE="/etc/systemd/system/${APP_NAME}-renew.service"
SYSTEMD_TIMER="/etc/systemd/system/${APP_NAME}-renew.timer"
CRON_FILE="/etc/cron.d/${APP_NAME}-renew"
ACME_HOME="/root/.acme.sh"
ACME_BIN="${ACME_HOME}/acme.sh"

# 全局状态默认值（防止 set -u 触发未绑定变量错误）
PUBLIC_IPV4=""
PUBLIC_IPV6=""
UPSTREAM_SCHEME="https"
UPSTREAM_HOST=""
SUBSCRIBE_PATH="s"
HTTPS_PORT="443"
PROXY_SECRET=""
ENABLE_HOMEPAGE="no"

# 终端颜色
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BLUE='\033[0;34m'
DIM='\033[2m'
BOLD='\033[1m'
NC='\033[0m'

log_info() { echo -e "${CYAN}[INFO]${NC} $*"; }
log_ok()   { echo -e "${GREEN}[ OK ]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_err()  { echo -e "${RED}[ERR ]${NC} $*" >&2; }

require_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        log_err "请使用 root 权限运行此脚本（例如：sudo bash $0）"
        exit 1
    fi
}

check_os() {
    if ! command -v apt-get >/dev/null 2>&1; then
        log_err "当前系统未检测到 apt-get，此脚本仅适用于 Debian / Ubuntu。"
        exit 1
    fi
}

migrate_legacy_if_needed() {
    local legacy_state="/etc/${LEGACY_APP_NAME}/config.env"
    if [[ -f "$STATE_FILE" || ! -f "$legacy_state" ]]; then
        return 0
    fi

    log_info "检测到旧版 ${LEGACY_APP_NAME} 配置，正在自动平滑迁移至 ${APP_NAME}..."
    mkdir -p "$CONF_DIR" "$SSL_DIR" "$WEBROOT_DIR" "$HTML_DIR"
    cp -f "$legacy_state" "$STATE_FILE"
    chmod 600 "$STATE_FILE"

    [[ -d "/etc/nginx/ssl/${LEGACY_APP_NAME}" ]] && cp -af "/etc/nginx/ssl/${LEGACY_APP_NAME}/." "$SSL_DIR/" 2>/dev/null || true
    [[ -d "/var/www/${LEGACY_APP_NAME}-html" ]] && cp -af "/var/www/${LEGACY_APP_NAME}-html/." "$HTML_DIR/" 2>/dev/null || true
    [[ -f "/etc/${LEGACY_APP_NAME}/default.nginx.bak" ]] && cp -f "/etc/${LEGACY_APP_NAME}/default.nginx.bak" "$NGINX_DEFAULT_BACKUP" 2>/dev/null || true

    # 停用并清理旧版 systemd / cron / nginx 站点
    systemctl disable --now "${LEGACY_APP_NAME}-renew.timer" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/${LEGACY_APP_NAME}-renew.service" \
          "/etc/systemd/system/${LEGACY_APP_NAME}-renew.timer" \
          "/etc/cron.d/${LEGACY_APP_NAME}-renew" \
          "/etc/nginx/sites-enabled/${LEGACY_APP_NAME}.conf" \
          "/etc/nginx/sites-available/${LEGACY_APP_NAME}.conf"

    if load_state; then
        # 重新绑定 acme.sh 证书安装目标路径到新版 SSL_DIR
        if [[ -x "$ACME_BIN" && -n "$PUBLIC_IPV4" ]]; then
            "$ACME_BIN" --install-cert -d "$PUBLIC_IPV4" --ecc \
                --fullchain-file "${SSL_DIR}/fullchain.pem" \
                --key-file "${SSL_DIR}/privkey.pem" \
                --reloadcmd "nginx -t && systemctl reload nginx" >/dev/null 2>&1 || true
        fi
        render_nginx_proxy_config >/dev/null 2>&1 || true
        setup_auto_renew >/dev/null 2>&1 || true
        save_state
    fi

    rm -rf "/etc/${LEGACY_APP_NAME}" "/etc/nginx/ssl/${LEGACY_APP_NAME}" "/var/www/${LEGACY_APP_NAME}-acme" "/var/www/${LEGACY_APP_NAME}-html"
    log_ok "旧版配置已无缝迁移完成。"
}

is_valid_public_ipv4() {
    local ip="$1"
    if [[ ! "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        return 1
    fi
    local IFS='.'
    local -a octets=($ip)
    for o in "${octets[@]}"; do
        (( o >= 0 && o <= 255 )) || return 1
    done
    local a="${octets[0]}" b="${octets[1]}"
    if (( a == 0 || a == 10 || a == 127 )); then return 1; fi
    if (( a == 100 && b >= 64 && b <= 127 )); then return 1; fi
    if (( a == 169 && b == 254 )); then return 1; fi
    if (( a == 172 && b >= 16 && b <= 31 )); then return 1; fi
    if (( a == 192 && b == 168 )); then return 1; fi
    if (( a >= 224 )); then return 1; fi
    return 0
}

is_valid_public_ipv6() {
    local ip="$1"
    [[ "$ip" == *:* ]] || return 1
    local lower="${ip,,}"
    if [[ "$lower" == "::1" || "$lower" == fe80:* || "$lower" == fc* || "$lower" == fd* ]]; then
        return 1
    fi
    return 0
}

detect_public_ipv4() {
    local ip=""
    for url in "https://api4.ipify.org" "https://ipv4.icanhazip.com" "https://ifconfig.me/ip"; do
        ip=$(curl -4 -fsS --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)
        if is_valid_public_ipv4 "$ip"; then
            echo "$ip"
            return 0
        fi
    done
    return 1
}

detect_public_ipv6() {
    local ip=""
    for url in "https://api6.ipify.org" "https://ipv6.icanhazip.com"; do
        ip=$(curl -6 -fsS --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)
        if is_valid_public_ipv6 "$ip"; then
            echo "$ip"
            return 0
        fi
    done
    return 1
}

generate_secret() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex 24
    else
        head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n'
    fi
}

check_port_conflicts() {
    local https_port="$1"
    if ! command -v ss >/dev/null 2>&1; then
        return 0
    fi

    local port="" conflict=""
    for port in 80 "$https_port"; do
        conflict=$(ss -tulpn 2>/dev/null | awk -v p=":${port}" '$5 ~ (p "$") && $0 !~ /nginx/' || true)
        if [[ -n "$conflict" ]]; then
            log_err "检测到端口 ${port} 已被非 Nginx 进程占用："
            echo "$conflict"
            log_err "请先释放端口 ${port}（80 用于证书 http-01 续签，${https_port} 用于 HTTPS 反代）。"
            exit 1
        fi
    done
}

install_dependencies() {
    log_info "安装系统依赖（nginx / curl / socat / openssl / cron）..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq curl socat openssl nginx ca-certificates cron >/dev/null
    systemctl enable nginx >/dev/null 2>&1 || true
    log_ok "系统依赖已就绪。"
}

install_acme_sh() {
    if [[ ! -x "$ACME_BIN" ]]; then
        log_info "安装最新版 acme.sh..."
        curl -fsSL https://get.acme.sh | sh >/dev/null
    else
        log_info "检查并升级 acme.sh..."
        "$ACME_BIN" --upgrade --auto-upgrade 0 >/dev/null 2>&1 || true
    fi

    if [[ ! -x "$ACME_BIN" ]]; then
        log_err "acme.sh 安装失败，请检查网络连通性。"
        exit 1
    fi

    "$ACME_BIN" --uninstall-cronjob >/dev/null 2>&1 || true
    "$ACME_BIN" --set-default-ca --server letsencrypt >/dev/null 2>&1 || true
    log_ok "acme.sh 已就绪。"
}

nginx_supports_http2_directive() {
    local ver=""
    ver=$(nginx -v 2>&1 | sed -n 's/.*nginx\/\([0-9.]*\).*/\1/p')
    [[ -n "$ver" ]] || return 1
    dpkg --compare-versions "$ver" ge "1.25.1"
}

prepare_acme_http_nginx() {
    mkdir -p "$CONF_DIR" "$SSL_DIR" "$WEBROOT_DIR"

    if [[ -e "$NGINX_DEFAULT_ENABLED" || -L "$NGINX_DEFAULT_ENABLED" ]]; then
        if [[ ! -e "$NGINX_DEFAULT_BACKUP" ]]; then
            cp -L "$NGINX_DEFAULT_ENABLED" "$NGINX_DEFAULT_BACKUP" 2>/dev/null || true
        fi
        rm -f "$NGINX_DEFAULT_ENABLED"
    fi

    local ipv6_listen=""
    if [[ -n "${PUBLIC_IPV6:-}" ]]; then
        ipv6_listen="    listen [::]:80 default_server;"
    fi

    cat > "$NGINX_SITE_AVAIL" <<EOF
server {
    listen 80 default_server;
${ipv6_listen}
    server_name _;

    location ^~ /.well-known/acme-challenge/ {
        root ${WEBROOT_DIR};
        default_type "text/plain";
        try_files \$uri =404;
    }

    location / {
        return 444;
    }
}
EOF
    ln -sf "$NGINX_SITE_AVAIL" "$NGINX_SITE_ENABLED"
    nginx -t
    systemctl restart nginx
    log_ok "80 端口 ACME 验证服务已启动。"
}

issue_ip_certificate() {
    local -a domain_args=(-d "$PUBLIC_IPV4")
    if [[ -n "${PUBLIC_IPV6:-}" ]]; then
        domain_args+=(-d "$PUBLIC_IPV6")
    fi

    log_info "正在向 Let's Encrypt 申请短周期 IP 证书（shortlived profile，有效期约 6 天）..."
    if ! "$ACME_BIN" --issue \
        --server letsencrypt \
        --cert-profile shortlived \
        "${domain_args[@]}" \
        --webroot "$WEBROOT_DIR" \
        --keylength ec-256 \
        --force; then
        log_err "IP 证书签发失败！请排查："
        log_err "  1. 本机公网 IP (${PUBLIC_IPV4}) 的 80/TCP 端口是否已放行；"
        log_err "  2. 是否为独立公网 IP（非 NAT 共享端口）；"
        log_err "  3. 若同时指定了 IPv6，确认 IPv6 的 80/TCP 亦可公网访问。"
        exit 1
    fi

    log_info "安装完整证书链到 ${SSL_DIR}..."
    "$ACME_BIN" --install-cert -d "$PUBLIC_IPV4" --ecc \
        --fullchain-file "${SSL_DIR}/fullchain.pem" \
        --key-file "${SSL_DIR}/privkey.pem" \
        --reloadcmd "nginx -t && systemctl reload nginx"

    chmod 600 "${SSL_DIR}/privkey.pem"
    log_ok "IP SSL 证书已签发并安装完成。"
}

ensure_default_homepage() {
    mkdir -p "$HTML_DIR"
    if [[ ! -f "${HTML_DIR}/index.html" ]]; then
        cat > "${HTML_DIR}/index.html" <<'HTML'
<!DOCTYPE html>
<html lang="zh-CN">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>Service Online</title>
  <style>
    body { margin: 0; min-height: 100vh; display: flex; align-items: center; justify-content: center;
           font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
           background: #0f172a; color: #e2e8f0; }
    .card { text-align: center; padding: 2.5rem 3rem; border-radius: 16px;
            background: rgba(30, 41, 59, 0.85); border: 1px solid rgba(148, 163, 184, 0.2);
            box-shadow: 0 20px 50px rgba(0, 0, 0, 0.35); }
    h1 { margin: 0 0 0.75rem; font-size: 1.5rem; font-weight: 600; }
    p { margin: 0; color: #94a3b8; font-size: 0.95rem; }
  </style>
</head>
<body>
  <div class="card">
    <h1>Service Online</h1>
    <p>All systems operational.</p>
  </div>
</body>
</html>
HTML
    fi
}

render_nginx_proxy_config() {
    local clean_sub_path="${SUBSCRIBE_PATH#/}"
    clean_sub_path="${clean_sub_path%/}"
    local origin_url="https://${PUBLIC_IPV4}"
    if [[ "$HTTPS_PORT" != "443" ]]; then
        origin_url="https://${PUBLIC_IPV4}:${HTTPS_PORT}"
    fi
    local upstream_sni="${UPSTREAM_HOST%%:*}"

    local root_location_block=""
    if [[ "${ENABLE_HOMEPAGE:-no}" == "yes" ]]; then
        ensure_default_homepage
        root_location_block=$(cat <<BLOCK
    # 自定义 HTML 主页（订阅路径与 80 端口 ACME 续签路径优先匹配，互不冲突）
    location / {
        root ${HTML_DIR};
        index index.html index.htm;
        try_files \$uri \$uri/ =404;
    }
BLOCK
)
    else
        root_location_block=$(cat <<BLOCK
    # 非订阅路径静默断开，避免暴露面板或被扫描索引
    location / {
        return 444;
    }
BLOCK
)
    fi

    local listen_v4="" listen_v6="" http2_line="" listen80_v6=""
    if nginx_supports_http2_directive; then
        listen_v4="    listen ${HTTPS_PORT} ssl default_server;"
        http2_line="    http2 on;"
        if [[ -n "${PUBLIC_IPV6:-}" ]]; then
            listen_v6="    listen [::]:${HTTPS_PORT} ssl default_server;"
            listen80_v6="    listen [::]:80 default_server;"
        fi
    else
        listen_v4="    listen ${HTTPS_PORT} ssl http2 default_server;"
        if [[ -n "${PUBLIC_IPV6:-}" ]]; then
            listen_v6="    listen [::]:${HTTPS_PORT} ssl http2 default_server;"
            listen80_v6="    listen [::]:80 default_server;"
        fi
    fi

    cat > "$NGINX_SITE_AVAIL" <<EOF
# Managed by ${APP_NAME} v${SCRIPT_VERSION} — FIREICE 订阅反代
# 上游订阅域名：${UPSTREAM_SCHEME}://${UPSTREAM_HOST}
# 备用订阅入口：${origin_url}

server {
    listen 80 default_server;
${listen80_v6}
    server_name _;

    # 保留 80 端口用于 Let's Encrypt shortlived IP 证书 http-01 自动续签
    location ^~ /.well-known/acme-challenge/ {
        root ${WEBROOT_DIR};
        default_type "text/plain";
        try_files \$uri =404;
    }

    location / {
        return 444;
    }
}

server {
${listen_v4}
${listen_v6}
${http2_line}
    server_name _;

    ssl_certificate     ${SSL_DIR}/fullchain.pem;
    ssl_certificate_key ${SSL_DIR}/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_cache   shared:FireiceSubProxySSL:10m;
    ssl_session_timeout 10m;

    resolver 1.1.1.1 8.8.8.8 223.5.5.5 valid=60s ipv6=off;
    resolver_timeout 5s;

    server_tokens off;
    access_log /var/log/nginx/${APP_NAME}.access.log;
    error_log  /var/log/nginx/${APP_NAME}.error.log warn;

    # 主订阅路径白名单（含 /${clean_sub_path}/{token} 与 /${clean_sub_path}/{token}/{client}）
    location ^~ /${clean_sub_path}/ {
        set \$sub_upstream "${UPSTREAM_SCHEME}://${UPSTREAM_HOST}";
        proxy_pass \$sub_upstream\$request_uri;

        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host ${UPSTREAM_HOST};
        proxy_ssl_server_name on;
        proxy_ssl_name ${upstream_sni};

        proxy_set_header X-Sub-Proxy-Secret "${PROXY_SECRET}";
        proxy_set_header X-Sub-Real-IP \$remote_addr;
        proxy_set_header X-Sub-Origin-Host "${origin_url}";
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-Proto https;

        proxy_buffering off;
        proxy_connect_timeout 10s;
        proxy_read_timeout 30s;
        proxy_send_timeout 15s;
        proxy_hide_header X-Powered-By;
    }

    # 兼容 Xboard 旧版订阅路径
    location = /api/v1/client/subscribe {
        set \$sub_upstream "${UPSTREAM_SCHEME}://${UPSTREAM_HOST}";
        proxy_pass \$sub_upstream\$request_uri;

        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host ${UPSTREAM_HOST};
        proxy_ssl_server_name on;
        proxy_ssl_name ${upstream_sni};

        proxy_set_header X-Sub-Proxy-Secret "${PROXY_SECRET}";
        proxy_set_header X-Sub-Real-IP \$remote_addr;
        proxy_set_header X-Sub-Origin-Host "${origin_url}";
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-Proto https;

        proxy_buffering off;
        proxy_connect_timeout 10s;
        proxy_read_timeout 30s;
        proxy_send_timeout 15s;
        proxy_hide_header X-Powered-By;
    }

${root_location_block}
}
EOF

    ln -sf "$NGINX_SITE_AVAIL" "$NGINX_SITE_ENABLED"
    nginx -t
    systemctl reload nginx
    log_ok "Nginx 订阅反代配置已生效。"
}

setup_auto_renew() {
    log_info "配置每 12 小时自动续签任务（适配 6 天短周期 IP 证书）..."
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        cat > "$SYSTEMD_SERVICE" <<EOF
[Unit]
Description=Renew Let's Encrypt short-lived IP SSL certificate (${APP_NAME})
After=network-online.target nginx.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${ACME_BIN} --cron --home ${ACME_HOME}
EOF

        cat > "$SYSTEMD_TIMER" <<EOF
[Unit]
Description=Run ${APP_NAME} IP SSL certificate renewal every 12 hours

[Timer]
OnBootSec=10min
OnUnitActiveSec=12h
RandomizedDelaySec=15min
Persistent=true

[Install]
WantedBy=timers.target
EOF
        rm -f "$CRON_FILE"
        systemctl daemon-reload
        systemctl enable --now "${APP_NAME}-renew.timer" >/dev/null
        log_ok "systemd 定时续签已启用（${APP_NAME}-renew.timer，每 12 小时检测一次）。"
    else
        cat > "$CRON_FILE" <<EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
17 */12 * * * root ${ACME_BIN} --cron --home ${ACME_HOME} >> /var/log/${APP_NAME}-renew.log 2>&1
EOF
        chmod 644 "$CRON_FILE"
        systemctl restart cron >/dev/null 2>&1 || true
        log_ok "cron 定时续签已启用（${CRON_FILE}，每 12 小时检测一次）。"
    fi
}

save_state() {
    mkdir -p "$CONF_DIR"
    cat > "$STATE_FILE" <<EOF
PUBLIC_IPV4='${PUBLIC_IPV4}'
PUBLIC_IPV6='${PUBLIC_IPV6:-}'
UPSTREAM_SCHEME='${UPSTREAM_SCHEME}'
UPSTREAM_HOST='${UPSTREAM_HOST}'
SUBSCRIBE_PATH='${SUBSCRIBE_PATH}'
HTTPS_PORT='${HTTPS_PORT}'
PROXY_SECRET='${PROXY_SECRET}'
ENABLE_HOMEPAGE='${ENABLE_HOMEPAGE:-no}'
EOF
    chmod 600 "$STATE_FILE"
}

load_state() {
    if [[ -f "$STATE_FILE" ]]; then
        # shellcheck disable=SC1090
        source "$STATE_FILE"
        return 0
    fi
    return 1
}

cert_remaining_summary() {
    if [[ ! -f "${SSL_DIR}/fullchain.pem" ]]; then
        echo -e "${YELLOW}未签发${NC}"
        return 0
    fi
    local end_str="" end_ts=0 now_ts=0 diff_h=0 days=0 hours=0
    end_str=$(openssl x509 -in "${SSL_DIR}/fullchain.pem" -noout -enddate 2>/dev/null | cut -d= -f2 || true)
    if [[ -z "$end_str" ]]; then
        echo -e "${YELLOW}未知${NC}"
        return 0
    fi
    end_ts=$(date -d "$end_str" +%s 2>/dev/null || echo 0)
    now_ts=$(date +%s)
    if (( end_ts <= now_ts )); then
        echo -e "${RED}已过期${NC}"
    else
        diff_h=$(( (end_ts - now_ts) / 3600 ))
        days=$(( diff_h / 24 ))
        hours=$(( diff_h % 24 ))
        echo -e "${GREEN}有效（剩余 ${days} 天 ${hours} 小时）${NC}"
    fi
}

print_summary() {
    local origin_url="https://${PUBLIC_IPV4}"
    [[ "$HTTPS_PORT" != "443" ]] && origin_url="https://${PUBLIC_IPV4}:${HTTPS_PORT}"
    local clean_sub_path="${SUBSCRIBE_PATH#/}"
    clean_sub_path="${clean_sub_path%/}"

    echo ""
    echo -e "${GREEN}╭──────────────────────────────────────────────────────────────╮${NC}"
    echo -e "${GREEN}│${NC}  ${BOLD}FIREICE 订阅反代部署完成${NC}                                    ${GREEN}│${NC}"
    echo -e "${GREEN}╰──────────────────────────────────────────────────────────────╯${NC}"
    echo -e "  ${BOLD}备用订阅入口${NC} : ${CYAN}${origin_url}${NC}"
    echo -e "  ${BOLD}订阅链接示例${NC} : ${origin_url}/${clean_sub_path}/<用户Token>"
    echo -e "  ${BOLD}上游订阅域名${NC} : ${UPSTREAM_SCHEME}://${UPSTREAM_HOST}"
    echo -e "  ${BOLD}反代鉴权密钥${NC} : ${YELLOW}${BOLD}${PROXY_SECRET}${NC}"
    [[ -n "${PUBLIC_IPV6:-}" ]] && echo -e "  ${BOLD}IPv6 证书${NC}    : ${PUBLIC_IPV6}"
    echo -e "  ${BOLD}HTML 主页${NC}    : $( [[ "${ENABLE_HOMEPAGE:-no}" == "yes" ]] && echo "已开启 (${HTML_DIR})" || echo "未开启 (非订阅路径返回 444)" )"
    echo ""
    echo -e "${CYAN}${BOLD}【Xboard 后台对接步骤（只需配置一次）】${NC}"
    echo -e "  1. 打开「订阅网关 → 插件配置 → 地域与来源 → 备用 IP 反代鉴权」："
    echo -e "     · 反代鉴权密钥　　：填入上方 ${YELLOW}${PROXY_SECRET}${NC}"
    echo -e "     · 反代真实 IP 头　：保持默认 ${BOLD}X-Sub-Real-IP${NC}"
    echo -e "     · 仅允许密钥反代　：${GREEN}保持关闭${NC}（主订阅域名与备用 IP 双轨共存）"
    echo -e "  2. 若上游订阅域名套了 Cloudflare："
    echo -e "     · WAF 自定义规则放行 ${BOLD}X-Sub-Proxy-Secret${NC} 匹配该密钥的请求（Skip）"
    echo -e "     · 确保 /${clean_sub_path}/* 路径为 ${BOLD}Bypass Cache${NC}"
    echo -e "  3. 多台备用反代机可直接共用同一密钥，无需重复修改源站配置。"
    echo ""
}

show_status() {
    echo ""
    echo -e "${CYAN}╭──────────────────────────────────────────────────────────────╮${NC}"
    echo -e "${CYAN}│${NC}  ${BOLD}运行状态与证书详情${NC}                                          ${CYAN}│${NC}"
    echo -e "${CYAN}╰──────────────────────────────────────────────────────────────╯${NC}"
    if load_state; then
        local origin_url="https://${PUBLIC_IPV4}"
        [[ "$HTTPS_PORT" != "443" ]] && origin_url="https://${PUBLIC_IPV4}:${HTTPS_PORT}"
        echo -e "  备用入口地址 : ${BOLD}${origin_url}${NC}"
        [[ -n "${PUBLIC_IPV6:-}" ]] && echo -e "  公网 IPv6    : ${PUBLIC_IPV6}"
        echo -e "  上游订阅域名 : ${UPSTREAM_SCHEME}://${UPSTREAM_HOST}"
        echo -e "  订阅路径前缀 : /${SUBSCRIBE_PATH#/}"
        echo -e "  HTTPS 端口   : ${HTTPS_PORT}"
        echo -e "  反代鉴权密钥 : ${YELLOW}${PROXY_SECRET}${NC}"
        echo -e "  自定义主页   : $( [[ "${ENABLE_HOMEPAGE:-no}" == "yes" ]] && echo -e "${GREEN}已开启${NC}（${HTML_DIR}）" || echo -e "${DIM}未开启（静默 444）${NC}" )"
    else
        log_warn "尚未检测到配置文件（${STATE_FILE}）。"
    fi

    if systemctl is-active --quiet nginx; then
        echo -e "  Nginx 状态   : ${GREEN}运行中${NC}"
    else
        echo -e "  Nginx 状态   : ${RED}未运行${NC}"
    fi
    echo -e "  SSL 证书状态 : $(cert_remaining_summary)"

    if [[ -f "${SSL_DIR}/fullchain.pem" ]]; then
        echo -e "  证书详细信息 :"
        openssl x509 -in "${SSL_DIR}/fullchain.pem" -noout -dates -ext subjectAltName 2>/dev/null | sed 's/^/    /'
    fi

    if systemctl list-timers --all 2>/dev/null | grep -q "${APP_NAME}-renew"; then
        echo -e "  定时续签任务 :"
        systemctl list-timers --all "${APP_NAME}-renew.timer" --no-pager 2>/dev/null | sed 's/^/    /'
    elif [[ -f "$CRON_FILE" ]]; then
        echo -e "  定时续签任务 : ${GREEN}Cron 已配置（${CRON_FILE}）${NC}"
    fi
    echo ""
}

test_renew() {
    if [[ ! -x "$ACME_BIN" ]]; then
        log_err "未安装 acme.sh，请先执行安装。"
        return 1
    fi
    log_info "执行 acme.sh 续签检测..."
    "$ACME_BIN" --cron --home "$ACME_HOME"
    log_ok "续签检测完成。"
}

test_upstream() {
    if ! load_state; then
        log_err "请先完成安装配置。"
        return 1
    fi
    local clean_sub_path="${SUBSCRIBE_PATH#/}"
    clean_sub_path="${clean_sub_path%/}"
    local test_url="${UPSTREAM_SCHEME}://${UPSTREAM_HOST}/${clean_sub_path}/health-check-dummy"
    log_info "测试上游回源连通性：${test_url}"
    local code=""
    code=$(curl -sS -o /dev/null -w "%{http_code}" --max-time 10 \
        -H "Host: ${UPSTREAM_HOST}" \
        -H "X-Sub-Proxy-Secret: ${PROXY_SECRET}" \
        -H "X-Sub-Real-IP: ${PUBLIC_IPV4}" \
        -H "User-Agent: ClashMeta/1.0" \
        "$test_url" || echo "000")
    if [[ "$code" == "403" || "$code" == "200" || "$code" == "404" ]]; then
        log_ok "上游回源正常（HTTP ${code}；测试 Token 返回 403/404 属正常网关行为）。"
    else
        log_warn "上游返回 HTTP ${code}，请检查上游域名、SSL 证书或 CDN WAF 放行规则。"
    fi
}

uninstall_all() {
    read -r -p "确认卸载 ${APP_NAME} 并清理 Nginx 配置、证书、主页与续签任务？[y/N]: " ans
    if [[ ! "${ans,,}" =~ ^y(es)?$ ]]; then
        log_info "已取消卸载。"
        return 0
    fi

    systemctl disable --now "${APP_NAME}-renew.timer" >/dev/null 2>&1 || true
    rm -f "$SYSTEMD_SERVICE" "$SYSTEMD_TIMER" "$CRON_FILE"
    systemctl daemon-reload >/dev/null 2>&1 || true

    rm -f "$NGINX_SITE_ENABLED" "$NGINX_SITE_AVAIL"
    if [[ -f "$NGINX_DEFAULT_BACKUP" ]]; then
        cp "$NGINX_DEFAULT_BACKUP" "$NGINX_DEFAULT_ENABLED" 2>/dev/null || true
    fi
    rm -rf "$SSL_DIR" "$WEBROOT_DIR" "$HTML_DIR" "$CONF_DIR"
    nginx -t >/dev/null 2>&1 && systemctl reload nginx >/dev/null 2>&1 || true
    log_ok "卸载清理完成。"
}

prompt_install_inputs() {
    local prev_ipv4="" prev_ipv6="" prev_upstream="" prev_scheme="https" prev_sub_path="s" prev_port="443" prev_secret="" prev_hp="no"
    if load_state; then
        prev_ipv4="${PUBLIC_IPV4:-}"
        prev_ipv6="${PUBLIC_IPV6:-}"
        prev_upstream="${UPSTREAM_HOST:-}"
        prev_scheme="${UPSTREAM_SCHEME:-https}"
        prev_sub_path="${SUBSCRIBE_PATH:-s}"
        prev_port="${HTTPS_PORT:-443}"
        prev_secret="${PROXY_SECRET:-}"
        prev_hp="${ENABLE_HOMEPAGE:-no}"
    fi

    local detected_v4=""
    detected_v4=$(detect_public_ipv4 || true)
    local default_v4="${prev_ipv4:-$detected_v4}"

    echo ""
    echo -e "${CYAN}${BOLD}--- 部署参数配置引导 ---${NC}"
    read -r -p "  1. 本机公网 IPv4 [${default_v4}]: " input_v4
    PUBLIC_IPV4="${input_v4:-$default_v4}"
    if ! is_valid_public_ipv4 "$PUBLIC_IPV4"; then
        log_err "无效的公网 IPv4：${PUBLIC_IPV4}（Let's Encrypt 仅支持公网 IP）"
        exit 1
    fi

    local detected_v6=""
    detected_v6=$(detect_public_ipv6 || true)
    if [[ -n "$prev_ipv6" ]]; then
        read -r -p "  2. 公网 IPv6 证书（输入 none 清除，回车保持）[${prev_ipv6}]: " input_v6
        if [[ "${input_v6,,}" == "none" ]]; then
            PUBLIC_IPV6=""
        else
            PUBLIC_IPV6="${input_v6:-$prev_ipv6}"
        fi
    elif [[ -n "$detected_v6" ]]; then
        read -r -p "  2. 是否同时签发 IPv6 证书（默认跳过；输入 y 使用 ${detected_v6}，或填 IPv6）[跳过]: " input_v6
        if [[ "${input_v6,,}" == "y" || "${input_v6,,}" == "yes" ]]; then
            PUBLIC_IPV6="$detected_v6"
        elif [[ -n "$input_v6" && "${input_v6,,}" != "n" && "${input_v6,,}" != "no" && "${input_v6,,}" != "none" ]]; then
            PUBLIC_IPV6="$input_v6"
        else
            PUBLIC_IPV6=""
        fi
    else
        read -r -p "  2. 是否同时签发 IPv6 证书（留空跳过，或直接输入 IPv6）[跳过]: " input_v6
        if [[ -n "$input_v6" && "${input_v6,,}" != "n" && "${input_v6,,}" != "no" && "${input_v6,,}" != "none" ]]; then
            PUBLIC_IPV6="$input_v6"
        else
            PUBLIC_IPV6=""
        fi
    fi
    if [[ -n "$PUBLIC_IPV6" ]] && ! is_valid_public_ipv6 "$PUBLIC_IPV6"; then
        log_err "无效的公网 IPv6：${PUBLIC_IPV6}"
        exit 1
    fi

    read -r -p "  3. 上游订阅域名（不带 https://，可带端口如 sub.example.com:8443）[${prev_upstream}]: " input_upstream
    UPSTREAM_HOST="${input_upstream:-$prev_upstream}"
    UPSTREAM_HOST="${UPSTREAM_HOST#https://}"
    UPSTREAM_HOST="${UPSTREAM_HOST#http://}"
    UPSTREAM_HOST="${UPSTREAM_HOST%%/*}"
    if [[ -z "$UPSTREAM_HOST" ]]; then
        log_err "上游订阅域名不能为空。"
        exit 1
    fi

    read -r -p "  4. 上游回源协议（https / http）[${prev_scheme}]: " input_scheme
    UPSTREAM_SCHEME="${input_scheme:-$prev_scheme}"
    if [[ "$UPSTREAM_SCHEME" != "https" && "$UPSTREAM_SCHEME" != "http" ]]; then
        log_err "回源协议仅支持 https 或 http。"
        exit 1
    fi

    read -r -p "  5. 订阅路径前缀（Xboard 后台 subscribe_path，不含斜杠）[${prev_sub_path}]: " input_sub_path
    SUBSCRIBE_PATH="${input_sub_path:-$prev_sub_path}"
    SUBSCRIBE_PATH="${SUBSCRIBE_PATH#/}"
    SUBSCRIBE_PATH="${SUBSCRIBE_PATH%/}"
    [[ -n "$SUBSCRIBE_PATH" ]] || SUBSCRIBE_PATH="s"

    read -r -p "  6. 对外 HTTPS 端口（默认 443，可自定义如 8443；80 保留给证书续签）[${prev_port}]: " input_port
    HTTPS_PORT="${input_port:-$prev_port}"
    if [[ ! "$HTTPS_PORT" =~ ^[0-9]+$ ]] || (( HTTPS_PORT < 1 || HTTPS_PORT > 65535 )) || [[ "$HTTPS_PORT" == "80" ]]; then
        log_err "无效端口：${HTTPS_PORT}（范围 1-65535，且不能占用 80 端口）"
        exit 1
    fi

    local default_secret="${prev_secret:-$(generate_secret)}"
    read -r -p "  7. 反代鉴权密钥 X-Sub-Proxy-Secret（多机可共用）[${default_secret}]: " input_secret
    PROXY_SECRET="${input_secret:-$default_secret}"

    read -r -p "  8. 是否开启自定义 HTML 主页（否则非订阅路径静默 444）(yes/no) [${prev_hp}]: " input_hp
    ENABLE_HOMEPAGE="${input_hp:-$prev_hp}"
    [[ "${ENABLE_HOMEPAGE,,}" == "yes" || "${ENABLE_HOMEPAGE,,}" == "y" ]] && ENABLE_HOMEPAGE="yes" || ENABLE_HOMEPAGE="no"
}

change_https_port() {
    if ! load_state; then
        log_err "尚未安装，请先选择选项 1 进行完整部署。"
        return 1
    fi
    echo ""
    log_info "当前对外 HTTPS 端口：${HTTPS_PORT}（修改端口无需重签 IP 证书；80 端口自动保留用于续签）"
    read -r -p "  请输入新的 HTTPS 端口（如 443 / 8443 / 2096）[${HTTPS_PORT}]: " new_port
    new_port="${new_port:-$HTTPS_PORT}"
    if [[ ! "$new_port" =~ ^[0-9]+$ ]] || (( new_port < 1 || new_port > 65535 )) || [[ "$new_port" == "80" ]]; then
        log_err "无效端口：${new_port}（范围 1-65535，且不能占用 80 端口）"
        return 1
    fi
    check_port_conflicts "$new_port"
    HTTPS_PORT="$new_port"
    render_nginx_proxy_config
    save_state
    local origin_url="https://${PUBLIC_IPV4}"
    [[ "$HTTPS_PORT" != "443" ]] && origin_url="https://${PUBLIC_IPV4}:${HTTPS_PORT}"
    log_ok "对外 HTTPS 端口已切换为 ${HTTPS_PORT}，新入口地址：${origin_url}"
    log_warn "请确保安全组与系统防火墙已放行 ${HTTPS_PORT}/TCP。"
}

manage_homepage() {
    if ! load_state; then
        log_err "尚未安装，请先选择选项 1 进行完整部署。"
        return 1
    fi
    echo ""
    echo -e "${CYAN}╭──────────────────────────────────────────────────────────────╮${NC}"
    echo -e "${CYAN}│${NC}  ${BOLD}自定义 HTML 主页管理${NC}                                        ${CYAN}│${NC}"
    echo -e "${CYAN}╰──────────────────────────────────────────────────────────────╯${NC}"
    echo -e "  当前状态 : $( [[ "${ENABLE_HOMEPAGE:-no}" == "yes" ]] && echo -e "${GREEN}已开启${NC}" || echo -e "${YELLOW}已关闭（返回 444）${NC}" )"
    echo -e "  静态目录 : ${HTML_DIR}"
    echo -e "  ${DIM}注：80 端口 /.well-known/acme-challenge/ 永远优先匹配，不影响续签。${NC}"
    echo ""
    echo "    1. 开启自定义 HTML 主页（使用默认模板或保留现有文件）"
    echo "    2. 从本机路径导入自定义 index.html 并开启"
    echo "    3. 关闭自定义 HTML 主页（恢复非订阅路径静默 444）"
    echo "    0. 返回主菜单"
    echo ""
    read -r -p "  请选择操作 [0-3]: " hp_choice
    case "$hp_choice" in
        1)
            ENABLE_HOMEPAGE="yes"
            ensure_default_homepage
            render_nginx_proxy_config
            save_state
            log_ok "已开启自定义 HTML 主页，可随时替换 ${HTML_DIR}/index.html。"
            ;;
        2)
            read -r -p "  请输入 HTML 文件绝对路径（例如 /root/index.html）: " src_html
            if [[ ! -f "$src_html" ]]; then
                log_err "文件不存在：${src_html}"
                return 1
            fi
            mkdir -p "$HTML_DIR"
            cp -f "$src_html" "${HTML_DIR}/index.html"
            chmod 644 "${HTML_DIR}/index.html"
            ENABLE_HOMEPAGE="yes"
            render_nginx_proxy_config
            save_state
            log_ok "已导入 ${src_html} 到 ${HTML_DIR}/index.html 并生效。"
            ;;
        3)
            ENABLE_HOMEPAGE="no"
            render_nginx_proxy_config
            save_state
            log_ok "已关闭自定义 HTML 主页，非订阅路径已恢复静默 444。"
            ;;
        0) return 0 ;;
        *) log_warn "无效选项。" ;;
    esac
}

run_full_install() {
    check_port_conflicts "$HTTPS_PORT"
    install_dependencies
    install_acme_sh
    prepare_acme_http_nginx
    issue_ip_certificate
    render_nginx_proxy_config
    setup_auto_renew
    save_state
    print_summary
}

update_proxy_only() {
    if ! load_state; then
        log_err "尚未安装，请先选择选项 1 进行完整部署。"
        return 1
    fi
    prompt_install_inputs
    render_nginx_proxy_config
    save_state
    print_summary
}

parse_cli_args() {
    local mode="" html_import=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --install)    mode="install"; shift ;;
            --status)     mode="status"; shift ;;
            --renew)      mode="renew"; shift ;;
            --uninstall)  mode="uninstall"; shift ;;
            --ip)         PUBLIC_IPV4="$2"; shift 2 ;;
            --ipv6)       PUBLIC_IPV6="$2"; shift 2 ;;
            --upstream)   UPSTREAM_HOST="$2"; shift 2 ;;
            --scheme)     UPSTREAM_SCHEME="$2"; shift 2 ;;
            --sub-path)   SUBSCRIBE_PATH="$2"; shift 2 ;;
            --https-port) HTTPS_PORT="$2"; shift 2 ;;
            --secret)     PROXY_SECRET="$2"; shift 2 ;;
            --homepage)   ENABLE_HOMEPAGE="yes"; shift ;;
            --html-file)  ENABLE_HOMEPAGE="yes"; html_import="$2"; shift 2 ;;
            -h|--help)
                grep '^#' "$0" | sed 's/^# \{0,1\}//'
                exit 0
                ;;
            *)
                log_err "未知参数：$1"
                exit 1
                ;;
        esac
    done

    case "$mode" in
        install)
            if [[ -z "$PUBLIC_IPV4" ]]; then
                PUBLIC_IPV4=$(detect_public_ipv4 || true)
            fi
            is_valid_public_ipv4 "$PUBLIC_IPV4" || { log_err "请通过 --ip 提供有效的公网 IPv4"; exit 1; }
            if [[ -n "$PUBLIC_IPV6" ]] && ! is_valid_public_ipv6 "$PUBLIC_IPV6"; then
                log_err "无效的公网 IPv6：${PUBLIC_IPV6}"
                exit 1
            fi
            UPSTREAM_HOST="${UPSTREAM_HOST#https://}"
            UPSTREAM_HOST="${UPSTREAM_HOST#http://}"
            UPSTREAM_HOST="${UPSTREAM_HOST%%/*}"
            [[ -n "$UPSTREAM_HOST" ]] || { log_err "请通过 --upstream 指定上游订阅域名"; exit 1; }
            if [[ ! "$HTTPS_PORT" =~ ^[0-9]+$ ]] || (( HTTPS_PORT < 1 || HTTPS_PORT > 65535 )) || [[ "$HTTPS_PORT" == "80" ]]; then
                log_err "无效端口：${HTTPS_PORT}（范围 1-65535，且不能占用 80 端口）"
                exit 1
            fi
            [[ -n "$PROXY_SECRET" ]] || PROXY_SECRET=$(generate_secret)
            if [[ -n "$html_import" ]]; then
                [[ -f "$html_import" ]] || { log_err "指定的 HTML 文件不存在：${html_import}"; exit 1; }
                mkdir -p "$HTML_DIR"
                cp -f "$html_import" "${HTML_DIR}/index.html"
                chmod 644 "${HTML_DIR}/index.html"
            fi
            run_full_install
            exit 0
            ;;
        status)    show_status; exit 0 ;;
        renew)     test_renew; exit 0 ;;
        uninstall) uninstall_all; exit 0 ;;
    esac
}

render_menu_header() {
    local status_str="" endpoint_str="" cert_str="" hp_str=""
    if systemctl is-active --quiet nginx 2>/dev/null && [[ -f "$NGINX_SITE_ENABLED" ]]; then
        status_str="${GREEN}● 运行中${NC}"
    else
        status_str="${YELLOW}○ 未部署 / 未运行${NC}"
    fi

    if load_state; then
        endpoint_str="https://${PUBLIC_IPV4}"
        [[ "$HTTPS_PORT" != "443" ]] && endpoint_str="${endpoint_str}:${HTTPS_PORT}"
        cert_str=$(cert_remaining_summary)
        hp_str=$( [[ "${ENABLE_HOMEPAGE:-no}" == "yes" ]] && echo -e "${GREEN}已开启${NC}" || echo -e "${DIM}关闭(444)${NC}" )
    else
        endpoint_str="${DIM}尚未配置${NC}"
        cert_str="${DIM}未签发${NC}"
        hp_str="${DIM}未配置${NC}"
    fi

    echo ""
    echo -e "${CYAN}╭──────────────────────────────────────────────────────────────╮${NC}"
    echo -e "${CYAN}│${NC}  ${BOLD}FIREICE · 订阅反代管理脚本${NC}  ${DIM}v${SCRIPT_VERSION}  (Debian / Ubuntu)${NC}       ${CYAN}│${NC}"
    echo -e "${CYAN}├──────────────────────────────────────────────────────────────┤${NC}"
    echo -e "   服务状态 : ${status_str}"
    echo -e "   当前入口 : ${endpoint_str}"
    echo -e "   IP  证书 : ${cert_str}   |   HTML 主页 : ${hp_str}"
    echo -e "${CYAN}╰──────────────────────────────────────────────────────────────╯${NC}"
}

interactive_menu() {
    while true; do
        render_menu_header
        echo -e "  ${BOLD}${BLUE}【部署与配置】${NC}"
        echo -e "    ${GREEN}1.${NC} 安装 / 重签 IP 证书并部署反代"
        echo -e "    ${GREEN}2.${NC} 修改反代参数（上游域名 / 路径 / 密钥）"
        echo -e "    ${GREEN}3.${NC} 修改对外 HTTPS 端口（免重签证书）"
        echo -e "    ${GREEN}4.${NC} 管理自定义 HTML 主页"
        echo ""
        echo -e "  ${BOLD}${BLUE}【运维与诊断】${NC}"
        echo -e "    ${CYAN}5.${NC} 查看运行状态与证书详情"
        echo -e "    ${CYAN}6.${NC} 立即检测并测试证书续签"
        echo -e "    ${CYAN}7.${NC} 测试上游订阅域名回源连通性"
        echo ""
        echo -e "  ${BOLD}${BLUE}【系统管理】${NC}"
        echo -e "    ${RED}8.${NC} 卸载并清理全部配置"
        echo -e "    ${DIM}0.${NC} 退出脚本"
        echo ""
        read -r -p "  请输入选项编号 [0-8]: " choice
        case "$choice" in
            1) prompt_install_inputs; run_full_install ;;
            2) update_proxy_only ;;
            3) change_https_port ;;
            4) manage_homepage ;;
            5) show_status ;;
            6) test_renew ;;
            7) test_upstream ;;
            8) uninstall_all ;;
            0) exit 0 ;;
            *) log_warn "无效选项，请输入 0-8。" ;;
        esac
    done
}

main() {
    require_root
    check_os
    migrate_legacy_if_needed
    if [[ $# -gt 0 ]]; then
        parse_cli_args "$@"
    else
        interactive_menu
    fi
}

main "$@"
