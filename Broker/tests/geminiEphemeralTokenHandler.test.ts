import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import test from "node:test";

import { parseGeminiBrokerConfiguration } from "../src/configuration.ts";
import { createGeminiEphemeralTokenHandler } from "../src/geminiEphemeralTokenHandler.ts";
import { createGeminiEphemeralTokenRoute } from "../api/gemini/ephemeral-token.ts";

const validToken = Buffer.alloc(32, 0x42).toString("base64url");
const secondToken = Buffer.alloc(32, 0x43).toString("base64url");
const validDigest = createHash("sha256").update(validToken, "utf8").digest("hex");
const testGeminiKey = "test-gemini-api-key";
const testEphemeralName = "auth_tokens/test-ephemeral-token-value";
const nowSeconds = 1_796_000_000;

function makeRequest(
  authorization?: string,
  init: RequestInit = {},
): Request {
  const headers = new Headers(init.headers);
  if (authorization !== undefined) {
    headers.set("authorization", authorization);
  }
  return new Request("https://broker.test/api/gemini/ephemeral-token", {
    method: "POST",
    ...init,
    headers,
  });
}

test("parseGeminiBrokerConfiguration parses GEMINI_API_KEY, allowlist, and rate limit", () => {
  const config = parseGeminiBrokerConfiguration({
    GEMINI_API_KEY: `  ${testGeminiKey}  `,
    LUMI_DEVICE_TOKEN_SHA256_ALLOWLIST: validDigest,
    LUMI_RATE_LIMIT_ID: "lumi-rate-limit",
  });
  assert.equal(config.geminiKey, testGeminiKey);
  assert.deepEqual(config.deviceTokenDigests, [validDigest]);
  assert.equal(config.rateLimitId, "lumi-rate-limit");
});

test("parseGeminiBrokerConfiguration rejects missing GEMINI_API_KEY", () => {
  assert.throws(() =>
    parseGeminiBrokerConfiguration({
      LUMI_DEVICE_TOKEN_SHA256_ALLOWLIST: validDigest,
      LUMI_RATE_LIMIT_ID: "lumi-rate-limit",
    }),
  );
});

test("method gate returns 405 without calling downstream dependencies", async () => {
  let fetchCalls = 0;
  const handler = createGeminiEphemeralTokenHandler({
    deviceTokenDigests: [validDigest],
    checkRateLimit: () => false,
    fetch: async () => {
      fetchCalls += 1;
      return new Response("{}", { status: 200 });
    },
    now: () => nowSeconds,
    geminiKey: testGeminiKey,
  });

  const response = await handler(makeRequest(`Bearer ${validToken}`, { method: "GET" }));
  assert.equal(response.status, 405);
  assert.deepEqual(await response.json(), { error: { code: "method_not_allowed" } });
  assert.equal(fetchCalls, 0);
});

test("unauthorized token returns 401 and does not leak secrets", async () => {
  const handler = createGeminiEphemeralTokenHandler({
    deviceTokenDigests: [validDigest],
    checkRateLimit: () => false,
    fetch: async () => new Response("{}", { status: 200 }),
    now: () => nowSeconds,
    geminiKey: testGeminiKey,
  });

  const response = await handler(makeRequest(`Bearer ${secondToken}`));
  assert.equal(response.status, 401);
  const text = await response.text();
  assert.deepEqual(JSON.parse(text), { error: { code: "unauthorized" } });
  assert.equal(text.includes(testGeminiKey), false);
});

