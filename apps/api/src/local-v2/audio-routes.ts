import { Hono, type MiddlewareHandler } from 'hono';
import type { ContentfulStatusCode } from 'hono/utils/http-status';
import { requestIdOf, type AppBindings, type AppContext } from '../http/app-context.js';
import { readBoundedBodyBytes, readJsonBody } from '../http/bounded-body.js';
import { respondInvalidArgument, toInternalErrorResponse } from '../http/error-mapping.js';
import {
  FISH_AUDIO_DEFAULT_BASE_URL,
  FISH_AUDIO_DEFAULT_TTS_MODEL,
  FishAudioClient,
  FishAudioError,
  MAX_AUDIO_SYNTHESIZE_TEXT_CHARS,
  MAX_AUDIO_UPLOAD_BYTES,
  type AudioOutputFormat,
  type V2AudioGateway,
} from './fish-audio.js';
import { decodeFishMsgpack, encodeFishMsgpack } from './fish-msgpack.js';

export const V2_AUDIO_MOUNT_PATH = '/v2';
export const AUDIO_TRANSCRIBE_PATH = '/audio/transcribe';
export const AUDIO_SYNTHESIZE_PATH = '/audio/synthesize';
export const AUDIO_TTS_LIVE_PATH = '/audio/tts/live';
export const FISH_AUDIO_BYOK_HEADER = 'x-fish-audio-key';

const MAX_SYNTHESIZE_REQUEST_BYTES = 16 * 1024;
const MAX_BYOK_API_KEY_LENGTH = 256;
const ALLOWED_FORMATS: ReadonlySet<string> = new Set(['mp3', 'wav', 'opus']);
const ALLOWED_RAW_AUDIO_PREFIX = 'audio/';

export interface LiveTtsProxyConfig {
  readonly apiKey?: string;
  readonly baseUrl?: string;
  readonly ttsModel?: string;
  readonly defaultReferenceId?: string;
}

export interface AudioRouteDependencies {
  readonly authMiddleware: MiddlewareHandler<AppBindings>;
  readonly gateway: V2AudioGateway | null;
  readonly byokGatewayFactory?: (apiKey: string) => V2AudioGateway;
  readonly liveTtsConfig?: LiveTtsProxyConfig;
}

function parseByokApiKey(rawHeader: string | undefined): string | null {
  if (rawHeader === undefined) return null;
  const trimmed = rawHeader.trim();
  if (trimmed.length === 0 || trimmed.length > MAX_BYOK_API_KEY_LENGTH) return null;
  // Reject ASCII control characters to prevent header injection.
  for (const character of trimmed) {
    const code = character.charCodeAt(0);
    if (code < 0x20 || code === 0x7f) return null;
  }
  return trimmed;
}

function resolveRequestGateway(c: AppContext, deps: AudioRouteDependencies): V2AudioGateway | null {
  const byokKey = parseByokApiKey(c.req.header(FISH_AUDIO_BYOK_HEADER));
  if (byokKey !== null) {
    return deps.byokGatewayFactory
      ? deps.byokGatewayFactory(byokKey)
      : new FishAudioClient({ apiKey: byokKey });
  }
  return deps.gateway;
}

function respondAudioError(
  c: AppContext,
  status: ContentfulStatusCode,
  code: string,
  message: string,
): Response {
  return c.json(
    {
      error: {
        code,
        message,
        request_id: requestIdOf(c),
      },
    },
    status,
  );
}

function mapFishAudioError(c: AppContext, error: FishAudioError): Response {
  switch (error.kind) {
    case 'invalid_argument':
      return respondAudioError(c, 400, 'INVALID_ARGUMENT', error.message);
    case 'unavailable':
      return respondAudioError(c, 503, 'AUDIO_UNAVAILABLE', 'Audio service is unavailable');
    case 'rate_limited':
      return respondAudioError(c, 429, 'RATE_LIMITED', 'Audio provider rate limit exceeded');
    case 'timeout':
      return respondAudioError(c, 504, 'EXECUTION_TIMEOUT', 'Audio provider request timed out');
    case 'upstream_error':
      return respondAudioError(c, 502, 'AUDIO_UPSTREAM_ERROR', 'Audio provider request failed');
  }
}

async function parseMultipartAudio(request: Request): Promise<
  | {
      readonly ok: true;
      readonly audio: Uint8Array;
      readonly contentType: string;
      readonly filename?: string;
      readonly language?: string;
    }
  | { readonly ok: false; readonly status: 400 | 413; readonly message: string }
