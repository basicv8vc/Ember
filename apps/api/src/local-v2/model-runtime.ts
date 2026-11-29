import { DomainError } from '@ember/domain';
import {
  ExaWebSearchClient,
  FAKE_MODEL_LABEL,
  FAKE_REPLY_PREFIX,
  FAKE_V2_RATE_VERSION,
  FakeStreamingModelGateway,
  LoopbackFakeModelGateway,
  MODEL_LIMITS,
  ModelGatewayFailure,
  WEB_SEARCH_LIMITS,
  createModelGateway,
  estimateCostMicroUsd,
  preflightConversationTurn,
  resolveModelExecution,
  type ConversationTurnInput,
  type ConversationTurnOutput,
  type FakeConversationJob,
  type FakeConversationJobStatus,
  type FakeConversationStreamRequest,
  type FetchLike,
  type ModelBudgetCeilings,
  type ModelCallResult,
  type ModelGateway,
  type ModelRateRow,
  type PythonAgentStepInput,
  type PythonAgentStepOutput,
  type WebSearchPort,
} from '@ember/model-gateway';
import {
  V2_BUDGET_LIMITS,
  type B2TaskDelegationCommand,
  type LocalBudgetCeilings,
  type ModelReservationInput,
} from '@ember/runtime-v2';
import {
  resolveV2AllowRecurringBriefs,
  resolveV2AlphaTenantAllowlist,
  resolveV2SandboxConfig,
  type V2SandboxConfig,
  type V2SandboxEnv,
} from './runtime-config.js';

const SAFE_INT_REGEX = /^\d+$/;

export type V2ConversationStreamEvent =
  | { readonly kind: 'job'; readonly handle: string }
  | { readonly kind: 'progress' }
  | { readonly kind: 'delta'; readonly text: string }
  | { readonly kind: 'result'; readonly result: ModelCallResult<ConversationTurnOutput> };

export interface V2StreamingModelGateway {
  readonly providerId?: 'fake' | 'openai' | 'openrouter';
  readonly modelLabel?: string;
  readonly simulated?: boolean;
  readonly webSearchEnabled?: boolean;
  streamConversationTurn(
    request: FakeConversationStreamRequest,
    signal: AbortSignal,
  ): AsyncGenerator<V2ConversationStreamEvent, void>;
  queryConversationJob(
    operationId: string,
    handle: string,
    signal: AbortSignal,
  ): Promise<FakeConversationJobStatus>;
  stepPythonAgent?(
    input: PythonAgentStepInput,
    signal: AbortSignal,
  ): Promise<ModelCallResult<PythonAgentStepOutput>>;
}

export interface V2ModelRuntimeEnv extends V2SandboxEnv {
  readonly EMBER_ENV: string;
  readonly NODE_ENV?: string;
  readonly EMBER_MODEL_MODE: string;
  readonly EMBER_V2_ISOLATED_HARNESS?: string;
  readonly EMBER_V2_STAGING_ISOLATED?: string;
  readonly FAKE_MODEL_GATEWAY_URL?: string;
  readonly EMBER_MODEL_PROVIDER?: string;
  readonly EMBER_MODEL_ID?: string;
  readonly EMBER_MODEL_API_KEY?: string;
  readonly EXA_API_KEY?: string;
  readonly EMBER_OPENROUTER_CF_AI_GATEWAY_ACCOUNT_ID?: string;
  readonly EMBER_OPENROUTER_CF_AI_GATEWAY_ID?: string;
  readonly EMBER_OPENROUTER_CF_AI_GATEWAY_TOKEN?: string;
  readonly EMBER_MODEL_ALPHA_SCOPE?: string;
  readonly EMBER_MODEL_ALPHA_TENANT_IDS?: string;
  readonly EMBER_MODEL_ALLOW_RECURRING_BRIEFS?: string;
  readonly EMBER_MODEL_ATTEMPT_TIMEOUT_MS?: string;
  readonly EMBER_MODEL_TURN_LEASE_MS?: string;
  readonly EMBER_MODEL_BUDGET_PER_ATTEMPT_MICRO_USD?: string;
  readonly EMBER_MODEL_BUDGET_PRINCIPAL_DAILY_MICRO_USD?: string;
  readonly EMBER_MODEL_BUDGET_TENANT_DAILY_MICRO_USD?: string;
  readonly EMBER_MODEL_BUDGET_GLOBAL_DAILY_MICRO_USD?: string;
  readonly EMBER_MODEL_BUDGET_PRINCIPAL_DAILY_TURNS?: string;
  readonly GLOBAL_DAILY_CEILING_MICRO_USD?: string;
}

