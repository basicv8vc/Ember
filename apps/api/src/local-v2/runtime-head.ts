// eslint-disable-next-line @typescript-eslint/triple-slash-reference -- Share the minimal Workers ambient module without adding browser-conflicting globals.
/// <reference path="../../../../packages/runtime-v2/src/global-budget/cloudflare-workers.d.ts" />

import type { DurableObjectState } from '@cloudflare/workers-types/index.js';
import type { R2BucketPort } from '@ember/contracts';
import { DomainError, isDomainError, type DomainErrorCode } from '@ember/domain';
import {
  AgentEventRuntimeFacade,
  AgentHeadCore,
  D1RecoveryRegistry,
  createAgentHeadGlobalBudgetOptions,
  formatRecoveryAgentKey,
  getHeadMetaSync,
  getMainConversationSync,
  resolveDeadLetterRetrySchedule,
  type AgentHeadDeadLetterPort,
  type AgentHeadRpc,
  type AgentRecoveryTargetPort,
  type D1DatabaseLike,
  type DeviceExecutionRpc,
  type GlobalBudgetBindings,
  type ObservedTurnUsage,
  type PersonalMemoryRpc,
  type ProactiveScheduleRpc,
  type QueueLike,
  type TaskArtifactCommand,
  type TaskArtifactRpc,
  type V2DispatchEnvelope,
} from '@ember/runtime-v2';
import { DurableObject } from 'cloudflare:workers';
import type { V2AudioRuntimeEnv } from './fish-audio.js';
import type { V2ModelRuntimeEnv } from './model-runtime.js';
import { resolveV2GlobalCeilingOverride, resolveV2LocalCeilings } from './model-runtime.js';
import { resolveV2AllowRecurringBriefs } from './runtime-config.js';
import { deleteV2R2KeysStrict } from './r2-artifacts.js';
import type { EdgeAgentHeadRpc, HeadScope } from './rpc.js';

export interface LocalRuntimeEnv
  extends GlobalBudgetBindings, V2ModelRuntimeEnv, V2AudioRuntimeEnv {
  readonly AGENT_HEAD: {
    getByName(name: string): AgentHeadDO;
    idFromName(name: string): DurableObjectState['id'];
  };
  readonly D1_RECOVERY: D1DatabaseLike;
  readonly DURABLE_TURN_QUEUE: QueueLike<V2DispatchEnvelope>;
  readonly AGENT_TASK_QUEUE: QueueLike<V2DispatchEnvelope>;
  readonly EMBER_BLOBS?: R2BucketPort;
  readonly EMBER_V2_ALLOWED_HOST?: string;
  readonly EMBER_V2_STAGING_ALLOWED_SUBJECTS?: string;
  readonly EMBER_APPLE_BUNDLE_ID?: string;
  readonly EMBER_APPLE_CLOCK_SKEW_SECONDS?: string;
  readonly EMBER_APPLE_MAX_TOKEN_AGE_SECONDS?: string;
  readonly EMBER_APPLE_JWKS_TIMEOUT_MS?: string;
  readonly EMBER_APPLE_JWKS_COOLDOWN_MS?: string;
  readonly EMBER_APPLE_JWKS_CACHE_MAX_AGE_MS?: string;
  readonly EMBER_V2_DURABLE_TURN_QUEUE_NAME?: string;
  readonly EMBER_V2_DURABLE_TURN_DLQ_NAME?: string;
  readonly EMBER_V2_AGENT_TASK_QUEUE_NAME?: string;
  readonly EMBER_V2_AGENT_TASK_DLQ_NAME?: string;
}

type LocalEdgeRpc = EdgeAgentHeadRpc &
  DeviceExecutionRpc &
  PersonalMemoryRpc &
  ProactiveScheduleRpc &
  TaskArtifactRpc;
type CoreEdgeRpc = AgentHeadRpc &
  DeviceExecutionRpc &
  PersonalMemoryRpc &
  ProactiveScheduleRpc &
  TaskArtifactRpc;
type EdgeMethod = keyof LocalEdgeRpc;
type EdgeRequest<K extends EdgeMethod> = Parameters<CoreEdgeRpc[K]>[0];
type EdgeResult<K extends EdgeMethod> = Awaited<ReturnType<CoreEdgeRpc[K]>>;
type RpcResult<T> = { readonly value: T } | { readonly code: DomainErrorCode };

export function getHead(env: LocalRuntimeEnv, tenantId: string, agentId: string) {
  return env.AGENT_HEAD.getByName(formatRecoveryAgentKey(tenantId, agentId));
}

