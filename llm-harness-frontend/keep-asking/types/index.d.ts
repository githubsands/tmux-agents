export type Option = { label: string; description: string }
export type Question = { question: string; header: string; options: Option[]; multiSelect: boolean }

declare module 'claude-code' {
  interface PluginState {
    'keep-asking': { isFollowUp: boolean; original: Question[] | null }
  }
}
