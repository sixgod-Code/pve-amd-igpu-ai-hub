# 性能基准实测数据与 7 阶段端到端测试验收手册 (`BENCHMARK_AND_TESTING.md`)

> 本文提供完整的硬件基准实测对照数据，以及一套可直接复用的 **7 阶段上线验收 SOP**，确保部署后的私有 AI 节点在性能、隐私、稳定性与流式体验上全部达标。

---

## 一、核心基准测试数据（同一批 GGUF 权重横向对照）

### 1.1 本机 Radeon 680M Vulkan (`-ngl 99 -fa 1`) vs 本机 Ryzen 7 7735HS 纯 CPU (`-ngl 0 -t 8 -fa 1`)

测试命令：`llama-bench -p 512 -n 128 -fa 1`（`Muse-30B` 使用 `-p 256 -n 64`），软件版本 `llama.cpp 1.2.0-dev (3aac6b7)` + Mesa `25.2.8` RADV (`uma: 1 | rebar: 1 | fp16: 1 | int dot: 1`)。

| 模型与量化 | 体积 | 后端 | Prompt 预填充 (`pp`) | Token 生成 (`tg`) | Vulkan 相对纯 CPU 提升 |
| :--- | :---: | :--- | :---: | :---: | :--- |
| **`heretic/qwen4-35b`** (`UD-Q4_K_XL`) | `33.74 GiB` | **Radeon 680M Vulkan** | **`263.11 ± 3.94 t/s`** | **`16.28 ± 0.01 t/s`** | 满血全层核显运行，首字极快 |
| **`heretic/gemma4-26b`** (`UD-Q4_K_XL`) | `13.26 GiB` | **Radeon 680M Vulkan** | **`375.41 ± 0.97 t/s`** | **`25.32 ± 0.31 t/s`** | 预填充 **+33.4%**，生成 **+43.1%** |
| `heretic/gemma4-26b` (`UD-Q4_K_XL`) | `13.26 GiB` | 7735HS 纯 CPU (`-t 8`) | `281.36 ± 3.02 t/s` | `17.70 ± 0.30 t/s` | 基准对照 |
| **`atomic/muse-1.5-30b`** (`Q4_K_M`) | `15.76 GiB` | **Radeon 680M Vulkan** | **`69.61 ± 0.00 t/s`** | **`3.91 ± 0.00 t/s`** | 预填充 **+47.6%**，生成 **+48.7%** |
| `atomic/muse-1.5-30b` (`Q4_K_M`) | `15.76 GiB` | 7735HS 纯 CPU (`-t 8`) | `47.15 ± 0.00 t/s` | `2.63 ± 0.00 t/s` | 基准对照 |

### 1.2 对比高价云端纯 CPU 机型实测

| 对比维度 | 本地零刻 SER6 Pro Vest (`\$0/月`) | 云端旗舰 10C 至强 8581C (`\$1.26/h`) | 云端均衡 8C 独享 EPYC (`\$0.36/h`) |
| :--- | :---: | :---: | :---: |
| **可用内存 / 显存** | 64 GB DDR5（52 GB 核显统一显存） | 160 GB DDR5 (纯 CPU AVX-512+AMX) | 32 GB RAM (纯 CPU AVX2) |
| **`heretic/qwen4-35b` 满血 `UD-Q4_K_XL`** | **`263.1 / 16.3 t/s`** *(满血+视觉)* | `47.5 / 9.1 t/s` | 装不下（被迫降级 `IQ3_S` `14.7 t/s`） |
| **`heretic/gemma4-26b` `UD-Q4_K_XL`** | **`375.4 / 25.3 t/s`** *(含视觉)* | — | `83.3 / 23.9 t/s` |
| **局域网延迟 / 离线语音热态** | `< 0.5 ms` · STT `77ms` / TTS `885ms` | 跨境 RTT `50–150 ms` | STT `143ms` / TTS `1132ms` |
| **功耗与静音** | 满载 `34.9 W` / 闲置 `4.7 W` | 云端按小时计费 | 云端按小时计费 |

---

## 二、7 阶段完整测试与验收流程（SOP）

每次全新部署或大版本升级后，建议按以下 7 个阶段完整验收：