export interface V2ModelRuntime {
  readonly mode: 'fake' | 'real';
  readonly sandboxConfig: V2SandboxConfig;
  readonly gateway: V2StreamingModelGateway;
  readonly providerId: 'fake' | 'openai' | 'openrouter';
  readonly modelLabel: string;
  readonly rateVersion: string;
  readonly rate: ModelRateRow | null;
  readonly simulated: boolean;
  readonly budgetMode: 'simulated_full_protocol' | 'real';
  readonly allowRecurringBriefs: boolean;
  readonly attemptTimeoutMs: number;
  readonly perAttemptCeilingMicroUsd: number;
  isTenantAuthorized(tenantId: string): boolean;
  getTurnReservation(): ModelReservationInput;
  estimateBriefReservation(prompt: string): number;
}

export interface ResolveV2ModelRuntimeOptions {
  /** Test-only transport substitution for real providers. Never overrides provider URL. */
  readonly fetchImpl?: FetchLike;
  /** Test-only fake gateway injection. */
  readonly fakeGateway?: V2StreamingModelGateway;
  readonly now?: () => Date;
}

/**
 * Deterministic in-worker fake turn router for isolated V2 staging (`EMBER_MODEL_MODE=fake`):
 * delegates non-image uploaded files (such as CSVs) to `delegate_python_agent` when delegation
 * tools are enabled so iPhone and API smoke runs can exercise upload -> NL delegation -> artifact
 * download end-to-end with zero paid provider spend.
 */
function resolveInWorkerFakeTurnOutput(
  input: ConversationTurnInput,
): ConversationTurnOutput | undefined {
  if (input.allowDelegationTools === false) {
    return undefined;
  }
  const lastMessage = input.context.at(-1);
  if (lastMessage === undefined || lastMessage.role !== 'user') {
    return undefined;
  }
  const dataAttachments = (lastMessage.attachments ?? []).filter(
    (attachment) => !attachment.mediaType.toLowerCase().startsWith('image/'),
  );
  if (dataAttachments.length === 0) {
    return undefined;
  }

  const filenames = dataAttachments.map((attachment) => attachment.filename).join(', ');
  const trimmedPrompt = lastMessage.text.trim();
  const prompt = (trimmedPrompt.length > 0 ? trimmedPrompt : `Analyze ${filenames}`).slice(
    0,
    8_000,
  );
  const title = `Analyze ${dataAttachments[0]!.filename}`.slice(0, 128);
  return {
    kind: 'delegate',
    toolName: 'delegate_python_agent',
    text: `${FAKE_REPLY_PREFIX}Started bounded Python task for ${filenames}.`.slice(0, 2_000),
    finishReason: 'stop',
    delegation: {
      toolName: 'delegate_python_agent',
      arguments: {
        title,
        prompt,
        attachmentIds: dataAttachments.map((attachment) => attachment.uploadId),
      },
    },
  };
}

function createInWorkerFakeGateway(): V2StreamingModelGateway {
  const jobs = new Map<string, FakeConversationJob>();
  return new FakeStreamingModelGateway(
    {
      create(job: FakeConversationJob) {
        if ([...jobs.values()].some((stored) => stored.operationId === job.operationId)) {
          return Promise.reject(new Error('operation exists'));
        }
        jobs.set(job.handle, job);
        return Promise.resolve();
      },
      get(handle: string) {
        return Promise.resolve(jobs.get(handle) ?? null);
      },
      findByOperationId(operationId: string) {
        return Promise.resolve(
          [...jobs.values()].find((job) => job.operationId === operationId) ?? null,
        );
      },
    },
    {
      reasoningMs: 0,
      usageCostMicroUsd: 0,
      onConversationTurn: resolveInWorkerFakeTurnOutput,
    },
  );
}

