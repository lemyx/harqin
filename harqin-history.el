;;; harqin-history.el --- Search, mark and archive local sessions -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Part of Harqin, a local coding agent dashboard for Emacs.

;;; Code:

(require 'harqin-core)

(declare-function harqin--sync-terminal-names "harqin-active" ())
(declare-function harqin--active-refresh "harqin-active" ())
(declare-function harqin--inherit-live-projects "harqin-dashboard" ())
(declare-function harqin--live-uid "harqin-dashboard" (rec agent &optional read-only))
(declare-function harqin--next-session "harqin-dashboard" (count))
(declare-function harqin--render "harqin-dashboard" (&optional reset preferred))
(declare-function harqin-view "harqin-transcript" (&optional selected))

;;;; Index, search and history management

(defun harqin--read-dashboard ()
  (let ((data (harqin--call "dashboard" harqin--query)))
    (setq harqin--catalog (plist-get data :projects)
          harqin--assignments (plist-get data :assignments)
          harqin--filtered (plist-get data :filtered)
          harqin--filtered-titles (plist-get data :filtered_titles)
          harqin--pending-aliases (plist-get data :pending_aliases)
          harqin--rows (plist-get data :rows))))

(defvar harqin--history-updated-hook nil
  "Hook run after reading the session index in History.")

(defun harqin--terminal-key (rec)
  "Identify a local terminal instance independently of its changing title."
  (when (and (not (herdrel-address-machine (plist-get rec :address)))
             (or (plist-get rec :identity)
                 (and (plist-get rec :created_ms) (plist-get rec :pid))))
    (let ((print-length nil) (print-level nil))
      (secure-hash 'sha256
                   (prin1-to-string
                    (mapcar (lambda (field) (plist-get rec field))
                            '(:address :identity :created_ms :pid)))))))

(defun harqin--pending-alias (rec)
  "Return the local alias for this exact terminal instance REC."
  (when-let* ((key (and harqin--pending-aliases (harqin--terminal-key rec))))
    (cadr (assoc key harqin--pending-aliases))))

(defun harqin--inherit-live-aliases ()
  "Move pending titles only to uniquely matched local sessions."
  (when harqin--pending-aliases
    (let (changed)
      (dolist (rec harqin--live)
        (when-let* ((key (harqin--terminal-key rec))
                    ((assoc key harqin--pending-aliases))
                    (agent (harqin--live-agent rec))
                    (uid (harqin--live-uid rec agent))
                    ((string-prefix-p (concat agent ":") uid))
                    ((not (seq-some
                           (lambda (other)
                             (and (not (eq rec other))
                                  (equal uid (harqin--live-uid other (harqin--live-agent other)))))
                           harqin--live)))
                    ((harqin--call "inherit-alias" key uid)))
          (setq changed t)))
      changed)))

(defvar-local harqin--pending-render nil
  "Non-nil if hidden Home needs a redraw, or `reset' to reset selection too.")

(defun harqin--render-if-visible (&optional reset)
  "Refresh Home now or defer drawing until displayed, preserving RESET."
  (if (get-buffer-window (current-buffer) t)
      (harqin--render reset)
    (setq harqin--pending-render (if reset 'reset (or harqin--pending-render t)))))

(defun harqin--list (&optional reset indexed)
  (harqin--read-dashboard)
  (setq harqin--live (harqin--live-records))
  (when indexed
    (let ((projects-changed (harqin--inherit-live-projects)))
      (when (or (harqin--inherit-live-aliases) projects-changed)
        (harqin--read-dashboard))))
  (harqin--sync-terminal-names)
  (harqin--render-if-visible reset)
  (run-hooks 'harqin--history-updated-hook))

(defun harqin--index-finished (home proc)
  "Refresh HOME from the completed indexer PROC."
  (when (memq (process-status proc) '(exit signal))
    (let ((log (process-buffer proc)))
      (unwind-protect
          (when (buffer-live-p home)
            (with-current-buffer home
              (setq harqin--process nil)
              (condition-case err
                  (let ((result (with-current-buffer log
                                 (goto-char (point-min))
                                 (unless (zerop (process-exit-status proc))
                                   (error "%s" (string-trim (buffer-string))))
                                 (json-parse-buffer :object-type 'plist :array-type 'list :null-object nil))))
                    (setq harqin--owners (plist-get result :owners))
                    (when-let* ((notes (plist-get result :warnings)))
                      (setq harqin--status (string-join notes ", ")))
                    (harqin--list nil t)
                    (harqin--active-refresh))
                (error (setq harqin--status (error-message-string err))
                       (harqin--render-if-visible)))
              (when harqin--rescan
                (setq harqin--rescan nil)
                (harqin-refresh))))
        (when (buffer-live-p log) (kill-buffer log))))))

(defun harqin-refresh (&optional redraw)
  "Refresh the local index asynchronously without starting an agent or Core.
With REDRAW, as in an interactive refresh, repaint even during a running scan."
  (interactive (list t))
  (when redraw (redraw-display))
  (unless (process-live-p harqin--process)
    (let ((home (current-buffer))
          (default-directory harqin--package-directory)
          (log (generate-new-buffer " *harqin-index*")))
      (setq harqin--status nil)
      (condition-case err
          (progn
            (setq harqin--process
                  (make-process :name "harqin-history" :buffer log :noquery t
                                :connection-type 'pipe :coding 'utf-8-unix
                                :command (list harqin-python-command "-B" harqin--script "sync-home")
                                :sentinel (lambda (proc _) (harqin--index-finished home proc))))
            (unless harqin--rows (harqin--list t)))
        (error (setq harqin--status (error-message-string err))
               (unless harqin--process (kill-buffer log))
               (harqin--render-if-visible))))))

(defun harqin-search (query)
  (interactive (list (read-string "Search text, project or MODIFIED (YYYY-MM-DD, empty clears) " harqin--query)))
  (setq harqin--query (string-trim query) harqin--project nil harqin--project-focus nil)
  (harqin--list t))

(defun harqin--quit (&optional kill)
  "Clear a search, otherwise pass KILL to `quit-window'."
  (interactive "P")
  (if (string-empty-p harqin--query)
      (quit-window kill)
    (harqin-search "")))

(defun harqin--saved-row ()
  (let ((row (harqin--at-point)))
    (when (plist-get row :temporary)
      (user-error "No indexed transcript yet. RET opens the live terminal"))
    row))

(defun harqin--mark-row (unmark)
  "Mark the current indexed session or UNMARK it, then advance."
  (let ((uid (plist-get (harqin--saved-row) :uid)))
    (if unmark (remhash uid harqin--marks) (puthash uid t harqin--marks))
    (harqin--render)
    (harqin--next-session 1)))

(defun harqin-mark ()
  "Mark this session for a batch operation and move down."
  (interactive)
  (harqin--mark-row nil))

(defun harqin-unmark ()
  "Unmark this session and move down."
  (interactive)
  (harqin--mark-row t))

(defun harqin-unmark-all ()
  "Clear all session marks."
  (interactive)
  (clrhash harqin--marks)
  (harqin--render))

(defun harqin-mark-all ()
  "Mark the current search and project results, including rows off screen."
  (interactive)
  (when harqin--project-focus (user-error "Select a project first"))
  (dolist (row harqin--rows)
    (when (and (not (plist-get row :temporary))
               (or (null harqin--project) (equal harqin--project (harqin--row-project row))))
      (puthash (plist-get row :uid) t harqin--marks)))
  (harqin--render))

(defun harqin-archive (&optional unarchive)
  "Toggle the current session, or archive all marks. With UNARCHIVE, restore."
  (interactive "P")
  (when harqin--project-focus (user-error "Select a project first"))
  (let ((uids (hash-table-keys harqin--marks)))
    (if uids
        (when (y-or-n-p (format "%s %d marked sessions in Harqin Home? "
                                (if unarchive "Unarchive" "Archive") (length uids)))
          ;; Pass the confirmed IDs together. A refresh cannot retarget the operation.
          (harqin--call "archive-many" (if unarchive 0 1) (vconcat uids))
          (clrhash harqin--marks)
          (harqin--list)
          (message "%s %d sessions" (if unarchive "Unarchived" "Archived") (length uids)))
      (let ((row (harqin--saved-row)))
        (harqin--call "archived" (if (or unarchive (equal 1 (plist-get row :archived))) 0 1)
                    (plist-get row :uid))
        (harqin--list)))))

(defun harqin--refresh-usage ()
  "Refresh writer PIDs and terminal matches without scanning conversation text."
  (when harqin--process (user-error "Indexing sessions. Try again in a moment"))
  (let ((owners (harqin--call "owners"))
        (live (harqin--live-records)))
    (unless (and (equal owners harqin--owners) (equal live harqin--live))
      (setq harqin--owners owners harqin--live live)
      (harqin--render))))

(defun harqin--busy-entry (row)
  "Return the local writer and any terminal displaying ROW, or nil if idle."
  (let* ((uid (plist-get row :uid))
         (temp (and (plist-get row :temporary) (plist-get row :live)))
         (owner (harqin--owner-pid row))
         (running (if temp
                      (seq-find (lambda (rec) (harqin--same-terminal-p temp rec)) harqin--live)
                    (seq-find (lambda (rec)
                                (equal uid (harqin--live-uid rec (harqin--live-agent rec))))
                              harqin--live)))
         ;; A shared writer can serve several sessions. An exact resume
         ;; command still identifies a display, not necessarily the writer.
         (terminal (or running
                       (and owner (seq-find (lambda (rec)
                                              (equal uid (harqin--live-uid rec (harqin--live-agent rec) t)))
                                            harqin--live))))
         (local (and terminal (not (herdrel-address-machine (plist-get terminal :address)))))
         (pid (or owner (and local (or (plist-get (plist-get terminal :foreground) :pid)
                                       (plist-get terminal :pid))))))
    (when (or terminal owner)
      (list :row row :terminal terminal :pid pid
            :status (if running "Running" "Locked")))))

(defun harqin--delete-entry ()
  "Return the busy entry currently selected in the transient."
  (let ((scope (transient-scope 'harqin--delete-menu)))
    (nth (plist-get scope :index) (plist-get scope :busy))))

(defun harqin--delete-heading ()
  (let* ((scope (transient-scope 'harqin--delete-menu))
         (count (length (plist-get scope :busy)))
         (entry (harqin--delete-entry))
         (row (plist-get entry :row))
         (addr (plist-get (plist-get entry :terminal) :address)))
    (concat "Session in use"
            (when (> count 1) (format "  %d/%d" (1+ (plist-get scope :index)) count))
            "\n" (harqin--agent row) " · " (harqin--clean (harqin--title row) 48)
            "\n" (plist-get entry :status)
            (when-let* ((pid (plist-get entry :pid))) (format " · PID %d" pid))
            (if addr (concat " · " addr) " · Outside Herdrel"))))

(transient-define-suffix harqin--delete-cycle ()
  "Cycle through the busy part of a frozen selection."
  (interactive)
  (let ((scope (transient-scope 'harqin--delete-menu)))
    (setf (plist-get scope :index)
          (mod (+ (plist-get scope :index) (if (equal (oref (transient-suffix-object) key) "p") -1 1))
               (length (plist-get scope :busy))))))

(defun harqin--describe-process (entry)
  "Show metadata for ENTRY without exposing process arguments or environment."
  (let* ((pid (plist-get entry :pid))
         (attrs (and pid (process-attributes pid)))
         (row (plist-get entry :row))
         (address (plist-get (plist-get entry :terminal) :address)))
    (when (and pid (not attrs)) (user-error "Process unavailable. Refresh with g"))
    (with-help-window "*Harqin Process*"
      (princ (format "%s · %s\n%s\n\n" (harqin--agent row) (plist-get entry :status)
                     (harqin--clean (harqin--title row) 72)))
      (princ (format "Terminal    %s\n" (or address "Outside Herdrel")))
      (if attrs
          (progn
            (princ (format "Process     %s\nPID         %s\nParent PID  %s\n"
                           (alist-get 'comm attrs) pid (alist-get 'ppid attrs)))
            (when-let* ((start (alist-get 'start attrs)))
              (princ (format "Started     %s\n" (format-time-string "%F %T" start))))
            (when-let* ((tty (alist-get 'ttname attrs)) ((not (string-empty-p tty))))
              (princ (format "TTY         %s\n" tty))))
        (princ "Local process information unavailable.\n"))
      (princ "\nOne process can hold multiple sessions. Close the session in its client,\nthen press g in Home to refresh."))))

(transient-define-suffix harqin--delete-visit ()
  "Inspect or switch to the original selection without launching an agent."
  (interactive)
  (let* ((entry (harqin--delete-entry))
         (row (plist-get entry :row))
         (terminal (plist-get entry :terminal))
         (key (oref (transient-suffix-object) key)))
    (harqin--refresh-usage)
    (let* ((current (harqin--busy-entry row))
           (now (plist-get current :terminal)))
      (unless (and current (equal (plist-get entry :pid) (plist-get current :pid))
                   (harqin--same-terminal-p terminal now))
        (user-error "Session ownership changed. Refresh with g"))
      (cond ((equal key "i") (harqin--describe-process entry))
            (terminal (harqin--runtime-open (plist-get terminal :address)))
            (t (harqin-view row))))))

(defun harqin--confirm-delete (rows marked)
  "Confirm deletion of just ROWS.  Recheck usage after confirmation."
  (let* ((desktop (seq-count (lambda (row) (equal (plist-get row :agent) "agy-desktop")) rows))
         (claude (seq-count (lambda (row) (equal (plist-get row :agent) "claude")) rows))
         (warning (concat
                   (when (> desktop 0)
                     (format " Includes %d Desktop session(s) with uploads, scratch and all session files."
                             desktop))
                   (when (> claude 0)
                     (format " Includes %d Claude transcript(s), subagents and all session directory files."
                             claude)))))
    (when (yes-or-no-p
           (format "Permanently delete %d %ssession(s) including Agent files?%s Cannot undo. "
                   (length rows) (if marked "marked " "") warning))
      (harqin--delete-confirmed rows (delq nil (list (when (> desktop 0) "desktop-files")
                                                     (when (> claude 0) "claude-files")))))))

(defun harqin--delete-confirmed (rows confirmations)
  "Delete confirmed ROWS with the file warnings shown in CONFIRMATIONS."
  (harqin--refresh-usage)
  (let (pending results)
    (dolist (row rows)
      (let ((uid (plist-get row :uid)))
        (if (harqin--busy-entry row)
            (push (list :uid uid :status "skipped" :reason "Session in use") results)
          (push uid pending))))
    (when pending
      (setq results (append results (apply #'harqin--call "delete-many" (vconcat pending)
                                          (when confirmations (list (vconcat confirmations)))))))
    (dolist (result results)
      (when (equal (plist-get result :status) "deleted")
        (remhash (plist-get result :uid) harqin--marks)))
    (harqin--list)
    (message "%s" (mapconcat
                   (lambda (result)
                     (let* ((uid (plist-get result :uid))
                            (row (seq-find (lambda (r) (equal uid (plist-get r :uid))) rows)))
                       (string-trim (format "%s · %s · %s %s" (harqin--agent row)
                                            (harqin--clean (harqin--title row) 36)
                                            (plist-get result :status)
                                            (plist-get result :reason)))))
                   results "\n"))))

(defun harqin--delete-idle ()
  "Ask for confirmation only for the original idle subset."
  (interactive)
  (let ((rows (plist-get (transient-scope 'harqin--delete-menu) :idle)))
    (unless (and rows (seq-every-p (lambda (row) (gethash (plist-get row :uid) harqin--marks)) rows))
      (user-error "Selection changed. Refresh with g"))
    (harqin--confirm-delete rows t)))

(transient-define-prefix harqin--delete-menu ()
  "Explore busy sessions before attempting any deletion."
  [:description harqin--delete-heading
   ("s" (lambda () (if (plist-get (harqin--delete-entry) :terminal)
                       "Switch to session" "Read transcript (outside Herdrel)"))
    harqin--delete-visit)
   ("i" "Inspect process" harqin--delete-visit)
   ("n" "Next busy session" harqin--delete-cycle :transient t
    :if (lambda () (cdr (plist-get (transient-scope) :busy))))
   ("p" "Previous busy session" harqin--delete-cycle :transient t
    :if (lambda () (cdr (plist-get (transient-scope) :busy))))
   ("D" (lambda () (format "Delete idle marks only (%d)…" (length (plist-get (transient-scope) :idle))))
    harqin--delete-idle :if (lambda () (plist-get (transient-scope) :idle)))
   ("q" "Cancel" transient-quit-one)])

(defun harqin-delete ()
  "Inspect busy sessions or confirm deletion of idle sessions."
  (interactive)
  (when harqin--project-focus (user-error "Select a project first"))
  (let* ((marked (> (hash-table-count harqin--marks) 0))
         (rows (if marked
                   (seq-filter (lambda (r) (gethash (plist-get r :uid) harqin--marks)) harqin--rows)
                 (list (harqin--at-point))))
         busy idle)
    (when (and marked (/= (length rows) (hash-table-count harqin--marks)))
      (user-error "Selection changed. Refresh with g"))
    (harqin--refresh-usage)
    (dolist (row rows)
      (if-let* ((entry (harqin--busy-entry row)))
          (push entry busy)
        (when (plist-get row :temporary) (user-error "Terminal closed. Refresh with g"))
        (push row idle)))
    (if busy
        (transient-setup 'harqin--delete-menu nil nil
                         :scope (list :busy (nreverse busy) :idle (nreverse idle) :index 0))
      (harqin--confirm-delete (nreverse idle) marked))))

(defun harqin-rename ()
  (interactive)
  (let* ((row (harqin--at-point))
         (rec (and (plist-get row :temporary) (plist-get row :live)))
         (key (and rec (or (harqin--terminal-key rec)
                           (user-error "No stable local terminal identity"))))
         (title (string-trim (read-string "Local title (empty resets) · " (harqin--title row)))))
    (if key
        (progn
          (unless (seq-some (lambda (now) (equal key (harqin--terminal-key now)))
                            (harqin--live-records))
            (user-error "Terminal changed or closed. Refresh with g"))
          (harqin--call "pending-alias" key title)
          (harqin--list)
          (harqin-refresh))
      (harqin--call "alias" title (plist-get row :uid))
      (harqin--list))
    (harqin--active-refresh)))

(defun harqin-backup ()
  (interactive)
  (when harqin--process (user-error "Indexing sessions. Try again in a moment"))
  (let ((info (harqin--call "backup")))
    (harqin--list)
    (message "Backed up %d sessions · %s%s" (plist-get info :count) (plist-get info :path)
             (if-let* ((notes (plist-get info :warnings)))
                 (concat " · Could not index " (string-join notes ", ")) ""))))

(defun harqin-restore ()
  (interactive)
  (when harqin--process (user-error "Indexing sessions. Try again in a moment"))
  (let* ((base (or (getenv "XDG_DATA_HOME") "~/.local/share"))
         (file (read-file-name "Restore local history · " (expand-file-name "herdrel-home/backups/" base)
                               nil t)))
    (when (file-remote-p file) (user-error "Choose a local backup"))
    (when (yes-or-no-p "Merge history and restore projects, assignments, titles and archive flags? ")
      (let ((info (harqin--call "restore" (expand-file-name file))))
        (setq harqin--project nil harqin--project-focus nil harqin--query "")
        (harqin--list t)
        (message "Restored %d sessions · Previous library saved to %s"
                 (plist-get info :count) (plist-get info :previous))))))

(provide 'harqin-history)
;;; harqin-history.el ends here
