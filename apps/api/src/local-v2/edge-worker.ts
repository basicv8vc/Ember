import {
  B1SendMessageReceiptSchema,
  B1SendMessageRequestSchema,
  IdSchema,
  type B1TaskCancelDto,
  type B1TaskDetailDto,
  type B1TaskEventPageDto,
  type B1TaskListDto,
  type B1TaskResultDto,
  type B3StagedUploadReceiptDto,
  type B3TaskArtifactsListDto,
  type R2BucketPort,
} from '@ember/contracts';
import { DomainError, isDomainError, type AuthContext } from '@ember/domain';
import {
  FAKE_MODEL_LABEL,
  FAKE_V2_RATE_VERSION,
  MODEL_LIMITS,
  type ModelRateRow,
} from '@ember/model-gateway';
import {
  type DeviceExecutionRpc,
  type PersonalMemoryRpc,
  type ProactiveScheduleRpc,
  type TaskArtifactCommand,
  type TaskArtifactResponse,
  type TaskArtifactRpc,
  type V2CheckArtifactsCommittedDto,
  type V2PythonTaskSubmitResultDto,
  type V2TaskArtifactDownloadDto,
} from '@ember/runtime-v2';
import { Hono, type MiddlewareHandler } from 'hono';
import type { B1SessionRuntime } from '../auth/b1-auth-runtime.js';
import { requireSessionAuth } from '../auth/session-authenticator.js';
import { createB1SessionRoutes } from '../auth/session-routes.js';
import { createConversationMessageReadRoutes } from '../conversation/message-read-routes.js';
import {
  createConversationMessageWriteRoutes,
  MAX_MESSAGE_REQUEST_BYTES,
} from '../conversation/message-write-routes.js';
import {
  generateRequestId,
  requestIdMiddleware,
  requestIdOf,
  type AppBindings,
} from '../http/app-context.js';
import { readBoundedBodyBytes, readJsonBody } from '../http/bounded-body.js';
import {
  respondInvalidArgument,
  respondNotFound,
  respondWithDomainError,
  toInternalErrorResponse,
} from '../http/error-mapping.js';
import type { ReadinessCheck } from '../readiness.js';
import { createB1TaskRoutes } from '../tasks/b1-task-routes.js';
import { createB1TurnRoutes } from '../turns/turn-routes.js';
import { createB3UploadArtifactRoutes } from '../uploads/b3-upload-artifact-routes.js';
import { V2_AUDIO_MOUNT_PATH, createAudioRoutes, type LiveTtsProxyConfig } from './audio-routes.js';
import { createDeviceRoutes } from './device-routes.js';
import type { V2AudioGateway } from './fish-audio.js';
import { createMemoryRoutes } from './memory-routes.js';
import { createProactiveScheduleRoutes } from './proactive-schedule-routes.js';
import { createPythonTaskRoutes } from './python-task-routes.js';
import { V2_WEB_EVIDENCE_MOUNT_PATH, createWebEvidenceRoutes } from './web-evidence-routes.js';
import {
  INTERACTIVE_TIMING,
  executeInteractive,
  type InteractiveExecution,
  type ReportObservedTurnUsage,
} from './interactive-executor.js';
import type { V2StreamingModelGateway } from './model-runtime.js';
import {
  encodeBytesBase64,
  resolveV2StoredFileBytes,
  stageV2UploadWithR2,
} from './r2-artifacts.js';
import type { EdgeAgentHeadRpc, PrepareTurnRequest, ResolvedMessageAttachment } from './rpc.js';

const LOCAL_STREAM_PATH = '/v2/conversations/:conversationId/messages/stream';
const B1_DURABLE_TIMING = {
  // Agent Head assigns no interactive lease when executionMode is durable_queue.
  leaseMs: 25_000,
  interactiveDeadlineMs: 22_000,
  turnDeadlineMs: MODEL_LIMITS.turnDeadlineMs,
};
// D's ordinary fake completion reports 120 micro-USD. Leave room for normal simulated
// calls and use larger scripted amounts to exercise the actual overage path.
const SIMULATED_RESERVATION_MICRO_USD = 250;
const SSE_MAX_BUFFERED_BYTES = 32 * 1024;
const SSE_HEARTBEAT_INTERVAL_MS = 5_000;
const SSE_ENCODER = new TextEncoder();
const SSE_HEARTBEAT_FRAME = SSE_ENCODER.encode(': keepalive\n\n');