> {
  const contentLengthHeader = request.headers.get('content-length');
  if (contentLengthHeader !== null) {
    const parsedLength = Number.parseInt(contentLengthHeader, 10);
    if (Number.isFinite(parsedLength) && parsedLength > MAX_AUDIO_UPLOAD_BYTES + 64 * 1024) {
      return {
        ok: false,
        status: 413,
        message: `audio upload exceeds ${String(MAX_AUDIO_UPLOAD_BYTES)} byte limit`,
      };
    }
  }

  let form: FormData;
  try {
    form = await request.formData();
  } catch {
    return { ok: false, status: 400, message: 'malformed multipart/form-data audio payload' };
  }

  const candidate = form.get('audio') ?? form.get('file');
  if (!(candidate instanceof File)) {
    return { ok: false, status: 400, message: 'multipart field "audio" is required' };
  }

  if (candidate.size === 0) {
    return { ok: false, status: 400, message: 'audio file must not be empty' };
  }

  if (candidate.size > MAX_AUDIO_UPLOAD_BYTES) {
    return {
      ok: false,
      status: 413,
      message: `audio upload exceeds ${String(MAX_AUDIO_UPLOAD_BYTES)} byte limit`,
    };
  }

  const bytes = new Uint8Array(await candidate.arrayBuffer());
  if (bytes.byteLength === 0) {
    return { ok: false, status: 400, message: 'audio file must not be empty' };
  }
  if (bytes.byteLength > MAX_AUDIO_UPLOAD_BYTES) {
    return {
      ok: false,
      status: 413,
      message: `audio upload exceeds ${String(MAX_AUDIO_UPLOAD_BYTES)} byte limit`,
    };
  }

  const rawLanguage = form.get('language');
  const language =
    typeof rawLanguage === 'string' && rawLanguage.trim().length > 0
      ? rawLanguage.trim().slice(0, 32)
      : undefined;

  return {
    ok: true,
    audio: bytes,
    contentType: candidate.type || 'audio/mp4',
    ...(candidate.name ? { filename: candidate.name } : {}),
    ...(language === undefined ? {} : { language }),
  };
}

