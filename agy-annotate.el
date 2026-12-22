;;; agy-annotate.el --- Code and diff annotations for agy.el -*- lexical-binding: t; -*-

;; Author: thenilpenguin
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (ghostel "0.1"))
;; Keywords: tools, convenience

;;; Commentary:

;; PR-review style annotations for saved files and Magit diffs, sent
;; directly into a live `agy' Ghostel buffer via bracketed paste.
;;
;; Workflow:
;;   1. Place point (or select a region) in any saved file or Magit diff hunk.
;;   2. Run `agy-annotate' to add an inline overlay and queue the comment.
;;   3. Run `agy-annotate-send' to paste all queued annotations for the
;;      current project into the live `agy' buffer and clear the overlays.

;;; Code:

(require 'agy)
(require 'cl-lib)
(require 'eieio)
(require 'ghostel)
(require 'project)
(require 'subr-x)

(declare-function magit-current-section "magit-section" ())
(declare-function magit-hunk-section-p "magit-diff" (obj))
(declare-function magit-file-at-point "magit-diff" (&optional expand assert))
(declare-function magit-diff-hunk-line "magit-diff" (section goto-from))
(declare-function magit-toplevel "magit-git" (&optional directory))

;;; Customization & faces

(defcustom agy-annotate-auto-submit nil
  "When non-nil, send Return after pasting annotations into the `agy' buffer."
  :type 'boolean
  :group 'agy)

(defface agy-annotate-highlight
  '((t :inherit secondary-selection))
  "Face used to highlight annotated lines or regions."
  :group 'agy)

(defface agy-annotate-comment
  '((t :inherit font-lock-comment-face :slant italic))
  "Face used to render inline annotation comments."
  :group 'agy)

;;; State

(cl-defstruct (agy-annotation (:constructor agy-annotation--create))
  "A queued code or diff annotation targeting an `agy' session."
  id
  root          ; Normalized project root, or nil for non-project files
  file          ; Absolute path to file
  display-file  ; Project-relative (or abbreviated) display path
  start-line    ; Integer start line (1-indexed)
  end-line      ; Integer end line (1-indexed)
  deleted-p     ; Non-nil if annotating only deleted (`-') diff lines
  diff-lines    ; Optional raw diff snippet (for Magit diff hunks)
  comment       ; User comment string
  overlay)      ; Live Emacs overlay (or nil if buffer closed)

(defvar agy-annotate--queue nil
  "List of queued `agy-annotation' structs in insertion order.")

(defvar agy-annotate--next-id 1
  "Monotonically increasing ID for queued annotations.")

;;; Location extraction

(defun agy-annotate--project-root-for (file)
  "Return normalized `project.el' root containing FILE, or nil."
  (when-let* ((dir (file-name-directory (expand-file-name file)))
              (proj (project-current nil dir)))
    (agy--normalize-dir (project-root proj))))

(defun agy-annotate--display-path (file root)
  "Return display path for FILE relative to ROOT, or abbreviated."
  (let ((abs (expand-file-name file)))
    (if root
        (file-relative-name abs (expand-file-name root))
      (abbreviate-file-name abs))))

(defun agy-annotate--region-bounds ()
  "Return `(BEG . END)' covering active region or current line.
Trims a trailing newline from an active region so full-line selections do
not include the following line."
  (if (use-region-p)
      (let* ((beg (region-beginning))
             (end (region-end))
             (adj-end (if (and (> end beg) (eq (char-before end) ?\n))
                          (1- end)
                        end)))
        (cons beg adj-end))
    (cons (line-beginning-position) (line-end-position))))

(defun agy-annotate--magit-buffer-p ()
  "Return non-nil if the current buffer is a Magit diff or status buffer."
  (derived-mode-p 'magit-diff-mode 'magit-status-mode))

(defun agy-annotate--magit-location ()
  "Extract annotation location plist from a Magit diff hunk at point."
  (let ((section (and (fboundp 'magit-current-section)
                      (magit-current-section))))
    (unless (and section (fboundp 'magit-hunk-section-p)
                 (magit-hunk-section-p section))
      (user-error "Move point inside a diff hunk to annotate"))
    (let* ((content (oref section content))
           (sec-end (max content (1- (oref section end))))
           (raw-bounds (agy-annotate--region-bounds))
           (beg (max content (car raw-bounds)))
           (end (min sec-end (max beg (cdr raw-bounds))))
           (ov-beg (save-excursion (goto-char beg) (line-beginning-position)))
           (ov-end (save-excursion (goto-char end) (line-end-position)))
           (diff-text (buffer-substring-no-properties ov-beg ov-end))
           (lines (split-string diff-text "\n"))
           (all-deleted (and lines
                             (cl-every (lambda (l) (string-prefix-p "-" l))
                                       lines)))
           (start-line (save-excursion
                         (goto-char ov-beg)
                         (magit-diff-hunk-line section all-deleted)))
           (end-line (save-excursion
                       (goto-char ov-end)
                       (magit-diff-hunk-line section all-deleted)))
           (rel-file (magit-file-at-point))
           (top (and (fboundp 'magit-toplevel) (magit-toplevel)))
           (abs-file (and rel-file
                          (expand-file-name rel-file (or top default-directory)))))
      (unless abs-file
        (user-error "Could not determine file for this diff hunk"))
      (let* ((root (or (agy-annotate--project-root-for abs-file)
                       (and top (agy--normalize-dir top))))
             (s-line (or start-line 1))
             (e-line (max s-line (or end-line s-line))))
        (list :root root
              :file abs-file
              :display-file (agy-annotate--display-path abs-file root)
              :start-line s-line
              :end-line e-line
              :deleted-p all-deleted
              :diff-lines diff-text
              :ov-beg ov-beg
              :ov-end ov-end)))))

(defun agy-annotate--file-location ()
  "Extract annotation location plist from a file-visiting buffer."
  (let ((file (buffer-file-name)))
    (unless file
      (user-error "Buffer is not visiting a saved file"))
    (when (buffer-modified-p)
      (if (y-or-n-p "Buffer has unsaved changes; save before annotating? ")
          (save-buffer)
        (user-error "Save the file before annotating")))
    (let* ((bounds (agy-annotate--region-bounds))
           (beg (car bounds))
           (end (cdr bounds))
           (start-line (line-number-at-pos beg))
           (end-line (line-number-at-pos end))
           (ov-beg (save-excursion (goto-char beg) (line-beginning-position)))
           (ov-end (save-excursion (goto-char end) (line-end-position)))
           (root (agy-annotate--project-root-for file)))
      (list :root root
            :file (expand-file-name file)
            :display-file (agy-annotate--display-path file root)
            :start-line start-line
            :end-line end-line
            :deleted-p nil
            :diff-lines nil
            :ov-beg ov-beg
            :ov-end ov-end))))

(defun agy-annotate--location-at-point ()
  "Return location plist for the current file buffer or Magit diff hunk."
  (if (agy-annotate--magit-buffer-p)
      (agy-annotate--magit-location)
    (agy-annotate--file-location)))

;;; Overlays

(defun agy-annotate--make-overlay (beg end ann)
  "Create an inline review overlay from BEG to END for ANN."
  (let ((ov (make-overlay beg end nil t nil)))
    (overlay-put ov 'face 'agy-annotate-highlight)
    (overlay-put ov 'after-string
                 (propertize
                  (format "\n  ↳ [agy] %s" (agy-annotation-comment ann))
                  'face 'agy-annotate-comment))
    (overlay-put ov 'agy-annotation ann)
    (overlay-put ov 'evaporate t)
    ov))

(defun agy-annotate--delete-overlay (ann)
  "Delete the overlay attached to ANN, if still live."
  (when-let* ((ov (agy-annotation-overlay ann)))
    (when (overlayp ov)
      (delete-overlay ov))
    (setf (agy-annotation-overlay ann) nil)))

;;; Formatting & delivery

(defun agy-annotate--line-ref (ann)
  "Format file:line reference string for ANN."
  (let* ((s (agy-annotation-start-line ann))
         (e (agy-annotation-end-line ann))
         (range (if (= s e) (format "%d" s) (format "%d-%d" s e)))
         (suffix (cond
                  ((agy-annotation-deleted-p ann) " (deleted in diff)")
                  ((agy-annotation-diff-lines ann) " (diff)")
                  (t ""))))
    (format "`%s:%s`%s" (agy-annotation-display-file ann) range suffix)))

(defun agy-annotate--format-one (ann &optional index)
  "Format ANN as Markdown.  When INDEX is non-nil, number it."
  (let* ((prefix (if index (format "%d. " index) ""))
         (indent (if index "   " ""))
         (ref (agy-annotate--line-ref ann))
         (diff (agy-annotation-diff-lines ann))
         (comment (agy-annotation-comment ann))
         (diff-block
          (when diff
            (concat "\n" indent "```diff\n"
                    (mapconcat (lambda (l) (concat indent l))
                               (split-string diff "\n")
                               "\n")
                    "\n" indent "```"))))
    (format "%s%s:%s\n%s%s"
            prefix ref (or diff-block "") indent comment)))

(defun agy-annotate--format (annotations)
  "Format ANNOTATIONS list into a prompt payload for `agy'."
  (if (= (length annotations) 1)
      (agy-annotate--format-one (car annotations))
    (concat "Review comments:\n\n"
            (mapconcat
             (lambda (pair)
               (agy-annotate--format-one (cdr pair) (car pair)))
             (cl-loop for i from 1
                      for ann in annotations
                      collect (cons i ann))
             "\n\n"))))

(defun agy-annotate--current-scope-root ()
  "Return the normalized project root for current buffer, or nil."
  (or (when-let* ((proj (project-current nil)))
        (agy--normalize-dir (project-root proj)))
      (when (and (derived-mode-p 'magit-mode)
                 (fboundp 'magit-toplevel))
        (when-let* ((top (magit-toplevel)))
          (agy--normalize-dir top)))))

(defun agy-annotate--target-buffer (root)
  "Find the live `agy' buffer matching ROOT (or default scope when nil)."
  (let ((pattern (if root
                     `((kind . agy) (scope . project) (project-root . ,root))
                   `((kind . agy) (scope . default) (name . ,agy-buffer-name)))))
    (or (agy--find-live-buffer pattern)
        (if root
            (user-error "No live agy buffer for %s; open one with C-x p a (or , a in Magit) first"
                        root)
          (user-error "No live agy buffer; open one with C-c A first")))))

(defun agy-annotate--deliver (annotations root)
  "Paste formatted ANNOTATIONS into the live `agy' buffer for ROOT."
  (let* ((buf (agy-annotate--target-buffer root))
         (payload (agy-annotate--format annotations)))
    (pop-to-buffer buf agy-display-buffer-action)
    (with-current-buffer buf
      (ghostel-paste-string payload)
      (when agy-annotate-auto-submit
        (ghostel-send-key "return")))))

(defun agy-annotate--prompt-comment (loc)
  "Prompt in minibuffer for an annotation comment at LOC."
  (let* ((s (plist-get loc :start-line))
         (e (plist-get loc :end-line))
         (range (if (= s e) (format "%d" s) (format "%d-%d" s e)))
         (prompt (format "Agy note (%s:%s): "
                         (plist-get loc :display-file) range))
         (comment (string-trim (read-string prompt))))
    (when (string-empty-p comment)
      (user-error "Annotation cancelled (empty comment)"))
    comment))

(defun agy-annotate--build (loc comment &optional with-overlay)
  "Construct an `agy-annotation' from LOC and COMMENT.
When WITH-OVERLAY is non-nil, attach an inline overlay in current buffer."
  (let ((ann (agy-annotation--create
              :id agy-annotate--next-id
              :root (plist-get loc :root)
              :file (plist-get loc :file)
              :display-file (plist-get loc :display-file)
              :start-line (plist-get loc :start-line)
              :end-line (plist-get loc :end-line)
              :deleted-p (plist-get loc :deleted-p)
              :diff-lines (plist-get loc :diff-lines)
              :comment comment)))
    (cl-incf agy-annotate--next-id)
    (when with-overlay
      (setf (agy-annotation-overlay ann)
            (agy-annotate--make-overlay (plist-get loc :ov-beg)
                                        (plist-get loc :ov-end)
                                        ann)))
    ann))

(defun agy-annotate--queue-for-root (root)
  "Return queued annotations scoped to ROOT (nil matches non-project)."
  (cl-remove-if-not (lambda (a) (equal (agy-annotation-root a) root))
                    agy-annotate--queue))

;;; Interactive commands

;;;###autoload
(defun agy-annotate ()
  "Annotate the line or region at point (saved file or Magit diff hunk).
Adds an inline overlay and queues the annotation for `agy-annotate-send'."
  (interactive)
  (let* ((loc (agy-annotate--location-at-point))
         (comment (agy-annotate--prompt-comment loc)))
    (deactivate-mark)
    (let ((ann (agy-annotate--build loc comment t)))
      (setq agy-annotate--queue (append agy-annotate--queue (list ann)))
      (message "Queued agy annotation #%d (%d total in scope)"
               (agy-annotation-id ann)
               (length (agy-annotate--queue-for-root
                        (agy-annotation-root ann)))))))

;;;###autoload
(defun agy-annotate-send (&optional all)
  "Paste all queued annotations for the current project into the `agy' buffer.
Clears the sent annotations and their inline overlays after pasting.
With prefix argument ALL (\\[universal-argument]), send every queued
annotation regardless of project."
  (interactive "P")
  (let* ((root (agy-annotate--current-scope-root))
         (batch (if all
                    (copy-sequence agy-annotate--queue)
                  (agy-annotate--queue-for-root root))))
    (unless batch
      (user-error "No queued agy annotations%s"
                  (if (and root (not all)) (format " for %s" root) "")))
    (agy-annotate--deliver batch root)
    (dolist (ann batch)
      (agy-annotate--delete-overlay ann)
      (setq agy-annotate--queue (delq ann agy-annotate--queue)))
    (message "Pasted %d annotation%s into agy"
             (length batch) (if (= (length batch) 1) "" "s"))))

;;;###autoload
(defun agy-annotate-remove ()
  "Remove the queued annotation at point, or prompt to pick one."
  (interactive)
  (let ((ann (cl-some (lambda (ov) (overlay-get ov 'agy-annotation))
                      (overlays-at (point)))))
    (unless ann
      (unless agy-annotate--queue
        (user-error "No queued agy annotations"))
      (let* ((choices
              (mapcar (lambda (a)
                        (cons (format "#%d %s: %s"
                                      (agy-annotation-id a)
                                      (agy-annotate--line-ref a)
                                      (agy-annotation-comment a))
                              a))
                      agy-annotate--queue))
             (picked (completing-read "Remove annotation: " choices nil t)))
        (setq ann (cdr (assoc picked choices)))))
    (when ann
      (agy-annotate--delete-overlay ann)
      (setq agy-annotate--queue (delq ann agy-annotate--queue))
      (message "Removed agy annotation #%d" (agy-annotation-id ann)))))

;;;###autoload
(defun agy-annotate-clear (&optional all)
  "Clear queued annotations for the current project and remove overlays.
With prefix argument ALL (\\[universal-argument]), clear all annotations."
  (interactive "P")
  (let* ((root (agy-annotate--current-scope-root))
         (batch (if all
                    (copy-sequence agy-annotate--queue)
                  (agy-annotate--queue-for-root root))))
    (dolist (ann batch)
      (agy-annotate--delete-overlay ann)
      (setq agy-annotate--queue (delq ann agy-annotate--queue)))
    (message "Cleared %d agy annotation%s"
             (length batch) (if (= (length batch) 1) "" "s"))))

;;;###autoload
(defun agy-annotate-list ()
  "Jump to a queued annotation via `completing-read'."
  (interactive)
  (unless agy-annotate--queue
    (user-error "No queued agy annotations"))
  (let* ((choices
          (mapcar (lambda (a)
                    (cons (format "#%d %s: %s"
                                  (agy-annotation-id a)
                                  (agy-annotate--line-ref a)
                                  (agy-annotation-comment a))
                          a))
                  agy-annotate--queue))
         (picked (completing-read "Jump to annotation: " choices nil t))
         (ann (cdr (assoc picked choices))))
    (when ann
      (let ((ov (agy-annotation-overlay ann)))
        (if (and ov (overlay-buffer ov))
            (progn
              (pop-to-buffer (overlay-buffer ov))
              (goto-char (overlay-start ov)))
          (find-file (agy-annotation-file ann))
          (goto-char (point-min))
          (forward-line (1- (agy-annotation-start-line ann))))))))

(provide 'agy-annotate)
;;; agy-annotate.el ends here
