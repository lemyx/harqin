;;; harqin-dashboard.el --- Render and navigate the session library -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Part of Harqin, a local coding agent dashboard for Emacs.

;;; Code:

(require 'harqin-core)
(require 'harqin-project)
(require 'harqin-active)
(require 'harqin-history)
(require 'harqin-agent)
(require 'harqin-transcript)
(require 'avy)
(require 'svg)

(defun harqin--place (column)
  (insert (propertize " " 'display `(space :align-to ,column))))

;; The text button's keymap takes precedence over the Home and Meow maps.
(defvar-keymap harqin--button-map
  :parent button-map
  "TAB" #'harqin-toggle-tab "<tab>" #'harqin-toggle-tab)

(defun harqin--button (label action &optional face help)
  (insert-text-button label 'keymap harqin--button-map
                      'face (or face 'link) 'mouse-face 'highlight
                      'help-echo help 'follow-link t
                      'action (lambda (_) (funcall action))))

(defun harqin--projects (rows)
  "Build the sidebar from the project catalog and the current search results."
  (let ((counts (make-hash-table :test 'equal))
        (latest (make-hash-table :test 'equal)) pinned recent)
    (dolist (row rows)
      (let ((id (harqin--row-project row)))
        (cl-incf (gethash id counts 0))
        (puthash id (max (gethash id latest 0) (or (plist-get row :updated) 0)) latest)))
    (dolist (project harqin--catalog)
      (unless (eq (plist-get project :archived) 1)
        (let* ((id (plist-get project :id))
               (entry (cons id (gethash id counts 0))))
          (if (eq (plist-get project :pinned) 1)
              (push entry pinned)
            (push entry recent)))))
    ;; Stable ties keep the catalog order, including projects with no sessions.
    (append (list (cons nil (length rows)) (cons "inbox" (gethash "inbox" counts 0)))
            (when pinned (cons 'pinned (nreverse pinned)))
            (when recent
              (cons 'recent (seq-sort-by (lambda (entry) (gethash (car entry) latest 0))
                                         #'> (nreverse recent)))))))

(defun harqin--remember-session ()
  (when-let* ((uid (plist-get (harqin--at-point t) :uid)))
    (setf (alist-get harqin--project
                     harqin--project-positions nil nil #'equal) uid)))

(defun harqin--set-project (id &optional preview)
  "Filter to ID and return to sessions unless PREVIEW keeps sidebar focus."
  (harqin--remember-session)
  (unless preview (setq harqin--project-focus nil))
  (setq harqin--project id)
  (harqin--render t (alist-get id
                             harqin--project-positions nil nil #'equal)))

(defun harqin--project-step (delta)
  "Move DELTA places through the current view, including All sessions."
  (let* ((ids harqin--project-ids)
         (index (or (seq-position ids harqin--project #'equal) 0)))
    (when ids
      (harqin--set-project (nth (mod (+ index delta) (length ids)) ids)
                         harqin--project-focus))))

(defun harqin--next-project (count)
  (interactive "p")
  (harqin--project-step count))

(defun harqin--previous-project (count)
  (interactive "p")
  (harqin--project-step (- count)))

(declare-function harqin-active-filter-group "harqin-active-view" ())

(defun harqin--focus-projects ()
  "Focus the project list, or use the project picker in narrow windows."
  (interactive)
  (if (< (or harqin--width 0) 96)
      (call-interactively (if harqin--active-home #'harqin-active-filter-group #'harqin--filter))
    (unless harqin--project-focus
      (harqin--remember-session)
      (setq harqin--project-focus (list harqin--project))
      (harqin--render t))))

(defun harqin--focus-sessions ()
  "Accept the previewed project without resuming a session."
  (interactive)
  (harqin--set-project harqin--project))

(defun harqin--cancel-project ()
  "Restore the project and session selected before starting the preview."
  (interactive)
  (harqin--set-project (car harqin--project-focus)))

(defun harqin--next-session (count)
  "Move COUNT sessions.  Above the first, visit the headings and tabs.
Moving down from the header always enters the session list directly."
  (interactive "p")
  (let ((destination (point))
        (step (if (< count 0) -1 1)))
    (while (and (/= count 0) (zerop (forward-line step)))
      (when-let* ((offset (or (get-text-property (point) 'hh-offset)
                            (get-text-property (point) 'hh-section-offset))))
        (setq destination (+ (point) offset)
              count (- count step))))
    (goto-char destination)
    (when (and (< count 0) harqin--header-stops)
      (dolist (stop harqin--header-stops)
        (when (and (< count 0) (< stop (line-beginning-position)))
          (goto-char stop)
          (cl-incf count)))
      ;; Reveal the whole header when it fits, even after scrolling from the end.
      (when (eq (window-buffer) (current-buffer))
        (set-window-vscroll nil 0)
        (set-window-start nil (point-min) t)))))

(defun harqin--previous-session (count)
  (interactive "p")
  (harqin--next-session (- count)))

(defface harqin--jump-hint
  '((t :foreground "#17150d" :background "#ffe584" :weight bold))
  "Temporary key labels for visible projects and History sessions."
  :group 'harqin)

(defun harqin--jump-visible-p (pos window)
  "Include a partially visible row at POS in WINDOW if its label fits."
  ;; Emacs can clip just the line spacing.  For clipped rows the fifth
  ;; field is the visible height in pixels, excluding the clipped part.
  (pcase (pos-visible-in-window-p pos window t)
    ('nil nil)
    (`(,_ ,_ ,_ ,_ ,height ,_) (>= height (default-font-height)))
    (_ t)))

(defun harqin--jump-targets (window &optional projects)
  "Return visible session anchors in WINDOW, or sidebar buttons for PROJECTS."
  (let ((end (window-end window t))
        (property (if projects 'hh-project-offset 'hh-offset)) targets)
    (save-excursion
      (goto-char (window-start window))
      (while (< (point) end)
        (when-let* ((offset (get-text-property (point) property))
                    (pos (+ (point) offset))
                    ((or noninteractive (harqin--jump-visible-p pos window))))
          (push pos targets))
        (forward-line 1)))
    (nreverse targets)))

(defun harqin--jump-badge (label wide)
  "Fit LABEL into two cells or the wider gap before STATUS when WIDE."
  (let* ((unit (frame-char-width))
         (height (min (default-font-height) (round (* 2.5 unit))))
         ;; The graphical project rule takes one pixel of a three-cell gap.
         (width (if wide (1- (* 3 unit)) (* 2 unit)))
         (margin (if wide 2 1))
         (inner (- width (* 2 margin)))
         (svg (svg-create width height)))
    (svg-rectangle svg margin 1 inner (- height 2)
                   :rx 4 :fill "#ffe584" :stroke "#dca933")
    (svg-text svg label :x (/ width 2) :y (round (* height 0.73)) :text-anchor "middle"
              :font-family "monospace" :font-weight "bold" :fill "#17150d"
              :font-size (min (round (* height 0.69)) (floor (/ (* 1.5 inner) (length label)))))
    (svg-image svg :scale 1.0 :ascent 'center)))

(defun harqin--jump-hint (window pos path &optional project)
  "Show Avy's reversed PATH before the session or PROJECT at POS in WINDOW."
  (let* ((label (apply #'string (reverse path)))
         (wide (and (not project) (not (derived-mode-p 'harqin-sidebar-mode))
                    (>= harqin--width 96)))
         ;; Sidebar buttons and narrow sessions start after two literal
         ;; spaces. Wide sessions follow a single alignment space.
         (beg (- pos (if wide 1 2)))
         (display (if (and harqin-enable-icons (display-images-p) (image-type-available-p 'svg))
                      (harqin--jump-badge label wide)
                    (propertize (format "%-2s" label) 'face 'harqin--jump-hint)))
         (hint (make-overlay beg pos)))
    (overlay-put hint 'window window)
    (overlay-put hint 'priority 100)
    (overlay-put hint 'evaporate t)
    (overlay-put hint 'display display)
    hint))

(defvar avy-handler-function)
(defvar avy-current-path)
(defvar avy-command)

(defun harqin-jump-session ()
  "Apply a visible project filter or select a session without opening it."
  (interactive)
  (unless harqin-enable-jump (user-error "Harqin jump navigation is disabled"))
  (let* ((window (selected-window))
         (sessions (harqin--jump-targets window))
         (projects (and (or (>= harqin--width 96) (derived-mode-p 'harqin-sidebar-mode))
                        (harqin--jump-targets window t)))
         (tick (buffer-chars-modified-tick))
         (avy-command 'harqin-jump-session)
         (avy-current-path "")
         ;; Consume unrecognized keys without invoking Avy's editing actions.
         (avy-handler-function (lambda (_) (throw 'hh-cancel nil)))
         hints)
    (cl-labels ((clear () (mapc #'delete-overlay hints) (setq hints nil))
                (show (path pos)
                  (unless (= tick (buffer-chars-modified-tick)) (throw 'hh-cancel nil))
                  (push (harqin--jump-hint window pos path (memq pos projects)) hints)))
      (if (not (or sessions projects))
          (message "No visible projects or sessions")
        (let ((pos (unwind-protect
                       (catch 'hh-cancel
                         ;; Disjoint keys keep the session labels stable as
                         ;; projects change. Avy splits its inputs in place.
                         (avy-read (append (avy-tree (copy-sequence sessions)
                                                     '(?a ?s ?d ?f ?g ?h ?j ?k ?l))
                                           (avy-tree (copy-sequence projects)
                                                     '(?q ?w ?e ?r ?t ?y ?u ?i ?o ?p)))
                                   #'show #'clear))
                     (clear))))
          ;; A Core or index refresh may have replaced the rows during read-key.
          (when (= tick (buffer-chars-modified-tick))
            (cond
             ;; Keep point on the old session until the filter saves it.
             ((and (memq pos projects) (derived-mode-p 'harqin-sidebar-mode))
              (goto-char pos)
              (when (string-empty-p harqin--query) (harqin-sidebar-fold)))
             ((memq pos projects) (button-activate (button-at pos)))
             ((memq pos sessions)
              (goto-char pos)
              (when harqin--project-focus
                (setq harqin--project-focus nil)
                (harqin--render))))))))))

(declare-function meow--get-leader-keymap "meow-util" ())
(defvar meow-keypad-start-keys)

(defun harqin--project-menu-hint ()
  "Describe the Projects transient in the current Home keymaps, if it fits."
  (when-let* ((suffix (ignore-errors (transient-get-suffix 'herdrel-menu 'harqin-project-menu)))
              (key (plist-get (cdr suffix) :key))
              (prefix
               (or (when-let* (((eq (key-binding " ") 'meow-keypad))
                               ((fboundp 'meow--get-leader-keymap))
                               (map (meow--get-leader-keymap))
                               (leader (where-is-internal 'herdrel-menu (list map) t))
                               ((length= leader 1))
                               ((not (alist-get (aref leader 0) meow-keypad-start-keys))))
                     (vconcat " " leader))
                   (where-is-internal 'herdrel-menu nil t)))
              (hint (concat (key-description prefix) " " key))
              ;; Keep the heading inside the sidebar's 24 text columns.
              ((<= (string-width hint) 12)))
    hint))

(defun harqin--sidebar (entry &optional label)
  (pcase entry
    ('heading
     (insert (propertize "PROJECTS" 'face 'bold))
     (when-let* ((hint (harqin--project-menu-hint)))
       (insert (propertize (format "  [%s]" hint) 'face 'shadow))))
    ((or 'pinned 'recent)
     (insert (propertize (if (eq entry 'pinned) "PINNED" "RECENT") 'face '(bold shadow))))
    (_
     (let* ((id (car entry))
            (count (number-to-string (cdr entry)))
            (count-col (- 26 (length count)))
            (selected (equal id harqin--project)))
       (harqin--button (concat (if selected "▸ " "  ")
                             (harqin--clean (or label (harqin--project-name id)) (min 18 (- count-col 5))))
                     (lambda () (harqin--set-project id))
                     (if selected '(bold font-lock-keyword-face) 'default)
                     (or label (harqin--project-info id)))
       (harqin--place count-col)
       (insert (propertize count 'face 'shadow))))))

(defface harqin--column-rule
  '((((background dark)) :foreground "#71849b") (t :foreground "#95a6b9"))
  "Rule between columns in the History table."
  :group 'harqin)

(defun harqin--divider (left &optional gap)
  "Draw a rule before LEFT, inside a column GAP or beside the project rail."
  (let ((face (if gap 'harqin--column-rule 'shadow)))
    (harqin--place (- left (if gap (1- gap) 3)))
    ;; Inverse video keeps the rule continuous across row tints and line spacing.
    (insert (if (display-graphic-p)
                (propertize " " 'display '(space :width (1))
                            'face (list :inherit face :inverse-video t))
              (propertize "│" 'face face))))
  (harqin--place left))

(defun harqin--icon (row)
  (let ((icon (pcase (plist-get row :agent)
                ("codex" "openai") ("claude" "claudecode-color") ("kiro" "kiro-color")
                ((or "agy" "agy-desktop") "antigravity-color")
                (_ "missing"))))
    (harqin-agent-label icon "" (when (equal icon "openai")
                                     '(:foreground "black" :background "white")))))

(defvar harqin--openai-svg nil)

(defun harqin--openai-image (file)
  "Keep the black OpenAI mark legible while letting the row show at the corners."
  (unless harqin--openai-svg
    (let ((svg (svg-create 26 26)))
      (svg-circle svg 13 13 13 :fill "white")
      (svg-embed svg file "image/svg+xml" nil :x 1 :y 1 :width 24 :height 24)
      (setq harqin--openai-svg svg)))
  (svg-image harqin--openai-svg :height (default-font-height) :scale 1.0 :ascent 'center))

(defun harqin--icon-on-tint (row)
  "Return ROW's icon and spacer, keeping the OpenAI mark's corners transparent."
  (let ((icon (harqin--icon row)))
    (when-let* (((equal (plist-get row :agent) "codex"))
                (image (get-text-property 0 'display icon))
                (file (plist-get (cdr image) :file)))
      (put-text-property 0 (next-single-property-change 0 'display icon)
                         'display (harqin--openai-image file) icon))
    icon))

(defun harqin--history-icon (row)
  "Show only the agent mark in History, with initials as a text fallback."
  (let* ((agent (plist-get row :agent))
         (icon (harqin--icon-on-tint row))
         (mark (if (string-empty-p icon)
                   (pcase agent
                     ("codex" "Cx") ("claude" "Cl") ("kiro" "Ki")
                     ((or "agy" "agy-desktop") "Ag") (_ (harqin--clean (harqin--agent row) 2)))
                 (string-remove-suffix " " icon))))
    (propertize (concat mark (when (equal agent "agy-desktop") "*"))
                'help-echo (harqin--agent row))))

(defface harqin--history-symbol
  '((((background dark)) :foreground "#a9b9cc") (t :foreground "#59697e"))
  "Saved conversation indicator in History."
  :group 'harqin)

(defface harqin--running
  '((((background dark)) :foreground "#64d8bb") (t :foreground "#087562"))
  "Running terminal indicator in History."
  :group 'harqin)

(defface harqin--locked
  '((((background dark)) :foreground "#f49da9") (t :foreground "#a33251"))
  "Session held by a writer outside a verified live terminal."
  :group 'harqin)

(defface harqin--archive-icon
  '((((background dark)) :foreground "#efbd7f") (t :foreground "#955414"))
  "Archive indicator in History."
  :group 'harqin)

(defun harqin--status-icons ()
  "Draw two-column outline icons, keeping distinct text glyphs for terminals."
  (let ((size (and harqin-enable-icons (display-images-p) (image-type-available-p 'svg)
                   (min (default-font-height) (* 2 (frame-char-width)))))
        (svg (concat "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' "
                     "width='24' height='24' fill='none' stroke='currentColor' "
                     "stroke-width='%d' stroke-linejoin='round' stroke-linecap='round'>"
                     "<path d='%s'/></svg>")))
    (cl-labels ((image (path weight)
                  (when size
                    (create-image (format svg weight path) 'svg t
                                  :height size :scale 1.0 :ascent 'center)))
                (icon (glyph face path)
                  (propertize glyph 'face face 'display (image path 2)
                              'hh-bold-icon (image path 3))))
      (list :history
            (icon "☰" 'harqin--history-symbol
                  "M6 3.5H18a3 3 0 0 1 3 3v8a3 3 0 0 1-3 3H9L3 21V6.5a3 3 0 0 1 3-3Z M7.5 8.5h9 M7.5 12.5h5")
            :archived
            (icon "⇩" 'harqin--archive-icon
                  "M12 2.5V11 M8 7l4 4 4-4 M6 10l-3 5v4a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2v-4l-3-5 M3 15h5l2 2h4l2-2h5")
            :locked
            (icon "L" 'harqin--locked
                  "M6 10h12a2 2 0 0 1 2 2v7a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2v-7a2 2 0 0 1 2-2Z M7 10V7a5 5 0 0 1 10 0v3 M12 14v3")
            :running
            (icon "▷" 'harqin--running
                  "M6 4h12a3 3 0 0 1 3 3v10a3 3 0 0 1-3 3H6a3 3 0 0 1-3-3V7a3 3 0 0 1 3-3Z M7 9l3 3-3 3 M13 15h4")))))

(defun harqin--status-text (row)
  (let ((live (plist-get row :live))
        (archived (equal 1 (plist-get row :archived))))
    (cond (live (concat (when archived "Archived · ") "Running · " (plist-get live :address)))
          ((harqin--owner-pid row)
           (format "%sLocked · PID %d" (if archived "Archived · " "") (harqin--owner-pid row)))
          (archived "Archived")
          (t "History"))))

(defun harqin--fork-info (row)
  "Describe ROW's direct parent even if it is outside the current filter."
  (when-let* ((uid (plist-get row :fork_parent)))
    (format "Fork of %s  (%s)" (or (plist-get row :fork_title) "unavailable parent") uid)))

(defun harqin-parent-session ()
  "Select the parent of this fork without resuming it.
Clear only filters that hide the parent."
  (interactive)
  (let ((uid (plist-get (harqin--at-point) :fork_parent)))
    (unless uid (user-error "No recorded parent for this session"))
    (when (assoc uid harqin--filtered)
      (setq harqin--query "")
      (harqin--read-dashboard))
    (let ((parent (seq-find (lambda (row) (equal uid (plist-get row :uid))) harqin--rows)))
      (unless parent (user-error "Parent not in History. Refresh with g"))
      (harqin--remember-session)
      (when (and harqin--project (not (equal harqin--project (harqin--row-project parent))))
        (setq harqin--project nil))
      (harqin--render t uid))))

(defun harqin--show-status ()
  "Show status, project assignment and the original working directory."
  (interactive)
  (let ((row (harqin--at-point)))
    (message "%s · %s · %s%s · %s%s" (harqin--agent row) (harqin--status-text row)
             (harqin--project-name (harqin--row-project row))
             (pcase (plist-get row :project_source)
               ("manual" " (manual)") ("inherited" " (inherited)")
               ("fork" " (from parent)") ("workspace" " (workspace)") (_ ""))
             (if (string-empty-p (plist-get row :cwd)) "No workspace" (plist-get row :cwd))
             (if-let* ((info (harqin--fork-info row))) (concat " · " info) ""))))

(defun harqin--insert-status (row icons column)
  "Center the state icons under the six-column STATUS heading."
  (let ((archive (and (equal 1 (plist-get row :archived)) (plist-get icons :archived)))
        (activity (cond ((plist-get row :live) (plist-get icons :running))
                        ((harqin--owner-pid row) (plist-get icons :locked)))))
    (harqin--place (+ column (if (and archive activity) 1 2)))
    (insert (propertize (if (and archive activity)
                            (concat archive activity)
                          (or archive activity (plist-get icons :history)))
                        'help-echo (harqin--status-text row)))))

;;;; Shared History, Active and Transcript presentation

(defface harqin--kiro
  '((((background dark)) :background "#352949") (t :background "#f1eaff"))
  "Kiro session background."
  :group 'harqin)
(defface harqin--claude
  '((((background dark)) :background "#432e28") (t :background "#fcece4"))
  "Claude Code session background."
  :group 'harqin)
(defface harqin--codex
  '((((background dark)) :background "#183a34") (t :background "#e4f5ef"))
  "Codex session background."
  :group 'harqin)
(defface harqin--agy
  '((((background dark)) :background "#20344c") (t :background "#e7f0ff"))
  "Antigravity session background."
  :group 'harqin)

(defun harqin--agent-face (agent)
  "Return the background face for AGENT."
  (pcase agent
    ("kiro" 'harqin--kiro)
    ("claude" 'harqin--claude)
    ("codex" 'harqin--codex)
    ((or "agy" "agy-desktop") 'harqin--agy)))

(defun harqin--tint (beg end agent)
  (when-let* ((face (harqin--agent-face agent)))
    (add-face-text-property beg end face)))

(defun harqin--header-line (hints)
  "Style the key at the start of each double-space-separated hint in HINTS."
  (replace-regexp-in-string
   "  \\(C-u a\\|[^ ]+\\) "
   (lambda (hint) (propertize (match-string 1 hint) 'face 'help-key-binding))
   hints t t 1))

(defun harqin--tabs (history active)
  "Insert the tab strip and return the position of the History tab."
  (insert "\n  ")
  (prog1 (point)
    (harqin--button (format "History  %d" history) #'harqin-show-history
                  (if harqin--active-home 'shadow 'bold))
    (insert "   ")
    (harqin--button (format "Active  %s" (harqin--activity-count active)) #'harqin-show-active
                  (if harqin--active-home 'bold 'shadow))))

(defun harqin--tab-rule (width)
  "Return a line for the tab strip with two columns left and three right."
  (let ((span (max 1 (- width 5))))
    ;; A single stretch glyph avoids gaps between adjacent box-drawing glyphs.
    (cond ((display-graphic-p)
           (propertize " " 'display `(space :width ,span)
                       'face '(:inherit shadow :strike-through t)))
          ((display-supports-face-attributes-p '(:underline t))
           (propertize (make-string span ?\s) 'face '(:inherit shadow :underline t)))
          (t (propertize (make-string span ?─) 'face 'shadow)))))

(defun harqin--live-uid (rec agent &optional read-only)
  "Match local sessions by owner PID or an exact native resume command.
For READ-ONLY viewing, a shared server may hold the session's write lock."
  (unless (herdrel-address-machine (plist-get rec :address))
    (let ((owned (seq-filter
                  (lambda (pair)
                    (and (or (not (equal agent "codex"))
                             (string-prefix-p "codex:" (car pair)))
                         (harqin--terminal-writer-p rec agent (cadr pair))))
                  harqin--owners)))
      (or (and (length= owned 1) (caar owned))
          (when-let* ((sid (harqin--resume-id rec agent))
                      (uid (concat agent ":" sid)))
            (when (or read-only (assoc uid owned)
                      (and (not owned) (not (assoc uid harqin--owners))))
              uid))))))

(defun harqin--label-project (rec)
  "Read the launch project of a local Herdrel terminal."
  (unless (herdrel-address-machine (plist-get rec :address))
    (let ((id (herdrel-state-label rec "herdrel.home-project")))
      (when (or (equal id "inbox") (harqin--project-by-id id)) id))))

(defun harqin--workspace-project (cwd)
  "Resolve a live terminal by the longest matching local workspace."
  (when (and cwd (file-name-absolute-p cwd) (not (file-remote-p cwd)))
    (let ((dir (file-name-as-directory (expand-file-name cwd))) match (size 0))
      (dolist (project harqin--catalog)
        (dolist (path (cons (plist-get project :scratch) (plist-get project :workspaces)))
          (when (and path (> (length path) size)
                     (string-prefix-p (file-name-as-directory path) dir))
            (setq match (plist-get project :id) size (length path)))))
      match)))

(defun harqin--live-project (rec uid)
  "Share History's project selection with a live or not-yet-indexed REC."
  (or (cadr (assoc uid harqin--assignments))
      (harqin--label-project rec)
      (cadr (assoc uid harqin--filtered))
      (and uid (plist-get (seq-find (lambda (row) (equal uid (plist-get row :uid)))
                                   harqin--rows) :project))
      (unless (herdrel-address-machine (plist-get rec :address))
        (harqin--workspace-project (herdrel-terminal-cwd rec)))
      "inbox"))

(defun harqin--inherit-live-projects ()
  "Persist launch labels only after matching an actual local thread ID."
  (let (changed)
    (dolist (rec harqin--live)
      (when-let* ((id (harqin--label-project rec))
                  (agent (harqin--live-agent rec))
                  (uid (harqin--live-uid rec agent))
                  ((string-prefix-p (concat agent ":") uid))
                  ((not (assoc uid harqin--assignments))))
        (harqin--call "project-inherit" uid id)
        (setq changed t)))
    changed))

(defun harqin--terminal-project (rec)
  (let ((agent (harqin--live-agent rec)))
    (harqin--live-project rec (and agent (harqin--live-uid rec agent)))))

(defun harqin--active-project-name (rec)
  "Group terminals by project only in the dashboard's native Active view."
  (when (buffer-live-p harqin--active-home)
    (with-current-buffer harqin--active-home
      (harqin--project-name (harqin--terminal-project rec)))))

(defun harqin--modified (row)
  "Return the local time displayed in ROW's MODIFIED column."
  (let ((updated (plist-get row :updated)))
    (if (and (plist-get row :temporary) (zerop updated)) "Live"
      (format-time-string "%Y-%m-%d %H:%M" updated))))

(defun harqin--modified-query-p (query)
  "Recognize the same date-only searches as the history indexer."
  (string-match-p (rx string-start (= 4 digit) "-" (= 2 digit) "-" (= 2 digit)
                      (optional " " (= 2 digit) ":" (= 2 digit)) string-end)
                  query))

(defun harqin--history ()
  "Overlay live Core records on the index without saving placeholder sessions."
  (let ((matches (make-hash-table :test 'equal))
        (query (downcase harqin--query))
        (modified-only (harqin--modified-query-p harqin--query))
        extra)
    (dolist (rec harqin--live)
      (let* ((agent (harqin--live-agent rec))
             (uid (harqin--live-uid rec agent))
             (address (plist-get rec :address))
             (dir (or (herdrel-terminal-cwd rec) ""))
             (project (harqin--live-project rec uid))
             ;; A temporary entry without a useful title can still identify
             ;; the live terminal by its label. Never persist this fallback.
             (title (or (harqin--terminal-title rec)
                        (harqin--nonempty (herdrel-state-label rec "herdrel.name"))
                        (herdrel-terminal-display-name rec)))
             (alias (or (harqin--pending-alias rec) ""))
             (row (list :uid (concat "live:" address) :agent agent :live rec :temporary t
                        :cwd dir :project project :title title :alias alias :preview "Open live terminal"
                        :archived 0 :updated (/ (or (plist-get rec :created_ms) 0) 1000))))
        (cond ((and uid (not (gethash uid matches))
                    (seq-find (lambda (r) (equal uid (plist-get r :uid))) harqin--rows))
               (puthash uid rec matches))
              ;; Do not show a filtered indexed session as a movable temporary row.
              ((and uid (or (gethash uid matches) (assoc uid harqin--filtered))) nil)
              ;; A resumed session uses its indexed modification time, even
              ;; if its terminal was opened on a different day.
              ((or (string-empty-p query)
                   (and (not uid) (string-search query (downcase (harqin--modified row))))
                   (and (not modified-only)
                        (string-search query (downcase (string-join (list agent title alias dir address (harqin--project-name project)) " ")))))
               (push row extra)))))
    (append (nreverse extra)
            (mapcar (lambda (row)
                      (if-let* ((rec (gethash (plist-get row :uid) matches)))
                          (cons :live (cons rec row))
                        row))
                    harqin--rows))))

(defun harqin--group-forks (rows)
  "Expand visible fork families in ROWS, newest family first.
The index supplies descending modification time with UID as tie breaker.
Filtering preserves that order, so the first encounter ranks the family.
Keep temporary terminals in their original leading positions."
  (if (not (seq-some (lambda (row) (plist-get row :fork_parent)) rows))
      rows
    (let ((visible (make-hash-table :test #'equal))
          (children (make-hash-table :test #'equal))
          (seen (make-hash-table :test #'equal))
          (path (make-hash-table :test #'equal))
          result)
      (dolist (row rows)
        (puthash (plist-get row :uid) row visible)
        (when-let* ((parent (plist-get row :fork_parent)))
          (push row (gethash parent children))))
      (dolist (row rows)
        (unless (gethash (plist-get row :uid) seen)
          (let ((root (plist-get row :uid))
                parent stack)
            (clrhash path)
            ;; A hidden parent is a virtual root shared by visible siblings.
            (while (and (not (gethash root path))
                        (setq parent (plist-get (gethash root visible) :fork_parent)))
              (puthash root t path)
              (setq root parent))
            (push root stack)
            (while stack
              (let ((uid (pop stack)))
                (unless (gethash uid seen)
                  (puthash uid t seen)
                  (when-let* ((item (gethash uid visible))) (push item result))
                  ;; Push newest first so the oldest child is visited next.
                  ;; Stable sorting on the reversed input preserves index ties.
                  (dolist (child (seq-sort
                                  (lambda (a b)
                                    (> (or (plist-get a :created) most-positive-fixnum)
                                       (or (plist-get b :created) most-positive-fixnum)))
                                  (gethash uid children)))
                    (push (plist-get child :uid) stack))))))))
      (nreverse result))))

(defun harqin--selection-colors (agent)
  "Return the marker and background colors of the selected AGENT."
  (let ((dark (eq (frame-parameter nil 'background-mode) 'dark)))
    (pcase agent
      ("kiro" (if dark '("#c9a9ff" "#402f5d") '("#6b36bf" "#e6d9ff")))
      ("claude" (if dark '("#ffb18a" "#54372c") '("#9b3e12" "#ffdfc9")))
      ("codex" (if dark '("#6ce1c4" "#1f4941") '("#006b59" "#cef0e6")))
      (_ (if dark '("#92bcff" "#294669") '("#1857a6" "#d8e8ff"))))))

(defun harqin--update-selection ()
  "Highlight only the session cells, leaving the project rail independent."
  (let ((row (harqin--at-point t)))
    ;; Meow can restore its default cursor when it sees a nil cursor on
    ;; window changes.  The colored marker replaces both cursors here.
    (when (display-graphic-p)
      (setq-local cursor-type (unless row t))
      (when (and harqin-enable-meow (featurep 'meow))
        (setq-local meow-cursor-type-default (unless row (default-value 'meow-cursor-type-default))
                    meow-cursor-type-motion (unless row (default-value 'meow-cursor-type-motion))
                    cursor-type meow-cursor-type-motion)))
    (mapc #'delete-overlay harqin--highlight-icons)
    (if (not row)
        (delete-overlay harqin--highlight)
      (let* ((start (line-beginning-position))
             (beg (+ start (get-text-property start 'hh-offset)))
             (colors (harqin--selection-colors (plist-get row :agent))))
        (move-overlay harqin--highlight beg (line-end-position))
        ;; Use the session title's ink over shadow text and status colors.
        (overlay-put harqin--highlight 'face
                     (list :foreground (face-foreground 'default nil t)
                           :background (cadr colors) :weight 'bold))
        (overlay-put harqin--highlight 'before-string
                     (when (and (display-graphic-p) (>= harqin--width 30))
                       (propertize " " 'display '(space :width (3))
                                   'face (list :background (car colors)))))
        ;; SVGs ignore face weight.  One or two icons follow the status padding.
        (cl-loop for overlay in harqin--highlight-icons
                 for pos from (1+ beg)
                 for image = (get-text-property pos 'hh-bold-icon)
                 while image do
                 (move-overlay overlay pos (1+ pos))
                 (overlay-put overlay 'display image))))))

(defun harqin--theme-changed (&rest _)
  (when-let* ((home (get-buffer harqin--buffer)))
    (with-current-buffer home
      (when (derived-mode-p 'harqin-home-mode) (harqin--update-selection)))))

(defun harqin--mark-icon (wide)
  "Display a check in the existing jump label gap without shifting STATUS."
  (if (and harqin-enable-icons (display-images-p) (image-type-available-p 'svg))
      (let* ((unit (frame-char-width))
             (width (if wide (1- (* 3 unit)) (* 2 unit)))
             (height (min (default-font-height) (* 2 unit))))
        (create-image
         (format "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='%d' viewBox='0 0 24 24'>
<rect x='2' y='2' width='20' height='20' rx='5' fill='#087562'/>
<path d='M7 12l3 3 7-7' fill='none' stroke='white' stroke-width='2.5'
stroke-linecap='round' stroke-linejoin='round'/></svg>" width height)
         'svg t :scale 1.0 :ascent 'center))
    (propertize "* " 'face '(bold success))))

(defun harqin--prune-marks (rows)
  "Keep marks by session ID across refreshes, excluding filtered-out sessions."
  (when (and (not harqin--project-focus) (> (hash-table-count harqin--marks) 0))
    (let ((keep (make-hash-table :test #'equal)))
      (dolist (row rows)
        (let ((uid (plist-get row :uid)))
          (when (gethash uid harqin--marks) (puthash uid t keep))))
      (setq harqin--marks keep))))

(defun harqin--insert-rail (start entry wide left &optional label)
  "Insert ENTRY beside a table row at START and return whether it has focus."
  (when entry
    (when (consp entry)
      (put-text-property start (1+ start) 'hh-project-offset (- (point) start)))
    (harqin--sidebar entry label)
    (put-text-property start (1+ start) 'hh-project-end (- (point) start)))
  (when wide (harqin--divider left))
  (and (consp entry) harqin--project-focus (equal (car entry) harqin--project)))

(defvar-local harqin--mark-image nil)

(defun harqin--row-anchor (start row wide)
  "Add jump and mark properties at the first cell of ROW after START."
  (when (gethash (plist-get row :uid) harqin--marks)
    (unless harqin--mark-image (setq harqin--mark-image (harqin--mark-icon wide)))
    (put-text-property (- (point) (if wide 1 2)) (point) 'display harqin--mark-image))
  (put-text-property start (1+ start) 'hh-offset (- (point) start)))

(declare-function harqin--active-render "harqin-active-view" (&optional reset preferred))

(defun harqin--render (&optional reset preferred)
  "Redraw the current dashboard, optionally selecting PREFERRED."
  ;; A Home opened before a package reload may still record edits.
  (when (and (not (eq buffer-undo-list t)) (derived-mode-p 'harqin-home-mode))
    (buffer-disable-undo))
  (if harqin--active-home
      (harqin--active-render reset preferred)
    (prog1 (harqin--render-history (or reset (eq harqin--pending-render 'reset)) preferred)
      (setq harqin--pending-render nil))))

(defun harqin--home-shown (window)
  "Draw deferred Home changes when WINDOW starts showing it."
  (with-current-buffer (window-buffer window)
    (when harqin--pending-render
      (harqin--render))))

(defun harqin--render-history (&optional reset preferred)
  "Draw one buffer.  The project rail never takes over an editing window."
  (let* ((inhibit-read-only t)
         (previous (unless reset (harqin--at-point t)))
         (header (unless reset (seq-position harqin--header-stops (point))))
         (selected (or preferred (plist-get previous :uid)))
         (pending (and (plist-get previous :temporary)
                       (plist-get (plist-get previous :live) :address)))
         (prev-line (line-number-at-pos))
         (width (window-body-width (get-buffer-window (current-buffer))))
         (wide (>= width 96))
         (left (if wide 31 2))
         (space (- width left))
         (status-col (and (>= width 30) left))
         (status-icons (and status-col (harqin--status-icons)))
         ;; A terminal rule takes a whole cell between the two padding spaces.
         (gap (if (display-graphic-p) 2 3))
         (after-status (+ left 6 gap))
         (project-col (and (>= space 60) after-status))
         (project-width (min 20 (/ space 5)))
         (time-col (and (>= width 55)
                        (if project-col (+ project-col project-width gap) after-status)))
         (session-col (cond (time-col (+ time-col 16 gap)) (status-col after-status) (t left)))
         (title-col (+ session-col 4))
         (title-width (- width title-col 2))
         (rows (harqin--history))
         (total (length rows))
         (projects (harqin--projects rows))
         (rail (and wide projects))
         (ids (mapcar #'car (seq-filter #'consp projects)))
         (active (and harqin--project (member harqin--project ids)))
         (rows (if active
                   (seq-filter (lambda (r) (equal harqin--project (harqin--row-project r))) rows)
                 rows))
         (rows (harqin--group-forks rows))
         (count (length rows))
         tabs first target last project-point)
    (setq harqin--total total
          harqin--project-ids ids)
    (unless active (setq harqin--project nil))
    (unless wide (setq harqin--project-focus nil))
    (harqin--prune-marks rows)
    (setq harqin--width width harqin--mark-image nil)
    (let* ((marked (and (not harqin--project-focus) (> (hash-table-count harqin--marks) 0)))
           (hints
            (cond
             (harqin--project-focus
              "  j/k Preview  RET/l Sessions  Esc Cancel  p Find project  TAB Views  n New")
             (marked
              "  m Mark  u Unmark  U Clear  * All  P Move  a Archive  C-u a Unarchive  D Delete  f Jump  ? Help")
             ((>= width 150)
              "  RET Continue  c Agent  n New  l Live  / Search  v Read  F Fork  p Projects  R Rename  a Archive  TAB Views  b Backup  r Restore  g Refresh  ? Help")
             ((>= width 126)
              "  RET Open  c Agent  n New  l Live  / Search  v Read  TAB Views  R Rename  a Archive  b Backup  r Restore  g Refresh  ? Help")
             ((>= width 96)
              "  RET Open  c Agent  n New  l Live  / Search  TAB Views  b Backup  r Restore  g Refresh  ? Help")
             (t
              "  RET Open  n New  p Projects  / Search  TAB Views  b Backup  r Restore  g Refresh  ? Help"))))
      (unless harqin-enable-jump
        (setq hints (string-replace "  f Jump" "" hints)))
      (when (and harqin-enable-jump (<= (+ (length hints) 8) width))
        (setq hints (string-replace "/ Search" "/ Search  f Jump" hints)))
      (when (<= (+ (length hints) 8) width)
        (setq hints (string-replace "p Projects" "p Projects  P Move" hints)))
      (when (and (not marked) (not harqin--project-focus) (<= (+ (length hints) 8) width))
        (setq hints (string-replace "/ Search" "m Mark  / Search" hints)))
      (when (and (seq-some (lambda (row) (plist-get row :fork_parent)) rows)
                 (<= (+ (length hints) 10) width))
        (setq hints (string-replace "F Fork" "F Fork  ^ Parent" hints)))
      (setq header-line-format
            (concat (when marked
                      (propertize (format "  %d marked" (hash-table-count harqin--marks))
                                  'face '(bold success)))
                    (harqin--header-line hints))))
    (erase-buffer)
    (setq tabs (harqin--tabs total (length harqin--live)))
    (unless (string-empty-p harqin--query)
      (if wide (harqin--place left) (insert "  "))
      (insert (propertize (concat "/  " (harqin--clean harqin--query 26))
                          'face 'font-lock-keyword-face)))
    (insert "\n  " (harqin--tab-rule width) "\n  ")
    (when wide (harqin--sidebar 'heading) (harqin--divider left))
    (setq harqin--header-stops (and rows (list (point) tabs (point-min))))
    (when status-col (insert (propertize "STATUS" 'face 'bold)))
    (when project-col (harqin--divider project-col gap) (insert (propertize "PROJECT" 'face 'bold)))
    (when time-col (harqin--divider time-col gap) (insert (propertize "MODIFIED" 'face 'bold)))
    (when status-col (harqin--divider session-col gap))
    (insert (propertize "SESSION" 'face 'bold))
    (when (and harqin--project (> (- width session-col) 18))
      (insert (propertize (harqin--clean (format "  %s (%d)" (harqin--project-name harqin--project) count)
                                      (- width session-col 9)) 'face 'shadow)))
    (insert "\n")
    (when harqin--status
      (insert "  ")
      (when wide (harqin--divider left))
      (insert (propertize harqin--status 'face 'warning) "\n"))
    (while (or rows rail (not first))
      (let ((start (point)) (entry (pop rail)) (row (pop rows)))
        (insert "  ")
        (when (harqin--insert-rail start entry wide left)
          (setq project-point (+ start 2)))
        (unless first (setq first (point)))
        (cond
         (row
          (setq last (point))
          (harqin--row-anchor start row wide)
          (when (or (equal (plist-get row :uid) selected)
                    (and pending (equal (plist-get (plist-get row :live) :address) pending)))
            (setq target (point)))
          (when status-col
            (harqin--insert-status row status-icons status-col))
          (when project-col
            (harqin--divider project-col gap)
            (insert (propertize (harqin--clean (harqin--project-name (harqin--row-project row)) project-width)
                                'face 'shadow 'help-echo (plist-get row :cwd))))
          (when time-col
            (harqin--divider time-col gap)
            (insert (propertize (harqin--modified row) 'face 'shadow)))
          (when status-col (harqin--divider session-col gap))
          (insert (harqin--history-icon row))
          (harqin--place title-col)
          (let ((item row)
                (fork (harqin--fork-info row)))
            (harqin--button
             (harqin--clean (concat (when fork "↳ ") (harqin--title item)) title-width)
             (lambda () (harqin-resume item)) 'default
             (concat (when fork (concat fork "  [^]\n"))
                     (harqin--agent row) " · " (plist-get row :cwd) "\n"
                     (harqin--title row) "\n" (harqin--summary row :preview))))
          ;; Short and truncated titles share the same right edge.
          (harqin--place (1- width))
          (harqin--tint last (point) (plist-get row :agent))
          (put-text-property start (point) 'hh-row row))
         ((= first (point))
          (insert (propertize (cond (harqin--process "Reading local sessions…")
                                   ((and harqin--project (string-empty-p harqin--query))
                                    "No sessions yet.  n New agent   p Switch project")
                                   (t "No matches.  / Search   n New agent   g Refresh"))
                              'face 'shadow))))
        (insert "\n")))
    (goto-char (or project-point target (and header (nth header harqin--header-stops))
                   (and (or reset (not selected)) first)
                   (save-excursion (goto-char (point-min)) (forward-line (1- prev-line))
                                   (min (or last first) (line-end-position)))))
    (set-buffer-modified-p nil)
    (harqin--update-selection)))

;;;; Dashboard keymap and startup

(defun harqin--open ()
  (interactive)
  (if-let* ((button (button-at (point))))
      (button-activate button)
    (harqin-resume)))

(defvar-keymap harqin--project-navigation-map
  "j" #'harqin--next-project "k" #'harqin--previous-project
  "<down>" #'harqin--next-project "<up>" #'harqin--previous-project
  "C-n" #'harqin--next-project "C-p" #'harqin--previous-project
  "l" #'harqin--focus-sessions "<right>" #'harqin--focus-sessions
  "RET" #'harqin--focus-sessions
  "<escape>" #'harqin--cancel-project "C-g" #'harqin--cancel-project)

(defvar harqin--project-navigation-alist
  `((harqin--project-focus . ,harqin--project-navigation-map)))

(defvar-keymap harqin-home-mode-map
  :parent special-mode-map
  "j" #'harqin--next-session "k" #'harqin--previous-session
  "h" #'harqin--focus-projects "<left>" #'harqin--focus-projects
  "<remap> <meow-next>" #'harqin--next-session "<remap> <meow-prev>" #'harqin--previous-session
  "<remap> <next-line>" #'harqin--next-session "<remap> <previous-line>" #'harqin--previous-session
  "RET" #'harqin--open "c" #'harqin-choose "n" #'harqin-new "l" #'herdrel-list
  "/" #'harqin-search "p" #'harqin--filter "v" #'harqin-view "F" #'harqin-fork
  "TAB" #'harqin-toggle-tab "<tab>" #'harqin-toggle-tab
  "D" #'harqin-delete "a" #'harqin-archive "R" #'harqin-rename "i" #'harqin--show-status
  "b" #'harqin-backup "r" #'harqin-restore "g" #'harqin-refresh "?" #'describe-mode)

(keymap-set harqin-home-mode-map "m" #'harqin-mark)
(keymap-set harqin-home-mode-map "u" #'harqin-unmark)
(keymap-set harqin-home-mode-map "U" #'harqin-unmark-all)
(keymap-set harqin-home-mode-map "*" #'harqin-mark-all)
(keymap-set harqin-home-mode-map "^" #'harqin-parent-session)
(keymap-set harqin-home-mode-map "P" #'harqin-project-move)
(keymap-set harqin-home-mode-map "f" #'harqin-jump-session)
(keymap-set harqin-home-mode-map "q" #'harqin--quit)

(define-derived-mode harqin-home-mode special-mode "Harqin"
  "Browse local session history.
Press f to jump to a visible project or session.  Esc or C-g cancels.
RET resumes, c chooses an agent, n starts a new agent, l lists live
terminals, v reads, F forks.  Use / for text or a modified date (YYYY-MM-DD).
Press q to clear the search or quit Home when no search is active.
Press g to redraw the display and refresh the local session index.
Above the first session, k visits column headings, tabs and buffer start.
Press j from any of these positions to return to the first session.
Use p to switch projects and P to move marks or the current session.
Manage folders and projects with \\[harqin-project-menu].  Use R to rename, a to archive or
unarchive, and TAB to open Active.  Use b to back up or r to restore.
The asterisk on Antigravity denotes desktop sessions (automatic transfer).
Forks are marked ↳.  Press ^ to select the parent without resuming it.
Press i for status, fork parent, terminal address or lock owner PID.

Mark with m and unmark with u.  Use * for all filtered sessions or U
to clear marks.  D asks to delete marked sessions or the current one.
For busy sessions D offers s to switch or read, i to inspect and q to cancel.
With marks, a archives them and C-u a unarchives them.
Sessions hidden by a new project or search filter lose their marks.
Press h to preview projects with j/k.  Use l or RET to accept,
or Escape or C-g to cancel."
  (buffer-disable-undo)
  (add-hook 'window-buffer-change-functions #'harqin--home-shown nil t)
  (harqin--setup-table))

(defun harqin--setup-table ()
  "Install shared dashboard navigation, selection and resize handling."
  ;; Override Meow motion keys only while the project sidebar has focus.
  (setq-local emulation-mode-map-alists
              (cons 'harqin--project-navigation-alist emulation-mode-map-alists))
  (setq-local truncate-lines t line-spacing 0.4
              harqin--marks (make-hash-table :test #'equal)
              harqin--highlight (make-overlay (point) (point))
              harqin--highlight-icons (cl-loop repeat 2 collect (make-overlay (point) (point)))
              hl-line-range-function
              (lambda ()
                (let* ((beg (line-beginning-position))
                       (end (and harqin--project-focus (get-text-property beg 'hh-project-end))))
                  (cons beg (+ beg (or end 0))))))
  (display-line-numbers-mode -1)
  (add-hook 'post-command-hook #'harqin--update-selection nil t)
  (add-hook 'window-size-change-functions
            (lambda (win)
              (when (and (eq (window-buffer win) (current-buffer))
                         (not (equal harqin--width (window-body-width win))))
                (harqin--render))) nil t))

(declare-function harqin-sidebar "harqin-sidebar" ())
(declare-function harqin-sidebar-fold "harqin-sidebar" ())

(defun harqin--ensure-home ()
  "Initialize the shared index buffer without displaying it."
  (with-current-buffer (get-buffer-create harqin--buffer)
    (unless (derived-mode-p 'harqin-home-mode)
      (harqin-home-mode)
      (setq-local default-directory (expand-file-name "~/")))
    (current-buffer)))

(defun harqin-home ()
  "Open the local session library and check for new conversations."
  (interactive)
  (when (window-parameter nil 'window-side)
    (select-window (or (get-mru-window nil nil t t)
                       (user-error "No ordinary window available"))))
  (switch-to-buffer (harqin--ensure-home))
  (harqin--connect-running-core)
  (harqin-refresh)
  (when (eq harqin-default-tab 'active) (harqin-show-active)))

(defun harqin--recent-view (terminal)
  "Find a recent dashboard, or an attached terminal when TERMINAL is non-nil."
  (seq-find
   (lambda (buffer)
     (and (buffer-live-p buffer)
          (with-current-buffer buffer
            (if terminal
                (and (bound-and-true-p herdrel-vt--address)
                     (bound-and-true-p herdrel-vt--attach-id))
              (harqin--home-buffer)))))
   (buffer-list (selected-frame))))

;;;###autoload
(defun harqin-toggle-home ()
  "Switch between the last Harqin dashboard and the last attached terminal.
Reuse visible windows in this frame.  Leave filters, marks and terminal
input alone.  With no dashboard yet, open the configured initial view."
  (interactive)
  (let* ((dashboard (harqin--home-buffer))
         (target (harqin--recent-view dashboard))
         (visible (and target (get-buffer-window target))))
    (cond
     (visible (select-window visible))
     ((and dashboard (not target)) (user-error "No attached Herdrel terminal"))
     (t
      (when (window-dedicated-p)
        (select-window (or (get-mru-window nil nil nil t)
                           (user-error "No ordinary window available"))))
      (if target
          (let ((switch-to-buffer-preserve-window-point t))
            (switch-to-buffer target)
            ;; Hidden Active buffers skip Core redraws.
            (when (and harqin--active-home (derived-mode-p 'herdrel-agents-mode))
              (harqin--render)))
        (harqin-home))))))

(defun harqin--startup ()
  (when (and (not noninteractive) (equal (buffer-name) "*scratch*")
             (not (buffer-modified-p)) (one-window-p))
    (if (eq harqin-layout 'sidebar) (harqin-sidebar) (harqin-home))))

(provide 'harqin-dashboard)
;;; harqin-dashboard.el ends here
