import { describe, expect, it } from 'vitest';
import {
  CONVERSATION_SYSTEM_PROMPT,
  PYTHON_AGENT_SYSTEM_PROMPT,
  DEFAULT_DELEGATION_ACK_TEXT,
  DEFAULT_PYTHON_DELEGATION_ACK_TEXT,
  DELEGATE_NOTES_TOOL_NAME,
  DELEGATE_PYTHON_TOOL_NAME,
  DELEGATION_TOOLS,
  DeepSeekModelGateway,
  FakeModelGateway,
  MODEL_LIMITS,
  ModelInputRefused,
  OpenAiModelGateway,
  OpenRouterModelGateway,
  PYTHON_AGENT_TOOLS,
  RUN_PYTHON_TOOL_NAME,
  isModelGatewayFailure,
  preflightPythonAgentStep,
  type ConversationTurnInput,
  type FetchLike,
  type FetchRequestInitLike,
  type FetchResponseLike,
  type ModelRateRow,
  type OpenRouterRoutingPolicy,
  type PythonAgentStepInput,
} from '@ember/model-gateway';

const VALID_KEY = 'sk-test-fixture-credential-for-unit-tests-only-12345';
const OPENROUTER_MODEL = 'nvidia/nemotron-3.5-lightning';
const UPLOAD_ID_1 = '11111111-1111-4111-8111-111111111111';
const UPLOAD_ID_2 = '22222222-2222-4222-8222-222222222222';

const OPENAI_RATE: ModelRateRow = {
  providerId: 'openai',
  modelId: 'gpt-5.6-luna',
  inputMicroUsdPerMillion: 250_000,
  outputMicroUsdPerMillion: 2_000_000,
  rateVersion: 'openai-test-rate',
  provenance: 'invoice_verified',
  source: 'unit test',
};

const OPENROUTER_RATE: ModelRateRow = {
  providerId: 'openrouter',
  modelId: OPENROUTER_MODEL,
  inputMicroUsdPerMillion: 60_000,
  outputMicroUsdPerMillion: 160_000,
  rateVersion: 'openrouter-test-rate',
  provenance: 'official_price_verified',
  source: 'unit test',
  reasoningEffort: 'none',
  promptCacheMode: 'explicit',
};

const OPENROUTER_ROUTING: OpenRouterRoutingPolicy = Object.freeze({
  only: ['deepinfra'],
  allowFallbacks: false,
  dataCollection: 'deny',
  zdr: true,
  requireParameters: true,
});

function response(status: number, body: unknown): FetchResponseLike {
  return {
    status,
    ok: status >= 200 && status < 300,
    json: () => Promise.resolve(body),
  };
}

function stubFetch(
  handler: (url: string, init: FetchRequestInitLike) => Promise<FetchResponseLike>,
) {
  const calls: Array<{ url: string; init: FetchRequestInitLike }> = [];
  const fetchImpl: FetchLike = (url, init) => {
    calls.push({ url, init });
    return handler(url, init);
  };
  return { calls, fetchImpl };
}

function openAi(fetchImpl: FetchLike): OpenAiModelGateway {
  return new OpenAiModelGateway({
    apiKey: VALID_KEY,
    modelId: 'gpt-5.6-luna',
    rate: OPENAI_RATE,
    isAuthorized: () => true,
    fetchImpl,
  });
}

function openRouter(fetchImpl: FetchLike): OpenRouterModelGateway {
  return new OpenRouterModelGateway({
    apiKey: VALID_KEY,
    modelId: OPENROUTER_MODEL,
    rate: OPENROUTER_RATE,
    routing: OPENROUTER_ROUTING,
    isAuthorized: () => true,
    fetchImpl,
  });
}

function turnInput(
  text = 'Analyze the uploaded sales CSV and output regional totals',
): ConversationTurnInput {
  return {
    conversationId: '33333333-3333-4333-8333-333333333333',
    turnId: '44444444-4444-4444-8444-444444444444',
    context: [
      {
        role: 'user',
        text,
        attachments: [
          {
            uploadId: UPLOAD_ID_1,
            filename: 'sales.csv',
            mediaType: 'text/csv',
            sizeBytes: 128,
          },
        ],
      },
    ],
    maxOutputTokens: 256,
  };
}

function stepInput(overrides: Partial<PythonAgentStepInput> = {}): PythonAgentStepInput {
  return {
    taskId: '55555555-5555-4555-8555-555555555555',
    prompt: 'Compute sum of gross_amount_usd_v2 per txn_region_code and save ./outputs/summary.csv',
    title: 'Sales CSV Analysis',
    instructions: 'Handle header names carefully',
    inputFiles: [
      {
        artifactId: UPLOAD_ID_1,
        filename: 'sales.csv',
        mediaType: 'text/csv',
        sizeBytes: 128,
        previewText: 'txn_region_code,gross_amount_usd_v2\nNA,100\nEU,200\n',
      },
    ],
    messages: [],
    maxOutputTokens: MODEL_LIMITS.pythonAgentMaxOutputTokens,
    remainingPythonCalls: 6,
    ...overrides,
  };
}

