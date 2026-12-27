#!/usr/bin/env bash
# ==============================================================================
# Step 2 (在 PVE 宿主机执行): 创建专属 AI 非特权 LXC 容器并零损耗直通 AMD 核显
# 架构要点:
#   - PVE 宿主机保持走主路由 (如 192.168.1.1)，保证底层管理高可用；
#   - 仅本 AI 容器指定旁路由网关 (如 192.168.1.3)，实现 -web 匿名出海且局域网二层直通 (<0.5ms)。
# ==============================================================================
set -euo pipefail

CTID="${CTID:-125}"
HOSTNAME="${HOSTNAME:-ai-hub}"
CORES="${CORES:-16}"
MEMORY_MB="${MEMORY_MB:-53248}"   # 52 GiB 弹性上限，空闲仅占 ~400MB
SWAP_MB="${SWAP_MB:-4096}"
DISK_GB="${DISK_GB:-300}"         # thin-provisioned，实际仅占 ~80GB
STORAGE="${STORAGE:-local-lvm}"
BRIDGE="${BRIDGE:-vmbr0}"
CT_IP="${CT_IP:-192.168.1.125/24}"
CT_GW="${CT_GW:-192.168.1.3}"     # 建议指向透明代理旁路由；如无旁路由可改为主路由 IP
CT_DNS="${CT_DNS:-192.168.1.3}"
TPL_NAME="${TPL_NAME:-ubuntu-24.04-standard_24.04-2_amd64.tar.zst}"
TPL_MIRROR="${TPL_MIRROR:-https://mirrors.ustc.edu.cn/proxmox/images/system}"

TPL_PATH="/var/lib/vz/template/cache/${TPL_NAME}"
mkdir -p /var/lib/vz/template/cache

if [ ! -s "$TPL_PATH" ]; then
  echo "[1/3] 下载 Ubuntu 24.04 LXC 模板..."
  curl -fL --progress-bar -o "${TPL_PATH}.part" "${TPL_MIRROR}/${TPL_NAME}"
  mv "${TPL_PATH}.part" "$TPL_PATH"
fi

# 自动探测核显主设备名 (card0 或 card1)
CARD_DEV=$(ls /dev/dri/card* 2>/dev/null | head -n 1 || echo "/dev/dri/card1")
RENDER_DEV="/dev/dri/renderD128"
if [ ! -e "$RENDER_DEV" ]; then
  echo "ERROR: 宿主机未找到 ${RENDER_DEV}，请确认 BIOS 已启用核显且加载 amdgpu 驱动。" >&2
  exit 1
fi

if pct status "$CTID" >/dev/null 2>&1; then
  echo "CT ${CTID} 已存在，跳过创建。"
else
  echo "[2/3] 创建非特权 LXC 容器 CT ${CTID} (${HOSTNAME}, ${CT_IP}, gw=${CT_GW})..."
  pct create "$CTID" "local:vztmpl/${TPL_NAME}" \
    --hostname "$HOSTNAME" \
    --cores "$CORES" \
    --memory "$MEMORY_MB" \
    --swap "$SWAP_MB" \
    --rootfs "${STORAGE}:${DISK_GB}" \
    --net0 "name=eth0,bridge=${BRIDGE},ip=${CT_IP},gw=${CT_GW}" \
    --nameserver "$CT_DNS" \
    --unprivileged 1 \
    --features nesting=1,keyctl=1 \
    --onboot 1 \
    --dev0 "${RENDER_DEV},mode=0666" \
    --dev1 "${CARD_DEV},mode=0666"
fi

echo "[3/3] 启动容器并核验核显直通..."
pct start "$CTID" || true
sleep 3
pct status "$CTID"
pct exec "$CTID" -- bash -lc '
  ip -br addr
  ip route
  ls -la /dev/dri
'
echo ""
echo "容器 CT ${CTID} 已就绪！可推送 SSH 公钥后执行 Step 3。"
