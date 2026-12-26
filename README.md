# agy.el

Lightweight Emacs integration for the Antigravity CLI (`agy`), powered by `ghostel` and `project.el` (modeled after `ghostel` / `ghostel-project`).

## Commands

### Non-project (default Antigravity project)
- **`C-c A` (`agy`)**: Opens or switches to `*agy*` in `default-directory` without `--project`. With `C-u`, creates a new buffer.
- **`M-x agy-new`**: Always creates a new `*agy*<N>` buffer in `default-directory`.

### Remote agents
- **`M-x agy-remote`**: Opens or switches to a remote-agent buffer (`agy --remote-agent`) independently of `project.el`, starting in `agy-remote-directory` (default `~/`). Prompts for an optional `--project` name; leaving it empty skips `--project` without saving anything. With `C-u`, creates a new buffer.
- **`M-x agy-remote-new`**: Always creates a new remote-agent buffer (`agy --remote-agent`) in `agy-remote-directory` (default `~/`).

### Project-scoped (`project.el`)
- **`C-x p a` (`agy-project`)**: Always goes through `project.el` (`(project-current t)`), opens or switches to `*<project>-agy*` at the project root with optional `agy --project <name>` (prompting once and saving the mapping in `~/.config/emacs/agy-projects.eld`). Leaving the prompt empty skips `--project` without saving anything, so it will prompt again next time. With `C-u`, re-prompts and updates the mapping.
- **`C-x p A` (`agy-project-new`)**: Starts an additional parallel `agy` buffer for the current `project.el` project.
- **`M-x agy-set-project` / `M-x agy-forget-project`**: Update or remove persisted `project.el` → Antigravity `--project` mappings.
- Integrated with `project-switch-commands` (`C-x p p` → `a`).

### Magit integration (`agy-magit`)
`agy-magit` automatically binds a single-character `<leader>` prefix in `magit-mode-map` (default `,`, customizable via `agy-magit-prefix-key` or `nil` to disable):

| Key | Command | Description |
| --- | --- | --- |
| `, c` | `agy-annotate` | Annotate the line/region or Magit diff hunk at point |
| `, s` | `agy-annotate-send` | Paste queued annotations into the live `agy` buffer |
| `, l` | `agy-annotate-list` | Jump to a queued annotation |
| `, d` | `agy-annotate-remove` | Remove annotation at point (or pick one) |
| `, x` | `agy-annotate-clear` | Clear queued annotations for the current project |
| `, a` | `agy-magit-open` | Open or switch to `agy` for the current repo or worktree |
| `, A` | `agy-magit-new` | Start a new `agy` buffer for the current repo or worktree |
| `, p` | `agy-magit-set-project` | Set `--project` mapping for the current repo or worktree |
| `, f` | `agy-magit-forget-project` | Forget `--project` mapping for the current repo or worktree |

**Worktree workflow:** Create a worktree in Magit (`Z b` or `Z c`), then press `, a` in that worktree's Magit status buffer (or press `, a` with point on a worktree entry in Magit's Worktrees section) to launch an `agy` session rooted in that worktree folder.

### Annotations (files & Magit diffs)
- **`C-c r a` (`agy-annotate`)**: Annotate the line or selected region in any saved file or Magit diff hunk. Adds an inline review overlay and queues the note.
- **`C-c r s` (`agy-annotate-send`)**: Pastes all queued annotations for the current project into the live `agy` buffer (via bracketed paste, without auto-submitting) and clears the overlays.
- **`C-c r l` (`agy-annotate-list`)**: Jump to any queued annotation.
- **`C-c r d` (`agy-annotate-remove`) / `C-c r c` (`agy-annotate-clear`)**: Remove one annotation or clear the queue.

## Setup (`straight.el`)

```elisp
(use-package agy
  :straight (agy :type git :host github :repo "thenilpenguin/agy.el")
  :custom
  (agy-environment '("AGY_CLI_HIDE_LOGO=1"
                     "AGY_CLI_HIDE_ACCOUNT=1"))
  ;; Optional: change or disable the Magit <leader> key (default ",")
  ;; (agy-magit-prefix-key ";")
  :bind (("C-c A" . agy)
         ("C-c r a" . agy-annotate)
         ("C-c r s" . agy-annotate-send)
         ("C-c r l" . agy-annotate-list)
         ("C-c r d" . agy-annotate-remove)
         ("C-c r c" . agy-annotate-clear)
         :map project-prefix-map
         ("a" . agy-project)
         ("A" . agy-project-new)))
```

*(If your package manager does not generate autoloads, add `(require 'agy-magit)` in `:config`.)*
