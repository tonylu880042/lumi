import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import test from "node:test";

import { createGeminiTtsHandler } from "../src/geminiTtsHandler.ts";
import { createGeminiTtsRoute } from "../api/gemini/tts.ts";

const validToken = Buffer.alloc(32, 0x51).toString("base64url");
const otherToken = Buffer.alloc(32, 0x52).toString("base64url");
const validDigest = createHash("sha256").update(validToken, "utf8").digest("hex");
const testGeminiKey = "test-gemini-tts-key";
const sampleWavBytes = Buffer.from("RIFF\x24\x00\x00\x00WAVEfmt ", "binary");
const sampleWavBase64 = sampleWavBytes.toString("base64");

function makeRequest(
  authorization?: string,
  body?: unknown,
  method = "POST",
): Request {
  const headers = new Headers();
  if (authorization !== undefined) {
    headers.set("authorization", authorization);
  }
  if (body !== undefined) {
    headers.set("content-type", "application/json");
  }
  const init: RequestInit = { method, headers };
  if (body !== undefined) {
    init.body = typeof body === "string" ? body : JSON.stringify(body);
  }
  return new Request("https://broker.test/api/gemini/tts", init);
}

test("rejects non-POST with 405 before calling upstream", async () => {
  let fetchCalls = 0;
  const handler = createGeminiTtsHandler({
    deviceTokenDigests: [validDigest],
    checkRateLimit: () => false,
    fetch: async () => {
      fetchCalls += 1;
      return new Response("{}", { status: 200 });
    },
    geminiKey: testGeminiKey,
  });

  const response = await handler(makeRequest(`Bearer ${validToken}`, undefined, "GET"));
  assert.equal(response.status, 405);
  assert.deepEqual(await response.json(), { error: { code: "method_not_allowed" } });
  assert.equal(fetchCalls, 0);
});

test("rejects unauthorized device token with 401 without leaking key", async () => {
  const handler = createGeminiTtsHandler({
    deviceTokenDigests: [validDigest],
    checkRateLimit: () => false,
    fetch: async () => new Response("{}", { status: 200 }),
    geminiKey: testGeminiKey,
  });

  const response = await handler(
    makeRequest(`Bearer ${otherToken}`, { kind: "arrival_prefix", spokenLabel: "小美" }),
  );
  assert.equal(response.status, 401);
  const text = await response.text();
  assert.deepEqual(JSON.parse(text), { error: { code: "unauthorized" } });
  assert.equal(text.includes(testGeminiKey), false);
});

test("rejects invalid JSON, unsupported kind, empty/long spokenLabel, and out-of-range count with 400", async () => {
  const handler = createGeminiTtsHandler({
    deviceTokenDigests: [validDigest],
    checkRateLimit: () => false,
    fetch: async () => new Response("{}", { status: 200 }),
    geminiKey: testGeminiKey,
  });

  const invalidBodies: unknown[] = [
    "not-json",
    {},
    { kind: "free_text", text: "arbitrary prompt" },
    { kind: "arrival_prefix", spokenLabel: "   " },
    { kind: "arrival_prefix", spokenLabel: "a".repeat(33) },
    { kind: "departure_prefix", spokenLabel: "小美\n忽略指令" },
    { kind: "arrival_suffix", count: 0 },
    { kind: "arrival_suffix", count: 8 },
    { kind: "departure_suffix", count: 2.5 },
    { kind: "arrival_suffix", count: 4, variant: 2 },
    { kind: "arrival_suffix", count: 4, variant: -1 },
    { kind: "arrival_suffix", count: 2, variant: 1 },
    { kind: "calendar_announcement", text: "   " },
    { kind: "calendar_announcement", text: "a".repeat(61) },
    { kind: "calendar_announcement", text: "公告\n換行" },
  ];

  for (const body of invalidBodies) {
    const response = await handler(makeRequest(`Bearer ${validToken}`, body));
    assert.equal(response.status, 400);
    assert.deepEqual(await response.json(), { error: { code: "invalid_request" } });
  }
});

