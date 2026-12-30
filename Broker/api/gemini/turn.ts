import { checkRateLimit as vercelCheckRateLimit } from "@vercel/firewall";

import {
  parseGeminiBrokerConfiguration,
  type BrokerEnvironment,
} from "../../src/configuration.ts";
import {
  createGeminiTurnHandler,
  getDefaultDailyUsageStore,
  type GeminiTurnHandlerDependencies,
} from "../../src/geminiTurnHandler.ts";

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

export type GeminiTurnRouteDependencies = Readonly<{
  environment: BrokerEnvironment;
  checkRateLimit: RateLimitCheck;
  fetch: GeminiTurnHandlerDependencies["fetch"];
  now: () => number;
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

function parseDailyTurnLimit(raw: string | undefined): number | undefined {
  if (typeof raw !== "string") {
    return undefined;
  }
  const parsed = Number.parseInt(raw.trim(), 10);
  if (!Number.isInteger(parsed) || parsed <= 0) {
    return undefined;
  }
  return parsed;
}

export function createGeminiTurnRoute(
  dependencies: GeminiTurnRouteDependencies,
): (request: Request) => Promise<Response> {
  return async (request: Request): Promise<Response> => {
    if (request.method !== "POST") {
      return jsonError(405, "method_not_allowed");
    }

    try {
      const configuration = parseGeminiBrokerConfiguration(
        dependencies.environment,
      );
      const dailyTurnLimit = parseDailyTurnLimit(
        dependencies.environment["LUMI_DAILY_TURN_LIMIT"],
      );
      const handler = createGeminiTurnHandler({
        deviceTokenDigests: configuration.deviceTokenDigests,
        geminiKey: configuration.geminiKey,
        ...(dailyTurnLimit !== undefined ? { dailyTurnLimit } : {}),
        usageStore: getDefaultDailyUsageStore(),
        fetch: dependencies.fetch,
        now: dependencies.now,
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
  return createGeminiTurnRoute({
    environment: process.env,
    checkRateLimit: (rateLimitId, options) =>
      vercelCheckRateLimit(rateLimitId, options),
    fetch: (input, init) => globalThis.fetch(input, init),
    now: () => Date.now(),
  })(request);
}
