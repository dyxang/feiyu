#!/bin/sh
# 构建期架构映射：s6-overlay / chsrc 的二进制名只在这里维护，避免 Dockerfile
# 两处 case 各写一份。用法：arch-map.sh s6|chsrc [targetarch]
set -eu
target="${2:-${TARGETARCH:-amd64}}"
case "$1:${target}" in
    s6:amd64)   echo x86_64 ;;
    s6:arm64)   echo aarch64 ;;
    s6:arm)     echo armhf ;;
    s6:riscv64) echo riscv64 ;;
    chsrc:amd64)   echo x64 ;;
    chsrc:arm64)   echo aarch64 ;;
    chsrc:arm)     echo armv7 ;;
    chsrc:riscv64) echo riscv64 ;;
    *)
        echo "arch-map: unsupported $1 target: $target" >&2
        exit 1
        ;;
esac