describe('B3-B1 controlled Python delegation and agent step gateway', () => {
  it('ships both closed delegation tools on conversation turns', () => {
    const names = DELEGATION_TOOLS.map((tool) => tool.function.name);
    expect(names).toEqual([DELEGATE_NOTES_TOOL_NAME, DELEGATE_PYTHON_TOOL_NAME]);
    expect(CONVERSATION_SYSTEM_PROMPT.length).toBeLessThanOrEqual(MODEL_LIMITS.systemPromptChars);
    expect(PYTHON_AGENT_SYSTEM_PROMPT).toContain('internet access');
    expect(PYTHON_AGENT_SYSTEM_PROMPT).toContain('pip');
  });

  it('neutralizes prior canned delegation acknowledgements in assistant history', async () => {
    const stub = stubFetch(() =>
      Promise.resolve(
        response(200, {
          model: OPENROUTER_MODEL,
          choices: [{ message: { content: 'Sure, send the notes.' }, finish_reason: 'stop' }],
          usage: { prompt_tokens: 90, completion_tokens: 10 },
        }),
      ),
    );

    await openRouter(stub.fetchImpl).generateConversationTurn(
      {
        conversationId: '33333333-3333-4333-8333-333333333333',
        turnId: '44444444-4444-4444-8444-444444444444',
        context: [
          { role: 'user', text: 'Extract action items' },
          { role: 'assistant', text: DEFAULT_DELEGATION_ACK_TEXT },
          { role: 'user', text: 'Run python on sales.csv' },
          { role: 'assistant', text: DEFAULT_PYTHON_DELEGATION_ACK_TEXT },
          { role: 'user', text: `Why did it say "${DEFAULT_PYTHON_DELEGATION_ACK_TEXT}"?` },
        ],
        maxOutputTokens: 256,
      },
      new AbortController().signal,
    );

    const body = JSON.parse(stub.calls[0]!.init.body) as {
      messages: Array<{ role: string; content: string }>;
    };
    expect(body.messages[2]).toEqual({
      role: 'assistant',
      content: '[Prior turn called delegate_notes_action_items.]',
    });
    expect(body.messages[4]).toEqual({
      role: 'assistant',
      content: '[Prior turn called delegate_python_agent.]',
    });
    expect(body.messages[5]).toEqual({
      role: 'user',
      content: `Why did it say "${DEFAULT_PYTHON_DELEGATION_ACK_TEXT}"?`,
    });
  });

  it('rejects unbacked plain-text delegation claims with model_invalid_output', async () => {
    for (const mimicked of [
      DEFAULT_DELEGATION_ACK_TEXT,
      DEFAULT_PYTHON_DELEGATION_ACK_TEXT,
      '[Prior turn called delegate_notes_action_items.]',
      '[Prior turn called delegate_python_agent.]',
    ]) {
      const stub = stubFetch(() =>
        Promise.resolve(
          response(200, {
            model: OPENROUTER_MODEL,
            choices: [{ message: { content: mimicked }, finish_reason: 'stop' }],
            usage: { prompt_tokens: 60, completion_tokens: 13 },
          }),
        ),
      );

      await expect(
        openRouter(stub.fetchImpl).generateConversationTurn(
          turnInput(),
          new AbortController().signal,
        ),
      ).rejects.toSatisfy(
        (err: unknown) => isModelGatewayFailure(err) && err.code === 'model_invalid_output',
      );
    }
  });

  it('parses delegate_python_agent tool calls with deduplicated attachmentIds and default ack text', async () => {
    const stub = stubFetch(() =>
      Promise.resolve(
        response(200, {
          model: OPENROUTER_MODEL,
          choices: [
            {
              message: {
                content: '   ',
                tool_calls: [
                  {
                    id: 'call_py_delegate_1',
                    type: 'function',
                    function: {
                      name: DELEGATE_PYTHON_TOOL_NAME,
                      arguments: JSON.stringify({
                        title: 'Regional Sales Rollup',
                        prompt: 'Aggregate sales.csv by region and emit summary.csv',
                        instructions: 'Verify column names first',
                        attachment_ids: [UPLOAD_ID_1, UPLOAD_ID_1, UPLOAD_ID_2],
                      }),
                    },
                  },
                ],
              },
              finish_reason: 'tool_calls',
            },
          ],
          usage: { prompt_tokens: 100, completion_tokens: 45 },
        }),
      ),
    );

    const result = await openRouter(stub.fetchImpl).generateConversationTurn(
      turnInput(),
      new AbortController().signal,
    );

    expect(result.output).toEqual({
      kind: 'delegate',
      toolName: DELEGATE_PYTHON_TOOL_NAME,
      text: DEFAULT_PYTHON_DELEGATION_ACK_TEXT,
      finishReason: 'stop',
      delegation: {
        toolName: DELEGATE_PYTHON_TOOL_NAME,
        arguments: {
          title: 'Regional Sales Rollup',
          prompt: 'Aggregate sales.csv by region and emit summary.csv',
          instructions: 'Verify column names first',
          attachmentIds: [UPLOAD_ID_1, UPLOAD_ID_2],
        },
      },
    });
  });

  it('rejects malformed delegate_python_agent attachment UUIDs or empty prompt', async () => {
    const badUuidStub = stubFetch(() =>
      Promise.resolve(
        response(200, {
          choices: [
            {
              message: {
                content: null,
                tool_calls: [
                  {
                    id: 'call_bad',
                    type: 'function',
                    function: {
                      name: DELEGATE_PYTHON_TOOL_NAME,
                      arguments: JSON.stringify({
                        prompt: 'Run analysis',
                        attachment_ids: ['not-a-uuid'],
                      }),
                    },
                  },
                ],
              },
              finish_reason: 'tool_calls',
            },
          ],
          usage: { prompt_tokens: 20, completion_tokens: 10 },
        }),
      ),
    );

    await expect(
      openAi(badUuidStub.fetchImpl).generateConversationTurn(
        turnInput(),
        new AbortController().signal,
      ),
    ).rejects.toSatisfy(
      (err: unknown) => isModelGatewayFailure(err) && err.code === 'model_invalid_output',
    );
  });

  it('stepPythonAgent includes PYTHON_AGENT_TOOLS when remainingPythonCalls > 0 and omits tools when 0', async () => {
    const withToolsStub = stubFetch(() =>
      Promise.resolve(
        response(200, {
          model: OPENROUTER_MODEL,
          choices: [
            {
              message: {
                content: 'Inspecting CSV headers first.',
                tool_calls: [
                  {
                    id: 'call_step_1',
                    type: 'function',
                    function: {
                      name: RUN_PYTHON_TOOL_NAME,
                      arguments: JSON.stringify({
                        code: "import pandas as pd\nprint(pd.read_csv('inputs/sales.csv').columns.tolist())",
                        purpose: 'Inspect CSV columns',
                      }),
                    },
                  },
                ],
              },
              finish_reason: 'tool_calls',
            },
          ],
          usage: { prompt_tokens: 120, completion_tokens: 35 },
        }),
      ),
    );

    const step1 = await openRouter(withToolsStub.fetchImpl).stepPythonAgent(
      stepInput({ remainingPythonCalls: 2 }),
      new AbortController().signal,
    );

    expect(step1.output).toMatchObject({
      kind: 'tool_call',
      toolCallId: 'call_step_1',
      purpose: 'Inspect CSV columns',
      assistantText: 'Inspecting CSV headers first.',
    });
    const req1 = JSON.parse(withToolsStub.calls[0]!.init.body) as Record<string, unknown>;
    expect(req1['tools']).toEqual(PYTHON_AGENT_TOOLS);
    expect(PYTHON_AGENT_TOOLS[0]?.function.description).toContain('sandbox network policy');
    expect(req1['tool_choice']).toBe('auto');

    const finalOnlyStub = stubFetch(() =>
      Promise.resolve(
        response(200, {
          choices: [
            {
              message: {
                content: 'Regional totals computed.\n\nNA: 100, EU: 200.',
              },
              finish_reason: 'stop',
            },
          ],
          usage: { prompt_tokens: 200, completion_tokens: 40 },
        }),
      ),
    );

    const step2 = await openAi(finalOnlyStub.fetchImpl).stepPythonAgent(
      stepInput({
        remainingPythonCalls: 0,
        messages: [
          {
            role: 'assistant',
            text: '',
            toolCalls: [
              {
                id: 'call_step_1',
                name: RUN_PYTHON_TOOL_NAME,
                argumentsJson: JSON.stringify({ code: 'print(1)' }),
              },
            ],
          },
          {
            role: 'tool',
            toolCallId: 'call_step_1',
            text: '{"exit_code":0,"stdout":"1"}',
          },
        ],
      }),
      new AbortController().signal,
    );

    expect(step2.output).toEqual({
      kind: 'final',
      summaryText: 'Regional totals computed.',
      detailText: 'Regional totals computed.\n\nNA: 100, EU: 200.',
      truncated: false,
      finishReason: 'stop',
    });
    const req2 = JSON.parse(finalOnlyStub.calls[0]!.init.body) as Record<string, unknown>;
    expect(req2['tools']).toBeUndefined();
    expect(req2['tool_choice']).toBeUndefined();
  });

  it('rejects a tool call when remainingPythonCalls <= 0', async () => {
    const stub = stubFetch(() =>
      Promise.resolve(
        response(200, {
          model: OPENROUTER_MODEL,
          choices: [
            {
              message: {
                content: null,
                tool_calls: [
                  {
                    id: 'call_illegal',
                    type: 'function',
                    function: {
                      name: RUN_PYTHON_TOOL_NAME,
                      arguments: JSON.stringify({ code: 'print(1)' }),
                    },
                  },
                ],
              },
              finish_reason: 'tool_calls',
            },
          ],
          usage: { prompt_tokens: 50, completion_tokens: 15 },
        }),
      ),
    );

    await expect(
      openRouter(stub.fetchImpl).stepPythonAgent(
        stepInput({ remainingPythonCalls: 0 }),
        new AbortController().signal,
      ),
    ).rejects.toSatisfy(
      (err: unknown) => isModelGatewayFailure(err) && err.code === 'model_invalid_output',
    );
  });

  it('preflightPythonAgentStep enforces pythonAgentMaxContextChars and FakeModelGateway simulates tool -> final', async () => {
    const huge = 'x'.repeat(MODEL_LIMITS.pythonAgentMaxContextChars + 500);
    expect(() => preflightPythonAgentStep(stepInput({ prompt: huge }))).toThrowError(
      ModelInputRefused,
    );

    const fake = new FakeModelGateway();
    const first = await fake.stepPythonAgent(stepInput(), new AbortController().signal);
    expect(first.output.kind).toBe('tool_call');
    expect(first.simulated).toBe(true);

    const second = await fake.stepPythonAgent(
      stepInput({
        messages: [
          {
            role: 'assistant',
            text: '',
            toolCalls: [
              {
                id: 'fake_call_1',
                name: 'run_python_script',
                argumentsJson: JSON.stringify({ code: 'print("ok")' }),
              },
            ],
          },
          { role: 'tool', toolCallId: 'fake_call_1', text: '{"exit_code":0}' },
        ],
      }),
      new AbortController().signal,
    );
    expect(second.output.kind).toBe('final');
    expect(second.simulated).toBe(true);
  });

  it('DeepSeek stepPythonAgent sends tool_choice none after prior tool calls when remainingPythonCalls is 0 and strips leaked DSML markup', async () => {
    const stub = stubFetch(() =>
      Promise.resolve(
        response(200, {
          model: 'deepseek-chat',
          choices: [
            {
              message: {
                content:
                  'PyPI works, but other hosts were reset by the sandbox proxy.\n\n<｜DSML｜ calls><｜DSML｜ invoke name="run_python_script"></｜DSML｜ calls>',
              },
              finish_reason: 'stop',
            },
          ],
          usage: { prompt_tokens: 120, completion_tokens: 40 },
        }),
      ),
    );

    const deepseek = new DeepSeekModelGateway({
      apiKey: VALID_KEY,
      modelId: 'deepseek-chat',
      rate: {
        providerId: 'deepseek',
        modelId: 'deepseek-chat',
        inputMicroUsdPerMillion: 280_000,
        outputMicroUsdPerMillion: 420_000,
        rateVersion: 'deepseek-test-rate',
        provenance: 'invoice_verified',
        source: 'unit test',
      },
      fetchImpl: stub.fetchImpl,
      isAuthorized: () => true,
    });

    const result = await deepseek.stepPythonAgent(
      stepInput({
        remainingPythonCalls: 0,
        messages: [
          {
            role: 'assistant',
            text: '',
            toolCalls: [
              {
                id: 'call_1',
                name: RUN_PYTHON_TOOL_NAME,
                argumentsJson: JSON.stringify({ code: 'print("probe")' }),
              },
            ],
          },
          { role: 'tool', toolCallId: 'call_1', text: '{"exit_code":0,"stdout":"ok"}' },
        ],
      }),
      new AbortController().signal,
    );

    const reqBody = JSON.parse(String(stub.calls[0]?.init?.body ?? '{}')) as {
      tools?: unknown[];
      tool_choice?: string;
    };
    expect(reqBody.tools).toEqual(PYTHON_AGENT_TOOLS);
    expect(reqBody.tool_choice).toBe('none');
    expect(result.output.kind).toBe('final');
    if (result.output.kind === 'final') {
      expect(result.output.detailText).toBe(
        'PyPI works, but other hosts were reset by the sandbox proxy.',
      );
      expect(result.output.detailText).not.toContain('DSML');
    }
  });
});
