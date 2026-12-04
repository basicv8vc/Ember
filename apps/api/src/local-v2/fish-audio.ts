export type FishAudioErrorKind =
  'invalid_argument' | 'unavailable' | 'rate_limited' | 'timeout' | 'upstream_error';

export class FishAudioError extends Error {
  readonly kind: FishAudioErrorKind;

  constructor(kind: FishAudioErrorKind, message: string) {
    super(message);
    this.name = 'FishAudioError';
    this.kind = kind;
  }
}

export const FISH_AUDIO_DEFAULT_BASE_URL = 'https://api.fish.audio';
export const FISH_AUDIO_DEFAULT_TTS_MODEL = 's3-pro-free';
export const FISH_AUDIO_DEFAULT_ASR_MODEL = 'transcribe-1-pro';
export const MAX_AUDIO_UPLOAD_BYTES = 10 * 1024 * 1024; // 10 MiB
export const MAX_AUDIO_SYNTHESIZE_TEXT_CHARS = 4096;
export const DEFAULT_AUDIO_TIMEOUT_MS = 60_000;

export function sanitizeAsrTranscript(raw: string): string {
  return raw.replace(/<\|[^|<>]+\|>/g, '').trim();
}

export type AudioOutputFormat = 'mp3' | 'wav' | 'opus';

export interface V2AudioRuntimeEnv {
  readonly EMBER_ENV: string;
  readonly EMBER_V2_ISOLATED_HARNESS?: string;
  readonly EMBER_AUDIO_MODE?: string;
  readonly FISH_AUDIO_API_KEY?: string;
  readonly FISH_AUDIO_API_BASE_URL?: string;
  readonly FISH_AUDIO_TTS_MODEL?: string;
  readonly FISH_AUDIO_ASR_MODEL?: string;
  readonly FISH_AUDIO_REFERENCE_ID?: string;
  readonly FISH_AUDIO_TIMEOUT_MS?: string;
}

export interface AudioTranscribeInput {
  readonly audio: Uint8Array;
  readonly contentType: string;
  readonly filename?: string;
  readonly language?: string;
}

export interface AudioTranscribeResult {
  readonly text: string;
  readonly language?: string;
  readonly durationSeconds?: number;
  readonly provider: 'fish_audio';
  readonly simulated: boolean;
}

export interface AudioSynthesizeInput {
  readonly text: string;
  readonly format: AudioOutputFormat;
  readonly referenceId?: string;
}

export interface AudioSynthesizeResult {
  readonly audio: Uint8Array;
  readonly contentType: string;
  readonly format: AudioOutputFormat;
  readonly provider: 'fish_audio';
  readonly simulated: boolean;
}

export interface AudioSynthesizeStreamResult {
  readonly stream: ReadableStream<Uint8Array>;
  readonly contentType: string;
  readonly format: AudioOutputFormat;
  readonly provider: 'fish_audio';
  readonly simulated: boolean;
}

export interface V2AudioGateway {
  readonly simulated: boolean;
  readonly provider: 'fish_audio';
  transcribe(input: AudioTranscribeInput, signal?: AbortSignal): Promise<AudioTranscribeResult>;
  synthesize(input: AudioSynthesizeInput, signal?: AbortSignal): Promise<AudioSynthesizeResult>;
  synthesizeStream?(
    input: AudioSynthesizeInput,
    signal?: AbortSignal,
  ): Promise<AudioSynthesizeStreamResult>;
}

export type AudioFetchLike = (input: string, init?: RequestInit) => Promise<Response>;

export interface FishAudioClientConfig {
  readonly apiKey: string;
  readonly baseUrl?: string;
  readonly ttsModel?: string;
  readonly asrModel?: string;
  readonly defaultReferenceId?: string;
  readonly timeoutMs?: number;
  readonly fetchImpl?: AudioFetchLike;
}

export function audioFormatToContentType(format: AudioOutputFormat): string {
  switch (format) {
    case 'mp3':
      return 'audio/mpeg';
    case 'wav':
      return 'audio/wav';
    case 'opus':
      return 'audio/ogg';
  }
}

