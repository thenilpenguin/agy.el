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
;; - `agy-project' / `agy-project-new': `project.el'-scoped sessions at
;;   the project root with `--project <name>', prompting on first use
;;   and persisting the mapping in `agy-projects-file'.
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

(defcustom agy-projects-file
  (expand-file-name "agy-projects.eld" user-emacs-directory)
  "File storing the alist mapping `project.el' roots to Antigravity projects."
  :type 'file
  :group 'agy)

(defcustom agy-display-buffer-action
  '((display-buffer-reuse-window display-buffer-in-side-window)
    (side . right)
    (window-width . 0.45))
  "Display action passed to `pop-to-buffer' when opening an `agy' buffer."
  :type 'sexp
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

(defun agy--prompt-project-name (root &optional current)
  "Prompt for the Antigravity `--project' name to associate with ROOT.
CURRENT, if non-nil, is offered as the default; otherwise ROOT's basename."
  (let* ((alist (agy--read-projects))
         (candidates (agy--known-project-names alist))
         (default (or current (agy--dir-basename root)))
         (prompt (format "Antigravity project for %s (default %s): " root default))
         (choice (completing-read prompt candidates nil nil nil nil default)))
    (if (string-empty-p choice) default choice)))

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
  "Return the Antigravity `--project' name for project ROOT.
When PROMPT is non-nil or ROOT is not yet mapped, prompt the user and
persist the chosen name."
  (let* ((key (agy--normalize-dir root))
         (alist (agy--read-projects))
         (saved (or agy-project-name (cdr (assoc key alist)))))
    (if (and saved (not prompt))
        saved
      (agy--save-mapping key (agy--prompt-project-name key saved)))))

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
      (setq default-directory (expand-file-name dir)))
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

;;; Project-scoped interactive commands

;;;###autoload
(defun agy-project (&optional prompt)
  "Open or switch to an Antigravity CLI buffer for the current project.
Always goes through `project.el' (prompting if not inside a project,
like `ghostel-project').  Prompts for the Antigravity `--project' name
the first time a project is used and persists the mapping in
`agy-projects-file'.

With prefix argument PROMPT (\\[universal-argument]), re-prompt for the
Antigravity project name and update the saved mapping."
  (interactive "P")
  (let* ((proj (project-current t))
         (root (agy--normalize-dir (project-root proj)))
         (agy-proj (agy--resolve-project-name root prompt))
         (pattern `((kind . agy) (scope . project) (project-root . ,root)))
         (existing (and (not prompt) (agy--find-live-buffer pattern))))
    (if existing
        (pop-to-buffer existing agy-display-buffer-action)
      (agy--launch root
                   (agy--project-buffer-name proj)
                   (append (list "--project" agy-proj) agy-extra-args)
                   (append pattern `((agy-project . ,agy-proj)))
                   (and prompt (agy--find-live-buffer pattern))))))

;;;###autoload
(defun agy-project-new (&optional prompt)
  "Start a new Antigravity CLI buffer for the current `project.el' project.
With prefix argument PROMPT, also re-prompt for the Antigravity project name."
  (interactive "P")
  (let* ((proj (project-current t))
         (root (agy--normalize-dir (project-root proj)))
         (agy-proj (agy--resolve-project-name root prompt)))
    (agy--launch root
                 (agy--project-buffer-name proj)
                 (append (list "--project" agy-proj) agy-extra-args)
                 `((kind . agy)
                   (scope . project)
                   (project-root . ,root)
                   (agy-project . ,agy-proj))
                 t)))

;;;###autoload
(defun agy-set-project ()
  "Set the Antigravity `--project' name for the current `project.el' project."
  (interactive)
  (let* ((root (agy--normalize-dir (project-root (project-current t))))
         (current (cdr (assoc root (agy--read-projects))))
         (chosen (agy--prompt-project-name root current)))
    (agy--save-mapping root chosen)
    (message "Mapped %s -> agy project %S" root chosen)))

;;;###autoload
(defun agy-forget-project ()
  "Remove the saved Antigravity project mapping for the current project."
  (interactive)
  (let* ((root (agy--normalize-dir (project-root (project-current t))))
         (alist (agy--read-projects))
         (new-alist (assoc-delete-all root alist)))
    (if (= (length alist) (length new-alist))
        (message "No saved agy project mapping for %s" root)
      (agy--write-projects new-alist)
      (message "Removed agy project mapping for %s" root))))

;;;###autoload
(with-eval-after-load 'project
  (add-to-list 'project-switch-commands '(agy-project "Agy") t))

(provide 'agy)
;;; agy.el ends here
