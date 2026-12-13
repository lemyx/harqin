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
(declare-function harqin--header-line "harqin-dashboard" (hints))
(declare-function harqin--render "harqin-dashboard" (&optional reset preferred))
(declare-function harqin--tab-rule "harqin-dashboard" (width))
(declare-function harqin--tabs "harqin-dashboard" (history active))
(declare-function harqin--tint "harqin-dashboard" (beg end agent))
(declare-function harqin--terminal-project "harqin-dashboard" (rec))
(declare-function harqin-home "harqin-dashboard" ())

;;;; Active · native Herdrel overview in a dedicated buffer

(defun harqin-show-history ()
  (interactive)
  (when harqin--active-home
    (if (buffer-live-p harqin--active-home)
        (progn
          (switch-to-buffer harqin--active-home)
          (setq harqin--live (harqin--live-records))
          (harqin--render)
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

(defun harqin-active-filter-group ()
  "Filter Active by the names displayed there.  Empty input clears the filter."
  (interactive)
  (let* ((harqin--active-groups (make-hash-table :test 'eq))
         (records (herdrel-state-terminals-list herdrel--state
                                               (not herdrel-agents--show-finished)))
         (names (delete-dups (delq nil (mapcar #'herdrel-terminal-group records)))))
    (herdrel-agents-filter-group
     (completing-read "Filter project or remote group (empty for all): "
                      (cons "" names) nil t))))

(defun harqin-terminal-buffer-name (address rec)
  "Format ADDRESS and REC with the local topic in Herdrel's group field.
Use as `herdrel-vt-buffer-name-function'.  With no matching project,
return nil to retain the native name.  Never change the Core group."
  (when-let* ((rec)
              ((memq 'group herdrel-vt-buffer-name-fields))
              ((not (herdrel-address-machine address)))
              (home (get-buffer harqin--buffer))
              (name (with-current-buffer home
                      (plist-get (harqin--project-by-id
                                  (harqin--terminal-project rec)) :name))))
    (let ((harqin--naming-group (cons address name))
          (herdrel-vt-buffer-name-function nil))
      (herdrel-vt-format-buffer-name address rec))))

(defun harqin--sync-terminal-names ()
  "Reflect project edits in attached buffers without overriding manual names."
  (when (and (eq herdrel-vt-buffer-name-function #'harqin-terminal-buffer-name)
             (herdrel-connected-p))
    (maphash (lambda (address buffer)
               (when-let* (((buffer-live-p buffer))
                           (rec (herdrel-state-terminal herdrel--state address)))
                 (herdrel-vt-sync-buffer-name buffer rec)))
             herdrel--buffers)))

(defun harqin--active-decoration (render)
  "Add tabs and colors only to the dashboard instance of the native overview."
  (if (not harqin--active-home) (funcall render)
    (let ((inhibit-read-only t)
          (width (window-body-width (get-buffer-window (current-buffer))))
          (total (if (buffer-live-p harqin--active-home)
                     (buffer-local-value 'harqin--total harqin--active-home) 0)))
      ;; Exclude our tab strip from the native renderer's line-number fallback.
      (when-let* ((end (get-text-property (point-min) 'hh-tab-end)))
        (delete-region (point-min) end))
      ;; Sections, row columns and tooltips all request the group field.
      (let ((harqin--active-groups (make-hash-table :test 'eq)))
        (funcall render))
      (setq header-line-format
            (harqin--header-line
             (concat "  TAB History  RET Open  o Observe  z Fold  s "
                     (pcase herdrel-agents--sort
                       ('group "Group") ('machine "Machine") (_ "Priority"))
                     "  n New  N Duplicate  p Pin  a "
                     (if herdrel-agents--show-all "Agents" "All") "  ? Menu")))
      (save-excursion
        (goto-char (point-min))
        (while (not (eobp))
          (when-let* ((addr (get-text-property (point) 'herdrel-address))
                      (rec (herdrel-state-terminal herdrel--state addr)))
            (harqin--tint (point) (line-end-position) (harqin--cli-name rec)))
          (forward-line 1)))
      (let ((pos (point)))
        (goto-char (point-min))
        (harqin--tabs total (and (herdrel-connected-p) (length (harqin--live-records))))
        (insert "\n  " (harqin--tab-rule width) "\n")
        (unless (herdrel-connected-p)
          (insert "  Core disconnected · g Reconnect\n"))
        (put-text-property (point-min) (1+ (point-min)) 'hh-tab-end (point))
        (goto-char (+ (point) (- pos (point-min)))))
      (set-buffer-modified-p nil))))

(defun harqin--reconnect ()
  (interactive)
  (herdrel-ensure-connected)
  (herdrel-agents--render))

(defun harqin-show-active ()
  "Open the native agents overview grouped by History project."
  (interactive)
  (unless harqin--active-home
    (require 'herdrel)
    (herdrel-ensure-connected)
    (when harqin--project-focus (harqin--focus-sessions))
    (let ((home (current-buffer))
          (addr (plist-get (plist-get (harqin--at-point t) :live) :address)))
      (switch-to-buffer (get-buffer-create harqin--active-buffer))
      (unless (derived-mode-p 'herdrel-agents-mode)
        (herdrel-agents-mode)
        (setq-local line-spacing 0.4)
        (setq herdrel-agents--show-all nil
              herdrel-agents--sort 'group)
        (use-local-map
         (define-keymap :parent herdrel-agents-mode-map
           "TAB" #'harqin-show-history "<tab>" #'harqin-show-history
           "z" #'herdrel-agents-toggle-fold "g" #'harqin--reconnect
           "G" #'harqin-active-filter-group
           "n" #'harqin-new)))
      (setq harqin--active-home home)
      ;; Replace the upstream timer for *herdrel-agents*, keeping its cleanup hook.
      (harqin--active-timer t)
      (herdrel-agents--render)
      (when-let* ((pos (and addr (herdrel-agents--find-prop 'herdrel-address addr))))
        (goto-char pos)))))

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
