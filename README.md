# feiyu

这是一个 Docker 镜像，内含 DeepSeek Harness（`dsh`）、Caddy（IP 白名单 + basic auth）、Node.js 24 和 Python 3.11（可用 uv 按项目安装任意版本）。
Tailscale 使用你自己的容器；本仓库只负责 dsh 这一个容器。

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

- `dsh web` 只监听容器内的 `127.0.0.1`，外部流量统一从 Caddy 进入。
- 白名单默认放行内网网段、Tailscale 网段（100.64.0.0/10）和回环地址，见下文「安全分层」。
- 容器内的服务由 s6-overlay 托管：Caddy 和 dsh 崩溃后自动拉起，也可以单独重启某个服务（`docker exec dsh s6-svc -r /run/service/dsh`）。

## 使用

### 快速开始（只改一处）

1. **出镜像**：把本仓库 push 到你的 GitHub，在 Actions → build-image 里手动触发一次（`workflow_dispatch`），等 check / smoke / publish 全部通过。当前 workflow 只保留手动触发，没有启用 push 和每周 schedule；要恢复自动重建，解开 `.github/workflows/docker-image.yml` 顶部的两段注释。Trivy 扫描采用「基线差分」：只有**基线外新出现**的 HIGH/CRITICAL 才会让运行标红，已知且上游暂时修不了的（`security/cve-baseline.txt`）不阻断，详见下文「漏洞扫描」。默认只构建 linux/amd64；NAS 是 ARM 时，把 workflow 里的 platforms 改成 `linux/amd64,linux/arm64`。
2. **部署**：NAS 上新建一个文件夹，把 `docker-compose.yml` 拷进去——文件顶部注释就是完整步骤。如果你 fork 了仓库，把 `image:` 行里的 `dyxang` 换成你的 GitHub 用户名（或同目录建 `.env` 设 `DSH_IMAGE`），然后：

   ```bash
   docker compose up -d
   ```

3. **进入**：浏览器打开 `http://<NAS局域网IP>:8443`（远程设备经 Tailscale 访问同一地址）。用户名 `dsh`，密码：

   ```bash
   cat data/dsh-home/INITIAL_PASSWORD.txt   # 或 docker logs dsh
   ```

   注意：`dsh web` 在 basic auth 之内还有一层自己的浏览器认证。首次进入（以及每次重启容器后），都要用启动日志里带 token 的地址换取会话 cookie，详见下文「DSH_TRUSTED_HOSTS」和排障第 3 条。

首次进入 Web UI 后，在 Settings → Models → Add a custom provider 接入你的本地 API 网关（Base URL 含 `/v1`，协议选 `openai-completions`，填入 key）。也可以使用文件方式，参考 `examples/settings.yaml`：复制到 `data/dsh-home/settings.yaml`，把 key 写入 `data/dsh-home/.credentials.yaml`（`chmod 600`）。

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
| 非 root 运行（默认启用） | dsh/Caddy 以 `PUID`/`PGID`（默认 1000）运行，不要用 compose 的 `user:` 改。NAS 上先用 `id <你的用户名>` 查 uid/gid，再写进 `.env`。`PUID=0` 会让整个服务栈以 root 启动，agent 的 bash 也跟着是 root；这是部署身份，不是装软件时切换的开关，详见「运行期安装软件」。首次启动会自动接管 `data/dsh-home` 所有权；`codespace/` 只接管顶层，子目录属主不对时请自行 chown。 |
| 缓存持久化 | uv 缓存落在 `data/dsh-home/.local/share/uv`，已随 `data/dsh-home` 卷持久化，无需额外挂载 |

### 运行期安装软件

镜像里的系统目录（`/usr`、`/usr/local`、PATH 默认的七个目录）全部 root 拥有，运行期默认按 `PUID` 降权，所以“能不能装”只取决于两件事：**落点是否可写**、**落点是否在 PATH**。

**默认：用户前缀（agent 和容器内终端都走这条）**

把软件装进 `$HOME/.local`：`./configure --prefix="$HOME/.local"`、`pip install --user`、把静态二进制放进 `~/.local/bin`、把语言包管理器的全局前缀设为 `~/.local`。这适用于绝大多数 CLI、开发工具、语言包和源码编译软件。`$HOME/.local/{bin,lib,include,share}` 会在首次启动时自动创建，`.local/bin` 已在 PATH 中（Docker ENV 和 `/etc/profile.d/dsh-path.sh`），`docker exec`、登录 shell、dsh 的 bash 子进程都能找到。装完直接执行命令即可，不用改镜像，也不用重启容器。

