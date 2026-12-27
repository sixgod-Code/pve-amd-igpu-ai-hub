# 实战踩坑与深度排障录 (`TROUBLESHOOTING.md`)

> 本文完整记录本次在 **Proxmox VE 9 + AMD Ryzen 7 7735HS (Radeon 680M) + 64 GB DDR5** 部署与压测全过程中遇到的 **8 个真实问题**，均附原始报错日志、底层根因分析、精准修复命令及修复前后实测对照。

---

## 坑 1：客户端显示“回答到一半卡住/断掉”，Caddy 报 `write: broken pipe`（最隐蔽！）

### 现象与日志证据
* 用户在电脑端 `LumenChat` 连续两次测试，回复分别到 ~1,800 字和 ~2,200 字处中断，前端显示 `status=aborted` 且无错误提示。
* 排查宿主机 `dmesg`：零 GPU Reset、零 OOM；`llama-server` PID 未变、槽位 `is_processing: false`，说明底层模型并未崩溃。
* 排查 `CT 125` 日志抓到两条同步记录：
  ```text
  caddy:      {"level":"error","logger":"http.handlers.reverse_proxy","msg":"aborting with incomplete response","error":"write tcp 192.168.1.125:80->192.168.1.20:53710: write: broken pipe"}
  llama-swap: [INFO] <heretic/qwen4-35b> recovered from upstream disconnection during streaming
  ```
* 使用逐块时间戳脚本 `scripts/sse-stress-test.mjs` 直连抓包后真相大白：
  ```text
  HTTP 200 { 'content-encoding': 'gzip', 'content-type': 'text/event-stream; charset=utf-8' }
  [17.6s] chunks=49   (首字整整干等 17.6 秒！)
  [85.3s] chunks=1005 content=961
  [98.1s] chunks=1209 content=1371  (+12.8s 才一口气吐出 204 个 chunks！)
  [110.7s] chunks=1414 content=1755 (+12.6s 才吐下一批！)
  ```

### 根因
`Caddyfile` 顶层写了全局 `encode zstd gzip`，Node.js (`undici` fetch) 默认会带 `Accept-Encoding: br, gzip, deflate` 请求头，导致 Caddy 强行把本该逐 token 实时推送的 `text/event-stream` SSE 流攒进 gzip 压缩缓冲窗口（每攒够 ~64 KB / 204 个 SSE event，约 **12.7 秒**才冲刷一次）！页面表现就是“写几行彻底冻住十几秒”，极易让用户以为断流而触发刷新/中止，进而丢失缓冲区里的后半段内容。

### 修复方案
将 `encode zstd gzip` 从顶层移出，**仅放到 Open WebUI 静态网页的 `handle` 块中**；对 `/v1/*` 与 `/v1/audio/*` 彻底禁用压缩，并加 `flush_interval -1` 与 `read_timeout 0 / write_timeout 0`（见 `configs/Caddyfile.example`）。

### 修复前后实测对比（穿透客户端全链路）
| 指标 | 修复前（全局 gzip） | 修复后（API 禁 gzip） |
| :--- | :---: | :---: |
| 首字延迟 (`TTFT`) | `17,600 ms` | **`1,931 ms`** *(快 9 倍)* |
| 最大单次 token 停顿 | `12,800 ms` | **`277 ms`** *(快 46 倍)* |
| 超长文 7,662 字 / 210s 稳定性 | 频繁假死/触发中止 | **100% 丝滑完整收尾 (`finish=stop`)** |

---

## 坑 2：AMD 64 GB 核显默认仅认 ~29 GiB GTT，装不下 33.74 GiB 满血模型

### 现象
64 GB 物理内存机器上，Linux `amdgpu` + `ttm` 默认将核显可用 GTT 限制在系统内存约 50%（`mem_info_gtt_total = 31461564416` ≈ 29.3 GiB），加上 4 GiB BIOS VRAM 总计 33.3 GiB，刚好放不下 33.74 GiB 的 `Qwen4-35B UD-Q4_K_XL` + 32K KV Cache。

