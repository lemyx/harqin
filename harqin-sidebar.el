;;; harqin-sidebar.el --- Persistent agent and session navigation -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Keep the session tree in a side window.  History owns the indexer.
;; The sidebar has its own search and folds and never owns a terminal.

;;; Code:

(require 'harqin-active-view)
(require 'text-property-search)

(defcustom harqin-sidebar-position 'left
  "Frame edge used when opening the sidebar."
  :group 'harqin :type '(choice (const left) (const right)))

(defcustom harqin-sidebar-width 42
  "Preferred width of the sidebar in columns."
  :group 'harqin :type 'natnum)

(defcustom harqin-sidebar-show-active t
  "Show live tasks at the top of the sidebar."
  :group 'harqin :type 'boolean)

(defcustom harqin-sidebar-show-projects t
  "Show the project tree in the sidebar."
  :group 'harqin :type 'boolean)

(defconst harqin--sidebar-buffer "*Harqin Sidebar*")
(defvar-local harqin--expanded nil "Project IDs expanded outside a search.")

(defun harqin--sidebar-active ()
  "Use Active's task order, without inheriting its filters or folds."
  (let ((harqin--active-home (get-buffer harqin--buffer))
        (harqin--active-groups (make-hash-table :test 'eq))
        (herdrel-agents--show-finished nil)
        (herdrel-agents--show-all nil)
        (herdrel-agents--sort 'priority)
        (herdrel-agents-fold nil)
        (herdrel-agents--helper-folds (make-hash-table :test 'equal)))
    (plist-get (harqin--active-model (float-time) nil) :rows)))

(defun harqin--sidebar-session (row icons)
  "Insert a live task or History ROW with status ICONS."
  (let* ((start (point))
         (state (plist-get row :state))
         (title (if state (plist-get row :title) (harqin--title row)))
         (status (if state
                     (propertize (if (equal state "blocked") "!" "●")
                                 'face (plist-get row :status-face))
                   (plist-get icons (cond ((plist-get row :live) :running)
                                          ((harqin--owner-pid row) :locked)
                                          ((eq 1 (plist-get row :archived)) :archived)
                                          (t :history)))))
         (suffix (when state (concat "  " (plist-get row :uid)))))
    (insert (if state "  " "    ") status " " (harqin--history-icon row) " "
            (harqin--clean (concat (plist-get row :prefix) title)
                           (- harqin--width (if state 9 11) (string-width (or suffix ""))))
            (if state (propertize suffix 'face 'shadow) ""))
    (add-text-properties
     start (point)
     (list 'hh-row row 'hh-offset (if state 2 4)
           'hh-key (cons (if state 'active 'history) (plist-get row :uid))
           'help-echo (if state (concat (plist-get row :status-label) " · "
                                        (harqin--task-help row))
                        (concat (harqin--status-text row) " · " title))))
    (insert "\n")))

(defun harqin--sidebar-projects ()
  "Group History by stable project ID, including empty topics."
  (let* ((rows (harqin--history))
         (groups (make-hash-table :test 'equal))
         (icons (harqin--status-icons))
         (search (not (string-empty-p harqin--query))))
    (dolist (row rows) (push row (gethash (harqin--row-project row) groups)))
    (insert (propertize "  PROJECTS\n" 'face 'bold))
    (dolist (entry (cdr (harqin--projects rows)))
      (when (and (consp entry) (or (not search) (> (cdr entry) 0)))
        (let* ((id (car entry))
               (open (or search (member id harqin--expanded)))
               (start (point)))
          (insert "  " (propertize (if open "▾ " "▸ ") 'face 'shadow)
                  (propertize (harqin--clean (harqin--project-name id) (- harqin--width 10))
                              'face (if open 'font-lock-keyword-face 'default))
                  (propertize (format "  %d" (cdr entry)) 'face 'shadow))
          (add-text-properties start (point)
                               (list 'hh-key (cons 'project id) 'hh-project-offset 2
                                     'hh-section-offset 2 'help-echo (harqin--project-info id)))
          (insert "\n")
          (when open
            (dolist (row (harqin--group-forks (nreverse (gethash id groups))))
              (harqin--sidebar-session row icons))))))))

(defun harqin--sidebar-render (&optional reset)
  "Redraw the tree and keep the current item across reorderings unless RESET."
  (let* ((inhibit-read-only t)
         (win (get-buffer-window (current-buffer) t))
         ;; An unselected side window has a point independent of buffer point.
         (key (unless reset (get-text-property (window-point win) 'hh-key)))
         (top (unless reset (get-text-property (window-start win) 'hh-key)))
         (active (and harqin-sidebar-show-active (harqin--sidebar-active))))
    (setq harqin--width (window-body-width win)
          header-line-format
          (if (string-empty-p harqin--query)
              (harqin--header-line
               (if (< harqin--width 40) "  RET Open  f Jump  q Hide"
                 "  RET Open  f Jump  / Search  q Hide"))
            (list "  / " (propertize (harqin--clean harqin--query (- harqin--width 14))
                                      'face 'font-lock-keyword-face) "   q Clear")))
    (erase-buffer)
    (when harqin-sidebar-show-active
      (insert (propertize "  ACTIVE" 'face 'bold)
              (propertize (format "  %s\n" (harqin--activity-count (length active))) 'face 'shadow))
      (dolist (row active) (harqin--sidebar-session row nil))
      (insert "\n"))
    (when harqin-sidebar-show-projects (harqin--sidebar-projects))
    (goto-char (point-min))
    (if-let* ((match (and key (text-property-search-forward 'hh-key key #'equal))))
        (goto-char (+ (prop-match-beginning match)
                      (get-text-property (prop-match-beginning match)
                                         (if (eq (car key) 'project) 'hh-section-offset 'hh-offset))))
      (harqin--next-session 1)
      (unless (get-text-property (pos-bol) 'hh-key)
        (goto-char (point-max))
        (insert (propertize "  No matches\n" 'face 'shadow))))
    (set-window-point win (point))
    (when-let* ((start (and top (save-excursion
                                  (goto-char (point-min))
                                  (text-property-search-forward 'hh-key top #'equal)))))
      (set-window-start win (prop-match-beginning start) t))
    (set-buffer-modified-p nil)))

(defun harqin--sidebar-read (home)
  "Share HOME's index snapshot where possible.  Never change its search."
  (setq harqin--owners (buffer-local-value 'harqin--owners home)
        harqin--live (buffer-local-value 'harqin--live home))
  (if (equal harqin--query (buffer-local-value 'harqin--query home))
      (dolist (var '(harqin--rows harqin--catalog harqin--assignments
                     harqin--filtered harqin--filtered-titles harqin--pending-aliases))
        (set var (buffer-local-value var home)))
    (harqin--read-dashboard)))

(defun harqin--sidebar-refresh (&optional indexed)
  "Follow Core changes.  Read saved sessions only after an INDEXED update."
  (when-let* ((sidebar (get-buffer harqin--sidebar-buffer))
              ((get-buffer-window sidebar t))
              (home (get-buffer harqin--buffer)))
    (with-current-buffer sidebar
      ;; Core hook order may differ after reloading a user configuration.
      (let ((live (unless indexed (harqin--live-records))))
        (when (or indexed (not (equal live harqin--live))
                  (and harqin-sidebar-show-active
                       (not (eq harqin--displayed-connection (harqin--runtime-connection)))))
          (if indexed (harqin--sidebar-read home) (setq harqin--live live))
          (harqin--sidebar-render))))))

(defun harqin--sidebar-indexed ()
  (harqin--sidebar-refresh t))

(defun harqin-sidebar-search (query)
  "Filter tasks and saved sessions by QUERY.  Expand matching projects."
  (interactive (list (read-string "Search sidebar · " harqin--query)))
  (setq harqin--query (string-trim query))
  (harqin--sidebar-read (harqin--ensure-home))
  (harqin--sidebar-render t))

(defun harqin-sidebar-fold ()
  "Toggle the current project, or collapse the parent of a session."
  (interactive)
  (let* ((key (get-text-property (pos-bol) 'hh-key))
         (id (pcase (car key)
               ('project (cdr key))
               ('history (harqin--row-project (harqin--at-point))))))
    (unless id (user-error "Select a project first"))
    (unless (string-empty-p harqin--query) (user-error "Press q to clear search first"))
    (if (member id harqin--expanded)
        (setq harqin--expanded (delete id harqin--expanded))
      (push id harqin--expanded))
    (when (eq (car key) 'history)
      (text-property-search-backward 'hh-key (cons 'project id) #'equal))
    (harqin--sidebar-render)))

(defun harqin-sidebar-leave ()
  "Focus the most recent ordinary window without opening a session."
  (interactive)
  (select-window (or (get-mru-window nil nil t t)
                     (user-error "No ordinary window available"))))

(defun harqin-sidebar-open ()
  "Toggle a project or open the selected item in an ordinary window."
  (interactive)
  (if (get-text-property (pos-bol) 'hh-project-offset)
      (harqin-sidebar-fold)
    (let* ((row (harqin--at-point))
           (rec (plist-get row :live))
           (addr (plist-get rec :address))
           (herdrel-open-terminal-display 'same-window))
      (when rec
        (let ((current (harqin--runtime-current addr)))
          (unless (and (equal (plist-get current :state) "live")
                       (harqin--same-terminal-p rec current))
            (user-error "Terminal changed or closed. Refresh with g"))))
      (harqin-sidebar-leave)
      (if rec
          (harqin--runtime-open addr t)
        (harqin-resume row)))))

(defun harqin-sidebar-refresh ()
  "Refresh the shared index without changing the selected window."
  (interactive)
  (with-current-buffer (harqin--ensure-home)
    (harqin--connect-running-core)
    (harqin-refresh)))

(defun harqin-sidebar-quit ()
  "Clear search, then hide the sidebar without closing any terminals."
  (interactive)
  (if (string-empty-p harqin--query)
      (if (window-parameter nil 'window-side) (delete-window) (quit-window))
    (harqin-sidebar-search "")))

(defvar-keymap harqin-sidebar-mode-map
  :parent special-mode-map
  "j" #'harqin--next-session "k" #'harqin--previous-session
  "<remap> <meow-next>" #'harqin--next-session "<remap> <meow-prev>" #'harqin--previous-session
  "<remap> <next-line>" #'harqin--next-session "<remap> <previous-line>" #'harqin--previous-session
  "RET" #'harqin-sidebar-open "TAB" #'harqin-sidebar-fold "<tab>" #'harqin-sidebar-fold
  "/" #'harqin-sidebar-search "f" #'harqin-jump-session
  "l" #'harqin-sidebar-leave "g" #'harqin-sidebar-refresh "q" #'harqin-sidebar-quit)

(define-derived-mode harqin-sidebar-mode special-mode "Harqin"
  "Navigate live tasks and project history.
RET opens a task or toggles a project.  TAB folds, f jumps and / searches.
Use j and k to move, g to refresh and q to clear search or hide the tree.
Press l to return to the main window without opening anything."
  (setq-local truncate-lines t line-spacing 0.25)
  (display-line-numbers-mode -1)
  (hl-line-mode 1)
  (add-hook 'window-size-change-functions
            (lambda (win)
              (unless (equal harqin--width (window-body-width win))
                (harqin--sidebar-render))) nil t))

;;;###autoload
(defun harqin-sidebar ()
  "Show or focus the Harqin side window.  Hide it when already selected."
  (interactive)
  (let ((win (get-buffer-window harqin--sidebar-buffer)))
    (cond
     ((eq win (selected-window))
      (if (window-parameter win 'window-side) (delete-window win) (quit-window)))
     (win (select-window win))
     (t
      (let ((home (harqin--ensure-home))
            (sidebar (get-buffer-create harqin--sidebar-buffer)))
        (with-current-buffer home
          (harqin--connect-running-core)
          (harqin-refresh))
        (with-current-buffer sidebar
          (unless (derived-mode-p 'harqin-sidebar-mode)
            (harqin-sidebar-mode)
            (setq harqin--expanded (list (or (buffer-local-value 'harqin--project home) "inbox"))))
          (harqin--sidebar-read home))
        (select-window
         (or (display-buffer-in-side-window
              sidebar `((side . ,harqin-sidebar-position) (slot . 1)
                        (window-width . ,harqin-sidebar-width)
                        (window-parameters . ((no-delete-other-windows . t)
                                              (no-other-window . t)))))
             (user-error "Not enough space for Harqin sidebar")))
        (harqin--sidebar-render))))))

(provide 'harqin-sidebar)
;;; harqin-sidebar.el ends here
