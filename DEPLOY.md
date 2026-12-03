# 自建部署（同机、加固）

给 geo-agent 用的画面素材检索服务。上游没有镜像发布，只能自己构建，所以把隔离做在这一层：
**容器非 root、只读根文件系统、丢掉全部 capability、只绑 docker0 网关**。

## 代码实际能碰到什么（2026-12-02 审计）

- 网络：只有 GET `www.pexels.com/api/v2|v3/...` 的 JSON；没有 POST，没有上传，不抓图片/视频文件本身。
- 磁盘：运行时不写文件（结果缓存只在内存）。唯一的写盘是 `scraper_utils/debug.py`，只在设置对应环境变量时才写，主流程没有调用点。
- 入参：`photo` / `video` / `user` / `collection` 接受 id 或链接，链接先过 host 白名单（`*.pexels.com`），只取其中的数字 id，不会把入参当请求地址，所以没有 SSRF。
- 没有 `subprocess` / `os.system` / `eval` / `pickle`。
- 依赖：`curl_cffi`（自带 TLS 指纹，走 wheel）、`bottle`、`cheroot`、`marshmallow`。
- 因此真实的暴露面是：**一个 HTTP 端口 + 一条出网通道 + 依赖供应链**，不是任意代码执行。

## 部署

代码来源固定为 `https://github.com/xiangming/pexels`（本仓库的 `fork` 远端），上游 `omkarcloud/pexels-scraper` 只作同步源。

```bash
git clone https://github.com/xiangming/pexels /opt/pexels-scraper/app
cd /opt/pexels-scraper/app && docker compose up -d --build
curl http://172.17.0.1:8000/health      # 宿主机自测
```

端口绑在 `172.17.0.1`（docker0 网关）：宿主机和同机容器可达，公网连不上。不要改成 `0.0.0.0`，也不要在 nginx 上给它开 location——这个服务没有鉴权，谁拿到地址谁就能用你的 IP 刷 Pexels，被封的是服务器的 IP。

### 出口（机房 IP 会被 Cloudflare 拦）

2026-12-03 实测：从阿里云深圳（bgeo，120.76.250.82）访问 `www.pexels.com`，首页与 JSON API 都是 **403 + "Just a moment..."** 挑战页；`api.pexels.com` 正常回 401（可达），`images`/`videos` CDN 可直连。腾讯云的 81.71.68.119、47.76.118.62 的 JSON API 都是 200。

所以这台机器上必须给 JSON 请求一个出口，视频下载不用管（CDN 直连）：

```bash
# bgeo 上，经腾讯云那台做 SSH 动态转发
cat > /etc/systemd/system/pexels-tunnel.service <<'EOF'
[Unit]
Description=Pexels SOCKS 出口
After=network-online.target
Wants=network-online.target
[Service]
ExecStart=/usr/bin/ssh -N -D 172.17.0.1:1080 -i /root/.ssh/pexels_tunnel -p 8119 \
  -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
  -o ExitOnForwardFailure=yes root@81.71.68.119
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
EOF
systemctl enable --now pexels-tunnel
```

容器带 `PEXELS_PROXY=socks5h://172.17.0.1:1080` 启动（compose 里已留出这一行）。出口被封时把 systemd 里的地址换成备用的 `47.76.118.62`（同样是腾讯云，实测 200），`systemctl restart pexels-tunnel` 即可，不用重建容器。

geo-agent 那边（`/opt/geo-agent/.env.prod`）：

```
PEXELS_SCRAPER_URL=http://host.docker.internal:8000
```


agent 容器已有 `extra_hosts: host.docker.internal:host-gateway`，不用改网络。改完 `docker compose up -d agent` 重启生效。

## 隔离项

| 项 | 值 | 作用 |
|---|---|---|
| `user` | 10001:10001 | 容器内非 root，无法改系统文件、无法装包 |
| `read_only` | true | 根文件系统只读，泄不出去也改不了镜像 |
| `cap_drop` | ALL | 丢弃全部 capability（不需要任何特权） |
| `no-new-privileges` | true | 进程无法提权（setuid 二进制失效） |
| `pids_limit` | 128 | 防 fork 炸弹 |
| `mem_limit` / `cpus` | 512m / 1 | 实测常驻 32 MB、18 个线程，够用 |
| `ports` | `172.17.0.1:8000` | 仅同机可达 |
| `logging` | 10m × 3 | 防止日志打满磁盘 |

## 供应链

- 镜像只装 `requirements.lock`（精确版本）。上游 `requirements.txt` 是范围（`curl_cffi>=0.16,<0.17`），不锁的话同一次构建在不同时间会装到不同代码。
- 升级流程：改 `requirements.lock` → `docker compose build` → `/health` 与 `/videos/search` 各打一次 → 再 `up -d`。
- 镜像标签跟着 `curl_cffi` 版本走（`pexels-scraper:0.16.3`），回滚就是改回上一个 tag。

## 还没解决的

- **出网没有白名单**：容器能连任意公网地址（它必须连 Pexels）。真要收紧就挂一个只放行 `*.pexels.com` 的代理，配 `PEXELS_PROXY`，上游代码本身支持。
- **没有鉴权**：目前靠「只有本机能访问」来保证，任何能上这台机器的容器都能调它。这在本机部署的威胁模型里可以接受；哪天要暴露到公网，必须先加 token。
- **Pexels 的公开 client id** 是写死在 `config.py` 里的，会轮换；全部 401 时用 `PEXELS_CLIENT_ID` 覆盖，不用改代码。
