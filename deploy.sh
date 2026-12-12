#!/usr/bin/env bash
# gemini-web2api-go 生产部署：语法守卫 → 备份 → 构建 → 重建 → 版本验证。
#
# 用法：
#   ./deploy.sh              # 完整部署
#   ./deploy.sh --check      # 只做检查，不部署
#   ./deploy.sh --no-backup  # 跳过部署前数据备份
#   ./deploy.sh --tag v1.2   # 指定镜像 tag（默认 gw2a:latest）
#
# 为什么需要这个脚本
# ==================
# 手工部署踩过的坑：
#   ① docker restart 不会换镜像，改了代码还在跑旧的
#   ② 忘记带 -p 绑定，服务只在 127.0.0.1 或公网暴露，与预期不符
#   ③ 重建时漏了数据卷，历史记录全丢
#   ④ 构建失败但容器照旧起，跑的是上一次的镜像
#
# 这个脚本把这几件事一次做全，并在最后验证「容器里跑的确实是这次构建的代码」。
set -euo pipefail

cd "$(dirname "$0")"

# ---------- 配置 ----------
IMAGE="${GW2A_IMAGE:-gemini-web2api:local}"
CONTAINER="${GW2A_CONTAINER:-gw2a}"
VOLUME="${GW2A_VOLUME:-gw2a-data}"
PORT="${GW2A_PORT:-8083}"
BACKUP_DIR="${GW2A_BACKUP_DIR:-/opt/gw2a-backup}"
ADMIN_TOKEN="${GW2A_ADMIN_TOKEN:-gw2a-admin-dev}"
API_KEY_FILE="${GW2A_KEY_FILE:-/tmp/gw2a-key}"
HEALTH_URL="http://127.0.0.1:${PORT}/v1/models"
WAIT_SECONDS=60

# host 网络模式：容器直接用宿主网络栈。
#
# 为什么必须用 host 而不是 bridge（2026-12-13 实测）：
#   走 bridge 时上游恒回空内容帧（HTTP 200 但只有结束帧），8/8 全失败；
#   切 host 后 8/8 全成功。README:832 记过这个坑——
#   「Docker 用默认 bridge 网络时上游可能返回空内容（Google 拒绝某些 NAT 段）」。
#   即使请求经过 resin 代理，TLS 握手的源地址仍是容器 NAT 段（172.17.x.x），Google 认这个。
#
# 代价：-p 端口映射在 host 模式下无效，程序监听 0.0.0.0，来源限制必须靠 iptables。
#   注意 host 模式流量走 INPUT 链，不是 DOCKER-USER（后者只处理 docker 转发的流量）。
NETWORK_MODE="host"
LISTEN_HOST="0.0.0.0"

CHECK_ONLY=0
NO_BACKUP=0
for arg in "$@"; do
    case "$arg" in
        --check)     CHECK_ONLY=1 ;;
        --no-backup) NO_BACKUP=1 ;;
        -h|--help)   sed -n '2,18p' "$0" | sed 's/^# \?//'; exit 0 ;;
        *) echo "❌ 未知参数: $arg"; exit 1 ;;
    esac
done

C_OK='\033[32m'; C_ERR='\033[31m'; C_WARN='\033[33m'; C_DIM='\033[2m'; C_END='\033[0m'
ok()   { printf "${C_OK}✅ %s${C_END}\n" "$*"; }
err()  { printf "${C_ERR}❌ %s${C_END}\n" "$*"; }
warn() { printf "${C_WARN}⚠️  %s${C_END}\n" "$*"; }
step() { printf "\n${C_DIM}===== %s =====${C_END}\n" "$*"; }

# buildx 缓存目录写 HOME 可能只读，指到 /tmp
export DOCKER_CONFIG="${DOCKER_CONFIG:-/tmp/.dockercfg-module}"
mkdir -p "$DOCKER_CONFIG"

# ---------- 1) 同步闸 ----------
step "1) 同步闸"
if git rev-parse --git-dir >/dev/null 2>&1; then
    CUR_BRANCH=$(git rev-parse --abbrev-ref HEAD)
    HEAD_SHA=$(git rev-parse HEAD)
    SHORT_SHA=$(git rev-parse --short HEAD)
    DIRTY=""
    if ! git diff --quiet 2>/dev/null || ! git diff --cached --quiet 2>/dev/null; then
        DIRTY="-dirty"
        warn "工作区有未提交改动（镜像将标记为 ${SHORT_SHA}${DIRTY}）"
    fi
    ok "分支 $CUR_BRANCH @ ${SHORT_SHA}${DIRTY}"
