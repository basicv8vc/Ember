import { Hono } from 'hono';
import { describe, expect, it, vi } from 'vitest';
import { requestIdMiddleware, type AppBindings } from '../../apps/api/src/http/app-context.js';
import {
  AUDIO_SYNTHESIZE_PATH,
  AUDIO_TRANSCRIBE_PATH,
  AUDIO_TTS_LIVE_PATH,
  FISH_AUDIO_BYOK_HEADER,
  V2_AUDIO_MOUNT_PATH,
  createAudioRoutes,
} from '../../apps/api/src/local-v2/audio-routes.js';
import { decodeFishMsgpack, encodeFishMsgpack } from '../../apps/api/src/local-v2/fish-msgpack.js';
import {
  FISH_AUDIO_DEFAULT_ASR_MODEL,
  FISH_AUDIO_DEFAULT_TTS_MODEL,
  FakeAudioGateway,
  FishAudioClient,
  FishAudioError,
  MAX_AUDIO_SYNTHESIZE_TEXT_CHARS,
  buildSilentWavBytes,
  resolveV2AudioGateway,
  sanitizeAsrTranscript,
  type AudioFetchLike,
  type V2AudioGateway,
} from '../../apps/api/src/local-v2/fish-audio.js';

function createTestApp(gateway: V2AudioGateway | null, authenticated = true) {
  const app = new Hono<AppBindings>();
  app.use(
    '*',
    requestIdMiddleware(() => 'req-audio-test'),
  );
  app.route(
    V2_AUDIO_MOUNT_PATH,
    createAudioRoutes({
      gateway,
      authMiddleware: async (c, next) => {
        if (!authenticated) {
          return c.json(
            {
              error: {
                code: 'UNAUTHENTICATED',
                message: 'Authentication required',
                request_id: 'req-audio-test',
              },
            },
            401,
          );
        }
        await next();
      },
    }),
  );
  return app;
}

describe('FishAudioClient', () => {
  it('calls Fish Audio /v1/asr with Authorization, model header, and multipart audio field', async () => {
    const fetchMock = vi.fn<AudioFetchLike>((url, init) => {
      expect(url).toBe('https://api.fish.audio/v1/asr');
      expect(init?.method).toBe('POST');
      const headers = new Headers(init?.headers);
      expect(headers.get('authorization')).toBe('Bearer test-fish-key');
      expect(headers.get('model')).toBe(FISH_AUDIO_DEFAULT_ASR_MODEL);
      expect(init?.body).toBeInstanceOf(FormData);
      const form = init?.body as FormData;
      const audioEntry = form.get('audio');
      expect(audioEntry).toBeInstanceOf(File);
      expect((audioEntry as File).name).toBe('voice.m4a');
      expect(form.get('language')).toBe('zh');

      return Promise.resolve(
        new Response(JSON.stringify({ text: '你好 Ember', language: 'zh', duration: 2.4 }), {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        }),
      );
    });

    const client = new FishAudioClient({
      apiKey: 'test-fish-key',
      fetchImpl: fetchMock,
    });

    const result = await client.transcribe({
      audio: new Uint8Array([1, 2, 3, 4]),
      contentType: 'audio/mp4',
      filename: 'voice.m4a',
      language: 'zh',
    });

    expect(result).toEqual({
      text: '你好 Ember',
      language: 'zh',
      durationSeconds: 2.4,
      provider: 'fish_audio',
      simulated: false,
    });
    expect(fetchMock).toHaveBeenCalledTimes(1);
  });

  it('calls Fish Audio /v1/tts with Authorization, model header, and JSON body', async () => {
    const expectedBytes = new Uint8Array([0x49, 0x44, 0x33, 0x03, 0x00]);
    const fetchMock = vi.fn<AudioFetchLike>((url, init) => {
      expect(url).toBe('https://api.fish.audio/v1/tts');
      expect(init?.method).toBe('POST');
      const headers = new Headers(init?.headers);
      expect(headers.get('authorization')).toBe('Bearer test-fish-key');
      expect(headers.get('content-type')).toBe('application/json');
      expect(headers.get('model')).toBe(FISH_AUDIO_DEFAULT_TTS_MODEL);
      expect(typeof init?.body).toBe('string');
      expect(JSON.parse(init?.body as string)).toEqual({
        text: 'Hello from Ember',
        format: 'mp3',
        reference_id: 'voice-ref-123',
      });

      return Promise.resolve(
        new Response(expectedBytes, {
          status: 200,
          headers: { 'Content-Type': 'audio/mpeg' },
        }),
      );
    });

    const client = new FishAudioClient({
      apiKey: 'test-fish-key',
      defaultReferenceId: 'voice-ref-123',
      fetchImpl: fetchMock,
    });

    const result = await client.synthesize({
      text: 'Hello from Ember',
      format: 'mp3',
    });

    expect(result.simulated).toBe(false);
    expect(result.provider).toBe('fish_audio');
    expect(result.contentType).toBe('audio/mpeg');
    expect(Array.from(result.audio)).toEqual(Array.from(expectedBytes));
  });

  it('maps Fish Audio HTTP 429 and 500 to typed FishAudioError without leaking secrets', async () => {
    const rateLimitedClient = new FishAudioClient({
      apiKey: 'secret-key-should-not-leak',
      fetchImpl: () => Promise.resolve(new Response('too many requests', { status: 429 })),
    });

    await expect(rateLimitedClient.synthesize({ text: 'hello', format: 'mp3' })).rejects.toSatisfy(
      (error: unknown) => {
        return (
          error instanceof FishAudioError &&
          error.kind === 'rate_limited' &&
          !error.message.includes('secret-key-should-not-leak')
        );
      },
    );

    const failingClient = new FishAudioClient({
      apiKey: 'secret-key-should-not-leak',
      fetchImpl: () => Promise.resolve(new Response('upstream boom', { status: 500 })),
    });

    await expect(
      failingClient.transcribe({ audio: new Uint8Array([1, 2]), contentType: 'audio/wav' }),
    ).rejects.toSatisfy((error: unknown) => {
      return error instanceof FishAudioError && error.kind === 'upstream_error';
    });
  });
});