export function createEdgeRpc(head: AgentHeadDO): LocalEdgeRpc {
  async function call<K extends EdgeMethod>(
    method: K,
    request: EdgeRequest<K>,
  ): Promise<EdgeResult<K>> {
    const result = await head.edgeRpc(method, request);
    if ('code' in result) throw new DomainError(result.code);
    return result.value;
  }

  return {
    prepareTurn: (req) => call('prepareTurn', req),
    markAttemptSent: (req) => call('markAttemptSent', req),
    renewTurnLease: (req) => call('renewTurnLease', req),
    commitTurn: (req) => call('commitTurn', req),
    handoffTurnToDurable: (req) => call('handoffTurnToDurable', req),
    readMessages: (req) => call('readMessages', req),
    readWebEvidence: (req) => call('readWebEvidence', req),
    findSubmissionReceipt: (req) => call('findSubmissionReceipt', req),
    getTurn: (req) => call('getTurn', req),
    cancelTurn: (req) => call('cancelTurn', req),
    clearTranscript: (req) => call('clearTranscript', req),
    deviceExecution: (req) => call('deviceExecution', req),
    personalMemory: (req) => call('personalMemory', req),
    proactiveSchedule: (req) => call('proactiveSchedule', req),
    taskArtifacts: (req) => call('taskArtifacts', req),
  };
}