### 修复方案
在 PVE 宿主机 `/etc/default/grub` 的 `GRUB_CMDLINE_LINUX_DEFAULT` 中追加三个参数并 `update-grub && reboot`（已封装至 `scripts/01-pve-host-unlock-vram.sh`）：
```text
amdgpu.gttsize=49152 ttm.pages_limit=12582912 ttm.page_pool_size=12582912
```
重启后 `llama-server --list-devices` 实测识别 **`53,248 MiB`（52.00 GiB）**，且 GTT 为按需动态分配，不跑模型时 0 占用，不抢宿主机与其他 VM 内存。

---

## 坑 3：Vulkan 设备列表含 `llvmpipe` 软件光栅，未锁定设备可能误用软解

### 现象
容器内 `vulkaninfo --summary` 同时暴露 `GPU0: AMD Radeon 680M (RADV REMBRANDT)` 与 `GPU1: llvmpipe (CPU)`。

### 修复方案
在 `llama-swap.service` 中显式设置 `Environment=GGML_VK_VISIBLE_DEVICES=0`，彻底屏蔽软件光栅设备，确保 100% 走真实硬件核显。

---

## 坑 4：新一代推理模型无限制思考烧干 `max_tokens` 导致正文 0 字

### 现象
在前期评测中，未加思考预算时 `Gemma-4-26B` 与 `Qwen4-35B` 多次把全部 `2048+` 输出 token 耗尽在 `<think>` 推理链里，最终正文输出 **0 字**（看似“假死/空回复”）。

### 修复方案
在 `llama-swap` 宏参数中统一强制启用 **`--reasoning-budget 1024`**（复杂代码场景可按需放宽到 `2048`），有效正文产出率从 ~44% 直接提升至 **100%**，同时保留高逻辑准确率。

---

## 坑 5：容器走旁路由拉取 65 GB 模型仅 `3.2 MiB/s` 且白耗代理流量

### 现象
AI 容器网关指向旁路由后，直接从 `huggingface.co` 拉取 65 GB 权重速度仅 `3.2 MiB/s`（需 6 小时），且白白消耗海外 VPS 流量配额。

### 修复方案
在 `scripts/04-ct-download-models.sh` 中支持传入 `DIRECT_GW=主路由IP` 与 `HF_BASE=https://hf-mirror.com`：脚本自动临时切换默认路由跑满国内 500M 宽带直连（**实测 70–76 MiB/s，约 15 分钟全部下完**），完成后通过 `trap EXIT` 无论成功与否都自动复原原旁路由网关与 DNS。

---

## 坑 6：`websearch-proxy` 联网版提问未注入搜索结果（静默跳过）

### 现象
测试 `heretic/qwen4-35b-web` 时，`prompt_tokens` 仅 `128`，模型回答“未检索到信息”，但单独 `curl http://127.0.0.1:8888/search` 正常返回结果。

### 根因与修复
`websearch_proxy.py` 代码内部会自动拼接 `/search`（`f"{SEARXNG_URL}/search"`），若 systemd 环境变量误写成 `SEARXNG_URL=http://127.0.0.1:8888/search`，实际请求就变成 `/search/search` 触发 404，代理捕获异常后降级为无搜索结果。
修正为 `SEARXNG_URL=http://127.0.0.1:8888` 并 `systemctl restart websearch-proxy` 后，`prompt_tokens` 立刻升至 `811–1,356`，精准注入最新搜索摘要。

---

## 坑 7：`SearXNG` 新版容器端口、真实 IP 头与引擎超时问题

### 现象与修复
1. 新版 `searxng/searxng:latest` 容器内部监听 **`8080`**（非 8888），必须用 `-p 127.0.0.1:8888:8080`。
2. 直接请求 JSON API 若缺少 `X-Forwarded-For` 会报错，已在 `websearch_proxy.py` 中统一注入 `X-Forwarded-For: 127.0.0.1` 与 `X-Real-IP: 127.0.0.1`。
3. 在 `configs/searxng-settings.yml.example` 中补充 `general.contact_url`（避免 Wikipedia/Wikidata 告警）并禁用易触发限流拖慢响应的 `brave` 与 `baidu`，实测中文/英文搜索响应稳定在 `< 1 秒`。