test("mints constrained Gemini 3.8 Live ephemeral token and returns value + expiresAt", async () => {
  let capturedURL: string | undefined;
  let capturedInit: RequestInit | undefined;

  const handler = createGeminiEphemeralTokenHandler({
    deviceTokenDigests: [validDigest],
    checkRateLimit: () => false,
    fetch: async (input, init) => {
      capturedURL = input;
      capturedInit = init;
      return new Response(
        JSON.stringify({ name: testEphemeralName }),
        { status: 200 },
      );
    },
    now: () => nowSeconds,
    geminiKey: testGeminiKey,
  });

  const incoming = makeRequest(`Bearer ${validToken}`, { body: "ignored-client-body" });
  const response = await handler(incoming);

  assert.equal(response.status, 200);
  assert.equal(response.headers.get("cache-control"), "no-store");
  assert.deepEqual(await response.json(), {
    value: testEphemeralName,
    expiresAt: nowSeconds + 120,
  });

  assert.equal(
    capturedURL,
    "https://generativelanguage.googleapis.com/v1beta/auth_tokens",
  );
  assert.equal(capturedInit?.method, "POST");
  const headers = new Headers(capturedInit?.headers);
  assert.equal(headers.get("x-goog-api-key"), testGeminiKey);
  assert.equal(headers.get("content-type"), "application/json");

  const sentBody = JSON.parse(capturedInit?.body as string) as Record<string, unknown>;
  assert.equal(sentBody["uses"], 1);
  assert.equal(
    sentBody["expireTime"],
    new Date((nowSeconds + 1800) * 1000).toISOString(),
  );
  assert.equal(
    sentBody["newSessionExpireTime"],
    new Date((nowSeconds + 120) * 1000).toISOString(),
  );
  assert.deepEqual(sentBody["bidiGenerateContentSetup"], {
    model: "models/gemini-3.8-live",
  });
  assert.equal(sentBody["fieldMask"], "model");
});

test("upstream errors and malformed payloads map to 502 without leaking key or provider body", async () => {
  const upstreamSecret = "provider-internal-error-marker";
  for (const responseFactory of [
    () => new Response(upstreamSecret, { status: 500 }),
    () => new Response(JSON.stringify({ name: "" }), { status: 200 }),
    () => new Response("not-json", { status: 200 }),
  ]) {
    const handler = createGeminiEphemeralTokenHandler({
      deviceTokenDigests: [validDigest],
      checkRateLimit: () => false,
      fetch: async () => responseFactory(),
      now: () => nowSeconds,
      geminiKey: testGeminiKey,
    });
    const response = await handler(makeRequest(`Bearer ${validToken}`));
    assert.equal(response.status, 502);
    const body = await response.text();
    assert.deepEqual(JSON.parse(body), { error: { code: "upstream_failure" } });
    assert.equal(body.includes(upstreamSecret), false);
    assert.equal(body.includes(testGeminiKey), false);
  }
});

test("route returns 503 when GEMINI_API_KEY is missing and 200 when configured", async () => {
  const unconfigured = createGeminiEphemeralTokenRoute({
    environment: {
      LUMI_DEVICE_TOKEN_SHA256_ALLOWLIST: validDigest,
      LUMI_RATE_LIMIT_ID: "lumi-rate-limit",
    },
    checkRateLimit: async () => ({ rateLimited: false }),
    fetch: async () => new Response("{}", { status: 200 }),
    now: () => nowSeconds,
  });
  const failRes = await unconfigured(makeRequest(`Bearer ${validToken}`));
  assert.equal(failRes.status, 503);

  const configured = createGeminiEphemeralTokenRoute({
    environment: {
      GEMINI_API_KEY: testGeminiKey,
      LUMI_DEVICE_TOKEN_SHA256_ALLOWLIST: validDigest,
      LUMI_RATE_LIMIT_ID: "lumi-rate-limit",
    },
    checkRateLimit: async () => ({ rateLimited: false }),
    fetch: async () =>
      new Response(JSON.stringify({ name: testEphemeralName }), { status: 200 }),
    now: () => nowSeconds,
  });
  const okRes = await configured(makeRequest(`Bearer ${validToken}`));
  assert.equal(okRes.status, 200);
  assert.deepEqual(await okRes.json(), {
    value: testEphemeralName,
    expiresAt: nowSeconds + 120,
  });
});
