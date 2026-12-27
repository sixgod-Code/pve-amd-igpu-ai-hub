# PVE + AMD 核显 52 GB 统一显存 · 全栈私有大模型实验室 (`pve-amd-igpu-ai-hub`)

> **用一台巴掌大的 64 GB AMD 迷你主机（零刻 SER6 Pro Vest · Ryzen 7 7735HS / Radeon 680M），在 Proxmox VE 非特权 LXC 容器里解锁 52 GB Vulkan 核显统一显存，完整落地「满血无审查大模型三强 + 双多模态视觉看图 + 100% 离线私有语音 + 经旁路由匿名联网 + Open WebUI」全栈方案——实测 33.74 GiB 满血模型预填充比 `\$1.26/h` 160 GB 云端至强 8581C 快 5.5 倍、吐字快 +78%，闲置 30 分钟自动回归 `4.7W` 静音待机，月费 `\$0`！**

---

## 一、实测硬核成绩单（为什么它吊打高价云机）

硬件实测平台：零刻 **SER6 Pro Vest**（AMD Ryzen 7 7735HS 8C/16T / **64 GB DDR5-4800** / Radeon 680M 12CU RDNA2 / 1 TB NVMe / **Proxmox VE 9.3.1**，Linux Kernel `7.0.14-pve` / Mesa `25.2.8` Vulkan RADV / `llama.cpp 1.2.0-dev`）。

| 模型（全层 `-ngl 99 -fa on` 跑在 Radeon 680M 核显） | 量化与体积 | Prompt 预填充 (`pp512`) | 生成速度 (`tg128`) | 对比云端/纯 CPU 实测 |
| :--- | :---: | :---: | :---: | :--- |
| **`heretic/qwen4-35b`** *(S+ 综合总冠 · 默认)* | 满血 `UD-Q4_K_XL`<br>`33.74 GiB` + 视觉 `0.84G` | **`263.11 tok/s`** | **`16.28 tok/s`** | 预填充是 **`\$1.26/h` 云端 10 核至强 8581C (`47.5 t/s`) 的 5.5 倍**；同权重吐字快 **+78%**（至强仅 `9.13 t/s`） |
| **`heretic/gemma4-26b`** *(S 级极速之王)* | QAT `UD-Q4_K_XL`<br>`13.26 GiB` + 视觉 `1.11G` | **`375.41 tok/s`** | **`25.32 tok/s`** | 预填充是 **`\$0.36/h` 云端 8 核独享 EPYC (`83.3 t/s`) 的 4.5 倍**；吐字比本机纯 CPU (`17.7 t/s`) 快 **+43%** |
| **`atomic/muse-1.5-30b`** *(A+ 工程代码 Dense)* | `Q4_K_M`<br>`15.76 GiB` | **`69.61 tok/s`** *(pp256)* | **`3.91 tok/s`** *(tg64)* | 预填充比云端 8 核 EPYC (`15.5 t/s`) 快 **4.5 倍**；吐字比本机纯 CPU (`2.63 t/s`) 快 **+49%** |
| **100% 离线私有语音网关** (`SenseVoice int8` + `Kokoro v1.1`) | `229 MB + 311 MB`<br>零外网/零日志 | **STT `77 ms`** *(热态)* | **TTS `885 ms`** *(24kHz)* | 局域网延迟 `< 0.5 ms`，比海外云端快近一倍 |
| **整机温控与能耗** | 64 GB DDR5 + 1TB NVMe | 满载 34G 推理：**`34.9 W` / `59°C`** | 30 分钟闲置自卸：**`4.7 W` / `33°C`** | 彻底静音、7×24 挂机几乎不耗电 |

> 完整对比数据与 7 阶段测试 SOP 见 [docs/BENCHMARK_AND_TESTING.md](docs/BENCHMARK_AND_TESTING.md)。

---

## 二、全栈架构与网络隔离设计