export function extensionForAudioContentType(contentType: string): string {
  const normalized = contentType.split(';')[0]?.trim().toLowerCase() ?? '';
  switch (normalized) {
    case 'audio/mp4':
    case 'audio/m4a':
    case 'audio/x-m4a':
      return 'm4a';
    case 'audio/mpeg':
    case 'audio/mp3':
      return 'mp3';
    case 'audio/wav':
    case 'audio/x-wav':
    case 'audio/wave':
      return 'wav';
    case 'audio/ogg':
    case 'audio/opus':
      return 'ogg';
    case 'audio/webm':
      return 'webm';
    case 'audio/aac':
      return 'aac';
    default:
      return 'm4a';
  }
}

function normalizeBaseUrl(raw: string | undefined): string {
  const trimmed = raw?.trim();
  if (!trimmed) return FISH_AUDIO_DEFAULT_BASE_URL;
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    throw new FishAudioError('invalid_argument', 'FISH_AUDIO_API_BASE_URL must be a valid URL');
  }
  const host = parsed.hostname.toLowerCase();
  const isLoopback = host === 'localhost' || host === '127.0.0.1' || host === '[::1]';
  if (parsed.protocol !== 'https:' && !(parsed.protocol === 'http:' && isLoopback)) {
    throw new FishAudioError(
      'invalid_argument',
      'FISH_AUDIO_API_BASE_URL must use https (or http for loopback)',
    );
  }
  return parsed.toString().replace(/\/+$/, '');
}

function parseTimeoutMs(raw: string | undefined): number {
  const trimmed = raw?.trim();
  if (!trimmed) return DEFAULT_AUDIO_TIMEOUT_MS;
  if (!/^\d+$/.test(trimmed)) {
    return DEFAULT_AUDIO_TIMEOUT_MS;
  }
  const parsed = Number.parseInt(trimmed, 10);
  if (!Number.isSafeInteger(parsed) || parsed < 1_000 || parsed > 120_000) {
    return DEFAULT_AUDIO_TIMEOUT_MS;
  }
  return parsed;
}

function createTimedSignal(
  timeoutMs: number,
  outerSignal?: AbortSignal,
): { signal: AbortSignal; cleanup: () => void } {
  const controller = new AbortController();
  const timer = setTimeout(() => {
    controller.abort(new DOMException('Fish Audio request timed out', 'TimeoutError'));
  }, timeoutMs);

  const onOuterAbort = () => {
    controller.abort(outerSignal?.reason);
  };
  if (outerSignal !== undefined) {
    if (outerSignal.aborted) {
      controller.abort(outerSignal.reason);
    } else {
      outerSignal.addEventListener('abort', onOuterAbort, { once: true });
    }
  }

  return {
    signal: controller.signal,
    cleanup: () => {
      clearTimeout(timer);
      outerSignal?.removeEventListener('abort', onOuterAbort);
    },
  };
}

function mapUpstreamStatus(status: number, operation: 'transcribe' | 'synthesize'): FishAudioError {
  if (status === 429) {
    return new FishAudioError('rate_limited', `Fish Audio ${operation} rate limited`);
  }
  if (status === 400 || status === 422) {
    return new FishAudioError('invalid_argument', `Fish Audio ${operation} rejected input`);
  }
  if (status === 401 || status === 403) {
    return new FishAudioError('upstream_error', `Fish Audio ${operation} authentication failed`);
  }
  if (status === 408 || status === 504) {
    return new FishAudioError('timeout', `Fish Audio ${operation} timed out`);
  }
  return new FishAudioError(
    'upstream_error',
    `Fish Audio ${operation} failed with status ${String(status)}`,
  );
}

/**
 * Generates a valid, minimal 16-bit mono PCM WAV buffer (0.15s silence) for fake/local mode
 * so AVAudioPlayer on iOS and automated tests receive a playable audio payload without
 * calling external paid APIs.
 */