interface LocalWorkerContext {
  waitUntil(work: Promise<void>): void;
}

export interface ResolvedAgentHead {
  readonly agentId: string;
  readonly conversationId: string;
  readonly rpc: EdgeAgentHeadRpc &
    Partial<DeviceExecutionRpc> &
    Partial<PersonalMemoryRpc> &
    Partial<ProactiveScheduleRpc> &
    Partial<TaskArtifactRpc>;
}

export interface LocalV2EdgeDependencies {
  /** Host supplies V1 session ports and an agent-head-backed B1 /me projection. */
  readonly sessions: B1SessionRuntime;
  /** Optional readiness probe for GET /readyz (e.g. D1_RECOVERY SELECT 1). */
  readonly readiness?: ReadinessCheck;
  /** Optional clock seam for deterministic health timestamps in tests. */
  readonly now?: () => Date;
  /** Allowed Hostnames for incoming requests. Defaults to loopback only. */
  readonly allowedHosts?: readonly string[];
  /** Optional Cloudflare R2 bucket for >1 MiB V2 uploads and task artifacts. */
  readonly r2Bucket?: R2BucketPort;
  /** Optional Fish Audio (or local fake) gateway for V2 audio transcription & synthesis. */
  readonly audioGateway?: V2AudioGateway | null;
  /** Optional Fish Audio live WebSocket TTS proxy config. */
  readonly audioLiveConfig?: LiveTtsProxyConfig;
  /** Resolve the canonical head from verified identity; request path IDs never select a head. */
  resolveAgentHead(auth: AuthContext): Promise<ResolvedAgentHead | null>;
  /** Read already-authorized local staged metadata, including attachments on accepted replays. */
  resolveAttachments?(
    auth: AuthContext,
    ids: readonly string[],
    clientSubmissionId?: string,
  ): Promise<readonly ResolvedMessageAttachment[]>;
  readonly stream?: {
    readonly gateway: Pick<V2StreamingModelGateway, 'streamConversationTurn'>;
    readonly reportObservedUsage: ReportObservedTurnUsage;
    readonly expectedSimulated?: boolean;
    readonly preflightRate?: ModelRateRow | null;
    readonly authorizeModelTurn?: (auth: AuthContext) => void;
    readonly resolveModelReservation?: (
      auth: AuthContext,
    ) => PrepareTurnRequest['modelReservation'];
  };
}

