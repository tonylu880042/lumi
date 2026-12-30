import {
  digestDeviceToken,
  findMatchingDigest,
  parseAuthorizationHeader,
} from "./clientSecretHandler.ts";

const AUTHORIZATION_HEADER = "authorization";
const BAD_REQUEST_STATUS = 400;
const UNAUTHORIZED_STATUS = 401;
const METHOD_NOT_ALLOWED_STATUS = 405;
const RATE_LIMITED_STATUS = 429;
const UPSTREAM_FAILURE_STATUS = 502;
const SERVICE_UNAVAILABLE_STATUS = 503;

const GEMINI_INTERACTIONS_URL =
  "https://generativelanguage.googleapis.com/v1beta/interactions";
const GEMINI_TTS_MODEL = "gemini-3.8-flash-lite-tts";
const GEMINI_TTS_VOICE = "Leda";
const GEMINI_TTS_STYLE =
  "natural Taiwanese Mandarin (台灣繁體中文), youthful mid-20s Taiwanese woman, " +
  "gentle, warm, sweet, bright smile, lively yet soft, brisk natural pace, " +
  "no Beijing accent, no robotic pauses";

const MAX_SPOKEN_LABEL_LENGTH = 32;
const MAX_CALENDAR_ANNOUNCEMENT_LENGTH = 60;
const CONTROL_CHAR_PATTERN = /[\u0000-\u001F\u007F]/;

const FIXED_CALENDAR_TEMPLATES: Readonly<Record<string, string>> = {
  trial_day_welcome:
    "哈囉你好！今天是 Curves 體驗日，歡迎來參觀體驗！點一下畫面上的通知教練按鈕，教練馬上來為妳介紹喔！",
  measurement_week_suffix: "這個月是量身週喔，記得找教練幫妳記錄最新成果！",
  coach_reminder_cue: "等一下離開前，記得找教練聊一下喔！",
};

const WEEKLY_ARRIVAL_SUFFIXES: Readonly<Record<number, readonly string[]>> = {
  1: ["這週第 1 次見面，好開心看到你喔！"],
  2: ["這週已經來 2 次囉，好認真，繼續加油喔！"],
  3: ["這週已經來 3 次囉，達成每週三次目標了，超棒的！"],
  4: [
    "這週第 4 次報到！超越目標的自律女神就是妳～",
    "這週第 4 次見面囉！突破三次目標，今天的妳一樣閃閃發光！",
  ],
  5: [
    "哇，第 5 次見面了！教練看到妳這麼認真一定超感動！",
    "這週第 5 次來報到！這份毅力太佩服了，一起加油喔～",
  ],
  6: [
    "第 6 次打卡成功！這週的運動量簡直滿分，今天也輕鬆享受流汗吧！",
    "哇～這週第 6 次了！簡直是 Curves 模範生，今天也開心動一動吧！",
  ],
  7: ["這週已經來 7 次囉，每天都來太強了，繼續保持喔！"],
};

const WEEKLY_DEPARTURE_SUFFIXES: Readonly<Record<number, readonly string[]>> = {
  1: ["這週已經來 1 次了，有空再回來湊滿三次喔！"],
  2: ["這週已經來 2 次了，再來一次就達成三次目標囉！"],
  3: ["這週已經來 3 次了，已經達成每週三次目標，超棒的，繼續保持喔！"],
  4: [
    "這週已經第 4 次報到囉！超越目標的自律女神，回家好好放鬆一下吧～",
    "這週第 4 次來囉！表現超棒，補充水分、路上小心喔！",
  ],
  5: [
    "這週第 5 次見面了！教練看到妳這麼有毅力一定超感動，回去好好休息喔～",
    "這週第 5 次打卡完成！真的太認真了，路上小心，下次見！",
  ],
  6: [
    "這週第 6 次打卡成功！運動量簡直滿分，今天辛苦囉，好好犒賞自己吧！",
    "哇～這週第 6 次完成！超佩服妳的堅持，路上小心喔！",
  ],
  7: ["這週已經來 7 次了，每天都來超強的，繼續保持喔！"],
};