export function buildSilentWavBytes(durationMs = 150, sampleRate = 16_000): Uint8Array {
  const numSamples = Math.max(1, Math.floor((sampleRate * durationMs) / 1000));
  const dataBytes = numSamples * 2; // 16-bit mono
  const buffer = new ArrayBuffer(44 + dataBytes);
  const view = new DataView(buffer);

  const writeAscii = (offset: number, value: string) => {
    for (let i = 0; i < value.length; i += 1) {
      view.setUint8(offset + i, value.charCodeAt(i));
    }
  };

  writeAscii(0, 'RIFF');
  view.setUint32(4, 36 + dataBytes, true);
  writeAscii(8, 'WAVE');
  writeAscii(12, 'fmt ');
  view.setUint32(16, 16, true); // PCM chunk size
  view.setUint16(20, 1, true); // PCM format
  view.setUint16(22, 1, true); // mono
  view.setUint32(24, sampleRate, true);
  view.setUint32(28, sampleRate * 2, true); // byte rate
  view.setUint16(32, 2, true); // block align
  view.setUint16(34, 16, true); // bits per sample
  writeAscii(36, 'data');
  view.setUint32(40, dataBytes, true);

  return new Uint8Array(buffer);
}

export class FakeAudioGateway implements V2AudioGateway {
  readonly simulated = true;
  readonly provider = 'fish_audio' as const;

  transcribe(input: AudioTranscribeInput): Promise<AudioTranscribeResult> {
    if (input.audio.byteLength === 0) {
      return Promise.reject(
        new FishAudioError('invalid_argument', 'audio payload must not be empty'),
      );
    }
    return Promise.resolve({
      text: `Simulated voice transcript (${String(input.audio.byteLength)} bytes)`,
      ...(input.language ? { language: input.language } : {}),
      durationSeconds: 1.0,
      provider: 'fish_audio',
      simulated: true,
    });
  }

  synthesize(input: AudioSynthesizeInput): Promise<AudioSynthesizeResult> {
    const trimmed = input.text.trim();
    if (trimmed.length === 0) {
      return Promise.reject(new FishAudioError('invalid_argument', 'text must not be empty'));
    }
    return Promise.resolve({
      audio: buildSilentWavBytes(),
      contentType: 'audio/wav',
      format: 'wav',
      provider: 'fish_audio',
      simulated: true,
    });
  }
}

export class FishAudioClient implements V2AudioGateway {
  readonly simulated = false;
  readonly provider = 'fish_audio' as const;
  readonly #apiKey: string;
  readonly #baseUrl: string;
  readonly #ttsModel: string;
  readonly #asrModel: string;
  readonly #defaultReferenceId: string | undefined;
  readonly #timeoutMs: number;
  readonly #fetchImpl: AudioFetchLike;

  constructor(config: FishAudioClientConfig) {
    const apiKey = config.apiKey.trim();
    if (!apiKey) {
      throw new FishAudioError('invalid_argument', 'FISH_AUDIO_API_KEY is required');
    }
    this.#apiKey = apiKey;
    this.#baseUrl = normalizeBaseUrl(config.baseUrl);
    this.#ttsModel = config.ttsModel?.trim() || FISH_AUDIO_DEFAULT_TTS_MODEL;
    this.#asrModel = config.asrModel?.trim() || FISH_AUDIO_DEFAULT_ASR_MODEL;
    this.#defaultReferenceId = config.defaultReferenceId?.trim() || undefined;
    this.#timeoutMs = config.timeoutMs ?? DEFAULT_AUDIO_TIMEOUT_MS;
    this.#fetchImpl = config.fetchImpl ?? ((url, init) => fetch(url, init));
  }