### 阶段 1：宿主机大显存与容器直通核验
```bash
# PVE 宿主机执行
cat /sys/class/drm/card*/device/mem_info_gtt_total   # 期望 51539607552 (48 GiB)
cat /sys/class/drm/card*/device/mem_info_vram_total  # 期望 4294967296  (4 GiB)

# LXC 容器内执行
ls -la /dev/dri/renderD128
GGML_VK_VISIBLE_DEVICES=0 /usr/local/bin/llama-server --list-devices
# 期望包含: Vulkan0: AMD Radeon 680M (RADV REMBRANDT) (53248 MiB, ...)
```

### 阶段 2：全栈服务与安全鉴权守卫检查
运行容器内一键巡检脚本 `scripts/06-verify-and-bench.sh`，核验：
* 4 个 systemd 服务（`llama-swap`、`websearch-proxy`、`voice-gateway`、`caddy`）全部 `active`；
* 2 个 Docker 容器（`open-webui`、`searxng`）均为 `Up` / `healthy`；
* 未携带 `Authorization: Bearer <KEY>` 请求 `/v1/models` 与 `/v1/audio/health` **必须严格返回 `401`**；
* 携带合法 Key 请求 `/v1/models` 返回全部 **6 个模型**（3 离线 + 3 `-web`）。

### 阶段 3：匿名出海链路与隐私边界验证
```bash
# 确认容器对外 IP 为旁路由海外代理节点，绝非家庭宽带真实公网 IP
curl -sS https://api.ipify.org

# 确认 SearXNG 本地 JSON 搜索直出国际结果
curl -sS -H "X-Forwarded-For: 127.0.0.1" -H "X-Real-IP: 127.0.0.1" \
  "http://127.0.0.1:8888/search?q=Proxmox+Vulkan&format=json" | jq '.results | length'
```

### 阶段 4：100% 离线私有语音往返测试（TTS → STT）
`scripts/06-verify-and-bench.sh` 自动执行两轮（冷启动 + 热态）：
* 请求 `/v1/audio/speech` 将中文句子合成为 24kHz PCM16 WAV；
* 立即将该 WAV 上传 `/v1/audio/transcriptions` 转写回文字；
* 验收标准：热态 **TTS `< 1,200 ms`**、**STT `< 150 ms`**，文字识别语义一致且磁盘零音频/文本日志残留。

### 阶段 5：跨主机长文本 SSE 流式丝滑度与热切换压测
在日常使用的电脑端执行 `scripts/sse-stress-test.mjs`（连续跑离线超长文 + `-web` 匿名联网 + 热切模型三连测试）：

```bash
BASE_URL="http://192.168.1.125/v1" API_KEY="sk-igpu-你的密钥" node scripts/sse-stress-test.mjs
```

本次实际验收通过指标（修复 Caddy SSE gzip 后）：

| 压测项 | 模型 | 首字延迟 (`TTFT`) | 最大单次卡顿 (`maxGap`) | 输出总量 / 耗时 | 实测速度 | 验收 |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: |
| **超长文稳定性** | `heretic/qwen4-35b` | `1.93 s` | **`277 ms`** | `7,662 字` (`3,351 tok` / 209.8s) | `16.1 tok/s` | ✅ PASS |
| **匿名实时联网** | `heretic/qwen4-35b-web` | `12.4 s` *(含搜网)* | **`121 ms`** | `2,017 字` (`869 tok` / 66.5s) | `16.1 tok/s` | ✅ PASS |
| **热切换模型** | `heretic/gemma4-26b` | `12.8 s` *(卸34G+载14G)* | **`250 ms`** | `3,799 字` (`1,300 tok` / 67.7s) | `23.6 tok/s` | ✅ PASS |

### 阶段 6：温控、功耗与闲置自动卸载检查
```bash
# PVE 宿主机检查满载与闲置回落
sensors | grep -E "edge|PPT|Tctl|Composite"
# 验收标准：满载推理温度 < 75°C、PPT ~35-45W；停止对话 30 分钟后模型自动卸载，回归 ~4.7-6W、~35°C。
```

### 阶段 7：底层零报错巡检
```bash
# 容器内检查四大核心服务错误日志
journalctl -u llama-swap -u websearch-proxy -u voice-gateway -u caddy -p err --since "1 hour ago" --no-pager
# 期望输出: -- No entries --

# 宿主机检查内核有无 GPU reset 或 OOM
dmesg -T | grep -iE "amdgpu.*(reset|timeout|fault)|oom|killed" | tail -n 20
# 期望无运行期异常记录
```