export type GeminiTtsHandlerDependencies = Readonly<{
  deviceTokenDigests: readonly string[];
  checkRateLimit: (rateLimitKey: string) => boolean | Promise<boolean>;
  fetch: (input: string, init?: RequestInit) => Promise<Response>;
  geminiKey: string;
}>;

function jsonError(status: number, code: string): Response {
  return new Response(JSON.stringify({ error: { code } }), {
    status,
    headers: {
      "Content-Type": "application/json",
      "Cache-Control": "no-store",
    },
  });
}

function parseTemplateText(payload: unknown): string | undefined {
  if (typeof payload !== "object" || payload === null || Array.isArray(payload)) {
    return undefined;
  }
  const record = payload as Record<string, unknown>;
  const kind = record["kind"];
  if (
    kind === "arrival_prefix" ||
    kind === "mid_visit_prefix" ||
    kind === "departure_prefix"
  ) {
    const rawLabel = record["spokenLabel"];
    if (typeof rawLabel !== "string") {
      return undefined;
    }
    const label = rawLabel.trim();
    if (
      label.length === 0 ||
      label.length > MAX_SPOKEN_LABEL_LENGTH ||
      CONTROL_CHAR_PATTERN.test(label)
    ) {
      return undefined;
    }
    if (kind === "arrival_prefix") {
      return `嗨～${label}，歡迎回來！`;
    }
    if (kind === "mid_visit_prefix") {
      return `${label}，無論剛要開始還是要回家，今天都很棒喔！`;
    }
    return `${label}，今天辛苦囉！`;
  }

  if (kind === "arrival_suffix" || kind === "departure_suffix") {
    const count = record["count"];
    if (typeof count !== "number" || !Number.isInteger(count) || count < 1 || count > 7) {
      return undefined;
    }
    const pool =
      kind === "arrival_suffix"
        ? WEEKLY_ARRIVAL_SUFFIXES[count]
        : WEEKLY_DEPARTURE_SUFFIXES[count];
    if (pool === undefined) {
      return undefined;
    }
    const rawVariant = record["variant"];
    const variant = rawVariant === undefined ? 0 : rawVariant;
    if (
      typeof variant !== "number" ||
      !Number.isInteger(variant) ||
      variant < 0 ||
      variant >= pool.length
    ) {
      return undefined;
    }
    return pool[variant];
  }

  if (typeof kind === "string" && kind in FIXED_CALENDAR_TEMPLATES) {
    return FIXED_CALENDAR_TEMPLATES[kind];
  }

  if (kind === "calendar_announcement") {
    const rawText = record["text"];
    if (typeof rawText !== "string") {
      return undefined;
    }
    const text = rawText.trim();
    if (
      text.length === 0 ||
      text.length > MAX_CALENDAR_ANNOUNCEMENT_LENGTH ||
      CONTROL_CHAR_PATTERN.test(text)
    ) {
      return undefined;
    }
    return text;
  }

  return undefined;
}

function extractAudioBase64(payload: unknown): string | undefined {
  if (typeof payload !== "object" || payload === null || Array.isArray(payload)) {
    return undefined;
  }
  const record = payload as Record<string, unknown>;

  const steps = record["steps"];
  if (Array.isArray(steps)) {
    for (const step of steps) {
      if (typeof step !== "object" || step === null) {
        continue;
      }
      const stepRecord = step as Record<string, unknown>;
      if (stepRecord["type"] !== "model_output") {
        continue;
      }
      const content = stepRecord["content"];
      if (!Array.isArray(content)) {
        continue;
      }
      for (const block of content) {
        if (typeof block !== "object" || block === null) {
          continue;
        }
        const blockRecord = block as Record<string, unknown>;
        if (
          blockRecord["type"] === "audio" &&
          typeof blockRecord["data"] === "string" &&
          blockRecord["data"].trim().length > 0
        ) {
          return blockRecord["data"].trim();
        }
      }
    }
  }

  const outputAudio = record["output_audio"];
  if (typeof outputAudio === "object" && outputAudio !== null) {
    const data = (outputAudio as Record<string, unknown>)["data"];
    if (typeof data === "string" && data.trim().length > 0) {
      return data.trim();
    }
  }

  return undefined;
}