  async transcribe(
    input: AudioTranscribeInput,
    outerSignal?: AbortSignal,
  ): Promise<AudioTranscribeResult> {
    if (input.audio.byteLength === 0) {
      throw new FishAudioError('invalid_argument', 'audio payload must not be empty');
    }

    const form = new FormData();
    const ext = extensionForAudioContentType(input.contentType);
    const filename = input.filename?.trim() || `recording.${ext}`;
    const audioCopy = new Uint8Array(input.audio.byteLength);
    audioCopy.set(input.audio);
    const blob = new Blob([audioCopy], { type: input.contentType || 'audio/mp4' });
    form.append('audio', blob, filename);
    form.append('ignore_timestamps', 'true');
    if (input.language?.trim()) {
      form.append('language', input.language.trim());
    }

    const timed = createTimedSignal(this.#timeoutMs, outerSignal);
    try {
      const response = await this.#fetchImpl(`${this.#baseUrl}/v1/asr`, {
        method: 'POST',
        headers: {
          Authorization: `Bearer ${this.#apiKey}`,
          model: this.#asrModel,
        },
        body: form,
        signal: timed.signal,
      });

      if (!response.ok) {
        throw mapUpstreamStatus(response.status, 'transcribe');
      }

      const json = (await response.json()) as {
        readonly text?: unknown;
        readonly language?: unknown;
        readonly duration?: unknown;
      };

      const text = typeof json.text === 'string' ? sanitizeAsrTranscript(json.text) : '';
      const durationSeconds =
        typeof json.duration === 'number' && Number.isFinite(json.duration) && json.duration >= 0
          ? json.duration
          : undefined;
      const language =
        typeof json.language === 'string' && json.language.trim().length > 0
          ? json.language.trim()
          : input.language?.trim() || undefined;

      return {
        text,
        ...(language === undefined ? {} : { language }),
        ...(durationSeconds === undefined ? {} : { durationSeconds }),
        provider: 'fish_audio',
        simulated: false,
      };
    } catch (error) {
      if (error instanceof FishAudioError) throw error;
      if (error instanceof DOMException && error.name === 'TimeoutError') {
        throw new FishAudioError('timeout', 'Fish Audio transcription request timed out');
      }
      throw new FishAudioError('upstream_error', 'Fish Audio transcription request failed');
    } finally {
      timed.cleanup();
    }
  }

  async synthesize(
    input: AudioSynthesizeInput,
    outerSignal?: AbortSignal,
  ): Promise<AudioSynthesizeResult> {
    const text = input.text.trim();
    if (text.length === 0) {
      throw new FishAudioError('invalid_argument', 'text must not be empty');
    }

    const referenceId = input.referenceId?.trim() || this.#defaultReferenceId;
    const payload: Record<string, unknown> = {
      text,
      format: input.format,
      ...(referenceId ? { reference_id: referenceId } : {}),
    };

    const timed = createTimedSignal(this.#timeoutMs, outerSignal);
    try {
      const response = await this.#fetchImpl(`${this.#baseUrl}/v1/tts`, {
        method: 'POST',
        headers: {
          Authorization: `Bearer ${this.#apiKey}`,
          'Content-Type': 'application/json',
          model: this.#ttsModel,
        },
        body: JSON.stringify(payload),
        signal: timed.signal,
      });

      if (!response.ok) {
        throw mapUpstreamStatus(response.status, 'synthesize');
      }

      const bytes = new Uint8Array(await response.arrayBuffer());
      if (bytes.byteLength === 0) {
        throw new FishAudioError('upstream_error', 'Fish Audio returned empty audio payload');
      }

      return {
        audio: bytes,
        contentType: response.headers.get('content-type') || audioFormatToContentType(input.format),
        format: input.format,
        provider: 'fish_audio',
        simulated: false,
      };
    } catch (error) {
      if (error instanceof FishAudioError) throw error;
      if (error instanceof DOMException && error.name === 'TimeoutError') {
        throw new FishAudioError('timeout', 'Fish Audio synthesis request timed out');
      }
      throw new FishAudioError('upstream_error', 'Fish Audio synthesis request failed');
    } finally {
      timed.cleanup();
    }
  }

  async synthesizeStream(
    input: AudioSynthesizeInput,
    outerSignal?: AbortSignal,
  ): Promise<AudioSynthesizeStreamResult> {
    const text = input.text.trim();
    if (text.length === 0) {
      throw new FishAudioError('invalid_argument', 'text must not be empty');
    }

    const referenceId = input.referenceId?.trim() || this.#defaultReferenceId;
    const payload: Record<string, unknown> = {
      text,
      format: input.format,
      ...(referenceId ? { reference_id: referenceId } : {}),
    };

    const timed = createTimedSignal(this.#timeoutMs, outerSignal);
    let response: Response;
    try {
      response = await this.#fetchImpl(`${this.#baseUrl}/v1/tts`, {
        method: 'POST',
        headers: {
          Authorization: `Bearer ${this.#apiKey}`,
          'Content-Type': 'application/json',
          model: this.#ttsModel,
        },
        body: JSON.stringify(payload),
        signal: timed.signal,
      });

      if (!response.ok) {
        timed.cleanup();
        throw mapUpstreamStatus(response.status, 'synthesize');
      }
    } catch (error) {
      timed.cleanup();
      if (error instanceof FishAudioError) throw error;
      if (error instanceof DOMException && error.name === 'TimeoutError') {
        throw new FishAudioError('timeout', 'Fish Audio synthesis request timed out');
      }
      throw new FishAudioError('upstream_error', 'Fish Audio synthesis request failed');
    }

    const contentType =
      response.headers.get('content-type') || audioFormatToContentType(input.format);
    const upstreamBody = response.body;
    if (upstreamBody === null) {
      timed.cleanup();
      throw new FishAudioError('upstream_error', 'Fish Audio returned empty audio stream');
    }

    const reader = upstreamBody.getReader();
    const passthrough = new ReadableStream<Uint8Array>({
      async pull(controller) {
        try {
          const { done, value } = await reader.read();
          if (done) {
            timed.cleanup();
            controller.close();
            return;
          }
          if (value && value.byteLength > 0) {
            controller.enqueue(value);
          }
        } catch (err) {
          timed.cleanup();
          controller.error(err);
        }
      },
      async cancel(reason) {
        timed.cleanup();
        try {
          await reader.cancel(reason);
        } catch {
          // Ignore upstream cancel errors.
        }
      },
    });

    return {
      stream: passthrough,
      contentType,
      format: input.format,
      provider: 'fish_audio',
      simulated: false,
    };
  }
}

