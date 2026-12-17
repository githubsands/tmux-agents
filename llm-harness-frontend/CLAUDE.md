# Asking questions (AskUserQuestion / plan mode)

The `keep-asking` mod (~/.claude/dev-mods/03033879-2054-480a-9cb8-82413826518f/keep-asking) adds the
"Keep asking questions" and "Return to original questions" options to every AskUserQuestion automatically.

- Don't add those two options yourself. Give your real options only: at most 3 on a first round, at most 2 in a follow-up round (anything past that is trimmed).
- If I pick "Keep asking questions", don't proceed or finalize the plan. Ask another round of clarifying questions.
- If I pick "Return to original questions", re-ask the original questions (the mod tells you which), taking into account what I said in the follow-up rounds.