export function createAudioRoutes(deps: AudioRouteDependencies): Hono<AppBindings> {
  const routes = new Hono<AppBindings>();

  routes.post(AUDIO_TRANSCRIBE_PATH, deps.authMiddleware, async (c) => {
    const gateway = resolveRequestGateway(c, deps);
    if (gateway === null) {
      return respondAudioError(c, 503, 'AUDIO_UNAVAILABLE', 'Audio service is not configured');
    }

    const contentTypeHeader = c.req.header('content-type') ?? '';
    const lowerType = contentTypeHeader.toLowerCase();

    let audio: Uint8Array;
    let contentType: string;
    let filename: string | undefined;
    let language: string | undefined;

    if (lowerType.includes('multipart/form-data')) {
      const parsed = await parseMultipartAudio(c.req.raw);
      if (!parsed.ok) {
        return respondAudioError(
          c,
          parsed.status,
          parsed.status === 413 ? 'PAYLOAD_TOO_LARGE' : 'INVALID_ARGUMENT',
          parsed.message,
        );
      }
      audio = parsed.audio;
      contentType = parsed.contentType;
      filename = parsed.filename;
      language = parsed.language;
    } else if (
      lowerType.startsWith(ALLOWED_RAW_AUDIO_PREFIX) ||
      lowerType.startsWith('application/octet-stream')
    ) {
      const body = await readBoundedBodyBytes(c.req.raw, MAX_AUDIO_UPLOAD_BYTES);
      if (!body.ok) {
        if (body.reason === 'too_large') {
          return respondAudioError(
            c,
            413,
            'PAYLOAD_TOO_LARGE',
            `audio upload exceeds ${String(MAX_AUDIO_UPLOAD_BYTES)} byte limit`,
          );
        }
        return respondInvalidArgument(c, 'audio body must not be empty');
      }
      audio = body.bytes;
      contentType = contentTypeHeader.split(';')[0]?.trim() || 'audio/mp4';
      const headerFilename = c.req.header('x-audio-filename')?.trim();
      filename = headerFilename ? headerFilename.slice(0, 128) : undefined;
      const queryLang = new URL(c.req.url).searchParams.get('language')?.trim();
      language = queryLang ? queryLang.slice(0, 32) : undefined;
    } else {
      return respondInvalidArgument(
        c,
        'Content-Type must be multipart/form-data or an audio/* media type',
      );
    }

    try {
      const result = await gateway.transcribe(
        {
          audio,
          contentType,
          ...(filename === undefined ? {} : { filename }),
          ...(language === undefined ? {} : { language }),
        },
        c.req.raw.signal,
      );

      return c.json(
        {
          text: result.text,
          ...(result.language === undefined ? {} : { language: result.language }),
          ...(result.durationSeconds === undefined
            ? {}
            : { duration_seconds: result.durationSeconds }),
          provider: result.provider,
          simulated: result.simulated,
        },
        200,
      );
    } catch (error) {
      if (error instanceof FishAudioError) {
        return mapFishAudioError(c, error);
      }
      return c.json(toInternalErrorResponse(requestIdOf(c)), 500);
    }
  });

  routes.post(AUDIO_SYNTHESIZE_PATH, deps.authMiddleware, async (c) => {
    const gateway = resolveRequestGateway(c, deps);
    if (gateway === null) {
      return respondAudioError(c, 503, 'AUDIO_UNAVAILABLE', 'Audio service is not configured');
    }

    const parsedBody = await readJsonBody(c.req.raw, MAX_SYNTHESIZE_REQUEST_BYTES);
    if (!parsedBody.ok) {
      return respondInvalidArgument(c, 'invalid JSON body for audio synthesis');
    }

    const record = parsedBody.value;
    if (record === null || typeof record !== 'object' || Array.isArray(record)) {
      return respondInvalidArgument(c, 'audio synthesis body must be a JSON object');
    }

    const bodyObj = record as Record<string, unknown>;
    const rawText = bodyObj.text;
    if (typeof rawText !== 'string' || rawText.trim().length === 0) {
      return respondInvalidArgument(c, 'text must be a non-empty string');
    }
    const text = rawText.trim();
    if (text.length > MAX_AUDIO_SYNTHESIZE_TEXT_CHARS) {
      return respondInvalidArgument(
        c,
        `text exceeds maximum length of ${String(MAX_AUDIO_SYNTHESIZE_TEXT_CHARS)} characters`,
      );
    }

    const rawFormat = bodyObj.format;
    let format: AudioOutputFormat = 'mp3';
    if (rawFormat !== undefined) {
      if (typeof rawFormat !== 'string' || !ALLOWED_FORMATS.has(rawFormat)) {
        return respondInvalidArgument(c, 'format must be one of mp3, wav, opus');
      }
      format = rawFormat as AudioOutputFormat;
    }

    const rawReferenceId = bodyObj.reference_id;
    let referenceId: string | undefined;
    if (rawReferenceId !== undefined && rawReferenceId !== null) {
      if (
        typeof rawReferenceId !== 'string' ||
        rawReferenceId.trim().length === 0 ||
        rawReferenceId.trim().length > 128
      ) {
        return respondInvalidArgument(c, 'reference_id must be a non-empty string up to 128 chars');
      }
      referenceId = rawReferenceId.trim();
    }

    try {
      if (typeof gateway.synthesizeStream === 'function') {
        const streamed = await gateway.synthesizeStream(
          {
            text,
            format,
            ...(referenceId === undefined ? {} : { referenceId }),
          },
          c.req.raw.signal,
        );

        return new Response(streamed.stream, {
          status: 200,
          headers: {
            'Content-Type': streamed.contentType,
            'Cache-Control': 'no-store',
            'X-Ember-Audio-Provider': streamed.provider,
            'X-Ember-Audio-Simulated': String(streamed.simulated),
          },
        });
      }

      const result = await gateway.synthesize(
        {
          text,
          format,
          ...(referenceId === undefined ? {} : { referenceId }),
        },
        c.req.raw.signal,
      );

      const audioBuffer = new ArrayBuffer(result.audio.byteLength);
      new Uint8Array(audioBuffer).set(result.audio);

      return new Response(audioBuffer, {
        status: 200,
        headers: {
          'Content-Type': result.contentType,
          'Content-Length': String(result.audio.byteLength),
          'Cache-Control': 'no-store',
          'X-Ember-Audio-Provider': result.provider,
          'X-Ember-Audio-Simulated': String(result.simulated),
        },
      });
    } catch (error) {
      if (error instanceof FishAudioError) {
        return mapFishAudioError(c, error);
      }
      return c.json(toInternalErrorResponse(requestIdOf(c)), 500);
    }
  });

  routes.get(AUDIO_TTS_LIVE_PATH, deps.authMiddleware, async (c) => {
    const upgradeHeader = c.req.header('upgrade')?.toLowerCase();
    if (upgradeHeader !== 'websocket') {
      return respondAudioError(c, 426, 'UPGRADE_REQUIRED', 'Expected WebSocket upgrade request');
    }

    const byokKey = parseByokApiKey(c.req.header(FISH_AUDIO_BYOK_HEADER));
    const apiKey = byokKey ?? deps.liveTtsConfig?.apiKey?.trim() ?? null;
    if (!apiKey) {
      return respondAudioError(c, 503, 'AUDIO_UNAVAILABLE', 'Audio service is not configured');
    }

    const WebSocketPairCtor = (
      globalThis as unknown as {
        WebSocketPair?: new () => { 0: WebSocket; 1: WebSocket & { accept(): void } };
      }
    ).WebSocketPair;
    if (typeof WebSocketPairCtor !== 'function') {
      return respondAudioError(c, 503, 'AUDIO_UNAVAILABLE', 'WebSocket proxy is unavailable');
    }

    const baseUrl = (deps.liveTtsConfig?.baseUrl?.trim() || FISH_AUDIO_DEFAULT_BASE_URL).replace(
      /\/+$/,
      '',
    );
    const ttsModel = deps.liveTtsConfig?.ttsModel?.trim() || FISH_AUDIO_DEFAULT_TTS_MODEL;
    const defaultReferenceId = deps.liveTtsConfig?.defaultReferenceId?.trim() || undefined;

    let upstreamRes: Response & { webSocket?: WebSocket & { accept(): void } };
    try {
      upstreamRes = await fetch(`${baseUrl}/v1/tts/live`, {
        headers: {
          Upgrade: 'websocket',
          Authorization: `Bearer ${apiKey}`,
          model: ttsModel,
        },
      });
    } catch {
      return respondAudioError(c, 502, 'AUDIO_UPSTREAM_ERROR', 'Failed to connect to Fish Audio');
    }

    const upstreamWs = upstreamRes.webSocket;
    if (!upstreamWs) {
      return respondAudioError(
        c,
        upstreamRes.status === 429 ? 429 : 502,
        upstreamRes.status === 429 ? 'RATE_LIMITED' : 'AUDIO_UPSTREAM_ERROR',
        'Fish Audio live TTS handshake failed',
      );
    }

    const pair = new WebSocketPairCtor();
    const clientWs = pair[0];
    const serverWs = pair[1];
    serverWs.accept();
    upstreamWs.accept();

    let closed = false;
    const closeBoth = (code = 1000, reason = ''): void => {
      if (closed) return;
      closed = true;
      try {
        serverWs.close(code, reason);
      } catch {
        // Ignore already-closed errors.
      }
      try {
        upstreamWs.close(code, reason);
      } catch {
        // Ignore already-closed errors.
      }
    };

    serverWs.addEventListener('message', (event) => {
      if (closed || typeof event.data !== 'string') return;
      let parsed: Record<string, unknown>;
      try {
        const raw = JSON.parse(event.data) as unknown;
        if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) return;
        parsed = raw as Record<string, unknown>;
      } catch {
        return;
      }

      const ev = parsed.event;
      if (ev === 'start') {
        const format =
          typeof parsed.format === 'string' && ALLOWED_FORMATS.has(parsed.format)
            ? parsed.format
            : 'mp3';
        const refRaw = typeof parsed.reference_id === 'string' ? parsed.reference_id.trim() : '';
        const referenceId = refRaw.length > 0 && refRaw.length <= 128 ? refRaw : defaultReferenceId;
        upstreamWs.send(
          encodeFishMsgpack({
            event: 'start',
            request: {
              text: '',
              format,
              ...(referenceId ? { reference_id: referenceId } : {}),
            },
          }),
        );
      } else if (ev === 'text' && typeof parsed.text === 'string' && parsed.text.length > 0) {
        upstreamWs.send(encodeFishMsgpack({ event: 'text', text: parsed.text }));
      } else if (ev === 'flush') {
        upstreamWs.send(encodeFishMsgpack({ event: 'flush' }));
      } else if (ev === 'stop') {
        upstreamWs.send(encodeFishMsgpack({ event: 'stop' }));
      }
    });

    upstreamWs.addEventListener('message', (event) => {
      if (closed) return;
      if (!(event.data instanceof ArrayBuffer) && !(event.data instanceof Uint8Array)) return;
      const bytes = event.data instanceof Uint8Array ? event.data : new Uint8Array(event.data);
      let decoded: unknown;
      try {
        decoded = decodeFishMsgpack(bytes);
      } catch {
        return;
      }
      if (decoded === null || typeof decoded !== 'object' || Array.isArray(decoded)) return;
      const msg = decoded as Record<string, unknown>;
      if (msg.event === 'audio' && msg.audio instanceof Uint8Array && msg.audio.byteLength > 0) {
        serverWs.send(msg.audio);
      } else if (msg.event === 'finish') {
        try {
          serverWs.send(
            JSON.stringify({
              event: 'finish',
              reason: typeof msg.reason === 'string' ? msg.reason : 'stop',
            }),
          );
        } catch {
          // Ignore send errors on closing socket.
        }
        closeBoth(1000, 'finish');
      }
    });

    serverWs.addEventListener('close', () => closeBoth(1000, 'client closed'));
    serverWs.addEventListener('error', () => closeBoth(1011, 'client error'));
    upstreamWs.addEventListener('close', () => closeBoth(1000, 'upstream closed'));
    upstreamWs.addEventListener('error', () => closeBoth(1011, 'upstream error'));

    return new Response(null, {
      status: 101,
      webSocket: clientWs,
    } as ResponseInit & { webSocket: WebSocket });
  });

  return routes;
}
