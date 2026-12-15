;;; harqin-active-view.el --- Active terminal dashboard -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Herdrel owns terminal state and urgency.  Only this dashboard consumes
;; the ordered sections as a table with a separate, searchable project rail.

;;; Code:

(require 'harqin-dashboard)

(defun harqin--active-row (rec)
  "Build a dashboard row for REC.  Only use an exact History match for titles."
  (let* ((addr (plist-get rec :address))
         (agent (or (harqin--live-agent rec) (herdrel-terminal-field rec 'program) "Shell")))
    (append (list :uid addr :live rec :agent agent
                  :project (or (herdrel-terminal-field rec 'group) "Ungrouped")
                  :cwd (or (herdrel-terminal-cwd rec) ""))
            (harqin--runtime-status rec)
            (harqin--task-details rec agent harqin--active-home))))

(defun harqin--task-help (row)
  "Explain the displayed task and its original session without opening it."
  (string-join
   (delq nil
         (list (concat "Task · " (plist-get row :title))
               (when-let* ((manual (plist-get row :manual))
                           ((not (equal manual (plist-get row :title)))))
                 (concat "Terminal · " manual))
               (when-let* ((title (plist-get row :session))) (concat "Session · " title))
               (concat "ID · " (plist-get row :uid) " · " (plist-get row :project))
               (harqin--nonempty (plist-get row :cwd))))
   "\n"))

(defun harqin--active-label (id)
  (pcase id
    ('nil (if herdrel-agents--show-all "All terminals" "All agents"))
    ('needs "Needs you")
    (_ id)))

(defun harqin--active-matches (row)
  (or (string-empty-p harqin--query)
      (string-search
       (downcase harqin--query)
       (downcase (string-join
                  (list (plist-get row :uid) (plist-get row :agent) (harqin--agent row)
                        (plist-get row :title) (or (plist-get row :manual) "")
                        (or (plist-get row :session) "") (plist-get row :project) (plist-get row :cwd)
                        (plist-get row :status-label)) " ")))))

(defun harqin--active-lines (model by-addr reveal)
  "Flatten native MODEL into section and terminal rows from BY-ADDR.
Keep children that need input visible.  REVEAL opens just the target path."
  (let ((helpers (plist-get model :helpers))
        (searching (not (string-empty-p harqin--query)))
        lines)
    (dolist (group (plist-get model :groups))
      (let* ((id (plist-get group :id))
             (members (plist-get group :members))
             (section (not (eq herdrel-agents--sort 'priority)))
             (folded (and section (not searching)
                          (gethash id herdrel-agents--folded-sections herdrel-agents-fold)))
             children)
        (dolist (item members)
          (let* ((addr (plist-get (car item) :address))
                 (kids (seq-remove (lambda (h) (herdrel-terminal-pinned-p (car h)))
                                   (gethash addr helpers)))
                 (forced (or searching (seq-some (lambda (h) (equal (cadr h) "blocked")) kids)))
                 (show-child (and reveal (seq-some (lambda (h) (equal (plist-get (car h) :address)
                                                                       reveal)) kids))))
            (when (or show-child (equal addr reveal))
              (setq folded nil)
              (puthash id nil herdrel-agents--folded-sections))
            (when show-child (puthash addr nil herdrel-agents--helper-folds))
            (let ((closed (and kids (not forced)
                               (gethash addr herdrel-agents--helper-folds herdrel-agents-fold))))
              (push (append (list :parent (and kids (not forced) addr)
                                  :prefix (cond (closed (format "▸%d " (length kids)))
                                                (kids "▾ ")))
                            (gethash addr by-addr)) children)
              (unless closed
                (dolist (h kids)
                  (push (append (list :prefix (nth 2 h))
                                (gethash (plist-get (car h) :address) by-addr)) children))))))
        (when section (push (list :section group :folded folded) lines))
        (unless folded (setq lines (nconc children lines)))))
    (nreverse lines)))

(defun harqin--active-model (now reveal)
  "Return rail counts and visible rows at NOW.  Unfold the path to REVEAL."
  (let* ((records (harqin--runtime-active-records))
         (rows (mapcar #'harqin--active-row records))
         (by-addr (make-hash-table :test 'equal))
         (counts (make-hash-table :test 'equal))
         (needs 0) (total 0) names visible items)
    (when-let* ((target (and reveal (seq-find (lambda (r) (equal (plist-get r :uid) reveal)) rows))))
      (unless (harqin--active-matches target) (setq harqin--query ""))
      (unless (or (equal harqin--project (plist-get target :project))
                  (and (eq harqin--project 'needs) (equal (plist-get target :state) "blocked")))
        (setq harqin--project nil)))
    (dolist (row rows)
      (when (harqin--active-matches row)
        (let ((name (plist-get row :project))
              (blocked (equal (plist-get row :state) "blocked")))
          (cl-incf total)
          (when blocked (cl-incf needs))
          (unless (gethash name counts) (push name names))
          (cl-incf (gethash name counts 0))
          (when (or (null harqin--project) (equal name harqin--project)
                    (and (eq harqin--project 'needs) blocked))
            (puthash (plist-get row :uid) row by-addr)
            (push (plist-get row :live) visible)))))
    ;; Keep an empty selection explicit when a terminal exits during navigation.
    (when (and (stringp harqin--project) (not (gethash harqin--project counts)))
      (push harqin--project names))
    (let ((model (harqin--runtime-groups (nreverse visible) now)))
      (setq items (harqin--active-lines model by-addr reveal)))
    (list :rows items
          :rail (append (list (cons nil total) (cons 'needs needs))
                        (mapcar (lambda (name) (cons name (gethash name counts 0)))
                                (nreverse names))))))

(defun harqin--active-columns (width left remote)
  "Fit columns after LEFT in WIDTH.  Include a machine column for REMOTE."
  (let* ((space (- width left)) (gap (if (display-graphic-p) 2 3))
         (result nil) (col left))
    (dolist (entry (list '(30 12 "STATUS") (list 64 (min 20 (/ space 5)) "PROJECT")
                         (if remote '(88 12 "MACHINE") '(0 0 nil))
                         '(50 8 "DURATION") '(40 6 "ID")))
      (when (and (nth 2 entry) (>= space (car entry)))
        (push (list (nth 2 entry) col (cadr entry)) result)
        (cl-incf col (+ gap (cadr entry)))))
    (nreverse (cons (list "TASK" col (- width col 2)) result))))

(defun harqin--active-cells (columns &optional row now)
  "Insert column titles or ROW, using NOW for status ages."
  (let* ((rec (plist-get row :live))
         (gap (if (display-graphic-p) 2 3)))
    (pcase-dolist (`(,name ,col ,span) columns)
      (unless (equal name (caar columns)) (harqin--divider col gap))
      (cond
       ((null row) (insert (propertize name 'face 'bold)))
       ((equal name "STATUS")
        (insert (propertize (concat (if (herdrel-terminal-pinned-p rec) "★ " "● ")
                                    (plist-get row :status-label))
                            'face (plist-get row :status-face))))
       ((equal name "TASK")
        (insert (harqin--history-icon row))
        (harqin--place (+ col 4))
        (let ((addr (plist-get row :uid)))
          (harqin--button
           (harqin--clean (concat (plist-get row :prefix) (plist-get row :title)) (- span 4))
           (lambda () (harqin--runtime-open addr)) 'default
           (harqin--task-help row)))
        (harqin--place (1- harqin--width)))
       (t
        (insert (propertize
                 (harqin--clean (pcase name
                                  ("PROJECT" (plist-get row :project))
                                  ("DURATION" (herdrel-agents--status-duration rec now))
                                  ("MACHINE" (or (herdrel-terminal-field rec 'machine) "Local"))
                                  ("ID" (let ((address (plist-get row :uid)))
                                            (if (assoc "MACHINE" columns)
                                                (file-name-nondirectory address) address)))) span)
                 'face 'shadow 'help-echo (plist-get row :uid))))))))

(defun harqin--active-header ()
  (let ((count (hash-table-count harqin--marks)))
    (cond
     (harqin--project-focus
      (harqin--header-line "  j/k Preview  RET Select  l Select  Esc Cancel"))
     ((> count 0)
      (concat (propertize (format "  %d marked" count) 'face '(bold success))
              (harqin--header-line "  m Mark  u Unmark  U Clear  * All  ? Actions  TAB History")))
     (t
      (harqin--header-line
       (concat "  RET Open  v Preview  o Observe  R Rename  n New  N Duplicate  / Search"
               (when harqin-enable-jump "  f Jump")
               "  s " (capitalize (symbol-name herdrel-agents--sort))
               "  ? Menu  TAB History  m Mark  p Projects  z Fold"
               (when (>= harqin--width 150)
                 (if herdrel-agents--show-all "  a Agents" "  a All"))
               (if (herdrel-connected-p) "  g Refresh" "  g Reconnect")))))))

(defun harqin--active-render (&optional reset preferred)
  "Redraw Active, following the terminal address through live reordering."
  (let* ((inhibit-read-only t)
         (harqin--active-groups (make-hash-table :test 'eq))
         (now (float-time))
         (width (window-body-width (get-buffer-window (current-buffer) t)))
         (wide (>= width 96)) (left (if wide 31 2))
         (selected (or preferred (unless reset (plist-get (harqin--at-point t) :uid))))
         (section (unless reset (get-text-property (line-beginning-position) 'herdrel-agents-section)))
         (header (unless reset (seq-position harqin--header-stops (point))))
         (model (harqin--active-model now (unless reset preferred)))
         (rows (plist-get model :rows))
         (columns (harqin--active-columns
                   width left (seq-some (lambda (r) (herdrel-address-machine (plist-get r :uid))) rows)))
         (entries (plist-get model :rail))
         (rail (and wide entries))
         (needs (cdadr entries))
         (total (if (buffer-live-p harqin--active-home)
                    (buffer-local-value 'harqin--total harqin--active-home) 0))
         first target project-point tabs)
    (unless wide (setq harqin--project-focus nil))
    (harqin--prune-marks (seq-filter #'harqin--active-markable-p rows))
    (setq harqin--width width harqin--mark-image nil harqin--project-ids (mapcar #'car entries)
          herdrel-agents--dirty nil header-line-format (harqin--active-header))
    (erase-buffer)
    (setq tabs (harqin--tabs total (length (harqin--live-records))))
    (when herdrel-agents--show-finished (insert (propertize "   + Finished" 'face 'shadow)))
    (when (> needs 0)
      (insert "    ")
      (harqin--button (format "Needs you  %d" needs) (lambda () (harqin--set-project 'needs))
                      'herdrel-status-blocked))
    (when (and harqin--project (not wide))
      (insert "   " (harqin--clean (harqin--active-label harqin--project) 18)))
    (unless (string-empty-p harqin--query)
      (insert "   " (propertize (concat "/ " (harqin--clean harqin--query 26))
                                'face 'font-lock-keyword-face)))
    (insert "\n  " (harqin--tab-rule width) "\n  ")
    (when wide (harqin--sidebar 'heading) (harqin--divider left))
    (setq harqin--header-stops (list (point) tabs (point-min)))
    (harqin--active-cells columns)
    (insert "\n")
    (while (or rail rows (not first))
      (let* ((start (point)) (entry (pop rail)) (row (pop rows))
             (group (plist-get row :section)))
        (insert "  ")
        (when (harqin--insert-rail start entry wide left (harqin--active-label (car entry)))
          (setq project-point (+ start 2)))
        (unless first (setq first (point)))
        (cond
         (group
          (let ((id (plist-get group :id)))
            (when (equal id section) (setq target (point)))
            (put-text-property start (1+ start) 'hh-section-offset (- (point) start))
            (insert (propertize (format "%s %s (%d)" (if (plist-get row :folded) "▸" "▾")
                                        (harqin--clean (plist-get group :label) (- width left 10))
                                        (length (plist-get group :members))) 'face 'bold))
            (add-text-properties start (point)
                                 (list 'herdrel-agents-section id
                                       'herdrel-agents-target (plist-get group :target)))))
         (row
          (let ((beg (point)) (addr (plist-get row :uid)))
            (when (equal addr selected) (setq target beg))
            (harqin--row-anchor start row wide)
            (harqin--active-cells columns row now)
            (harqin--tint beg (point) (plist-get row :agent))
            (add-text-properties start (point)
                                 (list 'hh-row row 'herdrel-address (unless harqin--project-focus addr)
                                       'herdrel-agents-parent (plist-get row :parent)))))
         ((= first (point))
          (insert (propertize (pcase harqin--displayed-connection
                                ('online "No matches.  p Projects   / Search   n New")
                                ('manual "Disconnected by user · g Reconnect")
                                ('retrying "Core reconnecting… · g Retry now")
                                (_ "Core offline · g Reconnect")) 'face 'shadow))))
        (insert "\n")))
    (goto-char (or project-point target (and header (nth header harqin--header-stops)) first))
    (set-buffer-modified-p nil)
    (harqin--update-selection)
    (when harqin-active-preview-mode (harqin--preview-sync))))

(defun harqin--active-select (addr)
  "Follow ADDR from History, retaining the previous selection when absent."
  (setq harqin--project-focus nil)
  (harqin--active-render nil (and addr (seq-some (lambda (r) (equal addr (plist-get r :address)))
                                                (harqin--live-records))
                                  addr)))

(defun harqin-active-filter-group ()
  "Select a displayed project or remote group.  Empty input clears the filter."
  (interactive)
  (let* ((names (mapcar #'harqin--active-label harqin--project-ids))
         (choice (completing-read "Active project (empty for all): " names nil t)))
    (harqin--set-project (and (not (string-empty-p choice))
                              (nth (seq-position names choice #'equal) harqin--project-ids)))))

(defun harqin-active-search (query)
  "Filter live terminals by literal QUERY without changing History."
  (interactive (list (read-string "Search Active: " harqin--query)))
  (setq harqin--query (string-trim query) harqin--project-focus nil)
  (harqin--render))

;; Herdrel 0.2.1 renamed its overview commands.  Resolve at load time
;; so bytecode works with either version, without changing the native map.
(defalias 'harqin--overview-quit-window
  (if (fboundp 'herdrel-ui--quit-window)
      'herdrel-ui--quit-window 'herdrel-ui-quit-window))
(defalias 'harqin--overview-sort
  (if (fboundp 'herdrel-ui--agents-toggle-sort)
      'herdrel-ui--agents-toggle-sort 'herdrel-agents-toggle-sort))
(defalias 'harqin--overview-all
  (if (fboundp 'herdrel-ui--agents-toggle-all)
      'herdrel-ui--agents-toggle-all 'herdrel-agents-toggle-all))
(defalias 'harqin--overview-finished
  (if (fboundp 'herdrel-ui--agents-toggle-finished)
      'herdrel-ui--agents-toggle-finished 'herdrel-agents-toggle-finished))
(defalias 'harqin--overview-fold
  (if (fboundp 'herdrel-ui--agents-toggle-fold)
      'herdrel-ui--agents-toggle-fold 'herdrel-agents-toggle-fold))
(defalias 'harqin--overview-menu
  (if (fboundp 'herdrel-ui--agents-menu)
      'herdrel-ui--agents-menu 'herdrel-agents-menu))

(defun harqin-active-observe ()
  "Observe the current task without taking over its terminal."
  (interactive)
  (herdrel-observe (plist-get (harqin--at-point) :uid)))

(defun harqin-active-quit ()
  "Clear search before quitting Active."
  (interactive)
  (if (string-empty-p harqin--query) (harqin--overview-quit-window)
    (harqin-active-search "")))

(defun harqin--active-markable-p (row)
  (equal (plist-get (plist-get row :live) :state) "live"))

(defun harqin-active-rename ()
  "Set the current terminal's task name, or clear it to restore automatic naming.
Also update the local alias for an exact History match.  Ignore marks."
  (interactive)
  (let* ((row (harqin--at-point))
         (rec (plist-get row :live))
         (addr (plist-get row :uid))
         (uid (plist-get row :history-uid))
         (home harqin--active-home)
         (core (harqin--runtime-core-id))
         (identity (plist-get rec :identity))
         (created (plist-get rec :created_ms))
         (pid (plist-get rec :pid))
         (old (or (herdrel-state-label rec "herdrel.name") "")))
    (unless (and harqin--active-home (harqin--active-markable-p row))
      (user-error "Select a live terminal"))
    (let ((name (string-trim
                 (read-string (format "Task %s (empty resets) · " addr)
                              (if (or uid (string-empty-p old)) (plist-get row :title) old)))))
      (when (string-match-p "[[:cntrl:]]" name)
        (user-error "Use a single line for the task name"))
      ;; While the minibuffer was open, the list may have reordered or the
      ;; address may have been reused.  Never resolve the target by point again.
      (let ((current (harqin--runtime-current addr)))
        (unless (and (equal core (harqin--runtime-core-id))
                     (equal (plist-get current :state) "live")
                     (equal identity (plist-get current :identity))
                     (equal created (plist-get current :created_ms))
                     (equal pid (plist-get current :pid))
                     (equal old (or (herdrel-state-label current "herdrel.name") "")))
          (user-error "Terminal changed or exited. Refresh with g and try again"))
        (when uid
          (let ((now (harqin--active-row current)))
            (unless (and (eq home harqin--active-home)
                         (equal uid (plist-get now :history-uid))
                         (equal (plist-get row :alias) (plist-get now :alias)))
              (user-error "Session changed. Refresh with g and try again")))))
      (unless (equal old name)
        (herdrel-rename-terminal addr name))
      (when (and uid (not (equal name (or (plist-get row :alias) ""))))
        (with-current-buffer home
          (harqin--call "alias" name uid)
          (harqin--list))
        (harqin--active-refresh))
      (message "Task %s · %s" addr (if (string-empty-p name) "Automatic title" name)))))

(defun harqin-active-mark (&optional clear)
  "Mark a live terminal or CLEAR its mark, then advance."
  (interactive)
  (let ((row (harqin--at-point)))
    (unless (harqin--active-markable-p row) (user-error "Select a live terminal"))
    (if clear (remhash (plist-get row :uid) harqin--marks)
      (puthash (plist-get row :uid) t harqin--marks))
    (harqin--render)
    (harqin--next-session 1)))

(defun harqin-active-unmark ()
  "Unmark the terminal at point."
  (interactive)
  (harqin-active-mark t))

(defun harqin-active-mark-all ()
  "Mark all live terminals shown by the current filters and folds."
  (interactive)
  (when harqin--project-focus (user-error "Select a project first"))
  (save-excursion
    (goto-char (point-min))
    (while (not (eobp))
      (when-let* ((row (harqin--at-point t)) ((harqin--active-markable-p row)))
        (puthash (plist-get row :uid) t harqin--marks))
      (forward-line 1)))
  (harqin--render))

(defun harqin--active-targets ()
  "Snapshot the marked terminals or the live terminal at point."
  (unless harqin--project-focus
    (let ((addresses (if (> (hash-table-count harqin--marks) 0)
                         (hash-table-keys harqin--marks)
                       (when-let* ((row (harqin--at-point t)) ((harqin--active-markable-p row)))
                         (list (plist-get row :uid))))))
      (mapcar (lambda (addr)
                (cons addr (plist-get (harqin--runtime-terminal addr) :created_ms)))
              addresses))))

(defun harqin--active-apply (action)
  "Apply a shared metadata ACTION to the menu snapshot, retaining failed marks."
  (let ((targets (transient-scope 'harqin-active-menu))
        (count 0) failures)
    (unless targets (user-error "Select a live terminal"))
    (herdrel-ensure-connected)
    (pcase-dolist (`(,addr . ,created) targets)
      (condition-case err
          (let ((rec (harqin--runtime-terminal addr)))
            (unless (and (equal (plist-get rec :state) "live")
                         (equal created (plist-get rec :created_ms)))
              (user-error "Terminal changed or exited"))
            (pcase action
              ('pin (herdrel-set-pinned addr t))
              ('unpin (herdrel-set-pinned addr nil))
              ('unread (herdrel-mark-unread addr)))
            (remhash addr harqin--marks)
            (cl-incf count))
        (error (push (format "%s: %s" addr (error-message-string err)) failures))))
    (harqin--render)
    (message "Updated %d terminal(s)%s" count
             (if failures (concat " · " (string-join failures " · ")) ""))))

(defun harqin-active-pin ()
  "Pin selected terminals."
  (interactive)
  (harqin--active-apply 'pin))

(defun harqin-active-unpin ()
  "Unpin selected terminals."
  (interactive)
  (harqin--active-apply 'unpin))

(defun harqin-active-unread ()
  "Mark the latest turn of selected terminals unread."
  (interactive)
  (harqin--active-apply 'unread))

(transient-define-prefix harqin-active-menu ()
  "Manage Active terminals.  Only metadata commands use multiple targets."
  [["View"
    ("v" "Toggle preview" harqin-active-preview-mode)
    ("s" "Cycle sort" harqin--overview-sort)
    ("a" "Toggle shells" harqin--overview-all)
    ("f" "Toggle finished" harqin--overview-finished)
    ("z" "Fold" harqin--overview-fold)
    ("G" "Projects" harqin-active-filter-group)]
   ["Selected" :if (lambda () (transient-scope))
    ("p" "Pin" harqin-active-pin)
    ("P" "Unpin" harqin-active-unpin)
    ("u" "Mark unread" harqin-active-unread)]
   ["At point"
    ("o" "Observe" harqin-active-observe)
    ("R" "Rename task" harqin-active-rename)
    ("m" "Set Core group" herdrel-set-group)
    ("N" "Duplicate" herdrel-duplicate)
    ("H" "Herdrel menu" harqin--overview-menu)]]
  (interactive)
  (transient-setup 'harqin-active-menu nil nil :scope (harqin--active-targets)))

(defun harqin--active-setup ()
  "Install dashboard commands locally, leaving the native overview alone."
  (harqin--setup-table)
  (setq herdrel-agents--sort 'priority herdrel-agents--show-all nil)
  (harqin--active-bind-keys))

(defun harqin--active-bind-keys ()
  "Install or refresh the Active map without resetting filters and marks."
  (use-local-map
   (define-keymap :parent herdrel-agents-mode-map
     "TAB" #'harqin-show-history "<tab>" #'harqin-show-history
     "v" #'harqin-active-preview-mode "o" #'harqin-active-observe
     "z" #'harqin--overview-fold "g" #'harqin--reconnect
     "G" #'harqin-active-filter-group "p" #'harqin-active-filter-group
     "n" #'harqin-new "/" #'harqin-active-search "q" #'harqin-active-quit
     "j" #'harqin--next-session "k" #'harqin--previous-session
     "h" #'harqin--focus-projects "<left>" #'harqin--focus-projects
     "<remap> <meow-next>" #'harqin--next-session "<remap> <meow-prev>" #'harqin--previous-session
     "<remap> <next-line>" #'harqin--next-session "<remap> <previous-line>" #'harqin--previous-session
     "R" #'harqin-active-rename "r" #'harqin-active-rename
     "m" #'harqin-active-mark "u" #'harqin-active-unmark
     "*" #'harqin-active-mark-all "U" #'harqin-unmark-all
     "?" #'harqin-active-menu "f" #'harqin-jump-session)))

(provide 'harqin-active-view)
;;; harqin-active-view.el ends here
