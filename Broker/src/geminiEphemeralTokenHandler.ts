import {
  digestDeviceToken,
  findMatchingDigest,
  parseAuthorizationHeader,
} from "./clientSecretHandler.ts";

const AUTHORIZATION_HEADER = "authorization";
const UNAUTHORIZED_STATUS = 401;
const METHOD_NOT_ALLOWED_STATUS = 405;
const RATE_LIMITED_STATUS = 429;
const UPSTREAM_FAILURE_STATUS = 502;
const SERVICE_UNAVAILABLE_STATUS = 503;

const GEMINI_AUTH_TOKENS_URL =
  "https://generativelanguage.googleapis.com/v1beta/auth_tokens";
const GEMINI_LIVE_MODEL = "models/gemini-3.8-live";
const NEW_SESSION_TTL_SECONDS = 120;
const SESSION_EXPIRE_TTL_SECONDS = 1800;

export type GeminiEphemeralTokenHandlerDependencies = Readonly<{
  deviceTokenDigests: readonly string[];
  checkRateLimit: (rateLimitKey: string) => boolean | Promise<boolean>;
  fetch: (input: string, init?: RequestInit) => Promise<Response>;
  now: () => number;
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

function tokenSuccessResponse(value: string, expiresAt: number): Response {
  return new Response(JSON.stringify({ value, expiresAt }), {
    status: 200,
    headers: {
      "Content-Type": "application/json",
      "Cache-Control": "no-store",
    },
  });
}

function parseAuthTokenName(payload: unknown): string | undefined {
  if (typeof payload !== "object" || payload === null || Array.isArray(payload)) {
    return undefined;
  }
  const name = (payload as Record<string, unknown>)["name"];
  if (typeof name !== "string" || name.trim().length === 0) {
    return undefined;
  }
  return name.trim();
}

export function createGeminiEphemeralTokenHandler(
  dependencies: GeminiEphemeralTokenHandlerDependencies,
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

    let rateLimited: boolean;
    try {
      rateLimited = await dependencies.checkRateLimit(matchedDigest);
    } catch {
      return jsonError(SERVICE_UNAVAILABLE_STATUS, "service_unavailable");
    }

    if (rateLimited) {
      return jsonError(RATE_LIMITED_STATUS, "rate_limited");
    }

    const nowSeconds = dependencies.now();
    const newSessionExpiresAt = nowSeconds + NEW_SESSION_TTL_SECONDS;
    const sessionExpiresAt = nowSeconds + SESSION_EXPIRE_TTL_SECONDS;
    const requestBody = JSON.stringify({
      uses: 1,
      expireTime: new Date(sessionExpiresAt * 1000).toISOString(),
      newSessionExpireTime: new Date(newSessionExpiresAt * 1000).toISOString(),
      bidiGenerateContentSetup: {
        model: GEMINI_LIVE_MODEL,
      },
      fieldMask: "model",
    });

    let upstreamResponse: Response;
    try {
      upstreamResponse = await dependencies.fetch(GEMINI_AUTH_TOKENS_URL, {
        method: "POST",
        headers: {
          "x-goog-api-key": dependencies.geminiKey,
          "Content-Type": "application/json",
        },
        body: requestBody,
        signal: request.signal,
      });
    } catch {
      return jsonError(UPSTREAM_FAILURE_STATUS, "upstream_failure");
    }

    if (!upstreamResponse.ok) {
      return jsonError(UPSTREAM_FAILURE_STATUS, "upstream_failure");
    }

    let payload: unknown;
    try {
      payload = await upstreamResponse.json();
    } catch {
      return jsonError(UPSTREAM_FAILURE_STATUS, "upstream_failure");
    }

    const ephemeralToken = parseAuthTokenName(payload);
    if (ephemeralToken === undefined) {
      return jsonError(UPSTREAM_FAILURE_STATUS, "upstream_failure");
    }

    return tokenSuccessResponse(ephemeralToken, newSessionExpiresAt);
  };
}
