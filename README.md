# feiyu

DeepSeek Harness（`dsh`）+ Caddy（IP 白名单 + basic auth）+ Node.js 24 + Python 3.11（uv 可按项目装任意新版）的 Docker 镜像。
Tailscale 用你自己已有的容器，本仓库只管 dsh 这一个容器。

## 架构

```
你的设备（远程走 Tailscale，到达 NAS 后等同局域网访问）
   │
   ▼
┌─ NAS ─────────────────────────────────────────────────┐
│  [你自己的 tailscale 容器]                              │
│                                                        │
│  [dsh 容器]  Caddy :8443 ──► dsh web 127.0.0.1:3080   │
│              │                                         │
│              ├─ 第1层：来源 IP 白名单（remote_ip）       │
│              └─ 第2层：basic auth（bcrypt）             │
│  Node 24 · Python 3.11 + uv · Git                       │
└───────────────────────────────────────────────────────┘
   公网：无端口映射，不可达
```

- `dsh web` 只绑容器内 `127.0.0.1`，Caddy 是唯一入口
- 白名单默认放行内网网段 + Tailscale 网段（100.64.0.0/10）+ 回环，见下文「安全分层」
- 容器内进程由 s6-overlay 托管：Caddy / dsh 崩溃自动拉起，支持软件级重启（`docker exec dsh s6-svc -r /run/service/dsh`）

## 使用

### 快速开始（只改一处）

1. **出镜像**：把本仓库 push 到你的 GitHub，到 Actions → build-image 手动触发一次（`workflow_dispatch`），等 check / smoke / publish 全绿。当前 workflow 只保留手动触发，没有启用 push / 每周 schedule；要恢复自动重建，解开 `.github/workflows/docker-image.yml` 顶部两段注释。Trivy 漏洞扫描发现 HIGH/CRITICAL 时该次运行标红；默认仅 linux/amd64，NAS 是 ARM 时在 workflow 里把 platforms 改成 `linux/amd64,linux/arm64`。
2. **部署**：NAS 上新建一个文件夹，把 `docker-compose.yml` 拷进去——文件顶部注释就是完整步骤。如果你 fork 了仓库，把 `image:` 行里的 `dyxang` 换成你的 GitHub 用户名（或同目录建 `.env` 设 `DSH_IMAGE`），然后：

   ```bash
   docker compose up -d
   ```

3. **进入**：浏览器打开 `http://<NAS局域网IP>:8443`（远程设备经 Tailscale 访问同一地址）。用户名 `dsh`，密码：

   ```bash
   cat data/dsh-home/INITIAL_PASSWORD.txt   # 或 docker logs dsh
   ```

   注意：`dsh web` 在 basic auth 之内还有自己的一层浏览器认证，首次进入（及每次重启容器后）需要用启动日志里带 token 的地址换取会话 cookie，见下文「DSH_TRUSTED_HOSTS」与排障第 3 条。

首次进入 Web UI：Settings → Models → Add a custom provider 接入你的本地 API 网关（Base URL 含 `/v1`、协议选 `openai-completions`、填 key）。文件方式参考 `examples/settings.yaml`：复制到 `data/dsh-home/settings.yaml`，key 写入 `data/dsh-home/.credentials.yaml`（`chmod 600`）。

### 可选配置（不改也能用，compose 里有对应注释）

