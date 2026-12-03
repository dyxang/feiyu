# shellcheck shell=sh
# s6 服务脚本共用的身份/环境辅助，避免每个 run 重复同一段 PUID 判断。

# 统一 HOME：s6 降权不会改环境，$HOME 仍是 /root（700 root:root）。
prepare_home() {
    HOME="${DSH_HOME:-/data/dsh-home}"
    export HOME
    mkdir -p "${HOME}"
}

# 以 app 身份执行（不 exec，调用方还要继续）。
as_app() {
    if [ "${PUID:-1000}" = "0" ]; then
        "$@"
    else
        /command/s6-setuidgid app "$@"
    fi
}

# 以 app 身份替换当前进程（run 脚本最后一步）。
run_as_app() {
    if [ "${PUID:-1000}" = "0" ]; then
        exec "$@"
    fi
    exec /command/s6-setuidgid app "$@"
}