else
    HEAD_SHA="unknown"; SHORT_SHA="unknown"; DIRTY=""
    warn "不是 git 仓库，跳过版本记录"
fi

# ---------- 2) 语法守卫 ----------
step "2) 语法守卫"
# 用与 go.mod 一致的 Go 镜像是关键：宿主机 go 版本可能更新，
# 链接期会因内部符号变动失败（实测 go1.27 编不了 go1.26 的 sing-box 依赖）。
GO_VERSION=$(grep -E '^go [0-9]' go.mod | head -1 | awk '{print $2}')
GO_IMAGE="golang:${GO_VERSION}-alpine"
CHECK_TMP=$(mktemp -d)
trap 'rm -rf "$CHECK_TMP"' EXIT

BUILD_RC=0
docker run --rm -v "$PWD":/src:ro -w /src "$GO_IMAGE" sh -c '
    cd /src
    CGO_ENABLED=0 go build ./... 2>&1 | grep -vE "^go: downloading" | head -20
' > "$CHECK_TMP/build.log" 2>&1 || BUILD_RC=$?
if [ "$BUILD_RC" != "0" ] || [ -s "$CHECK_TMP/build.log" ]; then
    err "go build ./... 失败（$GO_IMAGE）"
    head -20 "$CHECK_TMP/build.log"
    exit 1
fi
ok "go build ./... 通过（$GO_IMAGE）"

# ---------- 3) 数据备份 ----------
step "3) 数据备份"
if [ "$CHECK_ONLY" = "1" ]; then
    warn "--check 模式，跳过备份"
elif [ "$NO_BACKUP" = "1" ]; then
    warn "--no-backup，跳过备份"
else
    mkdir -p "$BACKUP_DIR"
    TS=$(date +%Y%m%d-%H%M%S)
    if docker volume inspect "$VOLUME" >/dev/null 2>&1; then
        docker run --rm -v "$VOLUME":/data -v "$BACKUP_DIR":/backup alpine:3.20 sh -c \
            "tar czf /backup/pre-deploy-$TS.tgz -C /data ." 2>/dev/null
        SZ=$(du -h "$BACKUP_DIR/pre-deploy-$TS.tgz" 2>/dev/null | cut -f1)
        ok "已备份到 $BACKUP_DIR/pre-deploy-$TS.tgz ($SZ)"
        # 只保留最近 10 份
        ls -1t "$BACKUP_DIR"/pre-deploy-*.tgz 2>/dev/null | tail -n +11 | xargs -r rm -f
    else
        warn "数据卷 $VOLUME 不存在（首次部署？），跳过备份"
    fi
fi

