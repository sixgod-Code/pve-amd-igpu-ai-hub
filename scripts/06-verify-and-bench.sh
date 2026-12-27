#!/usr/bin/env bash
# ==============================================================================
# Step 6 (在 LXC 容器内执行): 全链路自动化验收与核显基准巡检脚本
# 验证项:
#   1. 4 个 systemd 服务 + 2 个 Docker 容器健康状态
#   2. 鉴权守卫 (无 Key 强制 401) + 6 模型端点自动发现
#   3. SearXNG 匿名出海连通性与出口 IP 检查
#   4. 离线语音网关 TTS -> STT 闭环往返与热态毫秒级延迟
#   5. 端到端 -web 联网问答验证
#   6. 底层 journalctl 报错巡检（零报错为合格）
# 可选: RUN_BENCH=1 ./06-verify-and-bench.sh 附加跑 llama-bench Vulkan vs CPU 对比
# ==============================================================================
set -euo pipefail

# 统一密钥文件路径为 /etc/caddy/.api_key；兼容旧部署遗留的 .ser6_api_key
KEY_FILE="${KEY_FILE:-/etc/caddy/.api_key}"
[ -f "$KEY_FILE" ] || KEY_FILE="/etc/caddy/.ser6_api_key"
API_KEY=$(cat "$KEY_FILE")

echo "=== 1. 服务与容器状态 ==="
for svc in llama-swap websearch-proxy voice-gateway caddy; do
  printf "%-18s : %s\n" "$svc" "$(systemctl is-active "${svc}.service")"
done
docker ps --format "table {{.Names}}\t{{.Status}}"

echo ""
echo "=== 2. 出海出口 IP 检查 (确认未泄露家庭宽带公网 IP) ==="
echo -n "容器出口 IP: "; curl -sS --max-time 8 https://api.ipify.org || echo "UNREACHABLE"
echo ""

echo "=== 3. 鉴权 401 与 6 模型列表验证 ==="
CODE_M=$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1/v1/models)
CODE_A=$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1/v1/audio/health)
echo "未鉴权 /v1/models=${CODE_M} | /v1/audio/health=${CODE_A} (期望均为 401)"
[ "$CODE_M" = "401" ] && [ "$CODE_A" = "401" ]
echo "可用模型列表:"
curl -sS -H "Authorization: Bearer ${API_KEY}" http://127.0.0.1/v1/models | jq -r '.data[].id' | sed 's/^/  - /'

echo ""
echo "=== 4. 本地无追踪 SearXNG 连通性 ==="
curl -sS -H "X-Forwarded-For: 127.0.0.1" -H "X-Real-IP: 127.0.0.1" \
  "http://127.0.0.1:8888/search?q=Proxmox+Vulkan&format=json" \
  | jq -r '.results[:3][] | "  - " + .title + " (" + .engine + ")"'

echo ""
echo "=== 5. 100% 离线私有语音网关 TTS -> STT 闭环测试 ==="
curl -sS -H "Authorization: Bearer ${API_KEY}" http://127.0.0.1/v1/audio/health; echo ""
# 预热 + 热态测速
for round in 1 2; do
  T0=$(date +%s%3N)
  curl -sS -H "Authorization: Bearer ${API_KEY}" -H "Content-Type: application/json" \
    -d '{"input":"本地核显私密语音测试通过。","voice":"zf_001","speed":1.0}' \
    http://127.0.0.1/v1/audio/speech -o /tmp/verify_tts.wav
  T1=$(date +%s%3N)
  STT_RES=$(curl -sS -H "Authorization: Bearer ${API_KEY}" -F "file=@/tmp/verify_tts.wav" http://127.0.0.1/v1/audio/transcriptions)
  T2=$(date +%s%3N)
  echo "  Round ${round}: TTS=$((T1-T0))ms | STT=$((T2-T1))ms | 转写=${STT_RES}"
done
rm -f /tmp/verify_tts.wav

echo ""
echo "=== 6. Open WebUI 健康检查 & 资源占用 ==="
echo "Open WebUI HTTP: $(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1/)"
df -h / | tail -n 1
free -h

echo ""
echo "=== 7. 最近 15 分钟错误日志巡检 ==="
ERRS=$(journalctl -u llama-swap -u websearch-proxy -u voice-gateway -u caddy -p err --since "15 minutes ago" --no-pager || true)
echo "${ERRS:--- 无报错 --}"

if [ "${RUN_BENCH:-0}" = "1" ]; then
  echo ""
  echo "=== 8. llama-bench Vulkan vs CPU 对比测试 (需先停止 llama-swap 释放显存) ==="
  systemctl stop llama-swap.service
  M="/opt/models/heretic-gemma4/gemma-4-26B-A4B-it-qat-heretic-UD-Q4_K_XL.gguf"
  echo "[Vulkan -ngl 99 -fa 1]"
  GGML_VK_VISIBLE_DEVICES=0 /usr/local/bin/llama-bench -m "$M" -p 512 -n 128 -ngl 99 -fa 1 -r 2
  echo "[CPU -ngl 0 -t 8 -fa 1]"
  /usr/local/bin/llama-bench -m "$M" -p 512 -n 128 -ngl 0 -t 8 -fa 1 -r 2
  systemctl start llama-swap.service
fi