function parseBoundedInt(
  raw: string | undefined,
  name: string,
  min: number,
  max: number,
): number | undefined {
  if (raw === undefined || raw.trim().length === 0) return undefined;
  const trimmed = raw.trim();
  if (!SAFE_INT_REGEX.test(trimmed)) {
    throw new Error(`Invalid integer config for ${name}`);
  }
  const value = Number(trimmed);
  if (!Number.isSafeInteger(value) || value < min || value > max) {
    throw new Error(`Out-of-range integer config for ${name}`);
  }
  return value;
}

/**
 * Resolve optional local AgentHeadDO spend ceiling overrides from Worker env.
 * Returns undefined when no overrides are configured so AgentHeadCore uses its defaults.
 */
export function resolveV2LocalCeilings(
  env: Pick<
    V2ModelRuntimeEnv,
    | 'EMBER_MODEL_BUDGET_PER_ATTEMPT_MICRO_USD'
    | 'EMBER_MODEL_BUDGET_PRINCIPAL_DAILY_MICRO_USD'
    | 'EMBER_MODEL_BUDGET_TENANT_DAILY_MICRO_USD'
    | 'EMBER_MODEL_BUDGET_PRINCIPAL_DAILY_TURNS'
  >,
): LocalBudgetCeilings | undefined {
  const perAttemptMicroUsd = parseBoundedInt(
    env.EMBER_MODEL_BUDGET_PER_ATTEMPT_MICRO_USD,
    'EMBER_MODEL_BUDGET_PER_ATTEMPT_MICRO_USD',
    1,
    V2_BUDGET_LIMITS.perAttemptMicroUsd,
  );
  const principalDailyMicroUsd = parseBoundedInt(
    env.EMBER_MODEL_BUDGET_PRINCIPAL_DAILY_MICRO_USD,
    'EMBER_MODEL_BUDGET_PRINCIPAL_DAILY_MICRO_USD',
    0,
    V2_BUDGET_LIMITS.principalDailyMicroUsd,
  );
  const tenantDailyMicroUsd = parseBoundedInt(
    env.EMBER_MODEL_BUDGET_TENANT_DAILY_MICRO_USD,
    'EMBER_MODEL_BUDGET_TENANT_DAILY_MICRO_USD',
    0,
    V2_BUDGET_LIMITS.tenantDailyMicroUsd,
  );
  const principalDailyTurns = parseBoundedInt(
    env.EMBER_MODEL_BUDGET_PRINCIPAL_DAILY_TURNS,
    'EMBER_MODEL_BUDGET_PRINCIPAL_DAILY_TURNS',
    0,
    V2_BUDGET_LIMITS.principalDailyTurns,
  );

  if (
    perAttemptMicroUsd === undefined &&
    principalDailyMicroUsd === undefined &&
    tenantDailyMicroUsd === undefined &&
    principalDailyTurns === undefined
  ) {
    return undefined;
  }

  const resolved: LocalBudgetCeilings = {
    perAttemptMicroUsd: perAttemptMicroUsd ?? V2_BUDGET_LIMITS.perAttemptMicroUsd,
    principalDailyMicroUsd: principalDailyMicroUsd ?? V2_BUDGET_LIMITS.principalDailyMicroUsd,
    tenantDailyMicroUsd: tenantDailyMicroUsd ?? V2_BUDGET_LIMITS.tenantDailyMicroUsd,
    principalDailyTurns: principalDailyTurns ?? V2_BUDGET_LIMITS.principalDailyTurns,
  };
  if (resolved.principalDailyMicroUsd > resolved.tenantDailyMicroUsd) {
    throw new Error('principalDailyMicroUsd cannot exceed tenantDailyMicroUsd');
  }
  return Object.freeze(resolved);
}

/**
 * Resolve the effective global daily ceiling, ensuring `GLOBAL_DAILY_CEILING_MICRO_USD` (which
 * `GlobalBudgetDO` reads directly) is never looser than `EMBER_MODEL_BUDGET_GLOBAL_DAILY_MICRO_USD`.
 */
