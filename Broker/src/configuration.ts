const OPENAI_API_KEY_ENV = "OPENAI_API_KEY";
const GEMINI_API_KEY_ENV = "GEMINI_API_KEY";
const DEVICE_TOKEN_ALLOWLIST_ENV = "LUMI_DEVICE_TOKEN_SHA256_ALLOWLIST";
const PREVIEW_SHARED_TOKEN_ENV = "LUMI_PREVIEW_SHARED_TOKEN_SHA256";
const RATE_LIMIT_ID_ENV = "LUMI_RATE_LIMIT_ID";
const LOWERCASE_SHA256_DIGEST = /^[0-9a-f]{64}$/;

export type BrokerEnvironment = Readonly<Record<string, string | undefined>>;

export type BrokerConfiguration = Readonly<{
  readonly openAIKey: string;
  readonly deviceTokenDigests: readonly string[];
  readonly rateLimitId: string;
}>;

export type GeminiBrokerConfiguration = Readonly<{
  readonly geminiKey: string;
  readonly deviceTokenDigests: readonly string[];
  readonly rateLimitId: string;
}>;

export class BrokerConfigurationError extends Error {
  readonly code = "configuration_unavailable" as const;

  constructor() {
    super("Broker configuration unavailable");
    this.name = "BrokerConfigurationError";
  }
}

function requiredValue(value: string | undefined): string {
  if (typeof value !== "string") {
    throw new BrokerConfigurationError();
  }

  const trimmedValue = value.trim();
  if (trimmedValue.length === 0) {
    throw new BrokerConfigurationError();
  }

  return trimmedValue;
}

function parseDeviceTokenDigests(
  value: string | undefined,
  optionalSharedDigest: string | undefined = undefined,
): readonly string[] {
  const entries = requiredValue(value).split(",").map((entry) => entry.trim());
  const seen = new Set<string>();

  for (const entry of entries) {
    if (!LOWERCASE_SHA256_DIGEST.test(entry) || seen.has(entry)) {
      throw new BrokerConfigurationError();
    }

    seen.add(entry);
  }

  if (typeof optionalSharedDigest === "string") {
    const trimmedShared = optionalSharedDigest.trim();
    if (trimmedShared.length > 0) {
      if (!LOWERCASE_SHA256_DIGEST.test(trimmedShared)) {
        throw new BrokerConfigurationError();
      }
      if (!seen.has(trimmedShared)) {
        entries.push(trimmedShared);
        seen.add(trimmedShared);
      }
    }
  }

  return Object.freeze(entries);
}

export function parseBrokerConfiguration(
  environment: BrokerEnvironment,
): BrokerConfiguration {
  const configuration = {
    openAIKey: requiredValue(environment[OPENAI_API_KEY_ENV]),
    deviceTokenDigests: parseDeviceTokenDigests(
      environment[DEVICE_TOKEN_ALLOWLIST_ENV],
      environment[PREVIEW_SHARED_TOKEN_ENV],
    ),
    rateLimitId: requiredValue(environment[RATE_LIMIT_ID_ENV]),
  };

  return Object.freeze(configuration);
}

export function parseGeminiBrokerConfiguration(
  environment: BrokerEnvironment,
): GeminiBrokerConfiguration {
  const configuration = {
    geminiKey: requiredValue(environment[GEMINI_API_KEY_ENV]),
    deviceTokenDigests: parseDeviceTokenDigests(
      environment[DEVICE_TOKEN_ALLOWLIST_ENV],
      environment[PREVIEW_SHARED_TOKEN_ENV],
    ),
    rateLimitId: requiredValue(environment[RATE_LIMIT_ID_ENV]),
  };

  return Object.freeze(configuration);
}