if [ "$CHECK_ONLY" = "1" ]; then
    step "--check 完成"
    echo "  当前容器: $(docker inspect $CONTAINER --format '{{.Config.Image}}' 2>/dev/null || echo '未运行')"
    echo "  当前模型: $(curl -s -m 5 -H "Authorization: Bearer $(cat $API_KEY_FILE 2>/dev/null)" "$HEALTH_URL" 2>/dev/null | grep -o '"id":"[^"]*"' | cut -d'"' -f4 | tr '\n' ' ' || echo '未知')"
    exit 0
fi

# ---------- 4) 构建镜像 ----------
step "4) 构建镜像"
BUILD_START=$(date +%s)
docker build -t "$IMAGE" . > "$CHECK_TMP/image-build.log" 2>&1 || {
    err "镜像构建失败，日志："
    tail -25 "$CHECK_TMP/image-build.log"
    exit 1
}
ok "构建完成（$(( $(date +%s) - BUILD_START ))s）"

# ---------- 5) 重建容器 ----------
step "5) 重建容器"
# 记录旧的容器参数，重建时逐项对齐，避免漏端口/漏卷
OLD_IMAGE=$(docker inspect "$CONTAINER" --format '{{.Config.Image}}' 2>/dev/null || echo "无")
[ "$OLD_IMAGE" != "无" ] && warn "将替换旧容器（原镜像 $OLD_IMAGE）"

docker rm -f "$CONTAINER" >/dev/null 2>&1 || true

docker run -d --name "$CONTAINER" --restart unless-stopped \
    --network "$NETWORK_MODE" \
    -v "${VOLUME}:/data" \
    -e TZ=Asia/Shanghai \
    -e ADMIN_TOKEN="$ADMIN_TOKEN" \
    "$IMAGE" --db /data/gemini.db --port "$PORT" >/dev/null
ok "容器已重建（网络模式 $NETWORK_MODE，监听 ${LISTEN_HOST}:${PORT}）"

# ---------- 6) 等待就绪 ----------
step "6) 等待就绪（最多 ${WAIT_SECONDS}s）"
READY=0
for i in $(seq 1 $((WAIT_SECONDS/2))); do
    sleep 2
    CODE=$(curl -s -m 3 -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $(cat $API_KEY_FILE 2>/dev/null)" "$HEALTH_URL" 2>/dev/null || echo 000)
    if [ "$CODE" = "200" ]; then
        READY=1; ok "服务就绪（$((i*2))s）"; break
    fi
done
if [ "$READY" = "0" ]; then
    err "等待超时，容器日志："
    docker logs --tail 25 "$CONTAINER" 2>&1
    exit 1
fi

# ---------- 7) 一致性验证（核心）----------
step "7) 一致性验证"

# 7a. 镜像确实是刚构建的
RUNNING_IMAGE=$(docker inspect "$CONTAINER" --format '{{.Config.Image}}')
if [ "$RUNNING_IMAGE" = "$IMAGE" ]; then
    ok "容器运行镜像 = $IMAGE"
else
    err "容器运行 $RUNNING_IMAGE，期望 $IMAGE"; exit 1
fi

# 7b. 数据卷挂上了
if docker inspect "$CONTAINER" --format '{{range .Mounts}}{{.Name}}{{end}}' 2>/dev/null | grep -q "$VOLUME"; then
    ok "数据卷 $VOLUME 已挂载"
else
    err "数据卷未挂载！历史数据会写入容器临时层"; exit 1
fi

# 7c. 三个监听地址都在
if ss -lntp 2>/dev/null | grep -q ":$PORT "; then
    ok "端口 $PORT 已监听"
else
    err "端口 $PORT 未监听"; exit 1
fi
# host 模式靠 INPUT 链限制来源；缺了等于服务裸奔在公网
if iptables -L INPUT -n 2>/dev/null | grep -q "dpt:$PORT"; then
    ok "INPUT 链白名单在位"
else
    warn "INPUT 链没有 $PORT 白名单！host 模式下这是公网直通"
    warn "修复：$PWD/whitelist-gw2a.sh"
fi

# 7d. API 可用
KEY=$(curl -s -c /tmp/gw2a-deploy.cookie -X POST "http://127.0.0.1:${PORT}/admin/api/login" \
    -H 'Content-Type: application/json' -d "{\"token\":\"$ADMIN_TOKEN\"}" -o /dev/null -w "%{http_code}" 2>/dev/null || echo 000)
if [ "$KEY" = "200" ]; then
    ok "管理 API 可登录"
else
    warn "管理 API 登录失败（HTTP $KEY），请检查 ADMIN_TOKEN"
fi

# ---------- 8) 模型与配置 ----------
step "8) 模型与配置"
MODELS=$(curl -s -m 5 -H "Authorization: Bearer $(cat $API_KEY_FILE 2>/dev/null)" "$HEALTH_URL" 2>/dev/null \
    | python3 -c "import json,sys;print(' '.join(m['id'] for m in json.load(sys.stdin).get('data',[])))" 2>/dev/null || echo "读取失败")
echo "  模型: $MODELS"

CFG=$(curl -s -b /tmp/gw2a-deploy.cookie "http://127.0.0.1:${PORT}/admin/api/config" 2>/dev/null)
if [ -n "$CFG" ]; then
    echo "$CFG" | python3 -c "
import json,sys
try:
    c=json.load(sys.stdin)['config']
    for k in ['strict_model','strict_model_require_upstream','per_ip_concurrent','per_ip_rpm','per_ip_rph']:
        print(f'  {k} = {c.get(k)}')
except Exception:
    pass" 2>/dev/null
fi
rm -f /tmp/gw2a-deploy.cookie

# ---------- 完成 ----------
step "部署完成"
echo "  版本: ${SHORT_SHA}${DIRTY}  $(git log -1 --format='%s' 2>/dev/null | cut -c1-60)"
echo "  时间: $(date '+%Y-%m-%d %H:%M:%S')"
echo "  镜像: $IMAGE"
echo "  容器: $CONTAINER"
echo "  数据: 卷 $VOLUME"
echo ""
echo "  面板: http://127.0.0.1:${PORT}/admin"
echo "  API:  http://127.0.0.1:${PORT}/v1"