| 想做的事 | 怎么做 |
|---|---|
| 自己定入口密码 | 三选一（按安全排序）：文件 secret（见 compose 注释，inspect 不可见）＞ `.env` 设 `BASIC_AUTH_PASSWORD` ＞ `.env` 设 `CADDY_HASH`（bcrypt）；都不设 = 自动生成，写入 `data/dsh-home/INITIAL_PASSWORD.txt` |
| 主动换密码（如怀疑泄露） | 删除 `data/dsh-home/INITIAL_PASSWORD.txt` 后 `docker compose up -d`，自动生成新密码 |
| 收紧 IP 白名单 | `.env` 里设 `ALLOWED_IPS`，例如 `ALLOWED_IPS=192.168.1.23 100.64.0.0/10` |
| 过 dsh 自己那层认证 | `.env` 里设 `DSH_TRUSTED_HOSTS`（浏览器地址栏里的主机名/IP，空格分隔），并设 `DSH_PUBLIC_URL=http://<NAS局域网IP>:8443` 让启动日志直接打印可点开的带 token 地址 |
| 只绑指定网卡 | compose 里 ports 改成 `"<NAS局域网IP>:8443:8443"` |
| 换镜像源/回官方源 | 镜像内置 [chsrc](https://github.com/RubyMetric/chsrc)：容器启动时后台按实际网络测速，自动为 apt / npm / pnpm / pip / uv 选最快国内镜像；手动重测 `docker exec -u app -e HOME=/data/dsh-home -it dsh chsrc set <dish>`，回官方源把 `set` 换成 `reset`，日志 `/var/log/chsrc.log` |
| 只重启 dsh / 重载 Caddy（容器不动） | `docker exec dsh s6-svc -r /run/service/dsh`（token 会换新，重新从日志取）；改了 Caddyfile 后 `docker exec dsh caddy reload --config /etc/caddy/Caddyfile` |
| 非 root 运行（默认启用） | dsh/Caddy 以 `PUID`/`PGID`（默认 1000）运行，不要用 compose 的 `user:` 改；NAS 上 `id <你的用户名>` 查 uid/gid 后在 `.env` 设置，`PUID=0` 回退 root（整个服务栈以 root 启动，agent 的 bash 也跟着是 root；这是部署身份，不是装软件时切换的开关，见下文「运行期安装软件」）。首次启动自动接管 `data/dsh-home` 所有权，`codespace/` 只接管顶层（大目录不递归，属主不对时请自行 chown） |
| 缓存持久化 | uv 缓存落在 `data/dsh-home/.local/share/uv`，已随 `data/dsh-home` 卷持久化，无需额外挂载 |

### 运行期安装软件

镜像里的系统目录（`/usr`、`/usr/local`、PATH 默认的七个目录）全部 root 拥有，运行期默认按 `PUID` 降权，所以“能不能装”只取决于两件事：**落点是否可写**、**落点是否在 PATH**。

**默认：用户前缀（agent 和容器内终端都走这条）**

装进 `$HOME/.local`：`./configure --prefix="$HOME/.local"`、`pip install --user`、静态二进制放进 `~/.local/bin`、语言包管理器把全局前缀设为 `~/.local`。适合绝大多数 CLI、开发工具、语言包、源码编译软件。`$HOME/.local/{bin,lib,include,share}` 首次启动自动创建，`.local/bin` 已在 PATH（Docker ENV + `/etc/profile.d/dsh-path.sh`），`docker exec`、登录 shell、dsh 的 bash 子进程都覆盖。装完直接敲命令，不用改镜像、不用重启容器。

**要装 apt/系统包：在运行中的容器里显式以 root 执行，不重启任何东西**

```bash
docker exec -u 0 -it dsh bash        # 进去就是 root（镜像本来没有 USER）
apt-get update && apt-get install -y <包名>
# 或不进交互 shell：
docker exec -u 0 dsh apt-get install -y <包名>
```

装完立刻可用，容器不重启、不重建、当前内容不丢。代价只有一个：这些包在容器可写层，`docker restart` 还在，但容器重建（`docker compose down/up`、镜像更新）后消失——这是 Docker 的正常语义，临时工具不必进镜像；要长期保留的软件写进 Dockerfile，由 CI 重建。

**关于 `PUID=0`**：它是**部署身份**——让 dsh/Caddy 服务本身以 root 启动（agent 的 bash 工具也跟着是 root），**不是“装软件时切换的开关”**。改它必须重建容器，容器层里装着的东西会没，所以不要为了装一个软件去改 PUID。默认保持 `PUID=1000`；只有你确定“这个容器里的 agent 永远以 root 跑”时才在首次部署时设 `PUID=0`。

NAS 上的目录结构（挂载均为 compose 相对路径，相对 docker-compose.yml 所在目录）：

```
feiyu/                    # 你新建的部署文件夹（名字随意）
├── docker-compose.yml   # 从本仓库拷入的部署文件
├── .env                 # 可选，不建也行
├── codespace/           # 代码持久化：dsh 工作区根目录（项目放这里）
└── data/
    └── dsh-home/        # 数据持久化：settings.yaml / .credentials.yaml / INITIAL_PASSWORD.txt
```

## 安全分层（按单人使用设计）

| 层 | 措施 | 是否影响 NAS 其他应用 |
|---|---|---|
| 服务内 | Caddy `remote_ip` 白名单，默认内网+tailnet+回环，`.env` 可收紧 | 否（只作用于 8443 这一个端口） |
| 服务内 | Caddy basic auth（bcrypt，用户名 `dsh`） | 否 |
| 容器内 | `dsh web` 只绑 127.0.0.1，不直接暴露 | 否 |
| tailnet | **推荐**：在 Tailscale 管理台配 ACL，限定只有你的设备能访问 NAS | 否（ACL 只管 tailnet 流量） |
| NAS 防火墙 | **不推荐**：全局规则容易影响 NAS 上其他服务的入站 | 可能误伤 |

关于 SNAT：如果你的 Tailscale 容器做子网路由（默认开 SNAT），远程访问到 Caddy 时来源 IP 会变成 tailscale 容器的桥接地址，已包含在默认白名单 `172.16.0.0/12` 内；想要在 Caddy 里看到设备真实 tailnet IP（100.x），可在子网路由上关 SNAT（`--snat-subnet-routes=false`）。

## 更新

镜像更新：在 Actions → build-image 手动触发一次（`workflow_dispatch`）；若解开了 workflow 顶部的 schedule 注释，则会每周一自动重建（拉最新底座补丁与 dsh 新版）。Trivy 扫描发现 HIGH/CRITICAL 漏洞时该次运行标红，看到后 `docker compose pull` 前先确认下个版本是否已修；NAS 上手动更新：

```bash
docker compose pull && docker compose up -d
```

组件版本与官方支持窗口（升级 = 改 Dockerfile 里对应 tag）：

| 组件 | 版本 | 官方支持到 |
|---|---|---|
| Node.js | 24 LTS | 2028-04 |
| Python | 3.11（Debian 维护，补丁回移植） | 2028-06（更新版用 uv 按项目装） |
| Debian 底座 | 12 bookworm | 2028 |
| dsh / uv / Caddy / pnpm | 跟随上游 | 重建镜像时跟进 |

镜像内置 [chsrc](https://github.com/RubyMetric/chsrc)（默认跟随 GitHub 最新正式版，每次重建自动升级；需要可复现时用 `--build-arg CHSRC_VERSION=v0.2.7` 固定）：容器启动时在后台按实际网络测速，自动把 apt / npm / pnpm / pip / uv 换到最快的国内镜像，不写死任何源，换网络环境无需改配置，详情见容器内 `/var/log/chsrc.log`。chsrc 为 GPL-3.0 软件，随镜像分发需遵守其许可证。

## 排障

- **403 Forbidden**：来源 IP 不在白名单。远程访问时先确认 Caddy 看到的来源 IP（`docker exec dsh grep '"status":403' /var/log/caddy/access.log*`，访问日志写容器内文件，不再混进 `docker logs`），必要时加进 `ALLOWED_IPS`
- **401 进不去**：自动生成时密码在 `data/dsh-home/INITIAL_PASSWORD.txt`，或你 `.env` 里设置的密码；用户名固定为 `dsh`
- **"dsh web authentication required; reopen the URL printed by dsh web"**：这是 `dsh web` 自己的浏览器认证（在 Caddy basic auth 之内还有一层），不是密码错了。它有两道门：
  1. **Host 信任栅栏**：`dsh web` 只信任 loopback、绑定地址和 `--trusted-host` 点名的地址。你从浏览器经 Caddy 访问时 Host 是 NAS 地址，不在列表里——页面能开，但每个 API 调用都 403（如 `llm/listProviders failed: HTTP 403`）。解法：`.env` 设 `DSH_TRUSTED_HOSTS=192.168.1.23 100.101.102.103`（填你地址栏里实际用的主机名/IP，host 或 host:port，不带端口匹配任意端口，空格分隔多个），重建镜像并 `docker compose up -d`（容器内 dsh 服务脚本会自动探测 dsh 版本并透传）。
  2. **一次性启动 token**：`dsh web` 每次启动都生成新 token 并打印在日志里，浏览器首次访问带 token 的 URL 会换取会话 cookie，之后正常访问。解法：`docker logs dsh | grep "dsh web:"` 找到打印的地址，把其中 `?token=...` 手工拼到你自己的外部地址后面打开一次。设了 `DSH_PUBLIC_URL`（需 dsh ≥0.2.3-alpha.2，当前 latest 0.2.2-rc.5 不支持、会被自动忽略）时，日志打印的就是可直接点开的外部地址。
  每次重启容器 token 都会变，若又出现这个提示，重新取一次日志里的地址即可。
- **模型 401 / MISSING_CREDENTIAL**：Base URL 必须含 `/v1`；key 未被读到时检查 `.credentials.yaml` 权限与变量名是否和 `apiKeyEnv` 一致
