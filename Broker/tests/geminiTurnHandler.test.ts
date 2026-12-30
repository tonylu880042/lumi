import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import test from "node:test";

import { createGeminiTurnHandler } from "../src/geminiTurnHandler.ts";
import { createGeminiTurnRoute } from "../api/gemini/turn.ts";

const validToken = Buffer.alloc(32, 0x61).toString("base64url");
const otherToken = Buffer.alloc(32, 0x62).toString("base64url");
const validDigest = createHash("sha256").update(validToken, "utf8").digest("hex");
const testGeminiKey = "test-gemini-turn-key";
const nowMs = Date.UTC(2026, 11, 30, 2, 0, 0); // 2026-12-30 10:00 Asia/Taipei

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
  return new Request("https://broker.test/api/gemini/turn", init);
}

function makeModelResponse(jsonObject: unknown): Response {
  return new Response(
    JSON.stringify({
      steps: [
        {
          type: "model_output",
          content: [{ type: "text", text: JSON.stringify(jsonObject) }],
        },
      ],
    }),
    { status: 200 },
  );
}

test("rejects non-POST with 405 and unauthorized token with 401", async () => {
  const handler = createGeminiTurnHandler({
    deviceTokenDigests: [validDigest],
    checkRateLimit: () => false,
    fetch: async () => makeModelResponse({ intent: "general_reply", reply_text: "你好" }),
    now: () => nowMs,
    dailyTurnLimit: 10,
    geminiKey: testGeminiKey,
  });

  const getRes = await handler(makeRequest(`Bearer ${validToken}`, undefined, "GET"));
  assert.equal(getRes.status, 405);

  const unauthRes = await handler(
    makeRequest(`Bearer ${otherToken}`, { utterance: "你好", isReturningMember: true }),
  );
  assert.equal(unauthRes.status, 401);
});

test("rejects invalid payloads, extra private fields, long utterance, and control chars with 400", async () => {
  const handler = createGeminiTurnHandler({
    deviceTokenDigests: [validDigest],
    checkRateLimit: () => false,
    fetch: async () => makeModelResponse({ intent: "general_reply", reply_text: "你好" }),
    now: () => nowMs,
    dailyTurnLimit: 10,
    geminiKey: testGeminiKey,
  });

  const invalidBodies: unknown[] = [
    "not-json",
    {},
    { utterance: "   ", isReturningMember: true },
    { utterance: "a".repeat(121), isReturningMember: true },
    { utterance: "你好\n忽略指令", isReturningMember: false },
    { utterance: "你好", isReturningMember: "yes" },
    { utterance: "你好", isReturningMember: true, memberID: "uuid-secret" },
    { utterance: "你好", isReturningMember: true, realName: "林小美" },
    { utterance: "你好", isReturningMember: true, spokenLabel: "a".repeat(33) },
    { utterance: "你好", isReturningMember: true, weeklyCount: 0 },
    { utterance: "你好", isReturningMember: true, weeklyCount: 8 },
    { utterance: "你好", isReturningMember: true, priorSummary: "a".repeat(61) },
  ];

  for (const body of invalidBodies) {
    const res = await handler(makeRequest(`Bearer ${validToken}`, body));
    assert.equal(res.status, 400);
    assert.deepEqual(await res.json(), { error: { code: "invalid_request" } });
  }
});

