# FIREICE · 订阅反代管理脚本 (`FIREICE-Sub-Proxy`)

面向 **Xboard** 的 Debian / Ubuntu 备用 IP 订阅反代一键部署脚本。

无需绑定域名，直接基于公网 IP 自动签发并续签 **Let's Encrypt 短周期（Short-Lived）IP SSL 证书**，解决中国大陆部分白名单域名地区无法访问订阅域名的问题，同时与原有主订阅域名**双轨共存、零冲突**。

---

## 核心特性

- **免域名 IP SSL 证书**：自动调用 `acme.sh` 签发 Let's Encrypt `shortlived` Profile（EC-256，支持公网 IPv4 及可选 IPv6），无需购买或解析域名。
- **高频全自动续签**：针对约 6 天有效期的短周期 IP 证书，自动配置 `systemd timer`（无 systemd 自动回退 `cron`）**每 12 小时**检测续签并热重载 Nginx。
- **解决裸 IP 握手失败**：Nginx 默认配置 `default_server` 与完整证书链（`fullchain.pem`），兼容无 SNI 的裸 IP TLS 握手，适配 Clash / Mihomo / Sing-box / Shadowrocket / Surge / Loon / Quantumult X / v2rayN 等主流客户端。
- **真实 IP 透传与防伪造**：
  - 强制覆写 `X-Sub-Proxy-Secret`、`X-Sub-Real-IP`、`X-Sub-Origin-Host`、`X-Forwarded-For`、`X-Real-IP`，杜绝客户端伪造真实 IP；
  - 配合 **FIREICE 订阅网关 ≥ 5.2.8** 可穿透多层 CDN / Docker 内网精准识别真实用户 IP，且不影响原有主订阅域名；普通 Xboard 源站亦可直接使用。
- **灵活定制与安全隔离**：
  - 支持自定义对外 HTTPS 端口（如 `443`、`8443`、`2096`，修改端口免重签证书）；
  - 仅放行订阅路径（`/<subscribe_path>/` 与 `/api/v1/client/subscribe`），其余路径默认静默断连（`444`），或一键开启**自定义 HTML 静态主页**（与 80 端口自动续签完全隔离）。

---

## 工作原理

```mermaid
flowchart LR
    C["用户客户端"] -->|"主订阅域名"| D["主入口 / CDN"]
    C -->|"备用 IP 入口<br/>https://IP[:端口]"| P["FIREICE-Sub-Proxy<br/>IP 证书 (12h 自动续签)<br/>透传 Secret + 真实 IP"]
    D -->|"原有 trusted_proxy_ips"| S["Xboard 源站 / 订阅网关"]
    P -->|"校验 X-Sub-Proxy-Secret<br/>采信 X-Sub-Real-IP"| S
```

---

## 前置要求

1. **系统**：Debian 11+ / Ubuntu 20.04+（具备 `root` 权限）。
2. **网络**：独立公网 IPv4（Let's Encrypt 不支持内网 IP 或 NAT 共享端口）。
3. **端口放行**：
   - `80/TCP`：**必须开放**（仅用于 Let's Encrypt `http-01` 签发与自动续签，其余请求自动拒绝）；
   - `443/TCP`（或你自定义的对外 HTTPS 端口）：用于客户端 HTTPS 拉取订阅。
4. **源站配合（可选）**：如源站启用了 FIREICE 订阅网关，建议升级至 `>= 5.2.8` 以启用密钥鉴权与真实 IP 穿透。

---

## 快速开始

### 1. 一键快捷安装（推荐）

```bash
curl -sS -O https://raw.githubusercontent.com/VFLX/FIREICE-Sub-Proxy/main/install.sh && chmod +x install.sh && sudo ./install.sh
```

或免落地单行运行：

```bash
sudo bash <(curl -fsSL https://raw.githubusercontent.com/VFLX/FIREICE-Sub-Proxy/main/install.sh)
```

运行后进入交互菜单，顶部实时展示服务状态、当前入口、证书剩余有效期与主页状态：

```text
FIREICE · 订阅反代管理脚本  v1.1.0  (Debian / Ubuntu)
------------------------------------------------------
  服务状态 : ● 运行中
  当前入口 : https://203.0.113.10:8443
  IP  证书 : 有效（剩余 5 天 18 小时） | HTML 主页 : 已开启
------------------------------------------------------

  【部署与配置】
    1. 安装 / 重签 IP 证书并部署反代
    2. 修改反代参数（上游域名 / 路径 / 密钥）
    3. 修改对外 HTTPS 端口（免重签证书）
    4. 管理自定义 HTML 主页

  【运维与诊断】
    5. 查看运行状态与证书详情
    6. 立即检测并测试证书续签
    7. 测试上游订阅域名回源连通性

  【系统管理】
    8. 卸载并清理全部配置
    0. 退出脚本
```

