#!/usr/bin/env node
/**
 * 零依赖长文本 SSE 流式丝滑度 & 稳定性压测工具 (Node.js 18+)
 * 专治隐性代理缓冲（如 Caddy gzip 缓冲 SSE 导致 12 秒卡死一次）、中途断流与模型热切换超时。
 *
 * 用法示例:
 *   BASE_URL=http://192.168.1.125/v1 API_KEY=sk-igpu-xxx node scripts/sse-stress-test.mjs
 *   # 可选指定只测单个模型:
 *   MODELS=heretic/qwen4-35b BASE_URL=http://192.168.1.125/v1 API_KEY=sk-igpu-xxx node scripts/sse-stress-test.mjs
 */

const BASE_URL = (process.env.BASE_URL || 'http://192.168.1.125/v1').replace(/\/+$/, '');
const API_KEY = process.env.API_KEY || '';
const MODELS = (process.env.MODELS || 'heretic/qwen4-35b,heretic/qwen4-35b-web,heretic/gemma4-26b')
  .split(',')
  .map((s) => s.trim())
  .filter(Boolean);

if (!API_KEY) {
  console.error('请设置环境变量 API_KEY，例如: BASE_URL=http://192.168.1.125/v1 API_KEY=sk-xxx node scripts/sse-stress-test.mjs');
  process.exit(1);
}

const PROMPTS = {
  offline:
    '请详细分析 Proxmox VE 下 AMD Radeon 核显通过 Vulkan 跑大模型的内存架构与性能调优，分 5 节写约 1500 字，结尾写“测试完毕”。',
  web: '搜索一下最近开源大模型领域有哪些重磅发布，列出 3 个并简要分析，结尾写“联网测试完毕”。',
  swap: '用 5 个要点简明对比 Rust 和 Go 在网络代理开发中的优劣，结尾写“切换测试完毕”。',
};

async function runCase(model, prompt) {
  const t0 = Date.now();
  const ts = () => `${((Date.now() - t0) / 1000).toFixed(2)}s`;

  console.log(`\n================ [MODEL: ${model}] ================`);
  const res = await fetch(`${BASE_URL}/chat/completions`, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      Authorization: `Bearer ${API_KEY}`,
    },
    body: JSON.stringify({
      model,
      stream: true,
      stream_options: { include_usage: true },
      temperature: 0.7,
      messages: [{ role: 'user', content: prompt }],
    }),
  });

  const enc = res.headers.get('content-encoding') || 'none';
  console.log(`[${ts()}] HTTP ${res.status} | content-type=${res.headers.get('content-type')} | content-encoding=${enc}`);
  if (enc !== 'none') {
    console.warn(`⚠️ 警告: 检测到 SSE 响应启用了压缩 (${enc})，极易引起流式卡顿或假断流！请在反代层对 /v1/* 禁用 encode/gzip。`);
  }
  if (!res.ok) {
    throw new Error(`HTTP ${res.status}: ${(await res.text()).slice(0, 300)}`);
  }

  const reader = res.body.getReader();
  const dec = new TextDecoder();
  let buf = '';
  let content = '';
  let reasoning = '';
  let chunks = 0;
  let firstDeltaMs = null;
  let lastDeltaAt = null;
  let maxGapMs = 0;
  let finishReason = null;
  let gotDoneMarker = false;
  let usage = null;
  let timings = null;

  while (true) {
    const { value, done } = await reader.read();
    if (done) break;
    buf += dec.decode(value, { stream: true });
    const lines = buf.split(/\r?\n/);
    buf = lines.pop() ?? '';

    for (const raw of lines) {
      const line = raw.trim();
      if (!line.startsWith('data:')) continue;
      const payload = line.slice(5).trim();
      if (!payload) continue;
      if (payload === '[DONE]') {
        gotDoneMarker = true;
        continue;
      }
      const obj = JSON.parse(payload);
      const choice = obj.choices?.[0];
      const delta = choice?.delta || {};
      const c = typeof delta.content === 'string' ? delta.content : '';
      const r = typeof delta.reasoning_content === 'string' ? delta.reasoning_content : '';
      if (c || r) {
        const now = Date.now();
        if (firstDeltaMs === null) {
          firstDeltaMs = now - t0;
          console.log(`[${ts()}] 首字到达 TTFT=${firstDeltaMs}ms`);
        } else {
          const gap = now - lastDeltaAt;
          if (gap > maxGapMs) maxGapMs = gap;
        }
        lastDeltaAt = now;
        chunks++;
        content += c;
        reasoning += r;
        if (chunks % 200 === 0) {
          console.log(`[${ts()}] chunks=${chunks} content=${content.length}字 reasoning=${reasoning.length}字 maxGap=${maxGapMs}ms`);
        }
      }
      if (choice?.finish_reason) finishReason = choice.finish_reason;
      if (obj.usage) usage = obj.usage;
      if (obj.timings) timings = obj.timings;
    }
  }

  const summary = {
    model,
    contentEncoding: enc,
    totalSec: Number(((Date.now() - t0) / 1000).toFixed(2)),
    firstDeltaMs,
    maxInterTokenGapMs: maxGapMs,
    chunks,
    contentChars: content.length,
    reasoningChars: reasoning.length,
    finishReason,
    gotDoneMarker,
    tokPerSec: timings?.predicted_per_second ? Number(timings.predicted_per_second.toFixed(2)) : null,
    usage,
    tail: content.slice(-60),
    pass: gotDoneMarker && finishReason === 'stop' && enc === 'none' && maxGapMs < 3000,
  };
  console.log(JSON.stringify(summary, null, 2));
  return summary;
}

const results = [];
for (const model of MODELS) {
  const prompt = model.endsWith('-web')
    ? PROMPTS.web
    : model.includes('gemma')
      ? PROMPTS.swap
      : PROMPTS.offline;
  results.push(await runCase(model, prompt));
}

const failed = results.filter((r) => !r.pass);
console.log(`\n================ 压测总结: ${results.length - failed.length}/${results.length} 通过 ================`);
if (failed.length > 0) {
  process.exitCode = 1;
}