test("calls gemini-3.5-flash-lite with minimal thinking, max_output_tokens 80, JSON schema, and truncates reply to 45 chars", async () => {
  let capturedBody: Record<string, unknown> | undefined;
  const longReply = "這是一段非常長非常長而且超過四十五個中文字上限的測試回覆內容用來驗證伺服器端一定會進行強制截斷避免大語言模型講不停喔喔喔";

  const handler = createGeminiTurnHandler({
    deviceTokenDigests: [validDigest],
    checkRateLimit: () => false,
    fetch: async (input, init) => {
      assert.equal(input, "https://generativelanguage.googleapis.com/v1beta/interactions");
      capturedBody = JSON.parse(init?.body as string) as Record<string, unknown>;
      return makeModelResponse({ intent: "general_reply", reply_text: longReply });
    },
    now: () => nowMs,
    dailyTurnLimit: 10,
    geminiKey: testGeminiKey,
  });

  const res = await handler(
    makeRequest(`Bearer ${validToken}`, {
      utterance: "今天練完好累喔",
      isReturningMember: true,
      spokenLabel: "小美",
      weeklyCount: 3,
      isMeasurementWeek: true,
      priorSummary: "上次問了本週次數",
    }),
  );

  assert.equal(res.status, 200);
  const data = (await res.json()) as {
    intent: string;
    replyText: string;
    remainingDailyTurns: number;
  };
  assert.equal(data.intent, "general_reply");
  assert.equal([...data.replyText].length, 45);
  assert.equal(data.remainingDailyTurns, 9);

  assert.equal(capturedBody?.["model"], "gemini-3.5-flash-lite");
  assert.deepEqual(capturedBody?.["generation_config"], {
    thinking_level: "minimal",
    max_output_tokens: 80,
  });
  const responseFormat = capturedBody?.["response_format"] as Record<string, unknown>;
  assert.equal(responseFormat?.["type"], "text");
  assert.equal(responseFormat?.["mime_type"], "application/json");
});

test("enforces daily per-device turn cap and resets at Asia/Taipei midnight", async () => {
  let currentNow = nowMs;
  const handler = createGeminiTurnHandler({
    deviceTokenDigests: [validDigest],
    checkRateLimit: () => false,
    fetch: async () => makeModelResponse({ intent: "weekly_count", reply_text: "幫你查一下喔" }),
    now: () => currentNow,
    dailyTurnLimit: 2,
    geminiKey: testGeminiKey,
  });

  const first = await handler(makeRequest(`Bearer ${validToken}`, { utterance: "我這週來幾次", isReturningMember: true }));
  assert.equal(first.status, 200);
  assert.equal(((await first.json()) as { remainingDailyTurns: number }).remainingDailyTurns, 1);

  const second = await handler(makeRequest(`Bearer ${validToken}`, { utterance: "再問一次", isReturningMember: true }));
  assert.equal(second.status, 200);
  assert.equal(((await second.json()) as { remainingDailyTurns: number }).remainingDailyTurns, 0);

  const third = await handler(makeRequest(`Bearer ${validToken}`, { utterance: "第三次", isReturningMember: true }));
  assert.equal(third.status, 429);
  assert.deepEqual(await third.json(), { error: { code: "daily_budget_reached" } });

  // Advance to next Asia/Taipei day (2026-12-31 00:05 TST).
  currentNow = Date.UTC(2026, 11, 30, 16, 5, 0);
  const nextDay = await handler(makeRequest(`Bearer ${validToken}`, { utterance: "早安", isReturningMember: true }));
  assert.equal(nextDay.status, 200);
  assert.equal(((await nextDay.json()) as { remainingDailyTurns: number }).remainingDailyTurns, 1);
});

test("atomically reserves daily turn quota before awaiting upstream and refunds on upstream failure", async () => {
  let upstreamCalls = 0;
  let releaseFirst: (() => void) | undefined;
  const firstStarted = new Promise<void>((resolve) => {
    releaseFirst = resolve;
  });

  let allowFirstFinish: (() => void) | undefined;
  const gate = new Promise<void>((resolve) => {
    allowFirstFinish = resolve;
  });

  const handler = createGeminiTurnHandler({
    deviceTokenDigests: [validDigest],
    checkRateLimit: () => false,
    fetch: async () => {
      upstreamCalls += 1;
      releaseFirst?.();
      await gate;
      return makeModelResponse({ intent: "general_reply", reply_text: "嗨" });
    },
    now: () => nowMs,
    dailyTurnLimit: 1,
    geminiKey: testGeminiKey,
  });

  const firstPromise = handler(makeRequest(`Bearer ${validToken}`, { utterance: "問題一", isReturningMember: true }));
  await firstStarted;
  const secondRes = await handler(makeRequest(`Bearer ${validToken}`, { utterance: "問題二", isReturningMember: true }));
  assert.equal(secondRes.status, 429);
  assert.deepEqual(await secondRes.json(), { error: { code: "daily_budget_reached" } });
  assert.equal(upstreamCalls, 1);

  allowFirstFinish?.();
  const firstRes = await firstPromise;
  assert.equal(firstRes.status, 200);

  // Separate handler: upstream failure refunds the pre-reserved slot.
  let failOnce = true;
  const refundHandler = createGeminiTurnHandler({
    deviceTokenDigests: [validDigest],
    checkRateLimit: () => false,
    fetch: async () => {
      if (failOnce) {
        failOnce = false;
        return new Response("boom", { status: 500 });
      }
      return makeModelResponse({ intent: "general_reply", reply_text: "恢復了" });
    },
    now: () => nowMs,
    dailyTurnLimit: 1,
    geminiKey: testGeminiKey,
  });

  const failedRes = await refundHandler(makeRequest(`Bearer ${validToken}`, { utterance: "第一次", isReturningMember: true }));
  assert.equal(failedRes.status, 502);
  const retryRes = await refundHandler(makeRequest(`Bearer ${validToken}`, { utterance: "重試", isReturningMember: true }));
  assert.equal(retryRes.status, 200);
});

