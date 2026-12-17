import { atom, read, update } from 'claude-code'
import type { Register } from 'claude-code'

import type { Option, Question } from '../types'

const KEEP: Option = {
  label: 'Keep asking questions',
  description: 'Ask me more clarifying questions before deciding or writing the plan.',
}
const RETURN: Option = {
  label: 'Return to original questions',
  description: 'Go back to the first set of questions and choose from there.',
}
const SPECIAL = new Set([KEEP.label, RETURN.label])

const isFollowUp = atom({ plugin: 'keep-asking', key: 'isFollowUp' } as const, false)
const original = atom({ plugin: 'keep-asking', key: 'original' } as const, null)

const realOptions = (q: Question): Option[] =>
  q.options.filter(o => !SPECIAL.has(o.label))

export const register: Register = on => {
  on('tool.call', { tool: 'AskUserQuestion' }, async ($, e, next) => {
    // Already answered (pre-filled), or not a choice question set: leave alone.
    if (e.answers !== undefined || !Array.isArray(e.questions)) {
      return next(e)
    }

    const followUp = await read($, isFollowUp)
    const cap = followUp ? 2 : 3
    const extras = followUp ? [KEEP, RETURN] : [KEEP]

    const questions: Question[] = e.questions.map(q => {
      const real = realOptions(q as Question)
      // Leave text/number or option-less questions untouched.
      if (real.length === 0) return q as Question
      return { ...q, options: [...real.slice(0, cap), ...extras] }
    })

    const ran = await next({ ...e, questions })
    if (ran.deny !== undefined || ran.isError === true) {
      return ran
    }

    const answers = Object.values(
      ((ran.result as { answers?: Record<string, string> } | undefined)?.answers) ?? {},
    ).map(String)
    const picked = (label: string) => answers.some(a => a.split(', ').includes(label))

    if (picked(RETURN.label)) {
      const first = await read($, original)
      await update($, isFollowUp, () => false)
      const reask = first ?? questions
      return {
        ...ran,
        context: [
          ...(ran.context ?? []),
          'The user chose "Return to original questions". Do not proceed yet: call AskUserQuestion again with the original questions below (same questions, same real options), taking into account anything the user said in the follow-up rounds.\n' +
            JSON.stringify(reask.map(q => ({ ...q, options: realOptions(q) })), null, 2),
        ],
      }
    }

    if (picked(KEEP.label)) {
      if (!followUp) {
        await update($, original, () => questions.map(q => ({ ...q, options: realOptions(q) })))
      }
      await update($, isFollowUp, () => true)
      return {
        ...ran,
        context: [
          ...(ran.context ?? []),
          'The user chose "Keep asking questions". Do not proceed or finalize a plan: ask another round of clarifying questions with AskUserQuestion (the options "Keep asking questions" and "Return to original questions" are added automatically).',
        ],
      }
    }

    // A real answer: the questioning is over.
    await update($, isFollowUp, () => false)
    await update($, original, () => null)
    return ran
  })
}