export function resolveV2GlobalCeilingOverride(
  env: Pick<
    V2ModelRuntimeEnv,
    'GLOBAL_DAILY_CEILING_MICRO_USD' | 'EMBER_MODEL_BUDGET_GLOBAL_DAILY_MICRO_USD'
  >,
): number | undefined {
  const platformCeiling = parseBoundedInt(
    env.GLOBAL_DAILY_CEILING_MICRO_USD,
    'GLOBAL_DAILY_CEILING_MICRO_USD',
    0,
    V2_BUDGET_LIMITS.globalDailyMicroUsd,
  );
  const modelCeiling = parseBoundedInt(
    env.EMBER_MODEL_BUDGET_GLOBAL_DAILY_MICRO_USD,
    'EMBER_MODEL_BUDGET_GLOBAL_DAILY_MICRO_USD',
    0,
    V2_BUDGET_LIMITS.globalDailyMicroUsd,
  );
  if (modelCeiling !== undefined) {
    const effectivePlatformCeiling = platformCeiling ?? V2_BUDGET_LIMITS.globalDailyMicroUsd;
    if (effectivePlatformCeiling > modelCeiling) {
      throw new Error(
        'GLOBAL_DAILY_CEILING_MICRO_USD must be set and <= EMBER_MODEL_BUDGET_GLOBAL_DAILY_MICRO_USD so GlobalBudgetDO and AgentHeadDO share the same ceiling',
      );
    }
    return effectivePlatformCeiling;
  }
  return platformCeiling;
}

/**
 * Wrap a single-shot `ModelGateway` (`OpenAiModelGateway` / `OpenRouterModelGateway`) into the
 * V2 streaming/durable gateway interface without inventing a fake provider job handle.
 * Never yields `{ kind: 'job' }`, so interrupted in-flight requests retain conservative
 * unknown-outcome handling and are never blindly replayed.
 * Also exposes `stepPythonAgent` from the real `ModelGateway` for F's runner.
 */
export function adaptModelGatewayForV2(
  gateway: ModelGateway,
  attemptTimeoutMs: number,
  options: { readonly webSearchEnabled?: boolean; readonly maxCostMicroUsd?: number } = {},
): V2StreamingModelGateway {
  if (gateway.providerId === 'fake' || gateway.simulated) {
    throw new Error(
      'adaptModelGatewayForV2 is strictly for real non-simulated ModelGateway instances',
    );
  }
  const webSearchEnabled = options.webSearchEnabled === true;
  const maxCostMicroUsd = options.maxCostMicroUsd;
  return {
    providerId: gateway.providerId === 'openrouter' ? 'openrouter' : 'openai',
    modelLabel: gateway.modelLabel,
    simulated: false,
    webSearchEnabled,
    async *streamConversationTurn(request, signal) {
      signal.throwIfAborted();
      const remainingMs = request.deadlineAtMs - Date.now();
      if (remainingMs <= 0) {
        // Deadline already elapsed before egress; abort cleanly before fetch.
        throw new ModelGatewayFailure('model_timeout');
      }
      const timeoutMs = Math.max(1, Math.min(attemptTimeoutMs, remainingMs));
      const timeoutController = new AbortController();
      const timeoutTimer = setTimeout(() => timeoutController.abort(), timeoutMs);
      const combinedSignal = AbortSignal.any([signal, timeoutController.signal]);
      const effectiveMaxCost =
        request.input.maxCostMicroUsd !== undefined && maxCostMicroUsd !== undefined
          ? Math.min(request.input.maxCostMicroUsd, maxCostMicroUsd)
          : (request.input.maxCostMicroUsd ?? maxCostMicroUsd);
      const turnInput: ConversationTurnInput = {
        ...request.input,
        ...(webSearchEnabled && request.input.allowDelegationTools !== false
          ? { enableWebSearchTool: true }
          : {}),
        ...(effectiveMaxCost !== undefined ? { maxCostMicroUsd: effectiveMaxCost } : {}),
      };
      let result: ModelCallResult<ConversationTurnOutput>;
      try {
        result = await gateway.generateConversationTurn(turnInput, combinedSignal);
      } finally {
        clearTimeout(timeoutTimer);
      }
      signal.throwIfAborted();
      if (result.output.kind === 'reply' && result.output.text.length > 0) {
        yield { kind: 'delta', text: result.output.text };
      }
      yield { kind: 'result', result };
    },
    queryConversationJob() {
      // Single-shot Chat Completions has no resumable provider-side job handle.
      return Promise.resolve({ state: 'unavailable' });
    },
    stepPythonAgent(input, signal) {
      signal.throwIfAborted();
      const combinedSignal = AbortSignal.any([signal, AbortSignal.timeout(attemptTimeoutMs)]);
      return gateway.stepPythonAgent(input, combinedSignal);
    },
  };
}

