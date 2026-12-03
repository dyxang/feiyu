# shellcheck shell=sh
# /etc/profile.d/dsh-path.sh —— 登录 shell 的 PATH 修补（由 Dockerfile COPY 安装）。
#
# Debian 的 /etc/profile 会给每个 login shell 重设 PATH（bash -l、
# docker exec <c> bash -l、ssh 等），把镜像 ENV PATH 里的
# /data/dsh-home/.local/bin 丢掉，于是运行期装进用户前缀的命令在登录 shell 里
# command not found。这里按 Dockerfile ENV PATH 的同一策略把它补回末尾：
# 系统目录优先，只有系统里没有的名字才落到用户前缀——避免可写目录劫持
# root 阶段 s6 脚本对 find、chown、chsrc 的解析。
[ -n "${PATH:-}" ] || PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
dsh_local_bin="${DSH_HOME:-/data/dsh-home}/.local/bin"
case ":${PATH}:" in
  *":${dsh_local_bin}:"*) ;;
  *) PATH="${PATH}:${dsh_local_bin}" ;;
esac
export PATH
unset dsh_local_bin
