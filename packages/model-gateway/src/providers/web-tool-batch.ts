import { ModelGatewayFailure } from '../errors.js';
import { MODEL_LIMITS } from '../limits.js';
import { estimateCostMicroUsd, type ModelRateRow } from '../rates.js';
import type { WebEvidenceCollector } from '../web-evidence.js';
import {
  WEB_SEARCH_LIMITS,
  formatWebFetchToolOutput,
  formatWebSearchToolOutput,
  validateWebFetchUrl,
  validateWebSearchQueryPrivacy,
  type WebFetchResponse,
  type WebSearchPort,
  type WebSearchQueryPrivacyContext,
  type WebSearchResponse,
} from '../web-search.js';
import {
  WEB_FETCH_TOOL_NAME,
  WEB_SEARCH_TOOL_NAME,
  estimateProviderMessagesInputTokens,
  formatWebFetchPolicyRefusal,
  formatWebSearchPrivacyRefusal,
  maxInputTokensForRemainingCost,
  parseConversationTurnChoice,
  parseWebFetchToolArguments,
  parseWebSearchToolArguments,
  truncateToolOutputToTokenBudget,
  type ProviderChatMessage,
  type completionMessageSchema,
} from './shared.js';
import type { ConversationTurnOutput, ModelCallResult, ModelUsage } from '../types.js';
import type { z } from 'zod';

export const WEB_SEARCH_MIN_FOLLOW_UP_TOOL_TOKENS = 256;
export const WEB_SEARCH_MAX_TOOL_TOKENS_PER_ROUND = 1_500;
const DISALLOWED_WEB_TOOL_NOTICE =
  'Web search/fetch limit reached for this turn. Answer the user directly now using only the conversation context and web sources already retrieved above.';

export interface DisallowedWebToolCallLike {
  readonly id?: string | undefined;
  readonly type: string;
  readonly function: { readonly name: string; readonly arguments: string };
}

/**
 * Returns true when every tool call in a provider response targets `web_search` or `web_fetch`.
 */
export function isWebOnlyToolCalls(
  toolCalls: readonly DisallowedWebToolCallLike[] | undefined,
): toolCalls is readonly DisallowedWebToolCallLike[] {
  return (
    toolCalls !== undefined &&
    toolCalls.length > 0 &&
    toolCalls.every(
      (call) =>
        call.type === 'function' &&
        (call.function.name === WEB_SEARCH_TOOL_NAME || call.function.name === WEB_FETCH_TOOL_NAME),
    )
  );
}

/**
 * Appends matched synthetic tool-limit notices after a disallowed web tool call when a search
 * round is no longer permitted, and checks whether a final no-tools synthesis pass still fits
 * the turn's token and micro-USD budget caps.
 */
export function prepareDisallowedWebToolFinalMessages(params: {
  readonly messages: ProviderChatMessage[];
  readonly assistantContent: string | null;
  readonly toolCalls: readonly DisallowedWebToolCallLike[];
  readonly round: number;
  readonly finalTools: readonly unknown[];
  readonly rate: ModelRateRow;
  readonly maxOutputTokens: number;
  readonly remainingBudgetMicroUsd: number;
}):
  | { readonly ok: true }
  | { readonly ok: false; readonly reason: 'input_tokens_over_cap' | 'budget_exhausted' } {
  const normalized = params.toolCalls.map((call, idx) => ({
    id: call.id ?? `web_disallowed_${params.round}_${idx}`,
    type: 'function' as const,
    function: {
      name: call.function.name,
      arguments: call.function.arguments,
    },
  }));

  params.messages.push({
    role: 'assistant',
    content: params.assistantContent,
    tool_calls: normalized,
  });
  for (const call of normalized) {
    params.messages.push({
      role: 'tool',
      tool_call_id: call.id,
      content: DISALLOWED_WEB_TOOL_NOTICE,
    });
  }

  const finalInputTokens = estimateProviderMessagesInputTokens(params.messages, params.finalTools);
  if (finalInputTokens > MODEL_LIMITS.maxInputTokens) {
    return { ok: false, reason: 'input_tokens_over_cap' };
  }
  const finalWorstCaseCost = estimateCostMicroUsd(
    params.rate,
    finalInputTokens,
    params.maxOutputTokens,
  );
  if (finalWorstCaseCost > params.remainingBudgetMicroUsd) {
    return { ok: false, reason: 'budget_exhausted' };
  }
  return { ok: true };
}

