import { expect, test } from 'claude-code/testing'

const FAKE = JSON.stringify([
  { model: 'openai/gpt-5', ok: true, answer: 'Hello from GPT', seconds: 1.2 },
  { model: 'gemini/gemini-2.5-pro', ok: false, error: 'bad key', seconds: 0.4 },
])

test('/ask-all and ask_models run every model and label the answers', async ($, on) => {
  const argvs: string[][] = []
  const stdins: string[] = []
  // Stand in for the engine.
  on('process.run', (_, e: any) => {
    argvs.push([...e.argv])
    stdins.push(e.init.stdin)
    return { value: { exitCode: 0, stdout: FAKE, stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
  })
  on('ui.status', () => ({ value: undefined }))
  on('command.register', (_, e: any) => ({ value: { command: e.name } }))
  on('tool.register', (_, e: any) => ({ value: { tool: `mcp__multi-ask__${e.name}` } }))
  on('session.start', (_, e: any) => ({ cwd: e.cwd }))
  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })

  const cmd: any = await $.command.run({ command: 'ask-all', args: '-m openai/gpt-5 What is 2+2?' })
  expect(argvs[0]).toContain('openai/gpt-5')
  expect(stdins[0]).toBe('What is 2+2?')
  expect(cmd.text).toContain('## openai/gpt-5 (1.2s)')
  expect(cmd.text).toContain('Hello from GPT')
  expect(cmd.text).toContain('Error: bad key')

  const tool: any = await $.tool.call({ tool: 'mcp__multi-ask__ask_models', prompt: 'Compare A and B' } as any)
  expect(JSON.stringify(tool)).toContain('Hello from GPT')
  expect(stdins[1]).toBe('Compare A and B')
})