export class AgentHeadDO
  extends DurableObject<LocalRuntimeEnv>
  implements AgentRecoveryTargetPort, AgentHeadDeadLetterPort
{
  #runtime: { core: AgentHeadCore; events: AgentEventRuntimeFacade } | undefined;

  constructor(
    private readonly state: DurableObjectState,
    private readonly bindings: LocalRuntimeEnv,
  ) {
    super(state, bindings);
  }

  #load(bootstrap?: HeadScope) {
    if (this.#runtime !== undefined) return this.#runtime;

    const storage = this.state.storage;
    const anchored =
      storage.sql.exec('SELECT name FROM sqlite_master WHERE name = ?', 'agent_head_meta').toArray()
        .length > 0;
    const meta = anchored ? getHeadMetaSync(storage.sql) : null;
    const scope = meta === null ? bootstrap : { tenantId: meta.tenant_id, agentId: meta.agent_id };
    if (
      scope === undefined ||
      !this.state.id.equals(
        this.bindings.AGENT_HEAD.idFromName(formatRecoveryAgentKey(scope.tenantId, scope.agentId)),
      )
    ) {
      throw new DomainError('NOT_FOUND', 'agent head identity is unavailable');
    }

    // Core offers the business port before it needs the facade's recovery hooks.
    let events!: AgentEventRuntimeFacade;
    const registry = new D1RecoveryRegistry(this.bindings.D1_RECOVERY);
    const localCeilings = resolveV2LocalCeilings(this.bindings);
    resolveV2GlobalCeilingOverride(this.bindings);
    const allowRecurringModelBriefs = resolveV2AllowRecurringBriefs(this.bindings);
    const defaultGlobalBudgetOpts = createAgentHeadGlobalBudgetOptions(this.bindings);
    const core: AgentHeadCore = new AgentHeadCore({
      ...scope,
      storage,
      recoveryRegistry: registry,
      ...defaultGlobalBudgetOpts,
      ...(localCeilings === undefined ? {} : { localCeilings }),
      allowRecurringModelBriefs,
      deleteR2Keys: (keys) => deleteV2R2KeysStrict(this.bindings.EMBER_BLOBS, keys),
      eventRuntimeFactory(business) {
        events = new AgentEventRuntimeFacade({ ...scope, storage, business });
        return {
          recoveryAdmission: events.coverage,
          eventCoordinator: events.outbox,
          recoveryHooks: events.asTurnRecoveryHooks({
            globalBudget: { settleGlobal: (payload) => budget.settleGlobal(payload) },
          }),
        };
      },
    });
    const budget = core.createGlobalBudgetSettlePort();
    if (meta !== null) {
      // Apply pending DO SQLite migrations when an existing head wakes up on a newer deploy.
      core.ensureMigrations();
    }
    this.#runtime = { core, events };
    return this.#runtime;
  }

  bootstrap(scope: HeadScope, conversationId: string) {
    return Promise.resolve(this.#load(scope).core.bootstrapHead({ conversationId }));
  }

  async projectConversation(scope: HeadScope) {
    const identity = await this.#load().core.getMainConversation(scope);
    if (identity === null) return null;
    const row = getMainConversationSync(this.state.storage.sql)!;
    return {
      conversation_id: identity.conversationId,
      transcript_epoch: identity.transcriptEpoch,
      created_at: new Date(row.created_at_ms).toISOString(),
      updated_at: new Date(row.updated_at_ms).toISOString(),
    };
  }

  async edgeRpc<K extends EdgeMethod>(
    method: K,
    req: EdgeRequest<K>,
  ): Promise<RpcResult<EdgeResult<K>>> {
    try {
      const core = this.#load().core;
      // DO RPC serializes Error objects without domain fields. Preserve the safe code.
      const invoke = core[method] as (request: EdgeRequest<K>) => Promise<EdgeResult<K>>;
      return { value: await invoke.call(core, req) };
    } catch (error) {
      if (!isDomainError(error)) throw error;
      if (error.code === 'DB_UNAVAILABLE') {
        console.error(
          JSON.stringify({
            event: 'v2.agent_head.edge_rpc_unavailable',
            method,
            code: error.code,
            diagnostic: error.diagnostic.slice(0, 240),
          }),
        );
      }
      return { code: error.code };
    }
  }

  recordTurnUsage(req: ObservedTurnUsage) {
    return this.#load().core.turnService.recordTurnUsage(req);
  }

  markAttemptSent(req: Parameters<AgentHeadRpc['markAttemptSent']>[0]) {
    return this.#load().core.markAttemptSent(req);
  }

  reserveTaskModelAttempt(req: Parameters<AgentHeadCore['reserveTaskModelAttempt']>[0]) {
    return this.#load().core.reserveTaskModelAttempt(req);
  }

  settleTaskModelAttempt(req: Parameters<AgentHeadCore['settleTaskModelAttempt']>[0]) {
    return this.#load().core.settleTaskModelAttempt(req);
  }

  renewTaskLease(req: Parameters<AgentHeadCore['renewTaskLease']>[0]) {
    return this.#load().core.renewTaskLease(req);
  }

  loadTaskCheckpoint(req: Parameters<AgentHeadCore['loadTaskCheckpoint']>[0]) {
    return this.#load().core.loadTaskCheckpoint(req);
  }

  saveTaskCheckpoint(req: Parameters<AgentHeadCore['saveTaskCheckpoint']>[0]) {
    return this.#load().core.saveTaskCheckpoint(req);
  }

  claimDurableWork(req: Parameters<AgentHeadCore['claimDurableWork']>[0]) {
    return this.#load().core.claimDurableWork(req);
  }

  commitDurableResult(req: Parameters<AgentHeadCore['commitDurableResult']>[0]) {
    return this.#load().core.commitDurableResult(req);
  }

  taskArtifacts(req: TaskArtifactCommand) {
    return this.#load().core.taskArtifacts(req);
  }

  reconcileFromRegistry(req: Parameters<AgentHeadCore['reconcileFromRegistry']>[0]) {
    return this.#load().core.reconcileFromRegistry(req);
  }

  confirmRegistryPlan(req: Parameters<AgentHeadCore['confirmRegistryPlan']>[0]) {
    return this.#load().core.confirmRegistryPlan(req);
  }

  async onDispatchDeadLetter(req: Parameters<AgentHeadDeadLetterPort['onDispatchDeadLetter']>[0]) {
    const { events } = this.#load();
    const { envelope, errorCode, nowMs, graceMs } = req;
    const result = this.state.storage.transactionSync(() => {
      const row = events.outbox.getOutboxByIdSync(envelope.eventId);
      const target = events.business.inspectOutboxTargetSync(
        envelope.entityKind,
        envelope.entityId,
      );
      if (
        row === null ||
        row.queue_name !== envelope.queueName ||
        row.entity_kind !== envelope.entityKind ||
        row.entity_id !== envelope.entityId ||
        row.fence_epoch !== envelope.fenceEpoch ||
        target.currentLeaseEpoch !== envelope.fenceEpoch ||
        !target.exists ||
        target.isTerminal ||
        target.cancelRequested
      )
        return { action: 'ignored_stale_or_terminal', alarmAtMs: null } as const;

      const retry = resolveDeadLetterRetrySchedule({
        nowMs,
        deadlineAtMs: target.deadlineAtMs,
        graceMs,
        isTerminalOrCancelled: false,
      });
      if (
        retry.alarmAtMs === null ||
        !events.outbox.applyOutboxDeadLetterSync({
          outboxId: envelope.eventId,
          fenceEpoch: envelope.fenceEpoch,
          errorCode,
          nowMs,
          nextAttemptAtMs: Math.max(nowMs, retry.alarmAtMs),
        })
      )
        return { action: 'ignored_stale_or_terminal', alarmAtMs: null } as const;

      return { action: retry.action, alarmAtMs: events.outbox.recomputeAlarmSync(nowMs) };
    });
    if (result.action !== 'ignored_stale_or_terminal') {
      await events.alarm.syncPlatformAlarm(result.alarmAtMs, nowMs);
    }
    return result;
  }

  async runRecoveryAlarmCycle(nowMs: number) {
    const { core, events } = this.#load();
    await events.handleAlarm({
      nowMs,
      queues: {
        durable_turn: this.bindings.DURABLE_TURN_QUEUE,
        agent_task: this.bindings.AGENT_TASK_QUEUE,
      },
      globalBudget: core.createGlobalBudgetSettlePort(),
      registry: new D1RecoveryRegistry(this.bindings.D1_RECOVERY),
      afterWork: (cycleNowMs) => core.flushDeletedR2Keys(cycleNowMs, { skipAlarmSync: true }),
    });
  }

  override alarm() {
    return this.runRecoveryAlarmCycle(Date.now());
  }
}
