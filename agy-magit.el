;;; agy-magit.el --- Magit integration for agy.el -*- lexical-binding: t; -*-

;; Author: thenilpenguin
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (ghostel "0.1"))
;; Keywords: tools, vc, convenience

;;; Commentary:

;; Magit integration for `agy.el':
;;
;; - Single-character `<leader>' keybindings in `magit-mode-map' under
;;   `agy-magit-prefix-key' (default `,'):
;;     , c  agy-annotate
;;     , s  agy-annotate-send
;;     , l  agy-annotate-list
;;     , d  agy-annotate-remove
;;     , x  agy-annotate-clear
;;     , a  agy-magit-open
;;     , A  agy-magit-new
;;     , p  agy-magit-set-project
;;     , f  agy-magit-forget-project
;;
;; - Worktree-aware agent launching: inside a worktree's Magit status
;;   buffer (or with point on a worktree entry in Magit's Worktrees
;;   section), `, a' launches or switches to an `agy' session in that
;;   worktree directory.

;;; Code:

(require 'agy)
(require 'agy-annotate)
(require 'eieio)
(require 'project)
(require 'subr-x)

(defvar magit-mode-map)
(declare-function magit-current-section "magit-section" ())
(declare-function magit-toplevel "magit-git" (&optional directory))

;;; Directory & worktree resolution

(defun agy-magit--worktree-at-point ()
  "Return the worktree directory at point in a Magit buffer, or nil."
  (when (fboundp 'magit-current-section)
    (let ((sec (magit-current-section)))
      (while (and sec (not (eq (slot-value sec 'type) 'worktree)))
        (setq sec (slot-value sec 'parent)))
      (when sec
        (let ((val (slot-value sec 'value)))
          (when (and (stringp val) (file-directory-p val))
            val))))))

(defun agy-magit--target-directory ()
  "Return the normalized target directory for Magit `agy' commands.
Prefers a worktree section at point, then `magit-toplevel', then
`default-directory'."
  (agy--normalize-dir
   (or (agy-magit--worktree-at-point)
       (and (fboundp 'magit-toplevel) (magit-toplevel))
       default-directory)))

(defun agy-magit--buffer-name (dir)
  "Return the `agy' buffer name for DIR, respecting `project.el' if present."
  (if-let* ((proj (project-current nil dir)))
      (agy--project-buffer-name proj)
    (agy--dir-buffer-name dir)))

;;; Interactive commands

;;;###autoload
(defun agy-magit-open (&optional prompt)
  "Open or switch to an `agy' buffer for the current Magit repo or worktree.
If point is on a worktree section in Magit, target that worktree;
otherwise target `magit-toplevel'.  With prefix argument PROMPT
\(\\[universal-argument]), re-prompt for the Antigravity `--project' name."
  (interactive "P")
  (let ((dir (agy-magit--target-directory)))
    (agy--open-for-root dir prompt nil (agy-magit--buffer-name dir))))

;;;###autoload
(defun agy-magit-new (&optional prompt)
  "Start a new `agy' buffer for the current Magit repo or worktree.
If point is on a worktree section in Magit, target that worktree;
otherwise target `magit-toplevel'.  With prefix argument PROMPT
\(\\[universal-argument]), re-prompt for the Antigravity `--project' name."
  (interactive "P")
  (let ((dir (agy-magit--target-directory)))
    (agy--open-for-root dir prompt t (agy-magit--buffer-name dir))))

;;;###autoload
(defun agy-magit-set-project ()
  "Set the Antigravity `--project' name for the current Magit repo or worktree."
  (interactive)
  (agy--set-project-for-root (agy-magit--target-directory)))

;;;###autoload
(defun agy-magit-forget-project ()
  "Remove the saved Antigravity `--project' mapping for this Magit directory."
  (interactive)
  (agy--forget-project-for-root (agy-magit--target-directory)))

;;; Keymap & leader binding

(defvar agy-magit--bound-prefix-key nil
  "Key sequence currently bound to `agy-magit-prefix' in `magit-mode-map'.")

(defvar-keymap agy-magit-map
  :doc "Keymap for `agy' commands inside Magit buffers."
  :prefix 'agy-magit-prefix
  "c" #'agy-annotate
  "s" #'agy-annotate-send
  "l" #'agy-annotate-list
  "d" #'agy-annotate-remove
  "x" #'agy-annotate-clear
  "a" #'agy-magit-open
  "A" #'agy-magit-new
  "p" #'agy-magit-set-project
  "f" #'agy-magit-forget-project)

(defun agy-magit--apply-prefix-key (key)
  "Bind KEY to `agy-magit-prefix' in `magit-mode-map' when Magit is loaded.
Removes any previous binding recorded in `agy-magit--bound-prefix-key'."
  (when (boundp 'magit-mode-map)
    (when (and agy-magit--bound-prefix-key
               (eq (keymap-lookup magit-mode-map agy-magit--bound-prefix-key)
                   'agy-magit-prefix))
      (keymap-unset magit-mode-map agy-magit--bound-prefix-key t))
    (setq agy-magit--bound-prefix-key nil)
    (when (and (stringp key) (not (string-empty-p key)))
      (keymap-set magit-mode-map key 'agy-magit-prefix)
      (setq agy-magit--bound-prefix-key key))))

(defun agy-magit--set-prefix-key (symbol value)
  "Setter for `agy-magit-prefix-key' (SYMBOL) to VALUE."
  (set-default symbol value)
  (agy-magit--apply-prefix-key value))

(defcustom agy-magit-prefix-key ","
  "Leader key sequence for `agy-magit-map' inside `magit-mode-map'.
Set to nil to disable automatic Magit keybindings."
  :type '(choice (string :tag "Key sequence")
                 (const :tag "Disabled" nil))
  :set #'agy-magit--set-prefix-key
  :group 'agy)

;;;###autoload
(defun agy-magit-setup ()
  "Bind `agy-magit-prefix-key' in `magit-mode-map'."
  (agy-magit--apply-prefix-key agy-magit-prefix-key))

;;;###autoload
(with-eval-after-load 'magit-mode
  (agy-magit-setup))

(provide 'agy-magit)
;;; agy-magit.el ends here