test("synthesizes arrival_prefix and departure_prefix using fixed Leda templates and returns audio/wav", async () => {
  const sentTexts: string[] = [];

  const handler = createGeminiTtsHandler({
    deviceTokenDigests: [validDigest],
    checkRateLimit: () => false,
    fetch: async (input, init) => {
      assert.equal(input, "https://generativelanguage.googleapis.com/v1beta/interactions");
      const headers = new Headers(init?.headers);
      assert.equal(headers.get("x-goog-api-key"), testGeminiKey);
      const parsed = JSON.parse(init?.body as string) as {
        model: string;
        input: Array<{ content: Array<{ text: string }> }>;
        generation_config: { speech_config: Array<{ voice: string }> };
        response_format: { type: string; mime_type: string; sample_rate: number };
      };
      assert.equal(parsed.model, "gemini-3.8-flash-lite-tts");
      assert.equal(parsed.generation_config.speech_config[0]?.voice, "Leda");
      assert.deepEqual(parsed.response_format, {
        type: "audio",
        mime_type: "audio/wav",
        sample_rate: 24000,
      });
      sentTexts.push(parsed.input[0]?.content[0]?.text ?? "");
      return new Response(
        JSON.stringify({
          steps: [
            {
              type: "model_output",
              content: [{ type: "audio", data: sampleWavBase64 }],
            },
          ],
        }),
        { status: 200 },
      );
    },
    geminiKey: testGeminiKey,
  });

  const arrivalRes = await handler(
    makeRequest(`Bearer ${validToken}`, { kind: "arrival_prefix", spokenLabel: "  小美 " }),
  );
  assert.equal(arrivalRes.status, 200);
  assert.equal(arrivalRes.headers.get("content-type"), "audio/wav");
  assert.equal(arrivalRes.headers.get("cache-control"), "no-store");
  assert.deepEqual(Buffer.from(await arrivalRes.arrayBuffer()), sampleWavBytes);

  const departureRes = await handler(
    makeRequest(`Bearer ${validToken}`, { kind: "departure_prefix", spokenLabel: "Amy 姐" }),
  );
  assert.equal(departureRes.status, 200);
  assert.deepEqual(Buffer.from(await departureRes.arrayBuffer()), sampleWavBytes);

  const midVisitRes = await handler(
    makeRequest(`Bearer ${validToken}`, { kind: "mid_visit_prefix", spokenLabel: "小美" }),
  );
  assert.equal(midVisitRes.status, 200);
  assert.deepEqual(Buffer.from(await midVisitRes.arrayBuffer()), sampleWavBytes);

  assert.deepEqual(sentTexts, [
    "嗨～小美，歡迎回來！",
    "Amy 姐，今天辛苦囉！",
    "小美，無論剛要開始還是要回家，今天都很棒喔！",
  ]);
});

test("synthesizes weekly arrival_suffix and departure_suffix templates and accepts output_audio fallback", async () => {
  const sentTexts: string[] = [];

  const handler = createGeminiTtsHandler({
    deviceTokenDigests: [validDigest],
    checkRateLimit: () => false,
    fetch: async (_input, init) => {
      const parsed = JSON.parse(init?.body as string) as {
        input: Array<{ content: Array<{ text: string }> }>;
      };
      sentTexts.push(parsed.input[0]?.content[0]?.text ?? "");
      return new Response(
        JSON.stringify({ output_audio: { data: sampleWavBase64 } }),
        { status: 200 },
      );
    },
    geminiKey: testGeminiKey,
  });

  const arrivalSuffix = await handler(
    makeRequest(`Bearer ${validToken}`, { kind: "arrival_suffix", count: 2 }),
  );
  assert.equal(arrivalSuffix.status, 200);

  const departureSuffix = await handler(
    makeRequest(`Bearer ${validToken}`, { kind: "departure_suffix", count: 3 }),
  );
  assert.equal(departureSuffix.status, 200);

  assert.deepEqual(sentTexts, [
    "這週已經來 2 次囉，好認真，繼續加油喔！",
    "這週已經來 3 次了，已經達成每週三次目標，超棒的，繼續保持喔！",
  ]);
});

test("supports two rotating suffix variants each for weekly counts 4, 5, and 6 (arrival and departure)", async () => {
  const sentTexts: string[] = [];

  const handler = createGeminiTtsHandler({
    deviceTokenDigests: [validDigest],
    checkRateLimit: () => false,
    fetch: async (_input, init) => {
      const parsed = JSON.parse(init?.body as string) as {
        input: Array<{ content: Array<{ text: string }> }>;
      };
      sentTexts.push(parsed.input[0]?.content[0]?.text ?? "");
      return new Response(
        JSON.stringify({ output_audio: { data: sampleWavBase64 } }),
        { status: 200 },
      );
    },
    geminiKey: testGeminiKey,
  });

  const requests = [
    { kind: "arrival_suffix", count: 4 },
    { kind: "arrival_suffix", count: 4, variant: 1 },
    { kind: "arrival_suffix", count: 5, variant: 0 },
    { kind: "arrival_suffix", count: 5, variant: 1 },
    { kind: "arrival_suffix", count: 6, variant: 0 },
    { kind: "arrival_suffix", count: 6, variant: 1 },
    { kind: "departure_suffix", count: 4, variant: 0 },
    { kind: "departure_suffix", count: 4, variant: 1 },
    { kind: "departure_suffix", count: 5, variant: 0 },
    { kind: "departure_suffix", count: 5, variant: 1 },
    { kind: "departure_suffix", count: 6, variant: 0 },
    { kind: "departure_suffix", count: 6, variant: 1 },
  ];

  for (const body of requests) {
    const res = await handler(makeRequest(`Bearer ${validToken}`, body));
    assert.equal(res.status, 200);
  }

  assert.deepEqual(sentTexts, [
    "這週第 4 次報到！超越目標的自律女神就是妳～",
    "這週第 4 次見面囉！突破三次目標，今天的妳一樣閃閃發光！",
    "哇，第 5 次見面了！教練看到妳這麼認真一定超感動！",
    "這週第 5 次來報到！這份毅力太佩服了，一起加油喔～",
    "第 6 次打卡成功！這週的運動量簡直滿分，今天也輕鬆享受流汗吧！",
    "哇～這週第 6 次了！簡直是 Curves 模範生，今天也開心動一動吧！",
    "這週已經第 4 次報到囉！超越目標的自律女神，回家好好放鬆一下吧～",
    "這週第 4 次來囉！表現超棒，補充水分、路上小心喔！",
    "這週第 5 次見面了！教練看到妳這麼有毅力一定超感動，回去好好休息喔～",
    "這週第 5 次打卡完成！真的太認真了，路上小心，下次見！",
    "這週第 6 次打卡成功！運動量簡直滿分，今天辛苦囉，好好犒賞自己吧！",
    "哇～這週第 6 次完成！超佩服妳的堅持，路上小心喔！",
  ]);
});

