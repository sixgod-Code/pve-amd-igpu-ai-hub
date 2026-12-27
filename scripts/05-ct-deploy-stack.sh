#!/usr/bin/env bash
# ==============================================================================
# Step 5 (在 LXC 容器内仓库根目录执行): 一键部署全栈服务
# 包含: llama-swap + SearXNG (Docker) + websearch-proxy + voice-gateway (SenseVoice int8 + Kokoro v1.1) + Open WebUI + Caddy
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PIP_INDEX="${PIP_INDEX:-https://pypi.tuna.tsinghua.edu.cn/simple}"
HF_BASE="${HF_BASE:-https://hf-mirror.com}"

echo "[1/6] 部署 llama-swap 配置与 systemd 服务..."
mkdir -p /opt/llama-swap /opt/websearch-proxy /opt/voice-gateway/models /opt/searxng /etc/caddy
cp -a "${REPO_ROOT}/configs/llama-swap.yaml.example" /opt/llama-swap/config.yaml
cp -a "${REPO_ROOT}/configs/systemd/llama-swap.service" /etc/systemd/system/llama-swap.service
/usr/local/bin/llama-swap -config /opt/llama-swap/config.yaml -validate

echo "[2/6] 配置 Docker 日志轮转并部署无追踪 SearXNG (--log-driver none，彻底零搜索词落盘)..."
mkdir -p /etc/docker
cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "20m",
    "max-file": "3"
  }
}
EOF
systemctl restart docker
sleep 2

SEARX_SEC=$(openssl rand -hex 32)
sed "s|REPLACE_WITH_OPENSSL_RAND_HEX_32|${SEARX_SEC}|g" \
  "${REPO_ROOT}/configs/searxng-settings.yml.example" > /opt/searxng/settings.yml
docker rm -f searxng 2>/dev/null || true
docker run -d --name searxng --restart unless-stopped \
  --log-driver none \
  -p 127.0.0.1:8888:8080 \
  -v /opt/searxng/settings.yml:/etc/searxng/settings.yml:ro \
  searxng/searxng:latest

echo "[3/6] 部署透明 -web 联网代理 (websearch-proxy :8085)..."
cp -a "${REPO_ROOT}/services/websearch_proxy.py" /opt/websearch-proxy/server.py
[ -d /opt/websearch-proxy/venv ] || python3 -m venv /opt/websearch-proxy/venv
/opt/websearch-proxy/venv/bin/pip install -q -i "$PIP_INDEX" fastapi uvicorn httpx
cp -a "${REPO_ROOT}/configs/systemd/websearch-proxy.service" /etc/systemd/system/websearch-proxy.service

echo "[4/6] 部署 100% 离线私有语音网关 (voice-gateway :8090)..."
cp -a "${REPO_ROOT}/services/voice_gateway.py" /opt/voice-gateway/server.py
[ -d /opt/voice-gateway/venv ] || python3 -m venv /opt/voice-gateway/venv
/opt/voice-gateway/venv/bin/pip install -q -i "$PIP_INDEX" fastapi uvicorn python-multipart sherpa-onnx soundfile numpy

SV_DIR="/opt/voice-gateway/models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17"
KO_DIR="/opt/voice-gateway/models/kokoro-multi-lang-v1_1"
mkdir -p "$SV_DIR"

if [ ! -f "${SV_DIR}/model.int8.onnx" ]; then
  echo "  -> 仅拉取 SenseVoice int8 权重 (229MB，跳过冗余 800MB fp32)..."
  aria2c -x 16 -s 16 -d "$SV_DIR" -o model.int8.onnx \
    "${HF_BASE}/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main/model.int8.onnx" --console-log-level=warn
  curl -fLsS -o "${SV_DIR}/tokens.txt" \
    "${HF_BASE}/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main/tokens.txt"
fi

if [ ! -f "${KO_DIR}/model.onnx" ]; then
  echo "  -> 拉取 Kokoro v1.1 多语种 TTS 权重 (311MB)..."
  aria2c -x 16 -s 16 -d /tmp -o kokoro.tar.bz2 \
    "https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/kokoro-multi-lang-v1_1.tar.bz2" --console-log-level=warn
  tar -xjf /tmp/kokoro.tar.bz2 -C /opt/voice-gateway/models
  rm -f /tmp/kokoro.tar.bz2
fi
cp -a "${REPO_ROOT}/configs/systemd/voice-gateway.service" /etc/systemd/system/voice-gateway.service

echo "[5/6] 部署 Open WebUI (仅监听 127.0.0.1:3000 由 Caddy 统一代理，关闭后台更新与 HF 外联)..."
LAN_IP=$(hostname -I | awk '{print $1}')
docker rm -f open-webui 2>/dev/null || true
docker run -d --name open-webui --restart unless-stopped \
  --network host \
  -v open-webui:/app/backend/data \
  -e HOST=127.0.0.1 \
  -e PORT=3000 \
  -e OPENAI_API_BASE_URLS=http://127.0.0.1:8085/v1 \
  -e OPENAI_API_KEYS=local-igpu \
  -e ENABLE_OLLAMA_API=false \
  -e ENABLE_VERSION_UPDATE_CHECK=false \
  -e HF_HUB_OFFLINE=1 \
  -e CORS_ALLOW_ORIGIN="http://${LAN_IP}" \
  -e WEBUI_NAME="Private iGPU AI Hub" \
  ghcr.io/open-webui/open-webui:main

# 停用 Ubuntu LXC 模板冗余服务，消除 PVE 宿主机 dmesg AppArmor 刷屏与多余端口
systemctl disable --now rsyslog.service syslog.socket postfix.service postfix@-.service 2>/dev/null || true
systemctl disable proxmox-regenerate-snakeoil.service 2>/dev/null || true
systemctl reset-failed 2>/dev/null || true

echo "[6/6] 生成强随机 API Key 并启动 Caddy（已禁用 API gzip 缓冲）..."
if [ ! -f /etc/caddy/.api_key ]; then
  printf "sk-igpu-%s\n" "$(openssl rand -hex 24)" > /etc/caddy/.api_key
  chmod 600 /etc/caddy/.api_key
fi
API_KEY=$(cat /etc/caddy/.api_key)

[ -f /etc/caddy/Caddyfile.bak ] || cp -a /etc/caddy/Caddyfile /etc/caddy/Caddyfile.bak 2>/dev/null || true
sed "s|REPLACE_WITH_YOUR_STRONG_API_KEY|${API_KEY}|g" \
  "${REPO_ROOT}/configs/Caddyfile.example" > /etc/caddy/Caddyfile
caddy fmt --overwrite /etc/caddy/Caddyfile
caddy validate --config /etc/caddy/Caddyfile

systemctl daemon-reload
systemctl enable --now llama-swap.service websearch-proxy.service voice-gateway.service caddy.service
systemctl reload caddy

echo ""
echo "=========================================================="
echo "全栈服务部署完成！"
echo "  Open WebUI: http://$(hostname -I | awk '{print $1}')"
echo "  OpenAI API: http://$(hostname -I | awk '{print $1}')/v1"
echo "  API Key 已安全存放在 /etc/caddy/.api_key (权限 600)"
echo "下一步请运行 scripts/06-verify-and-bench.sh 进行全链路验收。"
echo "=========================================================="