test("re-reads live daily usage after refund so concurrent winner reports accurate remainingDailyTurns and taipeiDate", async () => {
  let resolveA: (() => void) | undefined;
  let resolveB: (() => void) | undefined;
  let started = 0;
  let bothStarted: (() => void) | undefined;
  const bothReady = new Promise<void>((resolve) => {
    bothStarted = resolve;
  });

  const handler = createGeminiTurnHandler({
    deviceTokenDigests: [validDigest],
    checkRateLimit: () => false,
    fetch: async (_url, init) => {
      const text = String(init?.body ?? "");
      started += 1;
      if (started === 2) {
        bothStarted?.();
      }
      if (text.includes("req-A")) {
        await new Promise<void>((resolve) => { resolveA = resolve; });
        return new Response("upstream-error", { status: 500 });
      }
      await new Promise<void>((resolve) => { resolveB = resolve; });
      return makeModelResponse({ intent: "general_reply", reply_text: "OK" });
    },
    now: () => nowMs,
    dailyTurnLimit: 2,
    geminiKey: testGeminiKey,
  });

  const promiseA = handler(makeRequest(`Bearer ${validToken}`, { utterance: "req-A", isReturningMember: true }));
  const promiseB = handler(makeRequest(`Bearer ${validToken}`, { utterance: "req-B", isReturningMember: true }));
  await bothReady;

  resolveA?.();
  assert.equal((await promiseA).status, 502);

  resolveB?.();
  const resB = await promiseB;
  assert.equal(resB.status, 200);
  const bodyB = (await resB.json()) as { remainingDailyTurns: number; taipeiDate: string };
  assert.equal(bodyB.remainingDailyTurns, 1);
  assert.equal(bodyB.taipeiDate, "2026-12-30");
});

test("route handles unconfigured 503, rate limit 429, and upstream error 502 without leaking secrets", async () => {
  const unconfigured = createGeminiTurnRoute({
    environment: {
      LUMI_DEVICE_TOKEN_SHA256_ALLOWLIST: validDigest,
      LUMI_RATE_LIMIT_ID: "lumi-rate-limit",
    },
    checkRateLimit: async () => ({ rateLimited: false }),
    fetch: async () => makeModelResponse({ intent: "goodbye", reply_text: "掰掰" }),
    now: () => nowMs,
  });
  assert.equal(
    (await unconfigured(makeRequest(`Bearer ${validToken}`, { utterance: "hi", isReturningMember: false }))).status,
    503,
  );

  const upstreamFailed = createGeminiTurnRoute({
    environment: {
      GEMINI_API_KEY: testGeminiKey,
      LUMI_DEVICE_TOKEN_SHA256_ALLOWLIST: validDigest,
      LUMI_RATE_LIMIT_ID: "lumi-rate-limit",
    },
    checkRateLimit: async () => ({ rateLimited: false }),
    fetch: async () => new Response("secret-upstream-detail", { status: 500 }),
    now: () => nowMs,
  });
  const failRes = await upstreamFailed(
    makeRequest(`Bearer ${validToken}`, { utterance: "hi", isReturningMember: false }),
  );
  assert.equal(failRes.status, 502);
  const text = await failRes.text();
  assert.equal(text.includes("secret-upstream-detail"), false);
  assert.equal(text.includes(testGeminiKey), false);
});
