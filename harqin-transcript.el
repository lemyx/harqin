;;; harqin-transcript.el --- Read agent conversations -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Part of Harqin, a local coding agent dashboard for Emacs.

;;; Code:

(require 'harqin-core)

(declare-function harqin--saved-row "harqin-history" ())
(declare-function harqin-agent-label "harqin-agent" (icon name &optional face))
(declare-function harqin--icon-on-tint "harqin-dashboard" (row))
(declare-function harqin--agent-face "harqin-dashboard" (agent))
(declare-function harqin--live-uid "harqin-dashboard" (rec agent &optional read-only))
(declare-function harqin--modified-query-p "harqin-dashboard" (query))

(declare-function meow-beginning-of-thing "meow-command" (thing))
(declare-function meow-end-of-thing "meow-command" (thing))
(declare-function meow-cancel-selection "meow-command" ())
(declare-function treesit-node-at "treesit" (pos &optional parser-or-lang named))
(declare-function treesit-node-text "treesit" (node &optional no-property))
(declare-function treesit-parent-until "treesit" (node pred &optional include-node))
(declare-function markdown-ts-mode "markdown-ts-mode")
(declare-function markdown-ts-table-mode "markdown-ts-mode")
(declare-function markdown-ts-code-block-context-mode "markdown-ts-mode")
(declare-function markdown-ts-appear-mode "markdown-ts-appear")
(declare-function markdown-ts-appear-stop "markdown-ts-appear")
(declare-function markdown-ts-appear-table--layout-display "markdown-ts-appear-table")
(declare-function markdown-ts-appear-table--make-layout "markdown-ts-appear-table")
(declare-function markdown-ts-appear-table--show-row "markdown-ts-appear-table")
(defvar markdown-ts-appear-table--overlays)
(defvar treesit-auto-install-grammar)

;;;; Transcript reader

(defun harqin--body (row)
  (harqin--call "get" (plist-get row :uid)))

(defface harqin--user-message
  '((((class color) (background light)) :background "#f2effc" :extend t)
    (((class color) (background dark)) :background "#302944" :extend t))
  "Background of the user's turns in a Harqin transcript."
  :group 'harqin)

(defvar-keymap harqin-transcript-mode-map
  :parent special-mode-map)

(defvar-keymap harqin--transcript-meow-map
  :parent harqin-transcript-mode-map
  "[" #'meow-beginning-of-thing
  "]" #'meow-end-of-thing
  "g" #'meow-cancel-selection)

(defun harqin--markdown-available-p ()
  "Return non-nil when both Markdown parsers are already installed."
  (and (version<= "31.1" emacs-version)
       (fboundp 'treesit-available-p)
       (treesit-available-p)
       (treesit-language-available-p 'markdown)
       (treesit-language-available-p 'markdown-inline)
       (locate-library "markdown-ts-mode")))

(defun harqin--fontify (fontify &rest args)
  "Don't prompt to install grammars in temporary code block buffers."
  (let ((treesit-auto-install-grammar nil))
    (apply fontify args)))

(define-derived-mode harqin-transcript-mode markdown-ts-mode "Harqin Read"
  "Read a transcript with optional Markdown rendering."
  ;; Skip file editing hooks such as language servers in this non-file
  ;; buffer.  The transcript has its own hook for reader customization.
  (setq-local markdown-ts-mode-hook nil
              markdown-ts-inline-images nil
              markdown-ts-display-remote-inline-images nil
              markdown-ts-appear-enable-math-preview nil
              markdown-ts-appear-table-style 'wrapped
              markdown-ts-appear-table-zebra-stripe nil
              markdown-ts-appear-diagram-renderers nil)
  (add-function :around (local 'font-lock-fontify-region-function) #'harqin--fontify)
  (markdown-ts-code-block-context-mode -1)
  (markdown-ts-table-mode -1)
  (when (require 'markdown-ts-appear nil t)
    (markdown-ts-appear-mode 1)
    (markdown-ts-appear-stop))
  (read-only-mode 1))

(defun harqin--prepare-reader ()
  "Select the available renderer and the local transcript keymap."
  (unless (and (not (eq harqin-transcript-renderer 'plain))
               (harqin--markdown-available-p)
               (condition-case err
                   (let ((treesit-auto-install-grammar nil))
                     (require 'markdown-ts-mode)
                     (harqin-transcript-mode)
                     t)
                 (error
                  (message "Harqin switched to plain text (%s)" (error-message-string err))
                  nil)))
    (special-mode))
  (visual-line-mode 1)
  (use-local-map (if (and harqin-enable-meow (bound-and-true-p meow-mode))
                     harqin--transcript-meow-map
                   harqin-transcript-mode-map)))

(defun harqin--table-center (text window)
  "Center each visual line of rendered table TEXT in WINDOW."
  (let* ((graphic (display-graphic-p (window-frame window)))
         (width (window-body-width window graphic))
         (start 0) parts)
    (while (< start (length text))
      (let* ((end (or (string-search "\n" text start) (length text)))
             (line (substring text start end))
             (used (if graphic (string-pixel-width line (current-buffer))
                     (string-width line)))
             (margin (/ (- width used) 2)))
        (when (> margin 0)
          (push (if graphic
                    (propertize " " 'display `(space :width (,margin)))
                  (make-string margin ?\s)) parts))
        ;; Preserve the original newline face and source mapping.
        (setq start (min (1+ end) (length text)))
        (push line parts)
        (when (< end start) (push (substring text end start) parts))))
    (apply #'concat (nreverse parts))))

(defun harqin--table-style-row (_row _lines window &rest _)
  "Style the freshly created wrapped row before its cursor map is built."
  (when (and (derived-mode-p 'harqin-transcript-mode)
             (boundp 'markdown-ts-appear-table--overlays)
             (fboundp 'markdown-ts-appear-table--layout-display)
             (fboundp 'markdown-ts-appear-table--make-layout)
             (fboundp 'markdown-ts-appear-table--show-row))
    (when-let* ((ov (car markdown-ts-appear-table--overlays))
                (layout (overlay-get ov 'markdown-ts-appear-table--layout))
                (message-face (get-char-property (overlay-start ov) 'harqin--message-face))
                (display (markdown-ts-appear-table--layout-display layout)))
      (when (window-live-p window)
        (setq display (harqin--table-center display window))
        ;; Emacs ignores nested space specifications in a display string.
        ;; The renderer's rich rows use before-string, including at point.
        (when (display-graphic-p (window-frame window))
          (overlay-put ov 'markdown-ts-appear-table--rich t)
          (overlay-put ov 'priority 100)))
      (add-face-text-property 0 (length display) message-face nil display)
      (overlay-put ov 'markdown-ts-appear-table--layout
                   (markdown-ts-appear-table--make-layout :display display :origin (overlay-start ov)))
      (markdown-ts-appear-table--show-row ov display))))

(defun harqin--transcript-enable ()
  "Style wrapped rows when the optional table renderer loads."
  (advice-add 'markdown-ts-appear-table--make-overlay :after #'harqin--table-style-row))

(defun harqin--transcript-disable ()
  "Remove Harqin's wrapped table decoration."
  (advice-remove 'markdown-ts-appear-table--make-overlay #'harqin--table-style-row))

(defun harqin--reader-label (text face &optional icon)
  "Insert a label with FACE and optional ICON that survive refontification."
  (let ((start (point)))
    (insert text)
    (let ((label (make-overlay start (point))))
      (overlay-put label 'face face)
      (when icon (overlay-put label 'before-string icon)))
    (insert "\n")
    ;; Separate the speaker from a leading table or list in the Markdown
    ;; source without an extra blank line on screen.
    (when icon
      (insert "\n")
      (overlay-put (make-overlay (1- (point)) (point)) 'invisible t))))

(defun harqin--open-fence (text)
  "Return the closing fence needed after a truncated Markdown message."
  (when (and (derived-mode-p 'harqin-transcript-mode)
             (string-match-p (rx (or "```" "~~~")) text))
    (with-temp-buffer
      (insert text "\n")
      (let* ((parser (treesit-parser-create 'markdown))
             (end (treesit-node-at (1- (point)) parser))
             (block (treesit-parent-until end "^fenced_code_block$" t)))
        (when (and block
                   (or (= (treesit-node-child-count block) 1)
                       (not (equal (treesit-node-type (treesit-node-child block -1))
                                   "fenced_code_block_delimiter"))))
          (string-trim (treesit-node-text (treesit-node-child block 0))))))))

(defun harqin--question-replies (text)
  "Decode a complete Codex question reply, leaving examples and bad data alone."
  (let ((open "<send_user_message_question_reply>")
        (close "</send_user_message_question_reply>"))
    (when (and (string-prefix-p open text) (string-suffix-p close text))
      (let ((items (condition-case nil
                       (json-parse-string (substring text (length open) (- (length close))))
                     (json-error nil))))
        (and (vectorp items) (> (length items) 0)
             (seq-every-p (lambda (item)
                            (and (hash-table-p item)
                                 (stringp (gethash "questionItemId" item))
                                 (stringp (gethash "question" item))
                                 (stringp (gethash "answer" item))))
                          items)
             items)))))

(defun harqin--insert-message-text (text &optional label face)
  "Insert TEXT with an optional LABEL in FACE inside the current message."
  (when label
    (let ((beg (point)))
      (insert label)
      (overlay-put (make-overlay beg (point)) 'face face)
      ;; Let multiline Markdown start at the beginning of its own line.
      (insert (if (string-search "\n" text) "\n" "  "))))
  (insert text "\n")
  ;; A partial reply must not turn subsequent messages into code.
  (when-let* ((fence (harqin--open-fence text))
              (beg (point)))
    (insert fence "\n")
    (overlay-put (make-overlay beg (point)) 'invisible t)))

(defun harqin--question-options (row body)
  "Read matching choices once per transcript, only for Codex replies."
  (when (and (equal (plist-get row :agent) "codex")
             (seq-some (lambda (turn)
                         (and (equal (car turn) "user")
                              (string-prefix-p "<send_user_message_question_reply>" (cadr turn))))
                       body))
    ;; Option metadata is optional, e.g. for a restored text-only backup.
    (condition-case nil
        (harqin--call "question-options" (plist-get row :uid))
      (user-error nil))))

(defun harqin--insert-reply (item suffix choices)
  "Show the question and choices for ITEM, retaining free text verbatim."
  (let* ((question (gethash "question" item))
         (answer (gethash "answer" item))
         (entry (assoc (gethash "questionItemId" item) choices))
         (options (and (equal question (cadr entry)) (nth 2 entry)))
         ;; Identical labels cannot distinguish two different options.
         (matched (= 1 (cl-count answer options :test #'equal))))
    (harqin--insert-message-text question (concat "问题" suffix) '(bold shadow))
    (dolist (option options)
      (let ((selected (and matched (equal option answer)))
            (beg (point)))
        (harqin--insert-message-text option (if selected "✓" "○")
                                   (if selected '(bold success) 'shadow))
        (when selected
          (overlay-put (make-overlay beg (1- (point))) 'face '(bold success)))))
    (unless matched
      (harqin--insert-message-text answer (concat "回答" suffix) '(bold font-lock-keyword-face)))))

(defun harqin--insert-turn (agent user text &optional choices)
  "Render one original message, including any inline questions and CHOICES."
  (if-let* ((user) ((equal agent "codex")) (items (harqin--question-replies text)))
      (cl-loop for item across items for n from 1
               for suffix = (if (> (length items) 1) (format " %d" n) "")
               do (when (> n 1) (insert "\n"))
               (harqin--insert-reply item suffix choices))
    (harqin--insert-message-text text)))

(defun harqin-view (&optional selected)
  "Read the conversation in SELECTED or at point, with speaker labels."
  (interactive)
  (let* ((row (or selected (harqin--saved-row))) (body (harqin--body row)) (query harqin--query)
         (choices (harqin--question-options row body))
         (agent-face (list :inherit (harqin--agent-face (plist-get row :agent)) :extend t))
         ;; A label's before-string does not inherit the message overlay.
         (emacs-logo (expand-file-name "images/icons/hicolor/scalable/apps/emacs.svg"
                                       data-directory))
         (user-icon (propertize (harqin-agent-label emacs-logo "") 'face 'harqin--user-message))
         (agent-icon (propertize (harqin--icon-on-tint row) 'face agent-face)))
    (switch-to-buffer (get-buffer-create "*Harqin Transcript*"))
    (let ((inhibit-read-only t))
      (buffer-disable-undo)
      (erase-buffer)
      (remove-overlays)
      (harqin--prepare-reader)
      (setq-local line-spacing 0.2)
      (combine-change-calls (point-min) (point-max)
        (harqin--reader-label (harqin--title row) '(:height 1.2 :weight bold))
        (harqin--reader-label (concat (harqin--agent row) "   ·   " (plist-get row :cwd)) 'shadow)
        (insert "\n")
        (dolist (turn body)
          (let ((user (equal (car turn) "user")) (start (point)))
            (if user
                (harqin--reader-label "User" '(bold font-lock-keyword-face) user-icon)
              (harqin--reader-label (harqin--agent row) '(bold success) agent-icon))
            (harqin--insert-turn (plist-get row :agent) user (cadr turn) choices)
            (let ((message (make-overlay start (point)))
                  (face (if user 'harqin--user-message agent-face)))
              (overlay-put message 'face face)
              (overlay-put message 'harqin--message-face face))
            (insert "\n"))))
      (goto-char (point-min))
      (when (and (not (string-empty-p query)) (not (harqin--modified-query-p query))
                 (search-forward query nil t))
        (goto-char (match-beginning 0)))
      (set-buffer-modified-p nil))))

(defun harqin--local-terminal-p ()
  "Return non-nil for the attached local Herdrel terminal in this buffer."
  (and (derived-mode-p 'ghostel-mode)
       (bound-and-true-p herdrel-vt--address)
       (bound-and-true-p herdrel-vt--conn)
       (eq herdrel-vt--conn herdrel--conn)
       (herdrel-connected-p)
       (not (herdrel-address-machine herdrel-vt--address))))

(defun harqin--terminal-row ()
  "Resolve a live local terminal to one exact indexed conversation."
  (unless (harqin--local-terminal-p)
    (user-error "Open a connected local Herdrel terminal first"))
  (let* ((address herdrel-vt--address)
         (rec (herdrel-state-terminal herdrel--state address))
         (pid (plist-get rec :pid))
         (agent (and (equal (plist-get rec :state) "live") (harqin--cli-name rec))))
    (unless agent (user-error "No live coding agent in %s" address))
    ;; A just-imported thread may not yet exist in Home's last snapshot.
    ;; Reuse its PID/resume matching, never a directory or title match.
    (let* ((harqin--owners (plist-get (harqin--call "sync-home") :owners))
           (uid (harqin--live-uid rec agent t))
           ;; The search index stores agent and SID in separate fields.
           (sid (and uid (cadr (split-string uid ":"))))
           (row (and sid (seq-find (lambda (item) (equal (plist-get item :uid) uid))
                                   (harqin--call "list" sid))))
           (current (and (harqin--local-terminal-p)
                         (herdrel-state-terminal herdrel--state address))))
      (unless (and (equal (plist-get current :state) "live")
                   (equal (plist-get current :pid) pid)
                   (equal (plist-get current :identity) (plist-get rec :identity)))
        (user-error "Terminal changed while reading history"))
      (or row (user-error "No matching local transcript yet for %s" address)))))

(defun harqin-view-terminal ()
  "Read this terminal's local transcript without sending any terminal input."
  (interactive)
  (harqin-view (harqin--terminal-row)))

(provide 'harqin-transcript)
;;; harqin-transcript.el ends here