/** Separate Worker fetch handler for local composition. The existing API does not mount it. */
export function createLocalV2EdgeWorker(deps: LocalV2EdgeDependencies) {
  return {
    async fetch(request: Request, _env?: unknown, ctx?: LocalWorkerContext): Promise<Response> {
      const requestId = generateRequestId();
      const app = new Hono<AppBindings>();
      const hostname = new URL(request.url).hostname;
      let auth: AuthContext | undefined;
      let resolution: Promise<ResolvedAgentHead & { readonly auth: AuthContext }> | undefined;

      const sessions: B1SessionRuntime['service'] = {
        createSession: (identity) => deps.sessions.service.createSession(identity),
        refreshSession: (token: string) => deps.sessions.service.refreshSession(token),
        logout: (token: string) => deps.sessions.service.logout(token),
        async resolveActiveSession(token: string) {
          const session = await callRuntime(() =>
            deps.sessions.service.resolveActiveSession(token),
          );
          auth = session?.auth;
          return session;
        },
      };

      function head(): Promise<ResolvedAgentHead & { readonly auth: AuthContext }> {
        const caller = auth;
        if (caller === undefined) throw new DomainError('UNAUTHENTICATED', 'session required');
        resolution ??= callRuntime(() => deps.resolveAgentHead(caller)).then((resolved) => {
          if (resolved === null) throw new DomainError('NOT_FOUND', 'no agent head for session');
          return { ...resolved, auth: caller };
        });
        return resolution;
      }

      async function prepare(
        conversationId: string,
        message: PrepareTurnRequest['request'],
        executionMode: PrepareTurnRequest['executionMode'],
      ) {
        const resolved = await head();
        deps.stream?.authorizeModelTurn?.(resolved.auth);
        if (resolved.conversationId.toLowerCase() !== conversationId.toLowerCase()) {
          throw new DomainError('NOT_FOUND', 'conversation is not visible');
        }
        const scope = { ...resolved.auth, agentId: resolved.agentId, requestId };
        const attachmentIds = message.attachment_ids?.map((id) => id.toLowerCase());
        const resolvedAttachments =
          attachmentIds === undefined
            ? undefined
            : await callRuntime(() => {
                if (deps.resolveAttachments === undefined) {
                  throw new DomainError(
                    'INVALID_ARGUMENT',
                    'staged attachments are unavailable in the local runtime',
                  );
                }
                return deps.resolveAttachments(
                  resolved.auth,
                  attachmentIds,
                  message.client_submission_id.toLowerCase(),
                );
              });
        const workerId = crypto.randomUUID();
        const timing =
          executionMode === 'fast_interactive' ? INTERACTIVE_TIMING : B1_DURABLE_TIMING;
        const outcome = await callRuntime(() =>
          resolved.rpc.prepareTurn({
            scope,
            conversationId: resolved.conversationId,
            request: {
              ...message,
              client_submission_id: message.client_submission_id.toLowerCase(),
              ...(attachmentIds === undefined ? {} : { attachment_ids: attachmentIds }),
            },
            ...(resolvedAttachments === undefined ? {} : { resolvedAttachments }),
            executionMode,
            workerId,
            leaseMs: timing.leaseMs,
            interactiveDeadlineMs: timing.interactiveDeadlineMs,
            turnDeadlineMs: timing.turnDeadlineMs,
            modelReservation: deps.stream?.resolveModelReservation?.(resolved.auth) ?? {
              budgetMode: 'simulated_full_protocol',
              providerId: 'fake',
              modelLabel: FAKE_MODEL_LABEL,
              rateVersion: FAKE_V2_RATE_VERSION,
              maxAttempts: 1,
              estimatedMicroUsd: SIMULATED_RESERVATION_MICRO_USD,
            },
          }),
        );
        return { outcome, resolved, scope, workerId };
      }

      app.use(
        '*',
        requestIdMiddleware(() => requestId),
      );
      const allowedHosts = deps.allowedHosts ?? ['localhost', '127.0.0.1', '[::1]'];
      const hostGuard: MiddlewareHandler<AppBindings> = async (c, next) => {
        if (!allowedHosts.includes(hostname.toLowerCase())) {
          return respondNotFound(c, 'local V2 entry');
        }
        c.header('Cache-Control', 'no-store');
        await next();
      };
      app.use('*', hostGuard);
      app.notFound((c) => respondNotFound(c, 'unknown route'));
      app.onError((error, c) =>
        isDomainError(error)
          ? respondWithDomainError(c, error)
          : c.json(toInternalErrorResponse(requestIdOf(c)), 500),
      );

      const now = deps.now ?? (() => new Date());
      app.get('/healthz', (c) =>
        c.json(
          {
            status: 'ok',
            service: 'ember-v2-edge',
            checkedAt: now().toISOString(),
          },
          200,
        ),
      );
      app.get('/readyz', async (c) => {
        const result =
          deps.readiness === undefined
            ? {
                status: 'unavailable' as const,
                checks: { d1_recovery: { status: 'not_configured' as const } },
              }
            : await deps.readiness();
        return c.json(
          {
            status: result.status,
            checks: result.checks,
            checkedAt: now().toISOString(),
          },
          result.status === 'ready' ? 200 : 503,
        );
      });

      app.route('/v1', createB1SessionRoutes({ runtime: { ...deps.sessions, service: sessions } }));
      app.route(
        '/v1',
        createConversationMessageWriteRoutes({
          session: sessions,
          conversations: {
            async submitUserMessage(command) {
              return (await prepare(command.conversationId, command.request, 'durable_queue'))
                .outcome;
            },
          },
        }),
      );
      app.route(
        '/v1',
        createConversationMessageReadRoutes({
          session: sessions,
          conversations: {
            async readMessages(command) {
              const { rpc, agentId } = await head();
              return callRuntime(() =>
                rpc.readMessages({
                  ...command,
                  conversationId: command.conversationId.toLowerCase(),
                  agentId,
                }),
              );
            },
            async findSubmissionReceipt(command) {
              const { rpc, agentId } = await head();
              return callRuntime(() =>
                rpc.findSubmissionReceipt({
                  ...command,
                  clientSubmissionId: command.clientSubmissionId.toLowerCase(),
                  agentId,
                }),
              );
            },
          },
        }),
      );
      app.route(
        '/v1',
        createB1TurnRoutes({
          sessions,
          repository: {
            async getTurn(command) {
              const { rpc, agentId } = await head();
              return callRuntime(() =>
                rpc.getTurn({
                  ...command,
                  conversationId: command.conversationId.toLowerCase(),
                  turnId: command.turnId.toLowerCase(),
                  agentId,
                }),
              );
            },
            async cancelTurn(command) {
              const { rpc, agentId } = await head();
              return callRuntime(() =>
                rpc.cancelTurn({
                  ...command,
                  conversationId: command.conversationId.toLowerCase(),
                  turnId: command.turnId.toLowerCase(),
                  agentId,
                }),
              );
            },
          },
        }),
      );

      app.delete(
        '/v1/me/conversation/messages',
        requireSessionAuth({ service: sessions }),
        async (c) => {
          const body = await readBoundedBodyBytes(c.req.raw, 0);
          if (body.ok || body.reason !== 'empty_body' || hasExtraInput(c.req.raw)) {
            return respondInvalidArgument(c, 'transcript deletion takes no query or body');
          }
          const { rpc, agentId, conversationId } = await head();
          const result = await callRuntime(() =>
            rpc.clearTranscript({ tenantId: c.get('auth').tenantId, agentId, conversationId }),
          );
          return c.json({
            deleted_messages: result.deletedMessages,
            deleted_turns: result.deletedTurns,
            transcript_epoch: result.transcriptEpoch,
          });
        },
      );

      app.route(
        '/v2',
        createDeviceRoutes(requireSessionAuth({ service: sessions }), async (command) => {
          const resolved = await head();
          const execute = resolved.rpc.deviceExecution;
          if (execute === undefined) throw new DomainError('NOT_FOUND');
          return callRuntime(() =>
            execute({ ...command, ...resolved.auth, agentId: resolved.agentId, requestId }),
          );
        }),
      );

      app.route(
        '/v2',
        createMemoryRoutes(requireSessionAuth({ service: sessions }), async (command) => {
          const resolved = await head();
          const execute = resolved.rpc.personalMemory;
          if (execute === undefined) throw new DomainError('NOT_FOUND');
          return callRuntime(() =>
            execute({ ...command, ...resolved.auth, agentId: resolved.agentId, requestId }),
          );
        }),
      );

      app.route(
        '/v2',
        createProactiveScheduleRoutes(
          requireSessionAuth({ service: sessions }),
          async (command) => {
            const resolved = await head();
            const execute = resolved.rpc.proactiveSchedule;
            if (execute === undefined) throw new DomainError('NOT_FOUND');
            return callRuntime(() =>
              execute({ ...command, ...resolved.auth, agentId: resolved.agentId, requestId }),
            );
          },
        ),
      );

      app.route(
        V2_AUDIO_MOUNT_PATH,
        createAudioRoutes({
          authMiddleware: requireSessionAuth({ service: sessions }),
          gateway: deps.audioGateway ?? null,
          ...(deps.audioLiveConfig === undefined ? {} : { liveTtsConfig: deps.audioLiveConfig }),
        }),
      );

      app.route(
        V2_WEB_EVIDENCE_MOUNT_PATH,
        createWebEvidenceRoutes({
          session: sessions,
          async readWebEvidence(command) {
            const { rpc, agentId } = await head();
            return callRuntime(() =>
              rpc.readWebEvidence({
                ...command,
                conversationId: command.conversationId.toLowerCase(),
                agentId,
              }),
            );
          },
        }),
      );

      type ScopedTaskArtifactCommand = TaskArtifactCommand extends infer T
        ? T extends TaskArtifactCommand
          ? Omit<T, 'tenantId' | 'principalId' | 'agentId' | 'requestId'>
          : never
        : never;

      const runTaskArtifacts = async (
        command: ScopedTaskArtifactCommand,
      ): Promise<TaskArtifactResponse> => {
        const resolved = await head();
        const execute = resolved.rpc.taskArtifacts;
        if (execute === undefined) throw new DomainError('NOT_FOUND');
        return callRuntime(() =>
          execute({
            ...command,
            ...resolved.auth,
            agentId: resolved.agentId,
            requestId,
          }),
        );
      };

      app.route(
        '/v1',
        createB1TaskRoutes({
          session: sessions,
          taskResults: {
            async getTaskResult(_tenantId, taskId) {
              return (await runTaskArtifacts({
                kind: 'get_task_result',
                taskId,
              })) as B1TaskResultDto | null;
            },
          },
          taskReads: {
            async listTasks(_tenantId, query) {
              return (await runTaskArtifacts({
                kind: 'list_tasks',
                ...(query?.status === undefined ? {} : { status: query.status }),
                ...(query?.limit === undefined ? {} : { limit: query.limit }),
                ...(query?.after === undefined ? {} : { after: query.after }),
              })) as B1TaskListDto;
            },
            async getTaskDetail(_tenantId, taskId) {
              return (await runTaskArtifacts({
                kind: 'get_task',
                taskId,
              })) as B1TaskDetailDto | null;
            },
            async listTaskEvents(_tenantId, taskId, after) {
              return (await runTaskArtifacts({
                kind: 'list_task_events',
                taskId,
                ...(after === undefined ? {} : { after }),
              })) as B1TaskEventPageDto | null;
            },
            async cancelTask(_tenantId, taskId) {
              return (await runTaskArtifacts({
                kind: 'cancel_task',
                taskId,
              })) as B1TaskCancelDto | null;
            },
          },
        }),
      );

      app.route(
        '/v1',
        createB3UploadArtifactRoutes({
          session: sessions,
          uploads: {
            async stageUpload(auth, input) {
              if (deps.r2Bucket !== undefined) {
                return stageV2UploadWithR2({
                  bucket: deps.r2Bucket,
                  tenantId: auth.tenantId,
                  filename: input.filename,
                  mediaType: input.mediaType,
                  bytes: input.bytes,
                  registerInDo: async (cmd) =>
                    (await runTaskArtifacts({
                      kind: 'stage_upload',
                      ...cmd,
                    })) as B3StagedUploadReceiptDto,
                  checkCommitted: async (artifactIds) =>
                    (await runTaskArtifacts({
                      kind: 'check_artifacts_committed',
                      artifactIds,
                    })) as V2CheckArtifactsCommittedDto,
                });
              }
              return (await runTaskArtifacts({
                kind: 'stage_upload',
                filename: input.filename,
                mediaType: input.mediaType,
                contentBase64: encodeBytesBase64(input.bytes),
              })) as B3StagedUploadReceiptDto;
            },
            async listTaskArtifacts(_auth, taskId) {
              return (await runTaskArtifacts({
                kind: 'list_task_artifacts',
                taskId,
              })) as B3TaskArtifactsListDto | null;
            },
            async getTaskArtifactDownload(_auth, artifactId) {
              const downloaded = (await runTaskArtifacts({
                kind: 'download_artifact',
                artifactId,
              })) as V2TaskArtifactDownloadDto | null;
              if (downloaded === null) return null;
              const bytes = await resolveV2StoredFileBytes(downloaded, deps.r2Bucket);
              return {
                artifactId: downloaded.artifactId,
                filename: downloaded.filename,
                mediaType: downloaded.mediaType,
                sha256: downloaded.sha256,
                size: downloaded.size,
                bytes,
              };
            },
            sweepExpiredUnboundUploads() {
              return Promise.resolve({ removed: 0 });
            },
          },
        }),
      );

      app.route(
        '/v2',
        createPythonTaskRoutes(requireSessionAuth({ service: sessions }), async (command) => {
          const resolved = await head();
          deps.stream?.authorizeModelTurn?.(resolved.auth);
          return (await runTaskArtifacts(command)) as V2PythonTaskSubmitResultDto;
        }),
      );

      const stream = deps.stream;
      if (stream !== undefined) {
        app.post(LOCAL_STREAM_PATH, requireSessionAuth({ service: sessions }), async (c) => {
          const conversation = IdSchema.safeParse(c.req.param('conversationId'));
          if (
            !conversation.success ||
            hasExtraInput(c.req.raw) ||
            c.req.header('idempotency-key') !== undefined
          ) {
            return respondInvalidArgument(c, 'invalid stream request');
          }
          const body = await readJsonBody(c.req.raw, MAX_MESSAGE_REQUEST_BYTES);
          const message = body.ok ? B1SendMessageRequestSchema.safeParse(body.value) : undefined;
          if (!message?.success) return respondInvalidArgument(c, 'invalid message');

          const { outcome, resolved, scope, workerId } = await prepare(
            conversation.data,
            message.data,
            'fast_interactive',
          );
          const receipt = B1SendMessageReceiptSchema.parse(outcome.receipt);
          const disconnect = new AbortController();
          let heartbeatTimer: ReturnType<typeof setInterval> | undefined;
          const stopHeartbeat = () => {
            if (heartbeatTimer !== undefined) {
              clearInterval(heartbeatTimer);
              heartbeatTimer = undefined;
            }
          };
          const detach = () => {
            stopHeartbeat();
            disconnect.abort();
          };
          c.req.raw.signal.addEventListener('abort', detach, { once: true });
          if (c.req.raw.signal.aborted) detach();

          let readerCancelled = false;
          const bodyStream = new ReadableStream<Uint8Array>(
            {
              start(controller) {
                const enqueueFrame = (frame: Uint8Array): void => {
                  if (disconnect.signal.aborted || readerCancelled) return;
                  if ((controller.desiredSize ?? 0) < frame.byteLength) {
                    detach();
                    return;
                  }
                  try {
                    controller.enqueue(frame);
                  } catch {
                    detach();
                  }
                };
                const emit: InteractiveExecution['emit'] = (event, data) => {
                  enqueueFrame(encodeSse(event, data));
                };

                if (!disconnect.signal.aborted) enqueueFrame(encodeSse('turn.accepted', receipt));
                if (outcome.kind !== 'replay' && !disconnect.signal.aborted) {
                  heartbeatTimer = setInterval(() => {
                    enqueueFrame(SSE_HEARTBEAT_FRAME);
                  }, SSE_HEARTBEAT_INTERVAL_MS);
                }
                const work =
                  outcome.kind === 'replay'
                    ? Promise.resolve()
                    : executeInteractive({
                        rpc: resolved.rpc,
                        gateway: stream.gateway,
                        reportObservedUsage: stream.reportObservedUsage,
                        ...(stream.expectedSimulated === undefined
                          ? {}
                          : { expectedSimulated: stream.expectedSimulated }),
                        ...(stream.preflightRate === undefined
                          ? {}
                          : { preflightRate: stream.preflightRate }),
                        prepared: outcome,
                        scope: { tenantId: scope.tenantId, agentId: scope.agentId },
                        conversationId: resolved.conversationId,
                        workerId,
                        signal: disconnect.signal,
                        emit,
                      });
                const finished = work
                  .catch((error: unknown) => {
                    // Post-ACK RPC failures leave authority with Agent Head. Reconcile via the B1 reads.
                    console.error(
                      JSON.stringify({
                        event: 'v2.interactive_stream_fault',
                        errorName: error instanceof Error ? error.name : typeof error,
                        errorCode: isDomainError(error) ? error.code : null,
                        errorMessage:
                          error instanceof Error
                            ? error.message.slice(0, 200)
                            : String(error).slice(0, 200),
                      }),
                    );
                  })
                  .finally(() => {
                    stopHeartbeat();
                    c.req.raw.signal.removeEventListener('abort', detach);
                    // cancel() already closes the readable side.
                    if (!readerCancelled) controller.close();
                  });
                ctx?.waitUntil(finished);
              },
              cancel() {
                readerCancelled = true;
                detach();
              },
            },
            { highWaterMark: SSE_MAX_BUFFERED_BYTES, size: (chunk) => chunk.byteLength },
          );
          return c.body(bodyStream, outcome.replayed ? 200 : 201, {
            'Content-Type': 'text/event-stream; charset=utf-8',
            'Cache-Control': 'no-store, no-transform',
          });
        });
      }

      return app.fetch(request);
    },
  };
}

function encodeSse(event: string, data: unknown): Uint8Array {
  return SSE_ENCODER.encode(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
}

function hasExtraInput(request: Request): boolean {
  return (
    new URL(request.url).searchParams.size > 0 ||
    ['x-tenant-id', 'x-principal-id', 'x-policy-version'].some((header) =>
      request.headers.has(header),
    )
  );
}

async function callRuntime<T>(call: () => Promise<T>): Promise<T> {
  try {
    return await call();
  } catch (error) {
    if (isDomainError(error)) throw error;
    console.error(
      JSON.stringify({
        event: 'v2.edge_worker.runtime_call_error',
        errorName: error instanceof Error ? error.name : typeof error,
        errorMessage:
          error instanceof Error ? error.message.slice(0, 240) : String(error).slice(0, 240),
      }),
    );
    throw new DomainError('DB_UNAVAILABLE', 'local runtime response unavailable');
  }
}