describe('resolveV2AudioGateway', () => {
  it('selects fake in local without key, real when key present, and fails closed in staging without key', () => {
    const localGateway = resolveV2AudioGateway({ EMBER_ENV: 'local' });
    expect(localGateway).toBeInstanceOf(FakeAudioGateway);

    const stagingNoKey = resolveV2AudioGateway({ EMBER_ENV: 'v2-staging' });
    expect(stagingNoKey).toBeNull();

    const disabledGateway = resolveV2AudioGateway({
      EMBER_ENV: 'local',
      EMBER_AUDIO_MODE: 'disabled',
      FISH_AUDIO_API_KEY: 'abc',
    });
    expect(disabledGateway).toBeNull();

    const realGateway = resolveV2AudioGateway({
      EMBER_ENV: 'v2-staging',
      FISH_AUDIO_API_KEY: 'real-key',
    });
    expect(realGateway).toBeInstanceOf(FishAudioClient);
  });
});

describe('V2 audio routes', () => {
  it('rejects unauthenticated requests with 401', async () => {
    const app = createTestApp(new FakeAudioGateway(), false);
    const res = await app.request(`${V2_AUDIO_MOUNT_PATH}${AUDIO_SYNTHESIZE_PATH}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ text: 'hello' }),
    });
    expect(res.status).toBe(401);
  });

  it('returns 503 AUDIO_UNAVAILABLE when gateway is not configured', async () => {
    const app = createTestApp(null);
    const res = await app.request(`${V2_AUDIO_MOUNT_PATH}${AUDIO_SYNTHESIZE_PATH}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ text: 'hello' }),
    });
    expect(res.status).toBe(503);
    const body = (await res.json()) as { error: { code: string } };
    expect(body.error.code).toBe('AUDIO_UNAVAILABLE');
  });

  it('transcribes multipart/form-data audio uploads and raw audio/* bodies', async () => {
    const app = createTestApp(new FakeAudioGateway());

    const form = new FormData();
    form.append(
      'audio',
      new File([new Uint8Array([10, 20, 30])], 'clip.m4a', { type: 'audio/mp4' }),
    );
    form.append('language', 'zh');

    const multipartRes = await app.request(`${V2_AUDIO_MOUNT_PATH}${AUDIO_TRANSCRIBE_PATH}`, {
      method: 'POST',
      body: form,
    });
    expect(multipartRes.status).toBe(200);
    const multipartJson = (await multipartRes.json()) as {
      text: string;
      language: string;
      provider: string;
      simulated: boolean;
    };
    expect(multipartJson.text).toContain('3 bytes');
    expect(multipartJson.language).toBe('zh');
    expect(multipartJson.provider).toBe('fish_audio');
    expect(multipartJson.simulated).toBe(true);

    const rawRes = await app.request(`${V2_AUDIO_MOUNT_PATH}${AUDIO_TRANSCRIBE_PATH}?language=en`, {
      method: 'POST',
      headers: {
        'Content-Type': 'audio/wav',
        'X-Audio-Filename': 'sample.wav',
      },
      body: buildSilentWavBytes(20),
    });
    expect(rawRes.status).toBe(200);
    const rawJson = (await rawRes.json()) as { text: string; language: string };
    expect(rawJson.language).toBe('en');
    expect(rawJson.text).toContain('bytes');
  });

  it('synthesizes audio and enforces text/format validation', async () => {
    const app = createTestApp(new FakeAudioGateway());

    const okRes = await app.request(`${V2_AUDIO_MOUNT_PATH}${AUDIO_SYNTHESIZE_PATH}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ text: 'Hello Ember', format: 'mp3' }),
    });
    expect(okRes.status).toBe(200);
    expect(okRes.headers.get('content-type')).toBe('audio/wav');
    expect(okRes.headers.get('x-ember-audio-provider')).toBe('fish_audio');
    expect(okRes.headers.get('x-ember-audio-simulated')).toBe('true');
    const wavBytes = new Uint8Array(await okRes.arrayBuffer());
    expect(wavBytes.byteLength).toBeGreaterThan(44);
    expect(String.fromCharCode(...wavBytes.slice(0, 4))).toBe('RIFF');

    const emptyRes = await app.request(`${V2_AUDIO_MOUNT_PATH}${AUDIO_SYNTHESIZE_PATH}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ text: '   ' }),
    });
    expect(emptyRes.status).toBe(400);

    const tooLongRes = await app.request(`${V2_AUDIO_MOUNT_PATH}${AUDIO_SYNTHESIZE_PATH}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ text: 'a'.repeat(MAX_AUDIO_SYNTHESIZE_TEXT_CHARS + 1) }),
    });
    expect(tooLongRes.status).toBe(400);

    const badFormatRes = await app.request(`${V2_AUDIO_MOUNT_PATH}${AUDIO_SYNTHESIZE_PATH}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ text: 'hi', format: 'flac' }),
    });
    expect(badFormatRes.status).toBe(400);
  });

  it('strips Fish Audio speaker tags from ASR transcripts', () => {
    expect(sanitizeAsrTranscript('<|speaker:0|>你好，我是 Ember。')).toBe('你好，我是 Ember。');
    expect(sanitizeAsrTranscript('  <|speaker:1|>Hello <|pause|> world  ')).toBe('Hello  world');
  });

  it('forwards authenticated requests using per-request X-Fish-Audio-Key when server gateway is unset', async () => {
    const seenKeys: string[] = [];
    const app = new Hono<AppBindings>();
    app.route(
      V2_AUDIO_MOUNT_PATH,
      createAudioRoutes({
        authMiddleware: async (_c, next) => {
          await next();
        },
        gateway: null,
        byokGatewayFactory: (apiKey) => {
          seenKeys.push(apiKey);
          return new FakeAudioGateway();
        },
      }),
    );

    const res = await app.request(`${V2_AUDIO_MOUNT_PATH}${AUDIO_SYNTHESIZE_PATH}`, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        [FISH_AUDIO_BYOK_HEADER]: 'user-byok-key-123',
      },
      body: JSON.stringify({ text: 'Hello via worker proxy', format: 'mp3' }),
    });
    expect(res.status).toBe(200);
    expect(seenKeys).toEqual(['user-byok-key-123']);
  });

  it('streams Fish Audio TTS response chunks without full buffering', async () => {
    const chunk1 = new Uint8Array([0xff, 0xfb, 0x90, 0x00]);
    const chunk2 = new Uint8Array([0x01, 0x02, 0x03, 0x04]);
    const fetchMock: AudioFetchLike = () => {
      const stream = new ReadableStream<Uint8Array>({
        start(controller) {
          controller.enqueue(chunk1);
          controller.enqueue(chunk2);
          controller.close();
        },
      });
      return Promise.resolve(
        new Response(stream, {
          status: 200,
          headers: { 'Content-Type': 'audio/mpeg' },
        }),
      );
    };

    const client = new FishAudioClient({
      apiKey: 'test-stream-key',
      fetchImpl: fetchMock,
    });
    const app = createTestApp(client);
    const res = await app.request(`${V2_AUDIO_MOUNT_PATH}${AUDIO_SYNTHESIZE_PATH}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ text: 'Stream me', format: 'mp3' }),
    });
    expect(res.status).toBe(200);
    expect(res.headers.get('content-type')).toBe('audio/mpeg');
    expect(res.headers.get('x-ember-audio-simulated')).toBe('false');
    const bytes = new Uint8Array(await res.arrayBuffer());
    expect(Array.from(bytes)).toEqual([...chunk1, ...chunk2]);
  });

  it('round-trips Fish Audio live WebSocket MessagePack frames', () => {
    const startFrame = {
      event: 'start',
      request: { text: '', format: 'mp3', reference_id: 'voice-123' },
    };
    expect(decodeFishMsgpack(encodeFishMsgpack(startFrame))).toEqual(startFrame);

    const audioPayload = new Uint8Array([0xff, 0xfb, 0x90, 0x00, 0x12, 0x34]);
    const audioFrame = { event: 'audio', audio: audioPayload };
    const decoded = decodeFishMsgpack(encodeFishMsgpack(audioFrame)) as {
      event: string;
      audio: Uint8Array;
    };
    expect(decoded.event).toBe('audio');
    expect(Array.from(decoded.audio)).toEqual(Array.from(audioPayload));
  });

  it('requires WebSocket upgrade header on /v2/audio/tts/live', async () => {
    const app = createTestApp(new FakeAudioGateway());
    const res = await app.request(`${V2_AUDIO_MOUNT_PATH}${AUDIO_TTS_LIVE_PATH}`, {
      method: 'GET',
    });
    expect(res.status).toBe(426);
  });
});
