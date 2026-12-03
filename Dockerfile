# DeepSeek Harness (dsh) + Caddy + Node.js + Python + uv
FROM caddy:2 AS caddy

FROM ghcr.io/astral-sh/uv:latest AS uv

FROM node:24-bookworm-slim

# 构建平台由 buildx 自动注入（CI 默认 linux/amd64；NAS 是 ARM 时在 workflow 改 platforms）
ARG TARGETARCH=amd64
# s6-overlay 版本（容器内 init/守护系统）：固定版本 + 官方 sha256 校验；升级只改这个数字
# renovate: datasource=github-releases depName=just-containers/s6-overlay versioning=loose
ARG S6_OVERLAY_VERSION=3.2.1.0

# 构建期 apt 走官方源（CI 在境外，走国内源反而慢）；运行时的换源交给内置的 chsrc。
# xz-utils 用于解压 s6-overlay。tini 已移除，1 号进程交给 s6 的 /init：
# 它负责信号转发、回收僵尸进程，并在各服务崩溃后自动拉起。
# 裸 Debian slim 缺少大量常规工具，脚本经常 command not found，这里补齐一批高频小工具。
# wget 由 curl 覆盖，不单独安装；编译器（build-essential，约 250–350MB）单独做成可选层，见下方。
RUN apt-get update && apt-get install -y --no-install-recommends \
      xz-utils \
      git \
      openssh-client \
      ca-certificates \
      curl \
      rsync \
      jq \
      unzip \
      zip \
      file \
      xxd \
      sqlite3 \
      procps \
      lsof \
      python3 \
      python3-venv \
      python3-pip \
      tzdata \
    && rm -rf /var/lib/apt/lists/*

# 安全：node:24-bookworm-slim 底座自带若干落后于 bookworm-security 的包，在此定向升级。
# 不写死目标版本号，升到构建时 security 源能拿到的最新版——修复版后来才发布也没关系，
# 下次重建自动跟进（Trivy 的 ignore-unfixed 会放过修复版尚未发布的 CVE）：
# - PAM 1.5.2-6+deb12u2：CVE-2025-6020（目录遍历，HIGH），需 1.5.2-6+deb12u3；
#   libpam-modules 依赖带入其余三个包，不影响底座其他包、层增量极小。
# - libzstd1 1.5.4+dfsg2-5：CVE-2026-124851（未初始化缓冲区信息泄露，HIGH），需 +deb12u1。
# - zlib1g 1:1.2.13.dfsg-1：CVE-2026-85091（gz_vacate() 堆溢出，HIGH），需 +deb12u1。
# apt-get update 后从 security 源取最新；残留索引同层清掉。
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends --only-upgrade \
      libpam0g libpam-modules libpam-modules-bin libpam-runtime \
      libzstd1 zlib1g; \
    rm -rf /var/lib/apt/lists/*

# 可选，默认关闭以控制体积：需要 C 编译栈时传 --build-arg INSTALL_BUILD_TOOLS=1。
# 日常的 node/python + pnpm 装插件不需要 gcc/make；apk-reverse、node-gyp 原生模块等场景再打开。
ARG INSTALL_BUILD_TOOLS=0
RUN set -eux; \
    if [ "${INSTALL_BUILD_TOOLS}" = "1" ]; then \
      apt-get update && apt-get install -y --no-install-recommends build-essential \
        && rm -rf /var/lib/apt/lists/*; \
    else \
      echo "build-essential 未安装（INSTALL_BUILD_TOOLS=${INSTALL_BUILD_TOOLS}）；需要编译请 --build-arg INSTALL_BUILD_TOOLS=1 重建"; \
    fi

# 统一时区与 locale，避免 UTC / POSIX 导致的日志时间和 UTF-8 排序/编码差异（可按组织习惯改 TZ）。
ENV TZ=Asia/Shanghai \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

# s6-overlay：caddy / dsh / chsrc-mirror 三个服务由它托管（服务定义在仓库 s6-overlay/ 目录）。
# 好处：崩溃自动拉起（带退避限速）、docker stop 按依赖优雅停机、软件级重启——
#   重启 dsh：       docker exec dsh s6-svc -r /run/service/dsh
#   停 / 启 dsh：    docker exec dsh s6-svc -d /run/service/dsh（-u 启动）
#   重载 Caddy 配置： docker exec dsh caddy reload --config /etc/caddy/Caddyfile
# 构建期架构映射：s6-overlay / chsrc 的二进制名只在这个脚本里维护。
# 放在下载层之前，避免改映射时连累上面的 apt 缓存。
COPY --chmod=0755 build/arch-map.sh /usr/local/bin/arch-map

RUN set -eux; \
    s6_arch="$(arch-map s6)"; \
    base="https://github.com/just-containers/s6-overlay/releases/download/v${S6_OVERLAY_VERSION}"; \
    curl -fsSL "${base}/s6-overlay-noarch.tar.xz" -o /tmp/s6-overlay-noarch.tar.xz; \
    curl -fsSL "${base}/s6-overlay-${s6_arch}.tar.xz" -o "/tmp/s6-overlay-${s6_arch}.tar.xz"; \
    curl -fsSL "${base}/s6-overlay-noarch.tar.xz.sha256" -o /tmp/s6-overlay-noarch.tar.xz.sha256; \
    curl -fsSL "${base}/s6-overlay-${s6_arch}.tar.xz.sha256" -o "/tmp/s6-overlay-${s6_arch}.tar.xz.sha256"; \
    ( cd /tmp && sha256sum -c "s6-overlay-noarch.tar.xz.sha256" "s6-overlay-${s6_arch}.tar.xz.sha256" ); \
    tar -C / -Jxpf /tmp/s6-overlay-noarch.tar.xz --no-same-owner; \
    tar -C / -Jxpf "/tmp/s6-overlay-${s6_arch}.tar.xz" --no-same-owner; \
    rm -rf /tmp/s6-overlay-*

COPY --from=caddy /usr/bin/caddy /usr/bin/caddy
COPY --from=uv /uv /uvx /usr/local/bin/

# 先升级 npm：node:24 自带的 npm 11 捆了 undici 6.28.0 / brace-expansion 5.0.9（HIGH CVE），npm 12 已修复。
# pnpm 预装进镜像，容器内开箱即用。三个 dsh 子包把 undici 精确锁死在 8.11.2（HIGH CVE 需 8.12.2），
# 精确版本无法用 overrides 修正，所以直接用 npm 官方 tarball 替换 dsh 下那份副本。
# 替换和安装放在同一层：跨层删除不会回收下层空间，旧副本会以死重形式留在镜像里。
# /root/.npm 是本轮所有下载（npm/pnpm/dsh/undici）的缓存，装完即死重，同层清掉。
RUN set -eux; \
    npm install -g npm@latest; \
    npm install -g pnpm; \
    npm install -g @deepseek-ai/dsh; \
    tmp="$(mktemp -d)"; \
    cd "$tmp"; \
    npm pack undici@8.12.2 >/dev/null; \
    tar xzf undici-8.12.2.tgz; \
    target="$(npm root -g)/@deepseek-ai/dsh/node_modules"; \
    rm -rf "$target/undici"; \
    mv package "$target/undici"; \
    cd /; rm -rf "$tmp" /root/.npm

# 内置 chsrc（换源工具）：默认跟随 GitHub 最新正式版，可用 CHSRC_VERSION 固定版本。
# 它放在 COPY 配置和服务脚本之前，配置或服务脚本改动不会触发重新下载。
# CI 每次重置 CHSRC_REFRESH，避免构建缓存复用旧包；拉取失败也只影响这一层。
ARG CHSRC_VERSION=latest
ARG CHSRC_REFRESH=0
RUN set -eux; \
    echo "chsrc: version=${CHSRC_VERSION} refresh=${CHSRC_REFRESH}"; \
    chsrc_arch="$(arch-map chsrc)"; \
    if [ "${CHSRC_VERSION}" = "latest" ]; then \
      want="https://github.com/RubyMetric/chsrc/releases/latest/download/chsrc-${chsrc_arch}-linux"; \
      spare="https://gitee.com/RubyMetric/chsrc/releases/download/pre/chsrc-${chsrc_arch}-linux"; \
    else \
      want="https://github.com/RubyMetric/chsrc/releases/download/${CHSRC_VERSION}/chsrc-${chsrc_arch}-linux"; \
      spare="https://gitee.com/RubyMetric/chsrc/releases/download/${CHSRC_VERSION}/chsrc-${chsrc_arch}-linux"; \
    fi; \
    if ! curl -fsSL "$want" -o /usr/local/bin/chsrc; then \
      curl -fsSL "$spare" -o /usr/local/bin/chsrc; \
    fi; \
    chmod +x /usr/local/bin/chsrc; \
    chsrc --version

# 运行期参数（PUID/PGID/DSH_HOME）与 WORKDIR 放在文件末尾：它们只在运行时生效，
# 调整默认值不会让前面的大层（apt/npm/chsrc）缓存失效。
# PUID/PGID 是容器内进程的运行身份（非 root，默认 1000）；NAS 上用 id <用户名> 查询。
# 设 PUID=0 会保持 root，兼容旧行为。user-setup 服务启动时会按这两个值准备用户和目录所有权。
ENV PUID=1000 \
    PGID=1000 \
    DSH_HOME=/data/dsh-home

# 运行期软件安装前缀：把 /data/dsh-home/.local/bin 追加到 PATH。
# 不管装什么软件、用什么包管理器，安装的最后一步都是往某个前缀目录写可执行文件；
# 只要这个前缀可写、又在 PATH 上，就能装，也能调用。
# 镜像里 PATH 的七个目录都是 root:root 755，运行期按 PUID 降权后一个也写不进去，安装必然 EACCES。
# 容器里可写的只有 /data/dsh-home 和 /data/workspace 两个卷，它们与 PATH 本来没有交集。
# 镜像默认把“装软件”限定在构建期，所以运行期无论装什么都会撞墙。
# $HOME/.local 是 Unix 标准的用户前缀（bin/lib/include/share），也是 uv、pip --user
# 的默认落点，本来就在持久卷上。
# 之所以追加在末尾：这个目录普通用户可写，如果排在前头，就能用同名文件劫持 root 阶段
# s6 脚本（user-setup / chsrc-mirror）对 find、chown、chsrc 的解析，等于多开一条提权路径。
# 放在末尾让系统目录优先，只有系统里没有的名字才落到这里——正好是“新装了一个软件”的场景。
ENV PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/data/dsh-home/.local/bin"

WORKDIR /data/workspace

COPY Caddyfile /etc/caddy/Caddyfile
COPY --chmod=0755 s6-overlay/ /etc/s6-overlay/
# 登录 shell 会重置 PATH（Debian /etc/profile），把用户安装前缀补回；与 ENV PATH 同策略。
COPY --chmod=0644 s6-overlay/scripts/profile-path.sh /etc/profile.d/dsh-path.sh
# 镜像没有 USER，docker exec 默认 root；把 dsh 入口换成降权 shim，避免
# `docker exec dsh dsh plugin add ...` 把 $DSH_HOME 写成 root:root。
# 真实入口仍是 /usr/local/lib/node_modules/@deepseek-ai/dsh/lib/bin.js。
RUN rm -f /usr/local/bin/dsh \
    && cp /etc/s6-overlay/scripts/dsh-exec-shim.sh /usr/local/bin/dsh \
    && chmod 0755 /usr/local/bin/dsh

# 仅 Caddy 对外；dsh 只绑容器内 127.0.0.1
EXPOSE 8443

# 存活 = 拿到非 502/503 的 HTTP 响应：dsh 崩溃时 Caddy 会回 502，不能再算"健康"；
# Caddy 自身挂掉时 curl 直接失败（非零退出）→ 立即判不健康
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
  CMD code=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8443/) || exit 1; [ "$code" != "502" ] && [ "$code" != "503" ]

# s6-overlay 的 /init 作为 1 号进程：启动时编译服务库、按依赖顺序启停、
# 把 docker stop 的 SIGTERM 转发给每个服务并回收僵尸进程
ENTRYPOINT ["/init"]