/**
 * Resolve V2 model & sandbox runtime from Worker env. Fails closed on disabled, unapproved,
 * expired, unverified-price, invalid-credential, or missing-allowlist configurations.
 */
export function resolveV2ModelRuntime(
  env: V2ModelRuntimeEnv,
  options: ResolveV2ModelRuntimeOptions = {},
): V2ModelRuntime {
  const sandboxConfig = resolveV2SandboxConfig(env);
  const allowRecurringBriefs = resolveV2AllowRecurringBriefs(env);
  const fakeReservationMicroUsd = 250;

  if (env.EMBER_MODEL_MODE === 'fake') {
    let gateway: V2StreamingModelGateway;
    if (options.fakeGateway !== undefined) {
      gateway = options.fakeGateway;
    } else if (['local', 'test', 'ci'].includes(env.EMBER_ENV)) {
      if (env.EMBER_V2_ISOLATED_HARNESS !== 'true' || !env.FAKE_MODEL_GATEWAY_URL) {
        throw new Error('Expected isolated V2 runtime with fake model gateway');
      }
      gateway = new LoopbackFakeModelGateway(env.FAKE_MODEL_GATEWAY_URL);
    } else if (env.EMBER_ENV === 'v2-staging' && env.EMBER_V2_STAGING_ISOLATED === 'true') {
      gateway = createInWorkerFakeGateway();
    } else {
      throw new Error('Expected isolated V2 runtime with fake model gateway');
    }

    return {
      mode: 'fake',
      sandboxConfig,
      gateway,
      providerId: 'fake',
      modelLabel: FAKE_MODEL_LABEL,
      rateVersion: FAKE_V2_RATE_VERSION,
      rate: null,
      simulated: true,
      budgetMode: 'simulated_full_protocol',
      allowRecurringBriefs,
      attemptTimeoutMs: MODEL_LIMITS.attemptTimeoutMs,
      perAttemptCeilingMicroUsd: V2_BUDGET_LIMITS.perAttemptMicroUsd,
      isTenantAuthorized: () => true,
      getTurnReservation: () => ({
        budgetMode: 'simulated_full_protocol',
        providerId: 'fake',
        modelLabel: FAKE_MODEL_LABEL,
        rateVersion: FAKE_V2_RATE_VERSION,
        maxAttempts: 1,
        estimatedMicroUsd: fakeReservationMicroUsd,
      }),
      estimateBriefReservation: () => fakeReservationMicroUsd,
    };
  }

  if (env.EMBER_MODEL_MODE !== 'real') {
    throw new Error(`V2 model execution refused: mode=${JSON.stringify(env.EMBER_MODEL_MODE)}`);
  }

  const isIsolatedStaging =
    env.EMBER_ENV === 'v2-staging' && env.EMBER_V2_STAGING_ISOLATED === 'true';
  const isTestHarness =
    ['local', 'test'].includes(env.EMBER_ENV) &&
    env.EMBER_V2_ISOLATED_HARNESS === 'true' &&
    options.fetchImpl !== undefined;
  if (!isIsolatedStaging && !isTestHarness) {
    throw new Error('V2 real model execution requires isolated v2-staging environment');
  }
  if (env.NODE_ENV?.trim().toLowerCase() === 'production') {
    throw new Error('V2 real model execution refused in production NODE_ENV');
  }

  const tenantAllowlist = resolveV2AlphaTenantAllowlist(env, { maxTenants: 1 });
  const localCeilings = resolveV2LocalCeilings(env);
  const globalCeiling = resolveV2GlobalCeilingOverride(env);
  const exaApiKey = env.EXA_API_KEY?.trim() ?? '';
  const configuredAttemptTimeoutMs = parseBoundedInt(
    env.EMBER_MODEL_ATTEMPT_TIMEOUT_MS,
    'EMBER_MODEL_ATTEMPT_TIMEOUT_MS',
    1_000,
    MODEL_LIMITS.turnDeadlineMs,
  );
  // Multi-round web_search + web_fetch executes sequentially inside one gateway call; align
  // the default attempt timeout below turnDeadlineMs (55s) so it does not cut off before
  // interactive-executor's 60s web-search idle timer unless explicitly lowered in env.
  const attemptTimeoutMs =
    configuredAttemptTimeoutMs ?? (exaApiKey.length > 0 ? 55_000 : undefined);
  const leaseMs = parseBoundedInt(
    env.EMBER_MODEL_TURN_LEASE_MS,
    'EMBER_MODEL_TURN_LEASE_MS',
    1_000,
    MODEL_LIMITS.turnDeadlineMs,
  );

  const ceilings: Partial<ModelBudgetCeilings> = {
    ...(localCeilings === undefined
      ? {}
      : {
          perAttemptMicroUsd: localCeilings.perAttemptMicroUsd,
          principalDailyMicroUsd: localCeilings.principalDailyMicroUsd,
          tenantDailyMicroUsd: localCeilings.tenantDailyMicroUsd,
          principalDailyTurns: localCeilings.principalDailyTurns,
        }),
    ...(globalCeiling === undefined ? {} : { globalDailyMicroUsd: globalCeiling }),
  };

  const resolution = resolveModelExecution(
    {
      mode: 'real',
      providerId: env.EMBER_MODEL_PROVIDER,
      modelId: env.EMBER_MODEL_ID,
      apiKey: env.EMBER_MODEL_API_KEY,
      executionPurpose: 'staging_alpha',
      ceilings,
      maxAttempts: 1,
      attemptTimeoutMs,
      leaseMs,
    },
    undefined,
    options.now?.() ?? new Date(),
  );

  if (!resolution.ok || resolution.mode !== 'real') {
    const reason = resolution.ok ? 'invalid_mode' : resolution.reason;
    throw new Error(`V2 real model execution refused: ${reason}`);
  }
  if (
    resolution.executionScope !== 'staging_alpha' ||
    resolution.settings.maxAttempts !== 1 ||
    resolution.settings.modelId === null
  ) {
    throw new Error('V2 real model execution requires staging_alpha single-attempt authorization');
  }

  const modelId = resolution.settings.modelId;
  // AgentHeadDO SQLite enforces CHECK (provider_id IN ('fake', 'openai', 'openrouter'));
  // direct OpenAI-compatible providers like 'deepseek' persist under the 'openai' slot while
  // preserving exact modelLabel ('deepseek-chat') and rateVersion ('deepseek-chat-official-...').
  const providerId: 'fake' | 'openai' | 'openrouter' =
    resolution.settings.providerId === 'openrouter'
      ? 'openrouter'
      : resolution.settings.providerId === 'fake'
        ? 'fake'
        : 'openai';
  const rate = resolution.rate;
  const perAttemptCeiling = resolution.settings.ceilings.perAttemptMicroUsd;
  const webSearch: WebSearchPort | undefined =
    exaApiKey.length > 0
      ? new ExaWebSearchClient({
          apiKey: exaApiKey,
          ...(options.fetchImpl === undefined ? {} : { fetchImpl: options.fetchImpl }),
        })
      : undefined;
  const cfAiGatewayAccountId = env.EMBER_OPENROUTER_CF_AI_GATEWAY_ACCOUNT_ID?.trim() ?? '';
  const cfAiGatewayId = env.EMBER_OPENROUTER_CF_AI_GATEWAY_ID?.trim() ?? '';
  const cfAiGatewayToken = env.EMBER_OPENROUTER_CF_AI_GATEWAY_TOKEN?.trim() ?? '';
  const openRouterCloudflareAiGateway =
    cfAiGatewayAccountId.length > 0 && cfAiGatewayId.length > 0
      ? {
          accountId: cfAiGatewayAccountId,
          gatewayId: cfAiGatewayId,
          ...(cfAiGatewayToken.length > 0 ? { token: cfAiGatewayToken } : {}),
        }
      : undefined;
  const rawGateway = createModelGateway(resolution, {
    ...(options.fetchImpl === undefined ? {} : { fetchImpl: options.fetchImpl }),
    ...(webSearch === undefined ? {} : { webSearch }),
    ...(openRouterCloudflareAiGateway === undefined ? {} : { openRouterCloudflareAiGateway }),
  });
  const gateway = adaptModelGatewayForV2(rawGateway, resolution.settings.attemptTimeoutMs, {
    webSearchEnabled: webSearch !== undefined,
    maxCostMicroUsd: perAttemptCeiling,
  });

  return {
    mode: 'real',
    sandboxConfig,
    gateway,
    providerId,
    modelLabel: modelId,
    rateVersion: rate.rateVersion,
    rate,
    simulated: false,
    budgetMode: 'real',
    allowRecurringBriefs,
    attemptTimeoutMs: resolution.settings.attemptTimeoutMs,
    perAttemptCeilingMicroUsd: perAttemptCeiling,
    isTenantAuthorized(tenantId: string) {
      return tenantAllowlist.tenantIds.has(tenantId.trim().toLowerCase());
    },
    getTurnReservation() {
      const singleRoundWorstCase = estimateCostMicroUsd(
        rate,
        MODEL_LIMITS.maxInputTokens,
        MODEL_LIMITS.maxOutputTokens,
      );
      if (singleRoundWorstCase > perAttemptCeiling) {
        throw new DomainError(
          'BUDGET_EXCEEDED',
          'worst-case turn reservation exceeds per-attempt budget ceiling',
        );
      }
      // Under `maxProviderAttemptsPerTurn = 1`, one authorized turn attempt encompasses the
      // bounded multi-round `web_search` loop (at most `maxRoundsPerTurn + 1` model POSTs), all
      // strictly capped at `estimatedMicroUsd <= perAttemptCeiling` before each round's egress.
      // Exa external search fees are bounded separately via `WEB_SEARCH_LIMITS.maxCallsPerTurn`
      // and the operator's Exa API key spend cap.
      const estimatedMicroUsd =
        webSearch !== undefined
          ? Math.min(
              perAttemptCeiling,
              singleRoundWorstCase * (WEB_SEARCH_LIMITS.maxRoundsPerTurn + 1),
            )
          : singleRoundWorstCase;
      return {
        budgetMode: 'real',
        providerId,
        modelLabel: modelId,
        rateVersion: rate.rateVersion,
        maxAttempts: 1,
        estimatedMicroUsd,
      };
    },
    estimateBriefReservation(prompt: string) {
      const preflight = preflightConversationTurn({
        messages: [{ role: 'user', text: prompt }],
        allowDelegationTools: false,
        maxOutputTokens: MODEL_LIMITS.maxOutputTokens,
      });
      const estimatedMicroUsd = estimateCostMicroUsd(
        rate,
        preflight.inputTokens,
        preflight.maxOutputTokens,
      );
      if (estimatedMicroUsd > perAttemptCeiling) {
        throw new DomainError(
          'BUDGET_EXCEEDED',
          'proactive brief reservation exceeds per-attempt budget ceiling',
        );
      }
      return estimatedMicroUsd;
    },
  };
}

/** Map a `delegate` `ConversationTurnOutput` into the authoritative `B2TaskDelegationCommand`. */
export function toV2DelegationCommand(
  output: ConversationTurnOutput,
): B2TaskDelegationCommand | undefined {
  if (output.kind !== 'delegate') return undefined;
  if (output.delegation.toolName === 'delegate_python_agent') {
    const args = output.delegation.arguments;
    return {
      toolName: 'delegate_python_agent',
      ...(args.title === undefined ? {} : { title: args.title }),
      input: {
        prompt: args.prompt,
        ...(args.instructions === undefined ? {} : { instructions: args.instructions }),
        ...(args.attachmentIds === undefined || args.attachmentIds.length === 0
          ? {}
          : { attachmentIds: args.attachmentIds }),
      },
    };
  }
  const args = output.delegation.arguments;
  return {
    toolName: output.delegation.toolName,
    ...(args.title === undefined ? {} : { title: args.title }),
    input: {
      notes: args.notes,
      ...(args.instructions === undefined ? {} : { instructions: args.instructions }),
    },
  };
}
