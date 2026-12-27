#!/usr/bin/env bash
# ==============================================================================
# Step 4 (在 LXC 容器内执行): 高速多线程下载无审查满血三强 + 双多模态视觉 mmproj (~65 GiB)
# 提速技巧: 国内宽带建议临时将容器默认路由切至主路由并设 HF_BASE=https://hf-mirror.com，
#           500M 宽带实测可达 70+ MiB/s (~15 分钟下完)，下完后再切回旁路由保隐私。
# ==============================================================================
set -euo pipefail

HF_BASE="${HF_BASE:-https://hf-mirror.com}"
# 可选环境变量：若设置了 DIRECT_GW（如 192.168.1.1），脚本自动临时切直连下完后再还原原网关！
DIRECT_GW="${DIRECT_GW:-}"
ORIG_GW=$(ip route show default | awk '/default/ {print $3; exit}')
ORIG_RESOLV=""

restore_route() {
  if [ -n "$DIRECT_GW" ] && [ -n "$ORIG_GW" ]; then
    echo "[清理] 恢复默认路由 -> ${ORIG_GW} ..."
    ip route replace default via "$ORIG_GW" dev eth0 || true
    if [ -n "$ORIG_RESOLV" ]; then
      printf "%s\n" "$ORIG_RESOLV" > /etc/resolv.conf || true
    fi
  fi
}
trap restore_route EXIT

if [ -n "$DIRECT_GW" ]; then
  echo "[加速] 临时切至主路由 ${DIRECT_GW} 跑满家宽直连下载 ${HF_BASE}..."
  ORIG_RESOLV=$(cat /etc/resolv.conf)
  ip route replace default via "$DIRECT_GW" dev eth0
  printf "nameserver 223.5.5.5\nnameserver 119.29.29.29\n" > /etc/resolv.conf
fi

mkdir -p /opt/models/heretic-gemma4 /opt/models/heretic-qwen4 /opt/models/atomic-muse

cat > /opt/models/download_list.txt <<EOF
${HF_BASE}/SC117/gemma-4-26B-A4B-it-qat-heretic-GGUF/resolve/main/mmproj-gemma-4-26B-A4B-it-qat-heretic-F16.gguf
  dir=/opt/models/heretic-gemma4
  out=mmproj-gemma-4-26B-A4B-it-qat-heretic-F16.gguf
${HF_BASE}/SC117/gemma-4-26B-A4B-it-qat-heretic-GGUF/resolve/main/gemma-4-26B-A4B-it-qat-heretic-UD-Q4_K_XL.gguf
  dir=/opt/models/heretic-gemma4
  out=gemma-4-26B-A4B-it-qat-heretic-UD-Q4_K_XL.gguf
${HF_BASE}/OS-Software/Qwen4-35B-A3B-Uncensored-Heretic-v3-GGUF/resolve/main/mmproj-Qwen4-35B-A3B-BF16.gguf
  dir=/opt/models/heretic-qwen4
  out=mmproj-Qwen4-35B-A3B-BF16.gguf
${HF_BASE}/OS-Software/Qwen4-35B-A3B-Uncensored-Heretic-v3-GGUF/resolve/main/Qwen4-35B-A3B-Uncensored-Heretic-v3-UD-Q4_K_XL-00001-of-00002.gguf
  dir=/opt/models/heretic-qwen4
  out=Qwen4-35B-A3B-Uncensored-Heretic-v3-UD-Q4_K_XL-00001-of-00002.gguf
${HF_BASE}/OS-Software/Qwen4-35B-A3B-Uncensored-Heretic-v3-GGUF/resolve/main/Qwen4-35B-A3B-Uncensored-Heretic-v3-UD-Q4_K_XL-00002-of-00002.gguf
  dir=/opt/models/heretic-qwen4
  out=Qwen4-35B-A3B-Uncensored-Heretic-v3-UD-Q4_K_XL-00002-of-00002.gguf
${HF_BASE}/AtomicChat/Muse-Glimmer-1.5-30B-Uncensored-GGUF/resolve/main/Muse-Glimmer-1.5-30B-Uncensored-Q4_K_M.gguf
  dir=/opt/models/atomic-muse
  out=Muse-Glimmer-1.5-30B-Uncensored-Q4_K_M.gguf
EOF

aria2c -i /opt/models/download_list.txt \
  -j 2 -x 16 -s 16 -k 4M \
  --continue=true --file-allocation=none \
  --max-tries=5 --retry-wait=2 \
  --summary-interval=20 --console-log-level=warn

echo "=== 模型下载完成 ==="
ls -lh /opt/models/heretic-gemma4 /opt/models/heretic-qwen4 /opt/models/atomic-muse