export function resolveV2AudioGateway(
  env: V2AudioRuntimeEnv,
  options?: { readonly fetchImpl?: AudioFetchLike },
): V2AudioGateway | null {
  const mode = env.EMBER_AUDIO_MODE?.trim().toLowerCase();
  const apiKey = env.FISH_AUDIO_API_KEY?.trim();

  if (mode === 'disabled' || mode === 'off') {
    return null;
  }

  if (mode === 'fake') {
    return new FakeAudioGateway();
  }

  if (mode === 'real') {
    if (!apiKey) {
      return null;
    }
    return new FishAudioClient({
      apiKey,
      ...(env.FISH_AUDIO_API_BASE_URL ? { baseUrl: env.FISH_AUDIO_API_BASE_URL } : {}),
      ...(env.FISH_AUDIO_TTS_MODEL ? { ttsModel: env.FISH_AUDIO_TTS_MODEL } : {}),
      ...(env.FISH_AUDIO_ASR_MODEL ? { asrModel: env.FISH_AUDIO_ASR_MODEL } : {}),
      ...(env.FISH_AUDIO_REFERENCE_ID ? { defaultReferenceId: env.FISH_AUDIO_REFERENCE_ID } : {}),
      timeoutMs: parseTimeoutMs(env.FISH_AUDIO_TIMEOUT_MS),
      ...(options?.fetchImpl ? { fetchImpl: options.fetchImpl } : {}),
    });
  }

  // Default behavior when EMBER_AUDIO_MODE is omitted:
  // - If FISH_AUDIO_API_KEY is configured, use real Fish Audio client.
  // - Otherwise, in local / isolated harness, provide FakeAudioGateway for offline dev/testing.
  // - In non-local environments without a key, fail closed (null -> 503).
  if (apiKey) {
    return new FishAudioClient({
      apiKey,
      ...(env.FISH_AUDIO_API_BASE_URL ? { baseUrl: env.FISH_AUDIO_API_BASE_URL } : {}),
      ...(env.FISH_AUDIO_TTS_MODEL ? { ttsModel: env.FISH_AUDIO_TTS_MODEL } : {}),
      ...(env.FISH_AUDIO_ASR_MODEL ? { asrModel: env.FISH_AUDIO_ASR_MODEL } : {}),
      ...(env.FISH_AUDIO_REFERENCE_ID ? { defaultReferenceId: env.FISH_AUDIO_REFERENCE_ID } : {}),
      timeoutMs: parseTimeoutMs(env.FISH_AUDIO_TIMEOUT_MS),
      ...(options?.fetchImpl ? { fetchImpl: options.fetchImpl } : {}),
    });
  }

  if (env.EMBER_ENV === 'local' || env.EMBER_V2_ISOLATED_HARNESS === 'true') {
    return new FakeAudioGateway();
  }

  return null;
}