```mermaid
flowchart LR
  subgraph LAN["家庭局域网 (二层直通 <0.5ms)"]
    PC["电脑客户端 / 浏览器\nLumenChat · Cherry Studio · Open WebUI"]
    PHONE["手机语音/文字 App\n自建AI对话 · SixGod AI"]
    MAIN_GW["主路由 (192.168.1.1)\n仅服务 PVE 宿主机管理"]
    BYPASS_GW["透明代理旁路由 (192.168.1.3)\n仅服务 AI 容器匿名出海"]
  end

  subgraph PVE["Proxmox VE 9 宿主机 (192.168.1.120 · 网关 192.168.1.1)"]
    IGPU["AMD Radeon 680M\n4GB VRAM + 48GB 动态 GTT = 52GB\n/dev/dri/renderD128"]
    subgraph CT["非特权 LXC 容器 CT 125 (192.168.1.125 · 网关 192.168.1.3)"]
      CADDY["Caddy :80\nBearer 强鉴权\nAPI 禁 gzip + flush_interval -1"]
      WEBUI["Open WebUI :3000\nDocker --network host"]
      VOICE["voice-gateway :8090\nSenseVoice int8 + Kokoro v1.1\n100% 离线 · 30m 闲置自卸"]
      PROXY["websearch-proxy :8085\n原版模型纯离线直通\n-web 自动注入 SearXNG 结果"]
      SEARX["SearXNG :8888\nDocker 无追踪聚合搜索"]
      SWAP["llama-swap :8080\n按需热切 · 30m 闲置自卸"]
      LLAMA["llama-server (Vulkan+AVX2)\n-ngl 99 -fa on --reasoning-budget 1024\n支持多模态视觉 --mmproj"]
    end
  end

  PC --> CADDY
  PHONE --> CADDY
  CADDY -->|"/"| WEBUI
  CADDY -->|"/v1/audio/*"| VOICE
  CADDY -->|"/v1/*"| PROXY
  WEBUI --> PROXY
  PROXY -->|"-web 搜索"| SEARX
  SEARX -->|"匿名出海 (隐藏家宽 IP)"| BYPASS_GW
  PROXY --> SWAP --> LLAMA
  IGPU -.->|"零损耗设备直通"| LLAMA
```

### 为什么「PVE 宿主机走主路由 + 仅 AI 容器走旁路由」是最佳网络设计？
1. **宿主机稳如磐石**：PVE 宿主机本身走主路由（`192.168.1.1`）+ 国内镜像源，哪怕以后旁路由重启、升级或断电，宿主机管理面和其它直连虚拟机 100% 不受牵连。
2. **局域网零损耗直连**：你的电脑、手机与 AI 容器同在局域网二层网段，所有聊天、传图、语音流量直接走交换机直通（`< 0.5 ms`），绝不绕行旁路由。
3. **`-web` 联网搜索零家庭 IP 泄露**：只有容器内 `SearXNG` 发出的搜索请求才走旁路由出海（如干净海外代理节点），完美隐藏家庭宽带公网 IP，且 Google / DuckDuckGo / Wikipedia 秒通。
4. **为什么选非特权 LXC 而非 KVM 虚拟机做核显直通？**
   * AMD 移动 APU（7735HS / 7840HS 等）做 PCIe VFIO 直通给 KVM 虚拟机存在宿主机丢控制台、AMD Reset Bug 及内存必须静态锁死（无法弹性共享）三大痛点；
   * 非特权 LXC 直接挂载 `/dev/dri/renderD128` 跑 Mesa Vulkan RADV：**0% 性能损耗、无 Reset Bug、52 GiB 内存按需弹性共享、支持 Docker (`nesting=1`)**，是 AMD APU HomeLab 的终极形态。

---

## 三、仓库目录结构

