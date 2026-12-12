#!/usr/bin/env bash
# gw2a 的 iptables 白名单（INPUT 链）。
#
# 为什么是 INPUT 而不是 DOCKER-USER：
#   host 网络模式的容器直接用宿主网络栈，流量不经过 docker 的 DNAT/FORWARD，
#   所以 DOCKER-USER 那条老规则对 host 模式无效。必须挂 INPUT。
#
# 源地址沿用原来的四条：本机、tailscale 全段、绑定的公网网卡、允许的外部 IP。
set -euo pipefail

PORT="${GW2A_PORT:-8083}"
COMMENT="gw2a-whitelist"
# 允许的来源（公网只有 142.249.167.6 = 本机网卡，207.32.216.151 = s1442）
ALLOW=(
    "127.0.0.1"
    "100.64.0.0/10"
    "142.249.167.6"
    "207.32.216.151"
)

clear_rules() {
    while iptables -L INPUT -n --line-numbers 2>/dev/null | grep -q "$COMMENT"; do
        n=$(iptables -L INPUT -n --line-numbers 2>/dev/null | grep "$COMMENT" | head -1 | awk '{print $1}')
        [ -n "$n" ] || break
        iptables -D INPUT "$n" 2>/dev/null || break
    done
}

apply() {
    clear_rules
    # DROP 先插，再往上插 ACCEPT —— 这样 ACCEPT 全部排在 DROP 之前
    iptables -I INPUT 1 -p tcp --dport "$PORT" -m comment --comment "$COMMENT" -j DROP
    for src in "${ALLOW[@]}"; do
        iptables -I INPUT 1 -p tcp --dport "$PORT" -s "$src" -m comment --comment "$COMMENT" -j ACCEPT
    done
    echo "✅ $PORT 白名单已应用（INPUT 链，允许 ${#ALLOW[@]} 个来源）"
}

show() {
    echo "=== INPUT 链 $PORT 规则 ==="
    iptables -L INPUT -n --line-numbers 2>/dev/null | grep -E "dpt:$PORT|^num" || echo "  (无规则)"
}

case "${1:-}" in
    --check) show ;;
    --clear) clear_rules; echo "已清除" ;;
    "") apply; show ;;
    *) echo "用法: $0 [--check|--clear]"; exit 1 ;;
esac