---

## 坑 8：直接修改客户端磁盘 `config.json` 后重启仍只看到旧节点

### 现象与根因
以 `LumenChat` 为例，其后台 `server.mjs` 常驻在 `:3842` 且浏览器页签一直开着；直接修改磁盘 `data/config.json` 后，已打开的浏览器页签触发一次自动保存就会把内存里的旧配置重新写回磁盘覆盖掉。

### 修复方案
修改前要么先停止客户端后台进程，要么直接通过运行中的接口 `PUT http://127.0.0.1:3842/api/config` 同步刷新内存与磁盘，再用 `GET /api/export` 核验生效后在浏览器按 `F5` 刷新。

---

## 坑 9：多轮 `-web` 对话每次都要重算全部历史上下文（KV Cache 前缀击穿！）

### 现象与根因
连续 10 轮 `-web` 对话到第 10 轮（`promptTokens = 12,697`）时，首字等待高达 `63 秒`。原因是初版 `websearch_proxy.py` 每轮都把动态联网结果改写进最开头的 `messages[0]`（System Prompt），导致整个对话前缀哈希每轮全变，彻底打穿 `llama-server` 的 KV Cache，被迫从头重算全部历史上下文！

### 修复方案
在 `services/websearch_proxy.py` 中改为将搜索结果追加到**最后一条 `user` 消息**（同时兼容纯文本 `str` 与多模态图片 `list` 结构），使前 `N-1` 轮对话前缀保持字节级 100% 不变，直接命中 `llama-server` 的 `cache_n` 复用，多轮 `-web` 首字延迟骤降 **5–10 倍**！

---

## 坑 10：`SearXNG` 容器日志明文泄露搜索词 & 失效引擎拖慢 10 秒

### 现象与根因
1. 当 `google` 报 403 或 `google cse` / `wikidata` 超时 10 秒时，`SearXNG` 会把包含用户中文查询词的完整 URL 打印到 Docker 默认 `json-file` 日志里，造成隐私残留且每次搜索白等 5–10 秒。
2. 未配置 `/etc/docker/daemon.json` 日志轮转上限。

### 修复方案
1. 启动 `searxng` 容器时强制加 **`--log-driver none`**（彻底零搜索日志落盘），并在 `settings.yml` 中禁用 `google` / `google cse` / `wikidata` / `brave` / `baidu`，将 `request_timeout` 收紧到 `3.5s`。
2. 配置 `/etc/docker/daemon.json` 限制其他容器日志为 `20m × 3`。

---

## 坑 11：`voice-gateway` 闲置卸载后 RSS 仍占 817 MB & Ubuntu LXC `rsyslogd` 刷爆 PVE `dmesg`

### 现象与根因
1. `voice-gateway` 闲置 30 分钟后虽已销毁 Python 引用，但 glibc/ONNX Runtime 不会自动归还大块 C++ 堆给内核，且 `ru_maxrss` 只显示历史最高水位。
2. Ubuntu 24.04 LXC 模板自带的冗余 `rsyslogd` 与 Proxmox AppArmor 冲突，每秒向宿主机 `dmesg` 刷出数十条 `apparmor="DENIED" ... profile="rsyslogd"`。
3. `Open WebUI` 默认 `--network host` 监听 `0.0.0.0:3000` 绕过 Caddy，且启动时外联 HF Hub。

### 修复方案
1. `services/voice_gateway.py` 在 `gc.collect()` 后增加 `ctypes.CDLL("libc.so.6").malloc_trim(0)` 强制归还物理内存，并将 `/v1/audio/health` 改为读 `/proc/self/statm` 实时 RSS。
2. 容器内停用 `rsyslog` 与 `postfix`，清理失败单元 `proxmox-regenerate-snakeoil.service`。
3. `Open WebUI` 增加 `-e HOST=127.0.0.1 -e ENABLE_VERSION_UPDATE_CHECK=false -e HF_HUB_OFFLINE=1 -e CORS_ALLOW_ORIGIN=...`，对外仅暴露 `:80` 与 `:22`。