```text
pve-amd-igpu-ai-hub/
├── README.md                              # 本文件：架构、实测与完整部署指南
├── LICENSE                                # MIT 协议
├── scripts/
│   ├── 01-pve-host-unlock-vram.sh         # Step 1 (宿主机): 解锁 48G GTT + 4G VRAM = 52G 统一显存
│   ├── 02-pve-create-lxc.sh               # Step 2 (宿主机): 一键创建非特权 LXC 并直通核显
│   ├── 03-ct-install-vulkan-and-build.sh  # Step 3 (容器内): 装 Mesa Vulkan/Docker、原生编译 llama.cpp 与 llama-swap
│   ├── 04-ct-download-models.sh           # Step 4 (容器内): 高速拉取满血无审查三强 + 双视觉 mmproj (支持直连提速自动回切)
│   ├── 05-ct-deploy-stack.sh              # Step 5 (容器内): 一键拉起全栈 6 服务并自动生成强随机 Key
│   ├── 06-verify-and-bench.sh             # Step 6 (容器内): 全链路验收 + Vulkan/CPU 跑分 + 语音闭环 + 日志巡检
│   └── sse-stress-test.mjs                # 压测工具 (PC/容器): 零依赖长文本 SSE 丝滑度压测（专抓 gzip 卡顿与断流）
├── services/
│   ├── websearch_proxy.py                 # 透明 OpenAI -web 联网代理（原版零联网直通、零日志、SSRF 防护）
│   └── voice_gateway.py                   # 100% 离线 SenseVoice int8 STT + Kokoro v1.1 TTS（闲置自动卸载）
├── configs/
│   ├── llama-swap.yaml.example            # 三强满血模型 + 视觉 mmproj + ttl 1800 自卸模板
│   ├── Caddyfile.example                  # 反代网关黄金模板（已对 /v1/* 禁 gzip 防 SSE 假死）
│   ├── searxng-settings.yml.example       # 无追踪 SearXNG 模板
│   └── systemd/                           # 3 个 systemd 托管单元文件
└── docs/
    ├── TROUBLESHOOTING.md                 # 8 大真实踩坑根因、日志证据与修复对比录
    └── BENCHMARK_AND_TESTING.md           # 完整实测数据与 7 阶段端到端测试验收 SOP
```

---

## 四、从零到一完整部署教程（保姆级）

### 前置条件
* **硬件建议**：AMD Ryzen 6000/7000/8000/AI 300 系列核显主机（RDNA2/3/3.5，支持 Vulkan 1.3+），建议 **64 GB 内存**（若为 32 GB 内存可将 `GTT_MB` 调至 `24576`，并选用 `Gemma-4-26B` / `Qwen4 IQ3_S`），至少 **120 GB 空闲 NVMe 空间**。
* **系统要求**：Proxmox VE 8.2+ 或 **PVE 9.x**（内核已加载 `amdgpu`，`/dev/dri/renderD128` 存在）。

### Step 1：PVE 宿主机解锁 52 GB 核显统一显存

默认 Linux 只允许核显使用约一半内存（~29 GiB GTT），刚好装不下 33.74 GiB 的满血 `Qwen4-35B UD-Q4_K_XL`。在 **PVE 宿主机** 上执行：

```bash
git clone https://github.com/sixgod-Code/pve-amd-igpu-ai-hub.git
cd pve-amd-igpu-ai-hub
chmod +x scripts/*.sh

# 默认解锁 48 GiB GTT (+4 GiB BIOS VRAM = 52 GiB 统一显存)，自动备份 /etc/default/grub.bak
./scripts/01-pve-host-unlock-vram.sh
reboot
```

重启后 25 秒回到宿主机核验：
```bash
cat /sys/class/drm/card*/device/mem_info_gtt_total   # 应输出 51539607552 (48 GiB)
cat /sys/class/drm/card*/device/mem_info_vram_total  # 应输出 4294967296  (4 GiB)
```

### Step 2：创建非特权 AI LXC 容器并直通核显

按你的实际网段覆盖环境变量（默认创建 `CT 125`，给足 300 GB 精简卷与 52 GiB 弹性内存上限，仅占用实际使用量）：

```bash
CTID=125 \
CT_IP="192.168.1.125/24" \
CT_GW="192.168.1.3" \
CT_DNS="192.168.1.3" \
./scripts/02-pve-create-lxc.sh
```

