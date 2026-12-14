---
name: harness-verbs
description: The neutral verbs the shared workflow uses for IDE actions — ask-user, enter-plan / exit-plan, dispatch, report-context, rename-chat, search-x — and the one table that maps each verb to Cursor, Claude Code, Codex, and Antigravity. Core docs use the verb; only this file and adapters/ name IDE tools.
keywords: harness verbs, ask-user, enter-plan, exit-plan, dispatch, report-context, rename-chat, search-x, plan mode, IDE neutral, adapter, tool names
---

# Harness Verbs

Skills, playbooks, and agents name a **verb**, never an IDE tool. Each adapter under
[../adapters/](../adapters/README.md) maps the verb to its runtime.

- **`ask-user`** — ask the user a question with explicit options and wait. Never guess an answer.
- **`enter-plan`** — draft in the IDE's plan mode. Pre-approved when a playbook says so; do not ask first.
- **`exit-plan`** — leave plan mode to start building. It runs only after the user approves the
  plan **in chat**; approval is a chat statement, never an IDE button. Do not exit plan mode or
  start building before that. In worktree mode the planning chat never builds.
- **`dispatch(function, tier)`** — run a [subagent function](subagent-functions.md) or Work Plan
  lane on the tier's model ([model-routing.md](model-routing.md)). The adapter maps the role to its
  subagent type and the tier to a model (and an effort, where the IDE has one), and declares
  `deepLane: inline | dispatch`.
- **`report-context`** — record this chat's context occupancy:
  `Set-TicketCtxPct.ps1 -Ticket <ticket> -Phase <start|review|close>`. Omit `-Percent` to use the
  value the IDE hook measured. Pass `-Percent` only when you can read a real number. Never invent
  one; a blank is honest. A measured stamp also records the chat's `cost`; `-Phase implement`
  records only that.
- **`rename-chat`** (optional) — rename the chat to `<ticket> <phase>`. Only where the adapter
  supports it; otherwise skip silently.
- **`search-x`** (optional) — search public posts on X. No API key. Skip silently where the
  adapter has no mapping.

## Map

| Verb | Cursor | Claude Code | Codex | Antigravity |
|---|---|---|---|---|
| `ask-user` | `AskQuestion` | `AskUserQuestion` | ask in chat and stop | `ask_question` |
| `enter-plan` | `SwitchMode` `target_mode_id: plan` | `EnterPlanMode` | plan mode | `/plan` slash command |
| `exit-plan` | `SwitchMode` back to Agent; never Plan mode's native Build | `ExitPlanMode` after the chat approval (it is the approval step itself) | leave plan mode | approval in chat |
| `dispatch` | `Task` (`subagent_type`, `model`) | `Agent` (`subagent_type`, `model`, `effort`) | `spawn_agent` (`model`, `reasoning_effort`) | `invoke_subagent` (`Model`, `Role`, `TypeName`, `Workspace`) |
| `report-context` | hook-measured, or the context-window indicator | hook-measured | hook-measured by `PostModelRequest` from `token_usage.input_tokens`; uses `TMO_CONTEXT_WINDOW` or the shared 200k/1M heuristic because Codex omits the model window | hook-measured by `Stop` from transcript; uses `TMO_CONTEXT_WINDOW` or 1M default |
| `rename-chat` | `cursor-app-control` `rename_chat` | not supported | not supported | not supported |
| `search-x` | `XSearch` | not supported — skip | not supported — skip | not supported — skip |

Subagent types and tier models: [Cursor](../adapters/cursor/model-usage.md) ·
[Claude Code](../adapters/claude/model-usage.md) · [Codex](../adapters/codex/model-usage.md) ·
[Cursor GPT](../adapters/gpt/model-usage.md) · [Antigravity](../adapters/antigravity/model-usage.md).
