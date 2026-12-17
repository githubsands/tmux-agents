import { expect, test } from 'claude-code/testing'

const opt = (label: string) => ({ label, description: label })
const ask = (labels: string[]) => ({
  tool: 'AskUserQuestion' as const,
  questions: [{ question: 'Which?', header: 'Pick', multiSelect: false, options: labels.map(opt) }],
})

test('adds options, tracks rounds, and returns to the original questions', async ($, on) => {
  const seen: string[][] = []
  let answer = ''
  // Stands for the engine: records the options shown and answers with `answer`.
  on('tool.call', (_, e) => {
    const q = (e as any).questions[0]
    seen.push(q.options.map((o: { label: string }) => o.label))
    return { result: { questions: (e as any).questions, answers: { [q.question]: answer } } }
  })

  answer = 'Keep asking questions'
  const r1: any = await $.tool.call(ask(['A', 'B', 'C', 'D']))
  expect(seen[0]).toEqual(['A', 'B', 'C', 'Keep asking questions'])
  expect(r1.context.join('')).toContain('Keep asking questions')

  answer = 'Return to original questions'
  const r2: any = await $.tool.call(ask(['X', 'Y', 'Z']))
  expect(seen[1]).toEqual(['X', 'Y', 'Keep asking questions', 'Return to original questions'])
  expect(r2.context.join('')).toContain(`"label": "C"`)

  answer = 'A'
  await $.tool.call(ask(['A', 'B', 'C']))
  expect(seen[2]).toEqual(['A', 'B', 'C', 'Keep asking questions'])

  await $.tool.call(ask(['P', 'Q']))
  expect(seen[3]).toEqual(['P', 'Q', 'Keep asking questions'])
})