export interface WebSearchTurnAccumulator {
  spentMicroUsd(): number;
  recordStepUsage(stepUsage: ModelUsage | null, fallbackCostMicroUsd: number): void;
  finalizeChoice(params: {
    readonly choice: {
      readonly message: z.infer<typeof completionMessageSchema>;
      readonly finish_reason?: string | null | undefined;
    };
    readonly round: number;
    readonly canSearchThisRound: boolean;
    readonly allowDelegation: boolean;
    readonly allowSavePersonalMemory: boolean;
    readonly allowCreateProactiveSchedule: boolean;
  }): ModelCallResult<ConversationTurnOutput>;
}

/**
 * Tracks multi-round model spend conservatively and builds the final frozen turn result
 * with structured `webEvidence` and safe invalid-output diagnostics.
 */
export function createWebSearchTurnAccumulator(params: {
  readonly providerTag: 'deepseek' | 'openrouter';
  readonly modelLabel: string;
  readonly evidenceCollector: WebEvidenceCollector;
}): WebSearchTurnAccumulator {
  let accumulatedUsage: ModelUsage | null = null;
  let sawMissingUsage = false;
  let spentMicroUsd = 0;

  return {
    spentMicroUsd: () => spentMicroUsd,
    recordStepUsage(stepUsage, fallbackCostMicroUsd) {
      if (stepUsage === null) {
        sawMissingUsage = true;
        spentMicroUsd += fallbackCostMicroUsd;
        return;
      }
      spentMicroUsd += stepUsage.costMicroUsd;
      if (!sawMissingUsage) {
        accumulatedUsage =
          accumulatedUsage === null
            ? stepUsage
            : Object.freeze({
                inputTokens: accumulatedUsage.inputTokens + stepUsage.inputTokens,
                outputTokens: accumulatedUsage.outputTokens + stepUsage.outputTokens,
                costMicroUsd: accumulatedUsage.costMicroUsd + stepUsage.costMicroUsd,
                rateVersion: stepUsage.rateVersion,
              });
      }
    },
    finalizeChoice(choiceParams) {
      let output: ConversationTurnOutput;
      try {
        output = parseConversationTurnChoice(choiceParams.choice, {
          allowDelegation: choiceParams.allowDelegation,
          allowSavePersonalMemory: choiceParams.allowSavePersonalMemory,
          allowCreateProactiveSchedule: choiceParams.allowCreateProactiveSchedule,
        });
      } catch (error) {
        console.log(
          JSON.stringify({
            event: `v2.${params.providerTag}.invalid_output`,
            stage: 'parse_choice',
            round: choiceParams.round,
            canSearchThisRound: choiceParams.canSearchThisRound,
            finishReason: choiceParams.choice.finish_reason ?? null,
            contentLength:
              typeof choiceParams.choice.message.content === 'string'
                ? choiceParams.choice.message.content.trim().length
                : null,
            toolNames: (choiceParams.choice.message.tool_calls ?? []).map((c) => c.function.name),
          }),
        );
        throw error;
      }
      const webEvidence = params.evidenceCollector.build();
      return Object.freeze({
        output: webEvidence !== undefined ? { ...output, webEvidence } : output,
        usage: sawMissingUsage ? null : accumulatedUsage,
        modelLabel: params.modelLabel,
        simulated: false as const,
      });
    },
  };
}

/**
 * Checks before issuing a model round whether advertising `web_search`/`web_fetch` still leaves
 * enough token and micro-USD headroom for at least one meaningful tool payload plus a final reply.
 */