export function createGeminiTtsHandler(
  dependencies: GeminiTtsHandlerDependencies,
): (request: Request) => Promise<Response> {
  return async (request: Request): Promise<Response> => {
    if (request.method !== "POST") {
      return jsonError(METHOD_NOT_ALLOWED_STATUS, "method_not_allowed");
    }

    const token = parseAuthorizationHeader(
      request.headers.get(AUTHORIZATION_HEADER),
    );
    if (token === undefined) {
      return jsonError(UNAUTHORIZED_STATUS, "unauthorized");
    }

    const presentedDigest = digestDeviceToken(token);
    const matchedDigest = findMatchingDigest(
      presentedDigest,
      dependencies.deviceTokenDigests,
    );
    if (matchedDigest === undefined) {
      return jsonError(UNAUTHORIZED_STATUS, "unauthorized");
    }

    let requestPayload: unknown;
    try {
      requestPayload = await request.json();
    } catch {
      return jsonError(BAD_REQUEST_STATUS, "invalid_request");
    }

    const text = parseTemplateText(requestPayload);
    if (text === undefined) {
      return jsonError(BAD_REQUEST_STATUS, "invalid_request");
    }

    let rateLimited: boolean;
    try {
      rateLimited = await dependencies.checkRateLimit(matchedDigest);
    } catch {
      return jsonError(SERVICE_UNAVAILABLE_STATUS, "service_unavailable");
    }

    if (rateLimited) {
      return jsonError(RATE_LIMITED_STATUS, "rate_limited");
    }

    const upstreamBody = JSON.stringify({
      model: GEMINI_TTS_MODEL,
      input: [
        {
          type: "user_input",
          content: [
            {
              type: "text",
              text,
              annotations: [
                {
                  type: "speech_metadata",
                  style: GEMINI_TTS_STYLE,
                },
              ],
            },
          ],
        },
      ],
      response_format: {
        type: "audio",
        mime_type: "audio/wav",
        sample_rate: 24000,
      },
      generation_config: {
        speech_config: [{ voice: GEMINI_TTS_VOICE }],
      },
    });

    let upstreamResponse: Response;
    try {
      upstreamResponse = await dependencies.fetch(GEMINI_INTERACTIONS_URL, {
        method: "POST",
        headers: {
          "x-goog-api-key": dependencies.geminiKey,
          "Content-Type": "application/json",
        },
        body: upstreamBody,
        signal: request.signal,
      });
    } catch {
      return jsonError(UPSTREAM_FAILURE_STATUS, "upstream_failure");
    }

    if (!upstreamResponse.ok) {
      return jsonError(UPSTREAM_FAILURE_STATUS, "upstream_failure");
    }

    let upstreamPayload: unknown;
    try {
      upstreamPayload = await upstreamResponse.json();
    } catch {
      return jsonError(UPSTREAM_FAILURE_STATUS, "upstream_failure");
    }

    const audioBase64 = extractAudioBase64(upstreamPayload);
    if (audioBase64 === undefined) {
      return jsonError(UPSTREAM_FAILURE_STATUS, "upstream_failure");
    }

    const wavBytes = Buffer.from(audioBase64, "base64");
    if (wavBytes.byteLength < 12) {
      return jsonError(UPSTREAM_FAILURE_STATUS, "upstream_failure");
    }

    return new Response(wavBytes, {
      status: 200,
      headers: {
        "Content-Type": "audio/wav",
        "Cache-Control": "no-store",
      },
    });
  };
}
