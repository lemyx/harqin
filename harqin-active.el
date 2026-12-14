;;; harqin-active.el --- Show live Herdrel agents -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Part of Harqin, a local coding agent dashboard for Emacs.

;;; Code:

(require 'harqin-core)
(require 'harqin-history)
(require 'harqin-agent)

(declare-function harqin--active-project-name "harqin-dashboard" (rec))
(declare-function harqin--focus-sessions "harqin-dashboard" ())
(declare-function harqin--render "harqin-dashboard" (&optional reset preferred))
(declare-function harqin--terminal-project "harqin-dashboard" (rec))
(declare-function harqin-home "harqin-dashboard" ())

;;;; Active · native Herdrel overview in a dedicated buffer

(defun harqin--history-target (addr)
  "Return the unique History UID for ADDR, relaxing only hiding filters."
  (when-let* ((rec (seq-find (lambda (r) (equal (plist-get r :address) addr)) harqin--live))
              (uid (harqin--live-uid rec (harqin--live-agent rec)))
              ((seq-some (lambda (r)
                           (and (not (eq rec r))
                                (equal uid (harqin--live-uid r (harqin--live-agent r)))))
                         harqin--live)))
    (setq addr nil))
  (when addr
    (let* ((find-row (lambda ()
                       (seq-find (lambda (row)
                                   (equal addr (plist-get (plist-get row :live) :address)))
                                 (harqin--history))))
           (row (funcall find-row)))
      (when (and (not row) (not (string-empty-p harqin--query))
                 (seq-some (lambda (r) (equal (plist-get r :address) addr)) harqin--live))
        (setq harqin--query "")
        (harqin--read-dashboard)
        (setq row (funcall find-row)))
      (when row
        (when (and harqin--project (not (equal harqin--project (harqin--row-project row))))
          (setq harqin--project nil))
        (plist-get row :uid)))))

(defun harqin-show-history ()
  (interactive)
  (when harqin--active-home
    (if (buffer-live-p harqin--active-home)
        (let ((addr (plist-get (harqin--active-record) :address)))
          (switch-to-buffer harqin--active-home)
          (setq harqin--live (harqin--live-records))
          (harqin--render nil (and addr (harqin--history-target addr)))
          (harqin-refresh))
      (harqin-home))))

(defun harqin--active-refresh ()
  (when-let* ((buf (get-buffer harqin--active-buffer))
              ((get-buffer-window buf t)))
    (with-current-buffer buf
      (when harqin--active-home (herdrel-agents--render)))))

(defun harqin--active-timer (enable)
  "Start or stop the refresh timer of Harqin's Active buffer."
  (when-let* ((buf (get-buffer harqin--active-buffer)))
    (with-current-buffer buf
      (when (and harqin--active-home (derived-mode-p 'herdrel-agents-mode))
        (when (timerp herdrel-agents--age-timer)
          (cancel-timer herdrel-agents--age-timer))
        (setq herdrel-agents--age-timer
              (and enable (run-with-timer 30 30 #'harqin--active-refresh)))))))

(defun harqin--core-changed ()
  "Update both views on Core events without repeatedly scanning transcripts."
  (when-let* ((home (get-buffer harqin--buffer)))
    (with-current-buffer home
      (let ((live (harqin--live-records)))
        (unless (equal live harqin--live)
          (setq harqin--live live)
          (harqin--render)))))
  (harqin--active-refresh))

(defun harqin--after-turn (&rest _)
  "Index after a turn or exit, coalescing overlapping scans."
  (when-let* ((home (get-buffer harqin--buffer)))
    (with-current-buffer home
      (when (derived-mode-p 'harqin-home-mode)
        (if harqin--process (setq harqin--rescan t)
          (harqin-refresh))))))

(defun harqin--active-cli-p (rec &optional _all _finished)
  ;; Include agents such as kiro-cli before the first OSC 7501 report.
  (and harqin--active-home (equal (plist-get rec :state) "live") (harqin--cli-name rec)))

(defvar harqin--active-groups nil
  "Map local terminal records to project names during one Active redraw.")

(defvar harqin--naming-group nil
  "Pair of address and project name for one terminal name calculation.")

(defun harqin--active-group (rec)
  "Use local project names in Active and when formatting a terminal name.
All other calls, including duplication, see the native Core group."
  (cond
   ((and harqin--naming-group
         (equal (car harqin--naming-group) (plist-get rec :address)))
    (cdr harqin--naming-group))
   ((and harqin--active-groups (buffer-live-p harqin--active-home)
         (not (herdrel-address-machine (plist-get rec :address))))
    (or (gethash rec harqin--active-groups)
        (puthash rec (harqin--active-project-name rec) harqin--active-groups)))))

(declare-function harqin--active-setup "harqin-active-view" ())
(declare-function harqin--active-select "harqin-active-view" (addr))
(declare-function harqin--history "harqin-dashboard" ())
(declare-function harqin--live-uid "harqin-dashboard" (rec agent &optional read-only))

(defun harqin--terminal-title (rec)
  "Return REC's automatic title without Codex's spinner or cwd suffix.
Do not use the shared, user-editable terminal label as a History title."
  (let* ((cwd (herdrel-terminal-cwd rec))
         (leaf (when cwd (file-name-nondirectory (directory-file-name cwd))))
         (parent (and cwd (file-name-directory (directory-file-name cwd))))
         (title (string-trim (or (herdrel--nonempty (plist-get rec :name))
                                 (plist-get rec :title) ""))))
    (when (equal (harqin--cli-name rec) "codex")
      (setq title (replace-regexp-in-string (rx bos (in "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏") (+ space)) "" title))
      (when (herdrel--nonempty leaf)
        (setq title (string-remove-suffix (concat " | " leaf) title))
        ;; Codex can show just the parent workspace name when started in a subdir.
        (when (and parent (equal title (file-name-nondirectory (directory-file-name parent))))
          (setq title ""))))
    (unless (member title (list "" "Session" (plist-get rec :address) cwd leaf))
      title)))

(defun harqin--task-details (rec agent home)
  "Return the task and underlying session names for REC and AGENT.
Resolve only exact matches in HOME, including rows hidden by History search."
  (let* ((indexed
          (when (buffer-live-p home)
            (with-current-buffer home
              (when-let* ((uid (harqin--live-uid rec agent)))
                (or (seq-find (lambda (r) (equal uid (plist-get r :uid))) harqin--rows)
                    (when-let* ((pair (assoc uid harqin--filtered-titles)))
                      (list :uid uid :agent agent :alias (nth 1 pair) :title (nth 2 pair))))))))
         (indexed-alias (herdrel--nonempty (plist-get indexed :alias)))
         (alias (if indexed indexed-alias
                  (when (buffer-live-p home)
                    (with-current-buffer home (harqin--pending-alias rec)))))
         (native (and indexed (herdrel--nonempty (harqin--summary indexed :title))))
         (original (or native (harqin--terminal-title rec)))
         (manual (herdrel--nonempty (herdrel-state-label rec "herdrel.name")))
         (task (or alias native manual original))
         (cwd (herdrel-terminal-cwd rec))
         (folder (and cwd (herdrel--nonempty (file-name-nondirectory (directory-file-name cwd)))))
         (program (harqin--agent (list :agent agent))))
    (list :title (or task (string-join (delq nil (list program folder)) " · "))
          :history-uid (plist-get indexed :uid) :session original :alias alias :manual manual
          :buffer-name (or manual indexed-alias original folder))))

(defun harqin-terminal-buffer-name (address rec)
  "Use the local topic and task in the configured group and name fields.
Format a copy of REC so Core keeps its original labels and ADDRESS."
  (when-let* ((rec)
              ((not (herdrel-address-machine address)))
              (home (get-buffer harqin--buffer)))
    (let* ((project (and (memq 'group herdrel-vt-buffer-name-fields)
                         (with-current-buffer home
                           (plist-get (harqin--project-by-id
                                       (harqin--terminal-project rec)) :name))))
           (agent (and (memq 'name herdrel-vt-buffer-name-fields) (harqin--live-agent rec)))
           (task (and agent (plist-get (harqin--task-details rec agent home) :buffer-name)))
           (harqin--naming-group (and project (cons address project)))
           (herdrel-vt-buffer-name-function nil))
      (when (or project task)
        ;; The formatter already honors explicit herdrel.name labels, length
        ;; limits, field order and address formatting. Supply only a fallback.
        (herdrel-vt-format-buffer-name address (if task (cons :name (cons task rec)) rec))))))

(defun harqin--sync-terminal-names ()
  "Sync tasks and projects without overriding manually named buffers."
  (when (and (eq herdrel-vt-buffer-name-function #'harqin-terminal-buffer-name)
             (herdrel-connected-p))
    (maphash (lambda (address buffer)
               (when-let* (((buffer-live-p buffer))
                           (rec (herdrel-state-terminal herdrel--state address)))
                 (herdrel-vt-sync-buffer-name buffer rec)))
             herdrel--buffers)))

(defun harqin--active-decoration (render)
  "Use the dashboard only in Harqin's own buffer."
  (if harqin--active-home (harqin--render) (funcall render)))

(defun harqin--reconnect ()
  (interactive)
  (herdrel-ensure-connected)
  (herdrel-agents--render))

(defun harqin-show-active ()
  "Open the Active dashboard and follow the selected live session."
  (interactive)
  (unless harqin--active-home
    (require 'harqin-active-view)
    (herdrel-ensure-connected)
    (when harqin--project-focus (harqin--focus-sessions))
    (let ((home (current-buffer))
          (addr (plist-get (plist-get (harqin--at-point t) :live) :address)))
      (switch-to-buffer (get-buffer-create harqin--active-buffer))
      (unless (and (derived-mode-p 'herdrel-agents-mode) harqin--highlight)
        (herdrel-agents-mode)
        (harqin--active-setup))
      (setq harqin--active-home home)
      ;; Replace the upstream timer for *herdrel-agents*, keeping its cleanup hook.
      (harqin--active-timer t)
      (harqin--active-select addr))))

(defun harqin-toggle-tab ()
  (interactive)
  (if harqin--active-home (harqin-show-history) (harqin-show-active)))

(defun harqin--connect-running-core ()
  "Subscribe to an existing local Core. History also works offline."
  (condition-case err
      (progn
        (require 'herdrel)
        (unless (or (herdrel-connected-p) herdrel--manual-disconnect)
          (when (zerop (call-process (herdrel-transport-find-hc) nil nil nil
                                     "server" "status" "--json"))
            (herdrel-ensure-connected))))
    (error (message "Harqin Active unavailable · %s" (error-message-string err)))))

(provide 'harqin-active)
;;; harqin-active.el ends here
