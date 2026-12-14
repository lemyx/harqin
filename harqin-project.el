;;; harqin-project.el --- Manage work topics and folders -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Part of Harqin, a local coding agent dashboard for Emacs.

;;; Code:

(require 'harqin-core)
(require 'harqin-history)
(require 'harqin-agent)

(declare-function harqin--history "harqin-dashboard" ())
(declare-function harqin--label-project "harqin-dashboard" (rec))
(declare-function harqin--remember-session "harqin-dashboard" ())
(declare-function harqin--render "harqin-dashboard" (&optional reset preferred))
(declare-function harqin--set-project "harqin-dashboard" (id &optional preview))
(declare-function harqin-home "harqin-dashboard" ())

(defun harqin--read-project (prompt ids &optional default)
  "Choose a project by its visible name, returning the stable ID."
  (unless ids (user-error "No matching projects"))
  (let* ((choices (mapcar (lambda (id) (cons (harqin--project-name id) id)) ids))
         (name (completing-read prompt choices nil t nil nil
                                (harqin--project-name (if (member default ids) default (car ids))))))
    (cdr (assoc name choices))))

(defun harqin--filter ()
  "Switch topics without changing the current search."
  (interactive)
  (harqin--set-project (harqin--read-project "Project · " harqin--project-ids harqin--project)))

(defun harqin--pick-managed-project (&optional archived)
  "Pick a real project, defaulting to the current topic or session."
  (let ((ids (cl-loop for project in harqin--catalog
                      when (eq (plist-get project :archived) (if archived 1 0))
                      collect (plist-get project :id))))
    (unless ids
      (user-error (if archived "No archived projects" "Use c in Projects to create a project")))
    (harqin--project-by-id
     (harqin--read-project (if archived "Restore project · " "Project · ") ids
                         (or harqin--project (harqin--row-project (harqin--at-point t)))))))

(defun harqin-project-create ()
  "Create an empty topic.  A folder is optional."
  (interactive)
  (let ((project (harqin--call "project-create" (read-string "Project name · "))))
    (harqin--remember-session)
    (setq harqin--project (plist-get project :id) harqin--project-focus nil harqin--query "")
    (harqin--list t)
    (message "%s created.  n starts an agent, use M-x harqin-project-menu to link a folder" (plist-get project :name))))

(defun harqin-project-rename ()
  (interactive)
  (let ((p (harqin--pick-managed-project)))
    (harqin--call "project-rename" (plist-get p :id)
                (read-string "Project name · " (plist-get p :name)))
    (harqin--list)))

(defun harqin--project-pin ()
  (interactive)
  (let ((p (harqin--pick-managed-project)))
    (harqin--call "project-pin" (plist-get p :id) (- 1 (plist-get p :pinned)))
    (harqin--list)))

(defun harqin--project-archive ()
  "Hide a project from navigation without archiving its sessions."
  (interactive)
  (let ((p (harqin--pick-managed-project)))
    (when (y-or-n-p (format "Archive project %s and keep its sessions in All sessions? "
                            (plist-get p :name)))
      (harqin--call "project-archive" (plist-get p :id) 1)
      (harqin--list))))

(defun harqin--project-restore ()
  (interactive)
  (let ((p (harqin--pick-managed-project t)))
    (harqin--call "project-archive" (plist-get p :id) 0)
    (harqin--list)))

(defun harqin-workspace-add ()
  "Link an existing local directory, suggesting the current Git root if available."
  (interactive)
  (let* ((p (harqin--pick-managed-project))
         (cwd (plist-get (harqin--at-point t) :cwd))
         (start (when (and cwd (file-name-absolute-p cwd) (not (file-remote-p cwd))
                           (file-directory-p cwd))
                  (or (locate-dominating-file cwd ".git") cwd)))
         (dir (read-directory-name (format "Link folder to %s · " (plist-get p :name))
                                   (or start (plist-get p :default) "~/") nil t)))
    (when (file-remote-p dir) (user-error "Choose a local folder"))
    (harqin--call "workspace-add" (plist-get p :id) (directory-file-name (expand-file-name dir)))
    (harqin--list)))

(defun harqin--workspace-edit (remove)
  "Choose a default workspace or REMOVE a folder link without touching its files."
  (let* ((p (harqin--pick-managed-project))
         (paths (or (plist-get p :workspaces) (user-error "No linked folders")))
         (dir (completing-read (if remove "Unlink folder · " "Default folder · ")
                               paths nil t nil nil (plist-get p :default))))
    (when (or (not remove) (y-or-n-p (format "Unlink %s and keep all files? " dir)))
      (harqin--call (if remove "workspace-remove" "workspace-default") (plist-get p :id) dir)
      (harqin--list))))

(defun harqin--workspace-remove ()
  (interactive)
  (harqin--workspace-edit t))

(defun harqin--workspace-default ()
  (interactive)
  (harqin--workspace-edit nil))

(defun harqin--project-details ()
  "Show all linked workspaces and the directory used for folderless launches."
  (interactive)
  (let ((p (harqin--pick-managed-project)))
    (with-help-window "*Harqin Project*"
      (princ (propertize (plist-get p :name) 'face 'bold))
      (princ (if (eq (plist-get p :pinned) 1) "  [Pinned]\n\n" "\n\n"))
      (if-let* ((paths (plist-get p :workspaces)))
          (dolist (dir paths)
            (princ (format "%s%s\n" (if (equal dir (plist-get p :default)) "* " "  ") dir)))
        (princ (format "No linked folders.  New sessions use\n  %s\n" (plist-get p :scratch))))
      (princ "\n* Default folder   M-x harqin-project-menu   a Link   d Unlink   s Set default\n"))))

(defun harqin--assignment-terminal (live)
  "Return the current terminal only while it still matches LIVE."
  (let ((address (plist-get live :address)))
    (when (herdrel-address-machine address)
      (user-error "Only local sessions can be assigned"))
    (let ((rec (herdrel-state-terminal herdrel--state address)))
      (unless (and (equal (plist-get rec :state) "live")
                   (equal (plist-get rec :identity) (plist-get live :identity))
                   (equal (plist-get rec :created_ms) (plist-get live :created_ms))
                   (equal (plist-get rec :pid) (plist-get live :pid)))
        (user-error "Terminal changed. Refresh with g"))
      rec)))

(defun harqin--write-session-project (row id)
  "Set project ID on ROW without moving the transcript or changing its cwd."
  (let* ((live (plist-get row :live))
         (rec (and live (harqin--assignment-terminal live)))
         (previous (and rec (harqin--label-project rec)))
         (label (unless (equal id "auto") id)))
    ;; Supersede the launch label so a later scan cannot reclaim the session.
    (when (or previous (plist-get row :temporary))
      (harqin--set-terminal-project (plist-get live :address) label))
    (unless (plist-get row :temporary)
      (condition-case err
          (harqin--call "project-assign" (plist-get row :uid) id)
        (error
         ;; Undo our label only if the terminal and label are still ours.
         (when (and previous (equal label (harqin--label-project
                                           (harqin--assignment-terminal live))))
           (harqin--set-terminal-project (plist-get live :address) previous))
         (signal (car err) (cdr err)))))))

(defun harqin--assign-session (row id)
  (harqin--write-session-project row id)
  (harqin--list)
  (message "%s" (if (equal id "auto") "Restored automatic project matching"
                  (format "Moved to %s" (harqin--project-name id)))))

(defun harqin--move-marked (rows id)
  "Move the snapshot ROWS to ID, keeping unfinished marks even on quit."
  (let ((moved 0) failure)
    (unwind-protect
        (dolist (row rows)
          (condition-case err
              (progn
                (harqin--write-session-project row id)
                (remhash (plist-get row :uid) harqin--marks)
                (cl-incf moved))
            (error (setq failure (error-message-string err)))))
      (harqin--list))
    (message "Moved %d to %s%s" moved (harqin--project-name id)
             (if failure (format " · %d failed · %s" (- (length rows) moved) failure)
               ""))))

(defun harqin--project-menu-row ()
  "Select the same session in History when entering Projects from Active."
  (cond
   ((derived-mode-p 'harqin-home-mode) (harqin--at-point t))
   ((buffer-live-p harqin--active-home)
    (let ((addr (plist-get (harqin--active-record) :address)))
      (switch-to-buffer harqin--active-home)
      (when addr
        (when (or harqin--project harqin--project-focus (not (string-empty-p harqin--query)))
          (harqin-search ""))
        (when-let* ((row (seq-find (lambda (item)
                                    (equal addr (plist-get (plist-get item :live) :address)))
                                  (harqin--history))))
          (harqin--render t (plist-get row :uid))
          row))))
   (t (harqin-home) nil)))

(defun harqin--project-target ()
  "Keep the session chosen before opening the menu, including during a refresh."
  (or (transient-scope 'harqin-project-menu) (harqin--at-point)))

(defun harqin-project-move ()
  "Move marked sessions or the current session to an existing or new topic."
  (interactive)
  (when harqin--project-focus (user-error "Select a project first"))
  ;; The Session menu can be opened from Active with an explicit target.
  (let* ((count (if (transient-scope 'harqin-project-menu) 0
                  (hash-table-count harqin--marks)))
         (rows (when (> count 0)
                 (seq-filter (lambda (r) (gethash (plist-get r :uid) harqin--marks))
                             (harqin--history))))
         (row (when (zerop count) (harqin--project-target)))
         (prompt (cond ((/= count (length rows)) (user-error "Selection changed. Refresh with g"))
                       (rows (format "Move %d marked sessions to · " count))
                       (t "Move session to · ")))
         (choices (mapcar (lambda (id) (cons (harqin--project-name id) id))
                          (cdr harqin--project-ids)))
         (create (let ((label "+ Create project…"))
                   (while (assoc label choices) (setq label (concat "+" label)))
                   label))
         (name (completing-read prompt (append choices (list create)) nil t))
         (id (if (equal name create)
                 (plist-get (harqin--call "project-create" (read-string "Project name · ")) :id)
               (cdr (assoc name choices)))))
    (when id
      (if rows (harqin--move-marked rows id)
        (harqin--assign-session row id)))))

(defun harqin--project-unassign ()
  "Keep the session in Inbox even when a workspace matches."
  (interactive)
  (harqin--assign-session (harqin--project-target) "inbox"))

(defun harqin--project-auto ()
  "Forget the override and use automatic project matching."
  (interactive)
  (harqin--assign-session (harqin--project-target) "auto"))

(transient-define-prefix harqin-project-menu ()
  "Organize topics, workspaces and session assignments in History."
  [["Projects"
    ("c" "Create" harqin-project-create)
    ("r" "Rename" harqin-project-rename)
    ("p" "Pin / unpin" harqin--project-pin)
    ("A" "Archive" harqin--project-archive)
    ("U" "Restore" harqin--project-restore)]
   ["Workspaces"
    ("a" "Link folder" harqin-workspace-add)
    ("d" "Unlink folder" harqin--workspace-remove)
    ("s" "Set default" harqin--workspace-default)
    ("i" "Show folders" harqin--project-details)]
   ["Session" :if (lambda () (transient-scope))
    ("m" "Move to project" harqin-project-move)
    ("u" "Keep in Inbox" harqin--project-unassign)
    ("x" "Auto match" harqin--project-auto)]]
  (interactive)
  (transient-setup 'harqin-project-menu nil nil :scope (harqin--project-menu-row)))

(provide 'harqin-project)
;;; harqin-project.el ends here