**要装 apt/系统包：在运行中的容器里显式以 root 执行，不重启任何东西**

```bash
docker exec -u 0 -it dsh bash        # 进去就是 root（镜像本来没有 USER）
apt-get update && apt-get install -y <包名>
# 或不进交互 shell：
docker exec -u 0 dsh apt-get install -y <包名>
```

装完立刻可用，容器不需要重启或重建，当前内容也不会丢。代价是：这些包装在容器可写层，`docker restart` 后还在，但容器重建（`docker compose down/up`、镜像更新）后会消失。这是 Docker 的正常语义：临时工具不必进镜像，要长期保留的软件写进 Dockerfile，由 CI 重建。

**关于 `PUID=0`**：它表示**部署身份**，让 dsh/Caddy 服务本身以 root 启动（agent 的 bash 工具也会是 root），**不是装软件时切换的开关**。改它必须重建容器，容器层里已经装好的东西会丢，所以不要为了装一个软件去改 PUID。默认保持 `PUID=1000`；只有确定“这个容器里的 agent 永远以 root 运行”时，才在首次部署时设 `PUID=0`。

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
| 服务内 | Caddy basic auth（bcrypt，用户名 `dsh`），通过一次后下发 30 天会话 cookie，之后免登录 | 否 |
| 容器内 | `dsh web` 只绑 127.0.0.1，不直接暴露 | 否 |
| tailnet | **推荐**：在 Tailscale 管理台配 ACL，限定只有你的设备能访问 NAS | 否（ACL 只管 tailnet 流量） |
| NAS 防火墙 | **不推荐**：全局规则容易影响 NAS 上其他服务的入站 | 可能误伤 |

关于 SNAT：Tailscale 容器做子网路由时默认开启 SNAT。这样远程访问 Caddy 时，来源 IP 会变成 tailscale 容器的桥接地址；该地址已包含在默认白名单 `172.16.0.0/12` 内。想在 Caddy 里看到设备真实的 tailnet IP（100.x），可以在子网路由上关闭 SNAT（`--snat-subnet-routes=false`）。

## 漏洞扫描

镜像出好之后，CI 会用 Trivy 扫 HIGH/CRITICAL。这里有个现实问题：**有些漏洞短期内就是修不了**——修复版在上游、而升级又是破坏性的。把这类条目一股脑塞进忽略文件，结果是清单越堆越长、再也没人回头看，等上游真修好了也不知道。

所以这里用的是**基线差分**，而不是「全部忽略」或「全部阻断」：

| 情况 | 流水线 | 说明 |
|---|---|---|
| 扫到，但基线里没有 | **失败** | 新出现的问题，需要人看 |
| 扫到，基线里也有 | 通过 | 已知风险，在 Job Summary 里列出 |
| 基线里有，但扫不到 | 通过 + warning | 上游已修，提示你删掉这行 |

关键在第 3 行：每次运行都会拿基线去比对实际结果，**修好了会主动提醒你删**，清单不会烂在仓库里。

基线文件是 `security/cve-baseline.txt`，判定逻辑是 `build/cve-gate.sh`，报告直接写进 Actions 的 Job Summary（不用翻日志）。收录新条目时必须在注释里写清「为什么现在修不了」和「什么条件下能删」——只写编号不写原因的条目等于把问题藏起来。

**镜像和扫描的关系**：扫描要按本次构建的 digest 精确进行，digest 只有推送完成后才有，所以 scan 排在 publish 之后。但这不影响出镜像——`publish` 阶段镜像就已经推上去了，scan 只决定这次运行的颜色。即便扫描失败，`docker compose pull` 照样能拉到最新镜像。

当前基线里有 23 条，全部卡在上游：

- **22 条 node-tar**（npm 自带 `tar@7.5.22`）：npm 12.2.3 仍声明 `tar ^7.5.22`；修复版 tar 8 是破坏性重写，硬换进去 `npm install` 解压阶段就失败。等 npm 把依赖升到 `>= 8.0.2`。
- **1 条 golang.org/x/net**（caddy:2 内置 `v0.60.0`）：静态链接进 caddy 二进制，本地换不了，等上游镜像重建。漏洞在 x/net/html，本项目的 Caddyfile 不解析不可信 HTML，实际不可达。

