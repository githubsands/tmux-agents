import type { EngineInterface, Register } from 'claude-code'

// The ask-all script in the claude-code repo (llm-proxy/); it reads keys and default models from llm-proxy/.env.
const ASK_ALL = '/Users/grace/cpp/tmux-agents/llm-harness-frontend/llm-proxy/ask-all'
const TIMEOUT_MS = 5 * 60 * 1000

type Answer = { model: string; ok: boolean; answer?: string; error?: string; seconds: number }

const askAll = async (
  $: EngineInterface,
  prompt: string,
  models: readonly string[] = [],
  system?: string,
): Promise<string> => {
  const argv = [ASK_ALL, '--json', ...models.flatMap(m => ['-m', m]), ...(system ? ['-s', system] : [])]
  const run = await $.process.run(argv, { stdin: prompt, timeoutMs: TIMEOUT_MS })
  let answers: Answer[]
  try {
    answers = JSON.parse(run.stdout)
  } catch {
    return `ask-all failed (exit ${run.exitCode}): ${(run.stderr || run.stdout).trim().slice(0, 2000)}`
  }
  return answers
    .map(a => `## ${a.model} (${a.seconds}s)\n\n${a.ok ? a.answer : `Error: ${a.error}`}`)
    .join('\n\n')
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    await $.command.register({
      name: 'ask-all',
      description: 'Ask OpenAI, Gemini and Ollama models the same question at once',
      argumentHint: '[-m provider/model ...] <question>',
    })
    await $.tool.register({
      name: 'ask_models',
      description:
        'Ask several other LLM providers (OpenAI, Google Gemini, local Ollama models) the same prompt in parallel and get every answer back, labelled by model. Use it for second opinions, comparing answers, or when the user asks what other models think. Models are "provider/model" names such as "openai/gpt-5", "gemini/gemini-2.5-pro", "ollama/qwen3-coder"; leave models out to use the user\'s default set.',
      inputSchema: {
        type: 'object',
        properties: {
          prompt: { type: 'string', description: 'The full, self-contained prompt to send to every model.' },
          models: { type: 'array', items: { type: 'string' }, description: 'Optional provider/model names; defaults to the configured set.' },
          system: { type: 'string', description: 'Optional system prompt.' },
        },
        required: ['prompt'],
      },
      isDeferred: false,
      isReadOnly: true,
      isConcurrencySafe: true,
      title: 'Ask other models',
    })
    return next(e)
  })

  on('command.run', { command: 'ask-all' }, async ($, e) => {
    const words = e.args.trim().split(/\s+/)
    const models: string[] = []
    while (words[0] === '-m' && words[1]) {
      models.push(words[1])
      words.splice(0, 2)
    }
    const prompt = words.join(' ').trim()
    if (!prompt) return { text: 'Usage: /ask-all [-m provider/model ...] <question>' }
    $.ui.status('Asking other models...')
    try {
      return { text: await askAll($, prompt, models) }
    } finally {
      $.ui.status(undefined)
    }
  })

  on('tool.run', { tool: /ask_models$/ }, async ($, e) => {
    const input = e as unknown as { prompt?: string; models?: string[]; system?: string }
    if (!input.prompt) return { result: 'Missing prompt.', content: [{ type: 'text', text: 'Missing prompt.' }] }
    const text = await askAll($, input.prompt, input.models ?? [], input.system)
    return { result: text, content: [{ type: 'text', text }] }
  })
}