export function canAffordWebSearchRound(params: {
  readonly round: number;
  readonly totalSearchCalls: number;
  readonly messages: readonly ProviderChatMessage[];
  readonly searchTools: readonly unknown[];
  readonly finalTools: readonly unknown[];
  readonly rate: ModelRateRow;
  readonly maxOutputTokens: number;
  readonly spentMicroUsd: number;
  readonly budgetCapMicroUsd: number;
}): boolean {
  const remainingSearchCalls = WEB_SEARCH_LIMITS.maxCallsPerTurn - params.totalSearchCalls;
  if (params.round >= WEB_SEARCH_LIMITS.maxRoundsPerTurn || remainingSearchCalls <= 0) {
    return false;
  }

  const searchRoundInputTokens = estimateProviderMessagesInputTokens(
    params.messages,
    params.searchTools,
  );
  const searchRoundWorstCaseCost = estimateCostMicroUsd(
    params.rate,
    searchRoundInputTokens,
    params.maxOutputTokens,
  );
  const minFollowUpInputTokens =
    estimateProviderMessagesInputTokens(params.messages, params.finalTools) +
    WEB_SEARCH_MIN_FOLLOW_UP_TOOL_TOKENS;
  const minFollowUpCost = estimateCostMicroUsd(
    params.rate,
    minFollowUpInputTokens,
    params.maxOutputTokens,
  );

  return (
    searchRoundInputTokens <= MODEL_LIMITS.maxInputTokens &&
    minFollowUpInputTokens <= MODEL_LIMITS.maxInputTokens &&
    params.spentMicroUsd + searchRoundWorstCaseCost + minFollowUpCost <= params.budgetCapMicroUsd
  );
}

/**
 * Computes the per-call tool output token budget for a search/fetch batch while respecting both
 * remaining turn spend headroom and a soft per-round cap so multi-round evidence fits `$0.005`.
 */
export function computeWebToolBatchTokenBudget(params: {
  readonly messages: readonly ProviderChatMessage[];
  readonly finalTools: readonly unknown[];
  readonly rate: ModelRateRow;
  readonly remainingBudgetMicroUsd: number;
  readonly maxOutputTokens: number;
  readonly callCount: number;
}): number {
  const nextRoundBaseTokens = estimateProviderMessagesInputTokens(
    params.messages,
    params.finalTools,
  );
  const maxAllowedNextInputTokens = maxInputTokensForRemainingCost(
    params.rate,
    params.remainingBudgetMicroUsd,
    params.maxOutputTokens,
  );
  const availableToolTokens = maxAllowedNextInputTokens - nextRoundBaseTokens;
  const boundedRoundToolTokens = Math.min(
    availableToolTokens - 16,
    WEB_SEARCH_MAX_TOOL_TOKENS_PER_ROUND,
  );
  return Math.floor(boundedRoundToolTokens / Math.max(1, params.callCount));
}

export interface WebToolCallInput {
  readonly id: string;
  readonly name: string;
  readonly arguments: string;
}

export interface ExecuteWebToolBatchParams {
  readonly calls: readonly WebToolCallInput[];
  readonly round: number;
  readonly perCallTokenBudget: number;
  readonly webSearch: WebSearchPort | undefined;
  readonly privacyContext: WebSearchQueryPrivacyContext;
  readonly evidenceCollector: WebEvidenceCollector;
  readonly signal: AbortSignal;
}

export interface ExecuteWebToolBatchResult {
  readonly outputs: readonly { readonly id: string; readonly content: string }[];
  readonly executedCallsCount: number;
}

type SettledWebToolReceipt =
  | { readonly kind: 'search_success'; readonly response: WebSearchResponse }
  | { readonly kind: 'fetch_success'; readonly page: WebFetchResponse }
  | { readonly kind: 'failure'; readonly content: string };

interface SettledWebToolEntry {
  readonly id: string;
  readonly counted: boolean;
  readonly receipt: SettledWebToolReceipt;
}

/**
 * Executes a round's bounded `web_search` and `web_fetch` tool calls, records
 * tool receipts into `evidenceCollector` in deterministic call order, and formats
 * search tool outputs with authoritative turn-wide source indices.
 */