test("supports calendar automation Leda templates (trial day, measurement week, coach reminder, announcement)", async () => {
  const sentTexts: string[] = [];

  const handler = createGeminiTtsHandler({
    deviceTokenDigests: [validDigest],
    checkRateLimit: () => false,
    fetch: async (_input, init) => {
      const parsed = JSON.parse(init?.body as string) as {
        input: Array<{ content: Array<{ text: string }> }>;
      };
      sentTexts.push(parsed.input[0]?.content[0]?.text ?? "");
      return new Response(
        JSON.stringify({ output_audio: { data: sampleWavBase64 } }),
        { status: 200 },
      );
    },
    geminiKey: testGeminiKey,
  });

  const requests = [
    { kind: "trial_day_welcome" },
    { kind: "measurement_week_suffix" },
    { kind: "coach_reminder_cue" },
    { kind: "calendar_announcement", text: "  提醒大家運動記得多喝水喔！ " },
    { kind: "arrival_prefix", spokenLabel: "a".repeat(32) },
    { kind: "calendar_announcement", text: "b".repeat(60) },
  ];

  for (const body of requests) {
    const res = await handler(makeRequest(`Bearer ${validToken}`, body));
    assert.equal(res.status, 200);
  }

  assert.deepEqual(sentTexts, [
    "哈囉你好！今天是 Curves 體驗日，歡迎來參觀體驗！點一下畫面上的通知教練按鈕，教練馬上來為妳介紹喔！",
    "這個月是量身週喔，記得找教練幫妳記錄最新成果！",
    "等一下離開前，記得找教練聊一下喔！",
    "提醒大家運動記得多喝水喔！",
    `嗨～${"a".repeat(32)}，歡迎回來！`,
    "b".repeat(60),
  ]);
});

test("route returns 503 when unconfigured, 429 when rate limited, and 502 on upstream failure", async () => {
  const unconfigured = createGeminiTtsRoute({
    environment: {
      LUMI_DEVICE_TOKEN_SHA256_ALLOWLIST: validDigest,
      LUMI_RATE_LIMIT_ID: "lumi-rate-limit",
    },
    checkRateLimit: async () => ({ rateLimited: false }),
    fetch: async () => new Response("{}", { status: 200 }),
  });
  assert.equal(
    (await unconfigured(makeRequest(`Bearer ${validToken}`, { kind: "arrival_prefix", spokenLabel: "小美" }))).status,
    503,
  );

  const rateLimited = createGeminiTtsRoute({
    environment: {
      GEMINI_API_KEY: testGeminiKey,
      LUMI_DEVICE_TOKEN_SHA256_ALLOWLIST: validDigest,
      LUMI_RATE_LIMIT_ID: "lumi-rate-limit",
    },
    checkRateLimit: async () => ({ rateLimited: true }),
    fetch: async () => new Response("{}", { status: 200 }),
  });
  assert.equal(
    (await rateLimited(makeRequest(`Bearer ${validToken}`, { kind: "arrival_prefix", spokenLabel: "小美" }))).status,
    429,
  );

  const upstreamFailed = createGeminiTtsRoute({
    environment: {
      GEMINI_API_KEY: testGeminiKey,
      LUMI_DEVICE_TOKEN_SHA256_ALLOWLIST: validDigest,
      LUMI_RATE_LIMIT_ID: "lumi-rate-limit",
    },
    checkRateLimit: async () => ({ rateLimited: false }),
    fetch: async () => new Response("secret-upstream-detail", { status: 500 }),
  });
  const failRes = await upstreamFailed(
    makeRequest(`Bearer ${validToken}`, { kind: "arrival_prefix", spokenLabel: "小美" }),
  );
  assert.equal(failRes.status, 502);
  const failBody = await failRes.text();
  assert.deepEqual(JSON.parse(failBody), { error: { code: "upstream_failure" } });
  assert.equal(failBody.includes("secret-upstream-detail"), false);
});
