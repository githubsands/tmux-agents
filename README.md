# tmux-agents

Tools for running teams of CLI agents (claude, codex, openai) in tmux.

| dir                     | what                                                                  |
|-------------------------|-----------------------------------------------------------------------|
| `tmux/`                 | tmux fork with agent sessions: planning, operator, control-agent + N agents |
| `llm-multiplex/`        | Zig frontend: all agents in panes of one window, one control pane     |
| `llm-harness-frontend/` | Claude Code mods (`keep-asking`, `multi-ask`) and `llm-proxy` for other models |
| `dotfiles/`             | neovim and tmux config                                                |

![agent system](tmux/docs/agent-system.png)

## tmux fork

    sh autogen.sh && ./configure && make
    ln -s "$PWD/tmux" ~/.local/bin/tmux          # ~/.local/bin first in PATH

    tmux new-agent-session -s research -N 3     # planning, operator, control-agent, agent-1..3
    tmux new-agent-session -s research -a codex # codex instead of claude
    tmux new-agent-session -s research -N 3 -l  # each agent in its own git worktree
    tmux new-agent -t research                  # add an agent
    tmux set-agent-task -p -t agent-1 'Write the parser'
    tmux choose-server                          # prefix + S: all servers, agents, status, questions

- **Feed:** `control-agent` gets every agent's output as `[index:name] line` (`agent-feed`: `off`, `file`, `input`, `both`).
- **Server:** agent sessions live on their own socket (`agents`, or `$TMUX_AGENTS`).
- **Worktrees (`-l`):** `<repo>-agents/<session>/<agent>` on branch `agents/<session>/<agent>`.
- **Context:** each claude agent gets `--session-id <uuid>`; crashes restart with `--resume`. Recorded in `$TMUX_AGENT_RECORD`.
- **Identity:** each agent has its own ed25519 gpg key, certified by your key (`agent-operator-key`).
- **Cloud:** `tmux provision-server -p gcp|aws|azure <name>` / `delete-provisioned-server <name>`.

Options: `agent`, `agent-count`, `agent-command`, `head-agent-command`, `planning-command`, `agent-feed`, `agent-restore`, `agent-local`, `agent-operator-key`.

## llm-multiplex

    cd llm-multiplex && zig build                # Zig 0.17
    zig-out/bin/llm-multiplex -s research claude codex 'local:ollama run qwen3-coder'

Plain text goes to every agent, `@name text` to one. Commands: `/agents /show /focus /new /kill /stop /quit /end`.

## llm-harness-frontend

See `llm-harness-frontend/README`. Model API keys go in `llm-proxy/.env` (git-ignored).
