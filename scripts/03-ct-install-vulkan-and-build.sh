#!/usr/bin/env bash
# ==============================================================================
# Step 3 (在 LXC 容器内执行): 安装 Mesa Vulkan RADV、Docker、Caddy，原生编译 llama.cpp (Vulkan+AVX2) 并安装 llama-swap
# ==============================================================================
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
timedatectl set-timezone Asia/Shanghai 2>/dev/null || ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime

echo "[1/5] 切换中科大 Ubuntu 源并安装基础依赖、Vulkan 驱动、Docker 与 Caddy..."
if [ -f /etc/apt/sources.list.d/ubuntu.sources ]; then
  sed -i "s|http://archive.ubuntu.com/ubuntu|https://mirrors.ustc.edu.cn/ubuntu|g; s|http://security.ubuntu.com/ubuntu|https://mirrors.ustc.edu.cn/ubuntu|g" /etc/apt/sources.list.d/ubuntu.sources
fi

apt-get update -qq
apt-get install -y -qq \
  curl wget aria2 git jq ca-certificates gnupg bzip2 \
  build-essential cmake ninja-build pkg-config libcurl4-openssl-dev \
  mesa-vulkan-drivers vulkan-tools libvulkan-dev glslc glslang-tools \
  python3 python3-venv python3-pip ffmpeg \
  docker.io caddy

systemctl enable --now docker caddy

echo "[2/5] 核验容器内 Vulkan 核显识别与可用显存..."
vulkaninfo --summary 2>&1 | grep -E "deviceName|driverName|driverInfo|apiVersion|deviceType|GPU" | head -n 20 || true
vulkaninfo 2>&1 | grep -A 3 "memoryHeaps\[" | head -n 16 || true

echo "[3/5] 拉取并原生编译 llama.cpp (GGML_VULKAN=ON + GGML_NATIVE=ON)..."
mkdir -p /opt/build /opt/llama-swap /opt/models
if [ ! -d /opt/build/llama.cpp/.git ]; then
  git clone --depth 1 https://github.com/ggml-org/llama.cpp.git /opt/build/llama.cpp
fi
cd /opt/build/llama.cpp
cmake -B build -G Ninja \
  -DGGML_VULKAN=ON \
  -DGGML_NATIVE=ON \
  -DBUILD_SHARED_LIBS=OFF \
  -DCMAKE_BUILD_TYPE=Release
cmake --build build -j "$(nproc)" --target llama-server llama-bench llama-cli
install -m 755 build/bin/llama-server /usr/local/bin/llama-server
install -m 755 build/bin/llama-bench /usr/local/bin/llama-bench
install -m 755 build/bin/llama-cli /usr/local/bin/llama-cli

echo "[4/5] 安装最新版 llama-swap..."
TAG=$(curl -sS https://api.github.com/repos/mostlygeek/llama-swap/releases/latest | jq -r .tag_name)
VER=${TAG#v}
URL="https://github.com/mostlygeek/llama-swap/releases/download/${TAG}/llama-swap_${VER}_linux_amd64.tar.gz"
curl -fL "$URL" | tar -xz -C /tmp
install -m 755 /tmp/llama-swap /usr/local/bin/llama-swap
rm -f /tmp/llama-swap

echo "[5/5] 最终设备与版本核验..."
/usr/local/bin/llama-server --version
GGML_VK_VISIBLE_DEVICES=0 /usr/local/bin/llama-server --list-devices
/usr/local/bin/llama-swap -version
