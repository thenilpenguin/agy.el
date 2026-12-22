# agy.el

Lightweight Emacs integration for the Antigravity CLI (`agy`), powered by `ghostel` and `project.el` (modeled after `ghostel` / `ghostel-project`).

## Commands

### Non-project (default Antigravity project)
- **`C-c A` (`agy`)**: Opens or switches to `*agy*` in `default-directory` without `--project`. With `C-u`, creates a new buffer.
- **`M-x agy-new`**: Always creates a new `*agy*<N>` buffer in `default-directory`.

### Project-scoped (`project.el`)
- **`C-x p a` (`agy-project`)**: Always goes through `project.el` (`(project-current t)`), opens or switches to `*<project>-agy*` at the project root with `agy --project <name>` (prompting once and saving the mapping in `~/.config/emacs/agy-projects.eld`). With `C-u`, re-prompts and updates the mapping.
- **`C-x p A` (`agy-project-new`)**: Starts an additional parallel `agy` buffer for the current `project.el` project.
- **`M-x agy-set-project` / `M-x agy-forget-project`**: Update or remove persisted `project.el` → Antigravity `--project` mappings.
- Integrated with `project-switch-commands` (`C-x p p` → `a`).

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