> 若家里没有旁路由，直接把 `CT_GW` 和 `CT_DNS` 填主路由 IP（如 `192.168.1.1`）即可。

### Step 3：进入容器安装 Mesa Vulkan、Docker 并原生编译 `llama.cpp`

进入容器（或先推 SSH 公钥再免密登录）：

```bash
pct enter 125
# 容器内拉取本仓库（或在宿主机复制进去）
apt-get update && apt-get install -y git
git clone https://github.com/sixgod-Code/pve-amd-igpu-ai-hub.git /opt/pve-amd-igpu-ai-hub
cd /opt/pve-amd-igpu-ai-hub
chmod +x scripts/*.sh

./scripts/03-ct-install-vulkan-and-build.sh
```

编译完成最后一行应清楚显示你的核显与 52 GB 可用显存：
```text
Available devices:
  Vulkan0: AMD Radeon 680M (RADV REMBRANDT) (53248 MiB, 53187 MiB free)
```

### Step 4：高速拉取满血无审查三强 + 双多模态视觉权重（约 65 GiB）

> **500M+ 家宽提速秘籍**：若容器默认网关指向旁路由代理，直接下 65 GB 模型既慢（~3 MiB/s）又浪费 VPS 流量！传入 `DIRECT_GW=主路由IP`，脚本会自动临时切主路由走 `hf-mirror.com` 跑满家宽（**实测 70–76 MiB/s，15 分钟全下完**），结束后通过 `trap EXIT` 自动恢复原旁路由网关！

```bash
# 推荐：临时切主路由直连国内镜像满速拉取，下完自动切回旁路由
DIRECT_GW="192.168.1.1" HF_BASE="https://hf-mirror.com" ./scripts/04-ct-download-models.sh

# 若在海外服务器/直连 HuggingFace 很快，直接执行：
# HF_BASE="https://huggingface.co" ./scripts/04-ct-download-models.sh
```

### Step 5：一键部署全栈服务（推理 + 语音 + 匿名联网 + WebUI + Caddy）

```bash
./scripts/05-ct-deploy-stack.sh
```

脚本会自动完成：
1. 部署 `llama-swap.service`（锁定 `GGML_VK_VISIBLE_DEVICES=0`，30 分钟闲置自动卸载）
2. 启动无追踪 `SearXNG` Docker 容器（`127.0.0.1:8888`）与 `websearch-proxy.service`（`127.0.0.1:8085`，自动挂载 `-web` 模型后缀）
3. 仅拉取 229 MB `SenseVoice int8` 与 311 MB `Kokoro v1.1`，启动 100% 离线 `voice-gateway.service`（`127.0.0.1:8090`）
4. 启动 `Open WebUI` Docker 容器（`:3000`）
5. 自动生成强随机 API Key（存放在 `/etc/caddy/.api_key`，权限 `600`）并上线已禁用 API 层 gzip 的 `Caddy` 网关（`:80`）

### Step 6：全链路自动验收与长文本 SSE 丝滑度压测

1. **容器内一键验收**（服务状态、401 鉴权、6 模型发现、出口 IP、SearXNG 搜网、离线语音 TTS→STT 往返、底层日志 0 报错）：
   ```bash
   ./scripts/06-verify-and-bench.sh
   # 如需附加跑一次 Vulkan vs CPU 速度对比：
   # RUN_BENCH=1 ./scripts/06-verify-and-bench.sh
   ```
2. **从你的电脑（Windows/macOS/Linux，Node.js 18+）运行长文本 SSE 丝滑度压测**（验证跨网段零卡顿、零断流、热切换模型）：
   ```bash
   # 先在容器里查一下自动生成的 API Key: cat /etc/caddy/.api_key
   BASE_URL="http://192.168.1.125/v1" API_KEY="sk-igpu-你的密钥" node scripts/sse-stress-test.mjs
   ```
   合格标准：`contentEncoding === "none"`、`gotDoneMarker === true`、`finishReason === "stop"`、`maxInterTokenGapMs < 500ms`。

