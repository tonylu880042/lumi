import { checkRateLimit as vercelCheckRateLimit } from "@vercel/firewall";

import {
  parseGeminiBrokerConfiguration,
  type BrokerEnvironment,
} from "../../src/configuration.ts";
import {
  createGeminiTtsHandler,
  type GeminiTtsHandlerDependencies,
} from "../../src/geminiTtsHandler.ts";

type RateLimitOptions = Readonly<{
  request: Request;
  rateLimitKey: string;
}>;

type RateLimitResult = Readonly<{
  rateLimited: boolean;
  error?: "not-found" | "blocked";
}>;

type RateLimitCheck = (
  rateLimitId: string,
  options: RateLimitOptions,
) => Promise<RateLimitResult>;

export type GeminiTtsRouteDependencies = Readonly<{
  environment: BrokerEnvironment;
  checkRateLimit: RateLimitCheck;
  fetch: GeminiTtsHandlerDependencies["fetch"];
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

export function createGeminiTtsRoute(
  dependencies: GeminiTtsRouteDependencies,
): (request: Request) => Promise<Response> {
  return async (request: Request): Promise<Response> => {
    if (request.method !== "POST") {
      return jsonError(405, "method_not_allowed");
    }

    try {
      const configuration = parseGeminiBrokerConfiguration(
        dependencies.environment,
      );
      const handler = createGeminiTtsHandler({
        deviceTokenDigests: configuration.deviceTokenDigests,
        geminiKey: configuration.geminiKey,
        fetch: dependencies.fetch,
        checkRateLimit: async (matchedDigest) => {
          const result = await dependencies.checkRateLimit(
            configuration.rateLimitId,
            {
              request,
              rateLimitKey: matchedDigest,
            },
          );
          if (result.error !== undefined) {
            throw new Error("rate_limit_unavailable");
          }
          return result.rateLimited;
        },
      });
      return await handler(request);
    } catch {
      return jsonError(503, "service_unavailable");
    }
  };
}

export async function POST(request: Request): Promise<Response> {
  return createGeminiTtsRoute({
    environment: process.env,
    checkRateLimit: (rateLimitId, options) =>
      vercelCheckRateLimit(rateLimitId, options),
    fetch: (input, init) => globalThis.fetch(input, init),
  })(request);
}
