#!/command/with-contenv sh
# shellcheck shell=sh
# /usr/local/bin/dsh —— docker exec 降权 shim（做法对齐 Hermes 的 hermes-exec-shim.sh）。
#
# 背景：镜像没有 USER，docker exec 默认以 root 运行。此时直接 `dsh plugin add ...`
# 会把 $DSH_HOME 下的 profile / pnpm store 写成 root:root，正在运行的 dsh（app
# 用户）随后读不了，表现为插件装完不生效或直接 Permission denied。
# 这里在入口处把 root 降回 app；PUID=0 的显式整容器 root 模式不降。
set -e
# shellcheck source=lib.sh
. /etc/s6-overlay/scripts/lib.sh

REAL=/usr/local/lib/node_modules/@deepseek-ai/dsh/lib/bin.js
if [ ! -x "$REAL" ]; then
    echo "dsh-shim: $REAL 不存在或不可执行" >&2
    exit 127
fi

# HOME 统一指到持久卷（docker exec --user 1000 时 $HOME 可能仍是 /root）。
export HOME="${DSH_HOME:-/data/dsh-home}"

# 非 root（s6 服务、docker exec --user、agent 自己的 shell）：直接执行。
if [ "$(id -u)" != 0 ]; then
    exec "$REAL" "$@"
fi

# PUID=0：显式整容器 root 模式，保持 root。
if [ "${PUID:-1000}" = "0" ]; then
    exec "$REAL" "$@"
fi

if [ ! -x /command/s6-setuidgid ]; then
    echo "dsh-shim: 找不到 /command/s6-setuidgid；拒绝以 root 静默运行。" >&2
    echo "dsh-shim: 用 docker exec --user 1000，或在 .env 设 PUID=0 显式使用 root 模式。" >&2
    exit 126
fi

prepare_home
run_as_app "$REAL" "$@"