## 更新

镜像更新：在 Actions → build-image 手动触发一次（`workflow_dispatch`）；如果解开了 workflow 顶部的 schedule 注释，则会每周一自动重建（拉取最新底座补丁与 dsh 新版）。扫描结果按基线差分判定：基线外的新漏洞才标红；基线里已经修好的会被提示删除。注意镜像在扫描之前就已经推送完成，扫描失败不影响你 `docker compose pull`。NAS 上手动更新：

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

镜像内置 [chsrc](https://github.com/RubyMetric/chsrc)。它默认跟随 GitHub 最新正式版，每次重建自动升级；需要可复现时用 `--build-arg CHSRC_VERSION=v0.2.7` 固定版本。容器启动时，chsrc 会在后台按实际网络测速，把 apt / npm / pnpm / pip / uv 换到最快的国内镜像；它不写死任何源，换网络环境无需改配置，详情见容器内 `/var/log/chsrc.log`。chsrc 为 GPL-3.0 软件，随镜像分发需遵守其许可证。

## 排障

- **403 Forbidden**：来源 IP 不在白名单。远程访问时先确认 Caddy 看到的来源 IP（`docker exec dsh grep '"status":403' /var/log/caddy/access.log*`，访问日志写容器内文件，不再混进 `docker logs`），必要时加进 `ALLOWED_IPS`
- **401 进不去**：自动生成时密码在 `data/dsh-home/INITIAL_PASSWORD.txt`，或你 `.env` 里设置的密码；用户名固定为 `dsh`
- **还是天天要输密码**：正常情况下密码只需输一次——通过后 Caddy 会下发 30 天有效期的 `dsh_session` cookie，之后同一浏览器直接进（到期或换浏览器才需要再输）。仍然反复要密码时按顺序查：
  1. 浏览器是不是在用隐私/无痕模式，或设了「关闭时清除 cookie」——这两种情况每次都是新会话，cookie 存不住，属于浏览器行为
  2. `.env` 里是否设了 `CADDY_SESSION_ENABLED=0`（关掉即退回每次都要密码）
  3. 换过域名/端口：cookie 按主机名隔离，`192.168.1.23:8443` 和 `nas:8443` 互不共享，各需登录一次
  4. 想让**所有设备**的已登录状态一起失效（换密码、怀疑泄露）：删掉容器里的令牌文件再重启容器
     ```bash
     docker exec dsh rm -f /data/dsh-home/.caddy-session-token
     docker compose restart
     ```
- **主动退出登录**：浏览器访问 `http://<你的地址>:8443/__logout`，只清本浏览器的会话 cookie，不影响其他设备
- **"dsh web authentication required; reopen the URL printed by dsh web"**：这是 `dsh web` 自己的浏览器认证（在 Caddy basic auth 之内还有一层），不是密码错了。它有两道门：
  1. **Host 信任栅栏**：`dsh web` 只信任 loopback、绑定地址和 `--trusted-host` 点名的地址。你从浏览器经 Caddy 访问时 Host 是 NAS 地址，不在列表里——页面能开，但每个 API 调用都 403（如 `llm/listProviders failed: HTTP 403`）。解法：`.env` 设 `DSH_TRUSTED_HOSTS=192.168.1.23 100.101.102.103`（填你地址栏里实际用的主机名/IP，host 或 host:port，不带端口匹配任意端口，空格分隔多个），重建镜像并 `docker compose up -d`（容器内 dsh 服务脚本会自动探测 dsh 版本并透传）。
  2. **一次性启动 token**：`dsh web` 每次启动都生成新 token 并打印在日志里，浏览器首次访问带 token 的 URL 会换取会话 cookie，之后正常访问。解法：`docker logs dsh | grep "dsh web:"` 找到打印的地址，把其中 `?token=...` 手工拼到你自己的外部地址后面打开一次。设了 `DSH_PUBLIC_URL`（需 dsh ≥0.2.3-alpha.2，当前 latest 0.2.2-rc.5 不支持、会被自动忽略）时，日志打印的就是可直接点开的外部地址。
  每次重启容器 token 都会变，若又出现这个提示，重新取一次日志里的地址即可。
- **模型 401 / MISSING_CREDENTIAL**：Base URL 必须含 `/v1`；key 未被读到时检查 `.credentials.yaml` 权限与变量名是否和 `apiKeyEnv` 一致
