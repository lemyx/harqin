;;; harqin-core.el --- Shared options, paths and session records -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Part of Harqin, a local coding agent dashboard for Emacs.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'button)
(require 'transient)
(require 'harqin-runtime)

(defun harqin--nonempty (value)
  "Return VALUE when it is a nonempty string."
  (and (stringp value) (not (string-empty-p value)) value))

(declare-function harqin--question-replies "harqin-transcript" (text))

(defgroup harqin nil
  "A local session library for coding agents."
  :group 'tools
  :prefix "harqin-")

(defcustom harqin-open-at-startup nil
  "Open Harqin on a clean interactive Emacs startup."
  :type 'boolean)

(defcustom harqin-layout 'dashboard
  "Initial layout when opening Harqin automatically."
  :type '(choice (const dashboard) (const sidebar)))

(defcustom harqin-default-tab 'history
  "Initial tab when opening Harqin."
  :type '(choice (const history) (const active)))

(defcustom harqin-enable-meow nil
  "Integrate Meow with attached terminals while Harqin is enabled.
Enable Meow globally in your configuration.  Toggle Harqin to apply changes."
  :type 'boolean)

(defcustom harqin-enable-rime-minibuffer t
  "Show Emacs-Rime candidates in the minibuffer throughout Emacs.
While Harqin is enabled, change the global candidate display when
Rime loads.  Restore the previous value unless the user changed it."
  :type 'boolean)

(defcustom harqin-disable-system-input-method t
  "Disable GTK input contexts throughout Linux PGTK Emacs while Harqin runs.
This affects ordinary editing buffers too.  Emacs input methods such as
Rime are independent.  Native X11 uses the useXIM startup resource instead.
On exit, restore the configured PGTK default for connections we changed."
  :type 'boolean)

(defcustom harqin-enable-icons t
  "Use bundled SVG logos and status icons when the display supports them."
  :type 'boolean)

(defcustom harqin-enable-jump t
  "Offer Avy navigation for visible projects, sessions and active terminals."
  :type 'boolean)

(defcustom harqin-transcript-renderer 'auto
  "Transcript display.  Missing Markdown dependencies fall back to plain text."
  :type '(choice (const auto) (const markdown-ts) (const plain)))

(defcustom harqin-enable-table-alignment t
  "Align mixed-font tables in Harqin transcripts on graphical displays.
Disable if another package already handles pixel alignment."
  :type 'boolean)

(defcustom harqin-agents '(agy codex kiro claude)
  "Agents to offer in the start and continue menus, in display order.
This does not hide existing sessions from the local history."
  :type '(repeat (choice (const codex) (const kiro) (const agy) (const claude))))

(defcustom harqin-yolo-agents t
  "Agents for which Harqin requests full tool permissions at launch.
The default t enables all supported agents, including after upgrades.
A list enables only the named agents.  Nil leaves CLI settings unchanged.
This may disable sandboxing as well as approval prompts.  Use only in
trusted, isolated environments.  Reconnecting never changes permissions."
  :risky t
  :type '(choice (const :tag "All agents" t)
                 (const :tag "Use CLI defaults" nil)
                 (set :tag "Selected agents" (const agy) (const codex)
                      (const kiro) (const claude))))

(defcustom harqin-python-command "python3"
  "Executable used to run the local history backend."
  :type 'string)

(defconst harqin--package-directory
  (file-name-directory (or (locate-library "harqin-core") load-file-name))
  "Installed package directory, including scripts and icons.")

(defconst harqin--script (expand-file-name "scripts/harqin_history.py" harqin--package-directory))

(defconst harqin--buffer "*Harqin Home*")
(defvar-local harqin--rows nil)
(defvar-local harqin--marks nil "Session IDs marked for batch operations in History.")
(defvar-local harqin--project nil)
(defvar-local harqin--project-ids nil)
(defvar-local harqin--catalog nil "Logical projects, independent of the current search.")
(defvar-local harqin--assignments nil "Persistent session-to-project overrides.")
(defvar-local harqin--filtered nil "Project IDs for indexed sessions excluded by text search.")
(defvar-local harqin--filtered-titles nil "Hidden History names as (UID ALIAS TITLE) triples.")
(defvar-local harqin--project-focus nil
  "While browsing the sidebar, a list containing the original project.")
(defvar-local harqin--project-positions nil
  "Last selected session ID per project in this Home buffer.")
(defconst harqin--active-buffer "*Harqin Active*")
(defvar-local harqin--active-home nil)
(defvar-local harqin--owners nil)
(defvar-local harqin--pending-aliases nil
  "Local titles keyed by terminal instance until an indexed match exists.")

(defun harqin--owner-pid (row)
  "Return the last observed local writer PID for ROW, if known."
  (cadr (assoc (plist-get row :uid) harqin--owners)))
(defvar-local harqin--live nil)
(defvar-local harqin--displayed-connection nil
  "Core connection shown at the last dashboard or sidebar redraw.")

(defun harqin--activity-count (count)
  "Display COUNT only while Core is online, even when COUNT is zero."
  (setq harqin--displayed-connection (harqin--runtime-connection))
  (pcase harqin--displayed-connection
    ('online (number-to-string count))
    ('manual "Paused")
    ('retrying "Retrying")
    (_ "Offline")))
(defvar-local harqin--rescan nil)
(defvar-local harqin--total 0)
(defvar-local harqin--query "")
(defvar-local harqin--process nil)
(defvar-local harqin--status nil)
(defvar-local harqin--width nil)
(defvar-local harqin--header-stops nil
  "Positions above the first session, from column headings to buffer start.")
(defvar-local harqin--highlight nil)
(defvar-local harqin--highlight-icons nil)

(defun harqin--call (op &rest args)
  "Read OP's JSON result.  Keep user-supplied text off the process command line."
  (let ((default-directory harqin--package-directory)
        (coding-system-for-read 'utf-8-unix)
        (coding-system-for-write 'utf-8-unix))
    (with-temp-buffer
      (insert (json-serialize (vconcat args)))
      (unless (zerop (call-process-region (point-min) (point-max) harqin-python-command t t nil
                                         "-B" harqin--script op "--stdin"))
        (user-error "Harqin history · %s" (string-trim (buffer-string))))
      (goto-char (point-min))
      (json-parse-buffer :object-type 'plist :array-type 'list :null-object nil))))

(defun harqin--summary (row field)
  "Avoid displaying raw Codex envelopes in a generated title or preview."
  (let ((text (plist-get row field)))
    (if (and (equal (plist-get row :agent) "codex") (stringp text)
             (string-prefix-p "<send_user_message_question_reply>" text)
             (string-search "questionItemId" text))
        ;; The index may have truncated this field in the middle of its JSON.
        (if-let* ((items (harqin--question-replies text)))
            (string-join (split-string (gethash (if (eq field :title) "question" "answer")
                                               (aref items 0))) " ")
          "Codex 问答")
      text)))

(defun harqin--title (row)
  (if (string-empty-p (plist-get row :alias)) (harqin--summary row :title)
    (plist-get row :alias)))

(defun harqin--agent (row)
  (pcase (plist-get row :agent)
    ("codex" "Codex") ("claude" "Claude Code") ("kiro" "Kiro")
    ("agy" "Antigravity") ("agy-desktop" "Antigravity Desktop")
    (name (or name "Agent"))))

(defun harqin--home-buffer ()
  "Return the History buffer associated with this dashboard view."
  (cond ((derived-mode-p 'harqin-home-mode) (current-buffer))
        ((buffer-live-p harqin--active-home) harqin--active-home)))

(defun harqin--project-by-id (id)
  (seq-find (lambda (project) (equal id (plist-get project :id))) harqin--catalog))

(defun harqin--project-name (id)
  (if id (or (plist-get (harqin--project-by-id id) :name) "Inbox")
    "All sessions"))

(defun harqin--row-project (row)
  (or (plist-get row :project) "inbox"))

(defun harqin--project-info (id)
  "Describe ID without replacing the original session directory."
  (let ((project (harqin--project-by-id id)))
    (string-join
     (delq nil (list (harqin--project-name id)
                     (when (eq (plist-get project :archived) 1) "Archived")
                     (plist-get project :default)))
     "  ")))

(defun harqin--clean (str width)
  "Fit STR in WIDTH columns, accounting for rescaled CJK fonts."
  (let ((text (replace-regexp-in-string "[[:cntrl:]]" " " str))
        (cols (max 1 width)))
    (if (and (display-graphic-p) (fboundp 'truncate-string-pixelwise))
        ;; Pixel measurement can temporarily replace the selected window's
        ;; buffer, losing a terminal's fractional-line scroll offset.
        (let* ((window (selected-window))
               (offset (window-vscroll window t)))
          (unwind-protect
              (truncate-string-pixelwise text (* cols (frame-char-width)) (current-buffer) "…")
            (when (and (window-live-p window)
                       (/= offset (window-vscroll window t)))
              (set-window-vscroll window offset t))))
      (truncate-string-to-width text cols nil nil "…"))))

(defun harqin--at-point (&optional quiet)
  ;; A project and an unrelated session can occupy the same display line.
  (or (and (not harqin--project-focus)
           (get-text-property (line-beginning-position) 'hh-row))
      (unless quiet (user-error "Select a session first"))))

(defconst harqin--launchers
  '(("codex" "Codex" ("codex") ("resume") "--yolo")
    ("agy" "Antigravity" ("agy") ("--conversation") "--dangerously-skip-permissions")
    ("kiro" "Kiro" ("kiro-cli" "chat") ("--resume-id") "--trust-all-tools")
    ("claude" "Claude Code" ("claude") ("--resume") "--dangerously-skip-permissions"))
  "Entries are (ID LABEL COMMAND RESUME-ARGS YOLO-FLAG).")

(provide 'harqin-core)
;;; harqin-core.el ends here
