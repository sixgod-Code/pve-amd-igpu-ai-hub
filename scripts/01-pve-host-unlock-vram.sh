#!/usr/bin/env bash
# ==============================================================================
# Step 1 (在 PVE 宿主机执行): 解锁 AMD 核显 GTT 统一显存上限至 48 GiB (+ 4 GiB VRAM = 52 GiB)
# 适用硬件: 64 GB 内存的 AMD Ryzen 7000/8000 系列 APU (如 R7 7735HS / Radeon 680M, 7840HS / 780M 等)
# 说明: GTT 为按需动态分配，空闲时 0 占用，不抢占宿主机及其他 VM 内存。
# ==============================================================================
set -euo pipefail

# 可按宿主机内存覆盖：64GB 宿主机推荐 GTT_MB=49152 (48GiB)；32GB 宿主机建议改为 24576 (24GiB)
GTT_MB="${GTT_MB:-49152}"
TTM_PAGES=$(( GTT_MB * 256 )) # 4KB 页大小: 1 MiB = 256 pages

echo "[1/4] 核查当前核显与内存参数..."
lspci | grep -iE "vga|display|3d" || true
ls -la /dev/dri /dev/kfd 2>/dev/null || true
echo -n "当前 VRAM (bytes): "; cat /sys/class/drm/card*/device/mem_info_vram_total 2>/dev/null || echo "N/A"
echo -n "当前 GTT  (bytes): "; cat /sys/class/drm/card*/device/mem_info_gtt_total 2>/dev/null || echo "N/A"

echo "[2/4] 备份 /etc/default/grub -> /etc/default/grub.bak ..."
if [ ! -f /etc/default/grub.bak ]; then
  cp -a /etc/default/grub /etc/default/grub.bak
fi

echo "[3/4] 写入 amdgpu.gttsize=${GTT_MB} ttm.pages_limit=${TTM_PAGES} ttm.page_pool_size=${TTM_PAGES} ..."
sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"quiet iommu=pt amdgpu.gttsize=${GTT_MB} ttm.pages_limit=${TTM_PAGES} ttm.page_pool_size=${TTM_PAGES}\"|" /etc/default/grub
grep '^GRUB_CMDLINE_LINUX_DEFAULT=' /etc/default/grub

echo "[4/4] 执行 update-grub..."
update-grub

echo ""
echo "=========================================================="
echo "完成！请执行 reboot 重启一次 PVE 宿主机使 52 GB 显存生效。"
echo "重启后可用以下命令核验："
echo "  cat /sys/class/drm/card*/device/mem_info_gtt_total"
echo "  cat /sys/class/drm/card*/device/mem_info_vram_total"
echo "回滚方式: cp -a /etc/default/grub.bak /etc/default/grub && update-grub && reboot"
echo "=========================================================="