---

## 五、客户端接入与外网安全回连建议

### 1. 局域网开箱即用
* **网页端 Open WebUI**：浏览器打开 `http://192.168.1.125`，首次进入自行注册本地管理员，已自动发现全部 6 个模型（支持直接拖图识图）。
* **电脑/手机 OpenAI 客户端**（LumenChat / Cherry Studio / ChatBox / SillyTavern / [自建AI对话](https://github.com/sixgod-Code/self-ai-chat)）：
  * **Base URL**：`http://192.168.1.125/v1`
  * **API Key**：容器内 `/etc/caddy/.api_key`
  * **语音接口**（同域同 Key）：`POST /v1/audio/transcriptions`、`POST /v1/audio/speech`、`GET /v1/audio/voices`

### 2. 出门外网安全回连（两种主流方案）
* **方案 A（推荐 · 零公网暴露面）**：在容器内安装 `Tailscale` 或用主路由自带的 `WireGuard VPN`，手机/笔记本在外面一键连回内网 `192.168.1.125`，公网不开任何端口。
* **方案 B（家里有公网 IP + DDNS · 最省事）**：在主路由将高位端口（如 `48443 → 192.168.1.125:443`）做 DNAT 映射，把 `Caddyfile` 里的 `:80` 改为 `your-ddns.example.com:443` 让 Caddy 自动签发 Let's Encrypt HTTPS 证书，配合强制 Bearer Key 鉴权即可在外网走家庭宽带上行直接聊天与语音通话。

---

## 六、真实踩坑与排障速览（必看！）

本次实装与压测中完整排查并根治了 **8 个极具代表性的隐藏大坑**，详见完整诊断录 [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md)：

1. **Caddy 全局 `encode zstd gzip` 导致回答一半卡死 13 秒甚至误判断流 (`broken pipe`)** → 仅对静态网页启用压缩，对 `/v1/*` 和 `/v1/audio/*` 彻底禁压缩后，首字从 `17.6s` 降至 **`1.93s`**，最大 token 间隔从 `12,800ms` 降至 **`277ms`**！
2. **AMD 核显默认 GTT 仅 ~29 GiB 放不下 34 GiB 满血模型** → GRUB 写入 `amdgpu.gttsize` + `ttm.pages_limit` + `ttm.page_pool_size` 解锁 52 GiB 动态显存。
3. **新一代推理模型无限制思考烧干 token 输出 0 字（Over-Thinking Burn）** → 必须强制加 `--reasoning-budget 1024`。
4. **容器走旁路由拉 65 GB 模型慢且费流量** → 下载脚本自动临时切主路由走国内镜像飙至 `76 MiB/s` 后自动复原。
5. **`websearch-proxy` 的 `SEARXNG_URL` 多写 `/search` 导致静默 404** → 正确值为 `http://127.0.0.1:8888`。
6. **`SearXNG` 新版容器端口变为 `8080` 且校验 `X-Forwarded-For`** → 端口映射 `127.0.0.1:8888:8080` + 代理补齐头 + 禁用限速引擎。
7. **客户端运行中直接改磁盘 `config.json` 被内存旧状态覆盖** → 通过活体 API `PUT /api/config` 或停服后修改。
8. **`SenseVoice` 官方归档 1 GB 含冗余 fp32 模型** → 精准单拉 229 MB `model.int8.onnx` 省时省空间。

---

## 七、日常运维速查

```bash
# 查看全栈 4 服务 + 2 容器状态
systemctl status llama-swap websearch-proxy voice-gateway caddy --no-pager
docker ps

# 查看最近错误日志（正常应为 -- No entries --）
journalctl -u llama-swap -u websearch-proxy -u voice-gateway -u caddy -p err --since "1 hour ago" --no-pager

# 在 PVE 宿主机查看核显温度、整机功耗与薄池磁盘占用
sensors | grep -E "edge|PPT|Tctl|Composite"
lvs -o lv_name,vg_name,lv_size,data_percent
```
