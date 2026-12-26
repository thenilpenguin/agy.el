;;; agy.el --- Antigravity CLI integration for Emacs -*- lexical-binding: t; -*-

;; Author: thenilpenguin
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (ghostel "0.1"))
;; Keywords: tools, processes, convenience

;;; Commentary:

;; Launch Antigravity CLI (`agy') inside a `ghostel' terminal buffer,
;; mirroring `ghostel' / `ghostel-project' conventions:
;;
;; - `agy' / `agy-new': non-project sessions in `default-directory'
;;   without `--project' (opens the default Antigravity project).
;; - `agy-remote' / `agy-remote-new': remote-agent sessions running
;;   `agy --remote-agent' with optional `--project', not tied to `project.el',
;;   started in `agy-remote-directory' (default `~/').
;; - `agy-project' / `agy-project-new': `project.el'-scoped sessions at
;;   the project root with optional `--project <name>', prompting on
;;   first use and persisting the mapping in `agy-projects-file' (leaving
;;   the prompt empty skips `--project' without saving).
;;
;; Typical configuration:
;;
;;   (use-package agy
;;     :straight (:local-repo "~/Work/agy.el")
;;     :bind (("C-c A" . agy)
;;            :map project-prefix-map
;;            ("a" . agy-project)
;;            ("A" . agy-project-new)))

;;; Code:

(require 'cl-lib)
(require 'ghostel)
(require 'pp)
(require 'project)
(require 'subr-x)

(defgroup agy nil
  "Antigravity CLI integration for Emacs."
  :group 'tools
  :prefix "agy-")

(defcustom agy-program "agy"
  "Executable name or path for the Antigravity CLI."
  :type 'string
  :group 'agy)

(defcustom agy-extra-args nil
  "Extra command-line arguments passed to `agy-program'."
  :type '(repeat string)
  :group 'agy)

(defcustom agy-environment nil
  "Extra environment variables for `agy' processes (list of \"VAR=VALUE\")."
  :type '(repeat string)
  :group 'agy)

(defcustom agy-buffer-name "*agy*"
  "Base buffer name for non-project `agy' sessions."
  :type 'string
  :group 'agy)

(defcustom agy-remote-buffer-name "*agy-remote*"
  "Base buffer name for remote-agent `agy' sessions."
  :type 'string
  :group 'agy)

(defcustom agy-remote-directory "~/"
  "Working directory for remote-agent `agy' sessions."
  :type 'directory
  :group 'agy)

(defcustom agy-projects-file
  (expand-file-name "agy-projects.eld" user-emacs-directory)
  "File storing the alist mapping `project.el' roots to Antigravity projects."
  :type 'file
  :group 'agy)

(defcustom agy-display-buffer-action nil
  "Display action passed to `pop-to-buffer' when opening an `agy' buffer.
When nil, use Emacs's default `display-buffer' behavior (standard split
and `display-buffer-alist')."
  :type '(choice (const :tag "Default Emacs display-buffer behavior" nil)
                 (sexp :tag "Custom display-buffer action"))
  :group 'agy)

(defvar-local agy-project-name nil
  "Optional buffer/dir-local override for the Antigravity `--project' name.")
(put 'agy-project-name 'safe-local-variable #'stringp)

;;; Directory & mapping persistence

(defun agy--normalize-dir (dir)
  "Normalize DIR for consistent lookup in `agy-projects-file'."
  (abbreviate-file-name (file-name-as-directory (expand-file-name dir))))

(defun agy--dir-basename (dir)
  "Return a human-readable basename for DIR."
  (let ((base (file-name-nondirectory
               (directory-file-name (expand-file-name dir)))))
    (if (string-empty-p base) "root" base)))

(defun agy--project-buffer-name (proj)
  "Return the default buffer name for `project.el' project PROJ."
  (format "*%s-agy*" (project-name proj)))

(defun agy--dir-buffer-name (dir)
  "Return the default buffer name for directory DIR."
  (format "*%s-agy*" (agy--dir-basename dir)))

(defun agy--read-projects ()
  "Read the project-root -> Antigravity project alist from `agy-projects-file'."
  (when (file-readable-p agy-projects-file)
    (with-temp-buffer
      (insert-file-contents agy-projects-file)
      (goto-char (point-min))
      (condition-case nil
          (let ((data (read (current-buffer))))
            (and (listp data) data))
        (end-of-file nil)))))

(defun agy--write-projects (alist)
  "Persist ALIST to `agy-projects-file'."
  (let ((dir (file-name-directory agy-projects-file)))
    (when dir
      (make-directory dir t)))
  (with-temp-file agy-projects-file
    (insert ";; -*- lisp-data -*-\n")
    (insert ";; Mapping of Emacs project.el roots to Antigravity CLI --project names.\n")
    (let ((print-length nil)
          (print-level nil))
      (pp alist (current-buffer)))))

(defun agy--known-project-names (alist)
  "Return a deduplicated list of Antigravity project names in ALIST."
  (cl-delete-duplicates
   (cl-remove-if-not #'stringp (mapcar #'cdr alist))
   :test #'string=))

(defun agy--prompt-project-name (&optional root current)
  "Prompt for the Antigravity `--project' name, optionally scoped to ROOT.
CURRENT, if non-nil, is shown in the prompt.  Returns nil if the user
submits an empty string so `--project' can be skipped without saving."
  (let* ((alist (agy--read-projects))
         (candidates (agy--known-project-names alist))
         (prompt (cond
                  ((and root current)
                   (format "Antigravity project for %s (current %s, empty to skip): "
                           root current))
                  (root
                   (format "Antigravity project for %s (empty to skip): " root))
                  (t
                   "Antigravity project (empty to skip): ")))
         (choice (string-trim
                  (completing-read prompt candidates nil nil nil nil ""))))
    (unless (string-empty-p choice)
      choice)))

(defun agy--save-mapping (root agy-proj)
  "Associate ROOT with AGY-PROJ in `agy-projects-file' and return AGY-PROJ."
  (let* ((key (agy--normalize-dir root))
         (alist (agy--read-projects))
         (cell (assoc key alist)))
    (if cell
        (setcdr cell agy-proj)
      (push (cons key agy-proj) alist))
    (agy--write-projects alist)
    agy-proj))

(defun agy--resolve-project-name (root &optional prompt)
  "Return the Antigravity `--project' name for project ROOT, or nil.
When PROMPT is non-nil or ROOT is not yet mapped, prompt the user and
persist the chosen name.  If the user submits an empty string, return
nil and leave `agy-projects-file' unchanged."
  (let* ((key (agy--normalize-dir root))
         (alist (agy--read-projects))
         (saved (or (and agy-project-name
                         (file-in-directory-p default-directory
                                              (expand-file-name key)))
                    (cdr (assoc key alist)))))
    (if (and saved (not prompt))
        saved
      (when-let* ((chosen (agy--prompt-project-name key saved)))
        (agy--save-mapping key chosen)))))

;;; Buffer management & launching

(defun agy--buffer-live-p (buffer)
  "Return non-nil if BUFFER has a live `ghostel' process."
  (and (buffer-live-p buffer)
       (with-current-buffer buffer
         (and (derived-mode-p 'ghostel-mode)
              (boundp 'ghostel--process)
              (process-live-p ghostel--process)))))

(defun agy--find-live-buffer (pattern)
  "Find the most recently used live `agy' buffer matching identity PATTERN."
  (cl-find-if
   (lambda (buf)
     (and (agy--buffer-live-p buf)
          (ghostel-identity-match-p
           pattern (buffer-local-value 'ghostel-identity buf))))
   (buffer-list)))

(defun agy--launch (dir base-name args identity &optional new-buffer)
  "Launch `agy' in DIR using BASE-NAME, ARGS, and IDENTITY.
When NEW-BUFFER is non-nil, always generate a fresh buffer name."
  (let* ((buf-name (if new-buffer
                       (generate-new-buffer-name base-name)
                     base-name))
         (buf (get-buffer-create buf-name))
         (full-identity (append identity
                                `((command . (,agy-program . ,args))))))
    (with-current-buffer buf
      (setq default-directory (file-name-as-directory (expand-file-name dir))))
    ;; Display the buffer first so `ghostel-exec' sizes the PTY to the window.
    (pop-to-buffer buf agy-display-buffer-action)
    (let ((process-environment (append agy-environment process-environment)))
      (ghostel-exec buf agy-program args full-identity))
    buf))

;;; Non-project interactive commands

;;;###autoload
(defun agy (&optional arg)
  "Open or switch to a non-project Antigravity CLI buffer in `default-directory'.
Runs `agy' without `--project' so it opens the default Antigravity project.
With prefix argument ARG (\\[universal-argument]), always create a new buffer."
  (interactive "P")
  (let* ((pattern `((kind . agy) (scope . default) (name . ,agy-buffer-name)))
         (existing (and (not arg) (agy--find-live-buffer pattern))))
    (if existing
        (pop-to-buffer existing agy-display-buffer-action)
      (agy--launch default-directory
                   agy-buffer-name
                   (copy-sequence agy-extra-args)
                   pattern
                   (and arg t)))))

;;;###autoload
(defun agy-new ()
  "Create a new non-project Antigravity CLI buffer in `default-directory'.
Like \\[universal-argument] `agy'."
  (interactive)
  (agy t))

(defun agy--remote-buffer-name (&optional agy-proj)
  "Return the default buffer name for a remote agent with optional AGY-PROJ."
  (if agy-proj
      (format "*%s-agy-remote*" agy-proj)
    agy-remote-buffer-name))

(defun agy--remote-args (agy-proj)
  "Return CLI argument list for a remote agent with optional AGY-PROJ."
  (append (list "--remote-agent")
          (when agy-proj (list "--project" agy-proj))
          agy-extra-args))

(defun agy--remote-identity (&optional agy-proj)
  "Return `ghostel' identity alist for a remote agent and optional AGY-PROJ."
  (append '((kind . agy) (scope . remote))
          (when agy-proj `((agy-project . ,agy-proj)))))

;;; Remote-agent interactive commands

;;;###autoload
(defun agy-remote (&optional arg)
  "Open or switch to a remote-agent Antigravity CLI buffer (`agy --remote-agent').
Not tied to `project.el'.  Runs in `agy-remote-directory' (default `~/').
When spawning a new buffer, prompts for an optional Antigravity `--project'
name; leaving the prompt empty skips `--project' without saving anything.
With prefix argument ARG (\\[universal-argument]), always create a new buffer."
  (interactive "P")
  (let* ((pattern '((kind . agy) (scope . remote)))
         (existing (and (not arg) (agy--find-live-buffer pattern))))
    (if existing
        (pop-to-buffer existing agy-display-buffer-action)
      (let ((agy-proj (agy--prompt-project-name)))
        (agy--launch agy-remote-directory
                     (agy--remote-buffer-name agy-proj)
                     (agy--remote-args agy-proj)
                     (agy--remote-identity agy-proj)
                     (and arg t))))))

;;;###autoload
(defun agy-remote-new ()
  "Create a new remote-agent Antigravity CLI buffer (`agy --remote-agent').
Like \\[universal-argument] `agy-remote'."
  (interactive)
  (agy-remote t))

(defun agy--project-args (agy-proj)
  "Return CLI argument list for AGY-PROJ (may be nil to skip `--project')."
  (if agy-proj
      (append (list "--project" agy-proj) agy-extra-args)
    (copy-sequence agy-extra-args)))

(defun agy--project-identity (root &optional agy-proj)
  "Return `ghostel' identity alist for project ROOT and optional AGY-PROJ."
  (append `((kind . agy) (scope . project) (project-root . ,root))
          (when agy-proj `((agy-project . ,agy-proj)))))

(defun agy--open-for-root (root &optional prompt new-buffer base-name)
  "Open or switch to a project-scoped `agy' buffer for directory ROOT.
When PROMPT is non-nil, re-prompt for the Antigravity `--project' name.
When NEW-BUFFER is non-nil, always create a fresh buffer.
BASE-NAME overrides the default buffer name derived from ROOT."
  (let* ((norm-root (agy--normalize-dir root))
         (buf-name (or base-name (agy--dir-buffer-name norm-root)))
         (pattern `((kind . agy) (scope . project) (project-root . ,norm-root)))
         (existing (and (not new-buffer)
                        (not prompt)
                        (agy--find-live-buffer pattern))))
    (if existing
        (pop-to-buffer existing agy-display-buffer-action)
      (let ((agy-proj (agy--resolve-project-name norm-root prompt)))
        (agy--launch norm-root
                     buf-name
                     (agy--project-args agy-proj)
                     (agy--project-identity norm-root agy-proj)
                     (or new-buffer
                         (and prompt (agy--find-live-buffer pattern))))))))

(defun agy--set-project-for-root (root)
  "Prompt for and save the Antigravity `--project' name for ROOT.
If the user submits an empty string, nothing is saved."
  (let* ((key (agy--normalize-dir root))
         (current (cdr (assoc key (agy--read-projects))))
         (chosen (agy--prompt-project-name key current)))
    (if chosen
        (progn
          (agy--save-mapping key chosen)
          (message "Mapped %s -> agy project %S" key chosen))
      (message "Skipped; no agy project saved for %s" key))))

(defun agy--forget-project-for-root (root)
  "Remove the saved Antigravity project mapping for ROOT."
  (let* ((key (agy--normalize-dir root))
         (alist (agy--read-projects))
         (new-alist (assoc-delete-all key alist)))
    (if (= (length alist) (length new-alist))
        (message "No saved agy project mapping for %s" key)
      (agy--write-projects new-alist)
      (message "Removed agy project mapping for %s" key))))

;;; Project-scoped interactive commands

;;;###autoload
(defun agy-project (&optional prompt)
  "Open or switch to an Antigravity CLI buffer for the current project.
Always goes through `project.el' (prompting if not inside a project,
like `ghostel-project').  Prompts for the Antigravity `--project' name
the first time a project is used and persists the mapping in
`agy-projects-file'.  Leaving the prompt empty skips `--project' without
saving, so you will be prompted again next time.

With prefix argument PROMPT (\\[universal-argument]), re-prompt for the
Antigravity project name and update the saved mapping."
  (interactive "P")
  (let ((proj (project-current t)))
    (agy--open-for-root (project-root proj)
                        prompt
                        nil
                        (agy--project-buffer-name proj))))

;;;###autoload
(defun agy-project-new (&optional prompt)
  "Start a new Antigravity CLI buffer for the current `project.el' project.
Leaving the project prompt empty skips `--project' without saving.
With prefix argument PROMPT, also re-prompt for the Antigravity project name."
  (interactive "P")
  (let ((proj (project-current t)))
    (agy--open-for-root (project-root proj)
                        prompt
                        t
                        (agy--project-buffer-name proj))))

;;;###autoload
(defun agy-set-project ()
  "Set the Antigravity `--project' name for the current `project.el' project."
  (interactive)
  (agy--set-project-for-root (project-root (project-current t))))

;;;###autoload
(defun agy-forget-project ()
  "Remove the saved Antigravity project mapping for the current project."
  (interactive)
  (agy--forget-project-for-root (project-root (project-current t))))

;;;###autoload
(with-eval-after-load 'project
  (add-to-list 'project-switch-commands '(agy-project "Agy") t))

(provide 'agy)
;;; agy.el ends here
