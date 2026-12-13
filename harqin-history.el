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

;;;; Index, search and history management

(defun harqin--read-dashboard ()
  (let ((data (harqin--call "dashboard" harqin--query)))
    (setq harqin--catalog (plist-get data :projects)
          harqin--assignments (plist-get data :assignments)
          harqin--filtered (plist-get data :filtered)
          harqin--rows (plist-get data :rows))))

(defun harqin--list (&optional reset indexed)
  (harqin--read-dashboard)
  (setq harqin--live (harqin--live-records))
  (when (and indexed (harqin--inherit-live-projects))
    (harqin--read-dashboard))
  (harqin--sync-terminal-names)
  (harqin--render reset))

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
                       (harqin--render)))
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
               (harqin--render))))))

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

(defun harqin-delete ()
  "Permanently delete marked sessions or the current indexed session."
  (interactive)
  (when harqin--project-focus (user-error "Select a project first"))
  (when harqin--process (user-error "Indexing sessions. Try again in a moment"))
  (let* ((marks (hash-table-keys harqin--marks))
         (uids (or marks (list (plist-get (harqin--saved-row) :uid)))))
    (when (yes-or-no-p
           (format "Permanently delete %d %ssession(s) including Agent files? Cannot undo. "
                   (length uids) (if marks "marked " "")))
      (let ((busy (mapcar (lambda (rec)
                            (harqin--live-uid rec (harqin--live-agent rec) t))
                          (harqin--live-records)))
            (labels (make-hash-table :test #'equal))
            pending results)
        (dolist (row harqin--rows)
          (when (member (plist-get row :uid) uids)
            (puthash (plist-get row :uid)
                     (format "%s · %s" (harqin--agent row)
                             (harqin--clean (harqin--title row) 36))
                     labels)))
        (dolist (uid uids)
          (if (or (member uid busy) (assoc uid harqin--owners))
              (push (list :uid uid :status "skipped"
                          :reason "Session in use. Close the session and refresh with g") results)
            (push uid pending)))
        (when pending
          (setq results (append results (harqin--call "delete-many" (vconcat pending)))))
        (dolist (result results)
          (when (equal (plist-get result :status) "deleted")
            (remhash (plist-get result :uid) harqin--marks)))
        (harqin--list)
        (message "%s" (mapconcat
                       (lambda (result)
                         (let ((uid (plist-get result :uid)))
                           (string-trim (format "%s · %s %s" (gethash uid labels uid)
                                                (plist-get result :status)
                                                (plist-get result :reason)))))
                       results "\n"))))))

(defun harqin-rename ()
  (interactive)
  (let ((row (harqin--saved-row)))
    (harqin--call "alias" (string-trim (read-string "Local title (empty resets) · " (harqin--title row)))
                (plist-get row :uid))
    (harqin--list)))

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