export async function executeWebToolCallBatch(
  params: ExecuteWebToolBatchParams,
): Promise<ExecuteWebToolBatchResult> {
  const { calls, round, perCallTokenBudget, webSearch, privacyContext, evidenceCollector, signal } =
    params;

  const settled = await Promise.all(
    calls.map(async (call): Promise<SettledWebToolEntry> => {
      if (call.name === WEB_FETCH_TOOL_NAME) {
        let args: ReturnType<typeof parseWebFetchToolArguments>;
        try {
          args = parseWebFetchToolArguments(call.arguments);
        } catch (error) {
          console.log(
            JSON.stringify({
              event: 'v2.web_tool.invalid_args',
              tool: call.name,
              round,
              argsLength: call.arguments.length,
            }),
          );
          throw error;
        }
        const validation = validateWebFetchUrl(args.url);
        if (!validation.ok) {
          console.log(
            JSON.stringify({
              event: 'v2.web_fetch.policy_refused',
              round,
              reason: validation.reason,
            }),
          );
          return {
            id: call.id,
            counted: false,
            receipt: {
              kind: 'failure',
              content: truncateToolOutputToTokenBudget(
                formatWebFetchPolicyRefusal(validation.reason),
                perCallTokenBudget,
              ),
            },
          };
        }

        if (webSearch?.fetchPage === undefined) {
          return {
            id: call.id,
            counted: false,
            receipt: {
              kind: 'failure',
              content: truncateToolOutputToTokenBudget(
                'Web fetch unavailable: page fetching is not enabled in this runtime.',
                perCallTokenBudget,
              ),
            },
          };
        }

        try {
          const page = await webSearch.fetchPage({ url: validation.url }, signal);
          return {
            id: call.id,
            counted: true,
            receipt: { kind: 'fetch_success', page },
          };
        } catch (error) {
          if (signal.aborted) {
            throw new ModelGatewayFailure('model_timeout');
          }
          const reason = error instanceof Error ? error.message.slice(0, 120) : 'fetch_failed';
          return {
            id: call.id,
            counted: true,
            receipt: {
              kind: 'failure',
              content: truncateToolOutputToTokenBudget(
                `Web fetch unavailable (${reason}). Continue without fetching this page and be honest about what could not be read.`,
                perCallTokenBudget,
              ),
            },
          };
        }
      }

      let args: ReturnType<typeof parseWebSearchToolArguments>;
      try {
        args = parseWebSearchToolArguments(call.arguments);
      } catch (error) {
        console.log(
          JSON.stringify({
            event: 'v2.web_tool.invalid_args',
            tool: call.name,
            round,
            argsLength: call.arguments.length,
          }),
        );
        throw error;
      }
      const privacy = validateWebSearchQueryPrivacy(args.query, privacyContext);
      if (!privacy.ok) {
        console.log(
          JSON.stringify({
            event: 'v2.web_search.privacy_refused',
            round,
            reason: privacy.reason,
          }),
        );
        return {
          id: call.id,
          counted: false,
          receipt: {
            kind: 'failure',
            content: truncateToolOutputToTokenBudget(
              formatWebSearchPrivacyRefusal(privacy.reason),
              perCallTokenBudget,
            ),
          },
        };
      }

      if (webSearch === undefined) {
        return {
          id: call.id,
          counted: false,
          receipt: {
            kind: 'failure',
            content: truncateToolOutputToTokenBudget(
              'Web search unavailable: search_not_configured',
              perCallTokenBudget,
            ),
          },
        };
      }

      try {
        const searchResponse = await webSearch.search(args, signal);
        return {
          id: call.id,
          counted: true,
          receipt: { kind: 'search_success', response: searchResponse },
        };
      } catch (error) {
        if (signal.aborted) {
          throw new ModelGatewayFailure('model_timeout');
        }
        const reason = error instanceof Error ? error.message.slice(0, 120) : 'search_failed';
        return {
          id: call.id,
          counted: true,
          receipt: {
            kind: 'failure',
            content: truncateToolOutputToTokenBudget(
              `Web search unavailable: ${reason}`,
              perCallTokenBudget,
            ),
          },
        };
      }
    }),
  );

  let executedCallsCount = 0;
  const outputs: { readonly id: string; readonly content: string }[] = [];

  for (const entry of settled) {
    if (entry.counted) {
      executedCallsCount += 1;
    }
    if (entry.receipt.kind === 'search_success') {
      evidenceCollector.recordSearchSuccess(entry.receipt.response.results);
      outputs.push({
        id: entry.id,
        content: truncateToolOutputToTokenBudget(
          formatWebSearchToolOutput(entry.receipt.response, undefined, {
            resolveIndex: (url) => evidenceCollector.getSourceIndexForUrl(url),
          }),
          perCallTokenBudget,
        ),
      });
    } else if (entry.receipt.kind === 'fetch_success') {
      evidenceCollector.recordFetchSuccess(entry.receipt.page);
      outputs.push({
        id: entry.id,
        content: truncateToolOutputToTokenBudget(
          formatWebFetchToolOutput(entry.receipt.page),
          perCallTokenBudget,
        ),
      });
    } else {
      evidenceCollector.recordToolFailure();
      outputs.push({
        id: entry.id,
        content: entry.receipt.content,
      });
    }
  }

  return {
    outputs,
    executedCallsCount,
  };
}