### 2. 命令行静默部署（适合多机批量部署）

```bash
sudo bash install.sh --install \
  --upstream sub.example.com \
  --sub-path s \
  --https-port 443 \
  --secret "你的32位以上共享密钥" \
  --homepage
```

#### 命令行参数说明

| 参数 | 说明 |
| :--- | :--- |
| `--install` | 执行静默安装并签发 IP 证书 |
| `--upstream <host[:port]>` | 上游订阅域名（必填，不带 `https://`，支持附带端口） |
| `--scheme <https\|http>` | 上游回源协议，默认 `https` |
| `--sub-path <path>` | Xboard 后台 `subscribe_path`，默认 `s` |
| `--ip <ipv4>` | 指定公网 IPv4（留空自动探测） |
| `--ipv6 <ipv6>` | 可选，同时为公网 IPv6 签发证书 |
| `--https-port <port>` | 对外 HTTPS 监听端口，默认 `443`（不可为 `80`） |
| `--secret <key>` | 反代鉴权密钥 `X-Sub-Proxy-Secret`（留空自动随机生成） |
| `--homepage` | 开启默认自定义 HTML 主页 |
| `--html-file <path>` | 导入指定 HTML 文件作为主页并开启 |
| `--status` | 查看当前服务状态与证书有效期 |
| `--renew` | 立即执行一次证书续签检测 |
| `--uninstall` | 卸载并清理全部配置与证书 |

---

## 源站对接指南

### 1. FIREICE 订阅网关配置（可选，推荐）

打开后台「订阅网关 → 插件配置 → 地域与来源 → 备用 IP 反代鉴权」：

- **反代鉴权密钥**：填入脚本生成的 `X-Sub-Proxy-Secret`（多台备用反代机可共用同一密钥）；
- **反代真实 IP 请求头**：保持默认 `X-Sub-Real-IP`；
- **仅允许密钥反代访问**：**保持关闭**，确保主订阅域名与备用 IP 反代双轨共存。

### 2. Cloudflare 配置（仅上游订阅域名套了 Cloudflare 时需要）

- 在 **Security → WAF → Custom rules** 中添加规则：当请求头 `X-Sub-Proxy-Secret` 等于你的密钥时，执行 **Skip**（跳过质询与速率限制）；
- 确保订阅路径（如 `/s/*`）为 **Bypass Cache**。

---

## 常见问题

**Q：开启自动续签后，还能放自己的 HTML 主页吗？**  
可以。80 端口仅匹配 `/.well-known/acme-challenge/` 用于续签，HTTPS 端口的根路径 `/` 完全独立。通过菜单 `4. 管理自定义 HTML 主页` 即可开启或导入自己的 `index.html`（静态目录位于 `/var/www/fireice-sub-proxy-html/`）。

**Q：修改对外 HTTPS 端口需要重新签发 IP 证书吗？**  
不需要。SSL 证书绑定的是公网 IP 本身，与端口号无关。通过菜单 `3` 切换端口后会自动重载 Nginx 并同步更新回源 `X-Sub-Origin-Host`。

**Q：日常如何排查反代或续签问题？**

```bash
# 查看反代错误日志
tail -n 50 /var/log/nginx/fireice-sub-proxy.error.log

# 查看实时访问日志
tail -f /var/log/nginx/fireice-sub-proxy.access.log

# 查看证书每 12 小时自动续签记录
journalctl -u fireice-sub-proxy-renew.service -n 50 --no-pager
```

---

## 目录说明

| 路径 | 用途 |
| :--- | :--- |
| `/etc/fireice-sub-proxy/config.env` | 脚本持久化配置（权限 `600`） |
| `/etc/nginx/sites-available/fireice-sub-proxy.conf` | Nginx 反代与 80 续签配置 |
| `/etc/nginx/ssl/fireice-sub-proxy/` | IP SSL 完整证书链与私钥 |
| `/var/www/fireice-sub-proxy-acme/` | Let's Encrypt `http-01` 验证目录 |
| `/var/www/fireice-sub-proxy-html/` | 自定义 HTML 主页静态目录 |
| `/etc/systemd/system/fireice-sub-proxy-renew.timer` | 每 12 小时自动续签定时器 |

---

## License

MIT
