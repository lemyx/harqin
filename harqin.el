;;; harqin.el --- A project and session dashboard for local coding agents -*- lexical-binding: t; -*-

;; Author: lemyx
;; URL: https://github.com/lemyx/harqin
;; Version: 0.2.0
;; Package-Requires: ((emacs "30.1") (herdrel "0.2.0") (ghostel "0.68.0") (avy "0.5.0") (transient "0.7.0"))
;; Keywords: tools, processes
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Harqin (喀喇沁) adds a local session library, work topics, transcript
;; reader and agent menus to Herdrel.  Install the complete repository,
;; including scripts and icons.  Run M-x harqin to open the dashboard.
;; Enable `harqin-global-mode' for the Herdrel menu and integration hooks.
;; No global keys are bound by the package.

;;; Code:

(require 'harqin-core)
(require 'harqin-project)
(require 'harqin-history)
(require 'harqin-agent)
(require 'harqin-dashboard)
(require 'harqin-active)
(require 'harqin-sidebar)
(require 'harqin-transcript)
(require 'harqin-table)

(declare-function harqin--meow-enable "harqin-meow")
(declare-function harqin--meow-disable "harqin-meow")
(declare-function pgtk-use-im-context "pgtkim.c" (use-p &optional terminal))
(defvar pgtk-use-im-context-on-new-connection)

(defvar harqin--im-terminals nil
  "PGTK terminals handled this activation and whether to restore GTK input.")
(defvar harqin--im-changing nil)

(defun harqin--im-user-change (_use &optional device)
  "Leave an explicit change to DEVICE alone, even on subsequent frames."
  (unless harqin--im-changing
    (when-let* ((entry (assq (get-device-terminal device) harqin--im-terminals)))
      (setcdr entry nil))))

(defun harqin--im-sync (&optional _frame)
  "Disable GTK input once per display connection, including daemon clients."
  ;; Emacs exposes a setter but no getter.  Leave its connection default
  ;; untouched and use that as the baseline for each newly seen terminal.
  (let ((harqin--im-changing t)
        (live (terminal-list)))
    (setq harqin--im-terminals
          (seq-filter (lambda (entry) (memq (car entry) live)) harqin--im-terminals))
    (dolist (term live)
      (when (and (eq (terminal-live-p term) 'pgtk)
                 (not (assq term harqin--im-terminals)))
        (pgtk-use-im-context nil term)
        (push (cons term pgtk-use-im-context-on-new-connection)
              harqin--im-terminals)))))

(defun harqin--im-stop ()
  "Release the input contexts still managed by Harqin."
  (remove-hook 'after-init-hook #'harqin--im-start)
  (remove-hook 'after-make-frame-functions #'harqin--im-sync)
  (when (fboundp 'pgtk-use-im-context)
    (advice-remove 'pgtk-use-im-context #'harqin--im-user-change)
    (dolist (entry harqin--im-terminals)
      (when (and (cdr entry) pgtk-use-im-context-on-new-connection
                 (eq (terminal-live-p (car entry)) 'pgtk))
        (condition-case err
            (pgtk-use-im-context t (car entry))
          (error (message "Harqin could not restore GTK input: %s"
                          (error-message-string err)))))))
  (setq harqin--im-terminals nil))

(defun harqin--im-start ()
  "Install input handling after Emacs has applied its own PGTK defaults."
  (condition-case err
      (progn
        (harqin--im-sync)
        (add-hook 'after-make-frame-functions #'harqin--im-sync)
        (advice-add 'pgtk-use-im-context :after #'harqin--im-user-change))
    (error
     ;; Live option changes and deferred startup run outside mode setup.
     (harqin--im-stop)
     (signal (car err) (cdr err)))))

(defun harqin--im-configure (enabled)
  "Apply ENABLED to Linux PGTK displays while the global mode is active."
  (if (not (and enabled (eq system-type 'gnu/linux)
                (boundp 'pgtk-use-im-context-on-new-connection)
                (fboundp 'pgtk-use-im-context)))
      (harqin--im-stop)
    ;; The PGTK startup handler applies the user's default at depth zero.
    (if after-init-time
        (harqin--im-start)
      (add-hook 'after-init-hook #'harqin--im-start 90))))

(defun harqin--im-option-changed (_symbol value operation where)
  "Apply global assignments from Customize, setopt or setq."
  (when (and (eq operation 'set) (null where))
    (harqin--im-configure value)))

(defvar harqin--rime-saved nil
  "Previous candidate display in a singleton list, or nil if unmanaged.")

(defun harqin--rime-configure (enabled)
  "Apply ENABLED to the global candidate display without loading Rime."
  (if enabled
      (when (and (not harqin--rime-saved) (featurep 'rime)
                 (default-boundp 'rime-show-candidate))
        (setq harqin--rime-saved (list (default-value 'rime-show-candidate)))
        (set-default 'rime-show-candidate 'minibuffer))
    (when harqin--rime-saved
      (when (and (default-boundp 'rime-show-candidate)
                 (eq (default-value 'rime-show-candidate) 'minibuffer))
        (set-default 'rime-show-candidate (car harqin--rime-saved)))
      (setq harqin--rime-saved nil))))

(defun harqin--rime-option-changed (_symbol value operation where)
  "Apply global changes to the Rime option immediately."
  (when (and (eq operation 'set) (null where))
    (harqin--rime-configure value)))

(with-eval-after-load 'rime
  (when (bound-and-true-p harqin-global-mode)
    (harqin--rime-configure harqin-enable-rime-minibuffer)))

(defvar harqin--menu-keys nil
  "Native Herdrel menu keys displaced by Harqin.")

(defun harqin--terminal-at-point-p ()
  "Return non-nil in an attached terminal or on a terminal overview row."
  (or (bound-and-true-p herdrel-vt--address)
      (and (derived-mode-p 'herdrel-agents-mode)
           (get-text-property (line-beginning-position) 'herdrel-address))))

(defun harqin--menu-enable ()
  "Add the Harqin commands once and remember the native shortcuts."
  (unless harqin--menu-keys
    (setq harqin--menu-keys
          (mapcar (lambda (cmd)
                    (cons cmd (plist-get (cdr (transient-get-suffix 'herdrel-menu cmd)) :key)))
                  '(herdrel-prev herdrel-next-attention)))
    (transient-suffix-put 'herdrel-menu 'herdrel-prev :key "M-p")
    (transient-suffix-put 'herdrel-menu 'herdrel-next-attention :key "N")
    (transient-insert-suffix 'herdrel-menu 'herdrel-run
      '("a" "Start agent" harqin-start-agent-menu))
    (transient-insert-suffix 'herdrel-menu 'herdrel-run-template
      '("D" "Duplicate terminal" herdrel-duplicate :if harqin--terminal-at-point-p))
    (transient-insert-suffix 'herdrel-menu 'herdrel-disconnect
      '("e" "RPC events" herdrel-show-events))
    (transient-insert-suffix 'herdrel-menu 'herdrel-machines
      '("p" "Projects" harqin-project-menu))
    (transient-insert-suffix 'herdrel-menu 'herdrel-agents
      '("H" "Session history" harqin-home))
    (transient-insert-suffix 'herdrel-menu 'harqin-home
      '("h" "Session sidebar" harqin-sidebar))
    (transient-insert-suffix 'herdrel-menu 'harqin-home
      '("v" "Read transcript" harqin-view-terminal :if harqin--local-terminal-p))))

(defun harqin--menu-disable ()
  "Remove only Harqin's suffixes, preserving other menu extensions."
  (when harqin--menu-keys
    (dolist (cmd '(harqin-start-agent-menu harqin-project-menu harqin-home harqin-sidebar
                   harqin-view-terminal herdrel-duplicate herdrel-show-events))
      (transient-remove-suffix 'herdrel-menu cmd))
    (dolist (pair harqin--menu-keys)
      (transient-suffix-put 'herdrel-menu (car pair) :key (cdr pair)))
    (setq harqin--menu-keys nil)))

(defconst harqin--hooks
  '((herdrel-ui-refresh-hook . harqin--sidebar-refresh)
    (harqin--history-updated-hook . harqin--sidebar-indexed)
    (herdrel-ui-refresh-hook . harqin--core-changed)
    (herdrel-turn-finished-hook . harqin--after-turn)
    (herdrel-state-terminal-finished-hook . harqin--after-turn)
    (enable-theme-functions . harqin--theme-changed)
    (disable-theme-functions . harqin--theme-changed)))

(defvar ghostel-immediate-redraw-interval)
(defvar ghostel-timer-delay)

(defun harqin--terminal-output (write-output bytes &optional no-reply)
  "Let Ghostel coalesce split Antigravity prompt updates within a frame.
Forward BYTES and NO-REPLY to WRITE-OUTPUT synchronously.  Only the
screen repaint is deferred, never protocol replies or terminal input."
  (if (and (boundp 'ghostel-immediate-redraw-interval)
           (boundp 'ghostel-timer-delay)
           (bound-and-true-p herdrel-vt--address)
           (harqin--local-terminal-p)
           (equal "agy" (harqin--cli-name (harqin--runtime-terminal herdrel-vt--address))))
      (let ((ghostel-immediate-redraw-interval 0)
            (ghostel-timer-delay (min 0.016 ghostel-timer-delay)))
        (funcall write-output bytes no-reply))
    (funcall write-output bytes no-reply)))

(defconst harqin--advice
  '((ghostel-write-output :around harqin--terminal-output)
    (herdrel-agents--agent-p :before-until harqin--active-cli-p)
    (herdrel-agents--render :around harqin--active-decoration)
    (herdrel-terminal-field :before-until harqin--active-group)))

(defun harqin--enable ()
  "Install the configured integrations."
  (harqin--rime-configure harqin-enable-rime-minibuffer)
  (add-variable-watcher 'harqin-enable-rime-minibuffer #'harqin--rime-option-changed)
  (harqin--im-configure harqin-disable-system-input-method)
  (add-variable-watcher 'harqin-disable-system-input-method #'harqin--im-option-changed)
  (harqin--menu-enable)
  (harqin--active-timer t)
  (dolist (hook harqin--hooks) (add-hook (car hook) (cdr hook)))
  (dolist (entry harqin--advice) (apply #'advice-add entry))
  (when harqin-open-at-startup
    (add-hook 'emacs-startup-hook #'harqin--startup 90))
  (harqin--transcript-enable)
  (when harqin-enable-table-alignment (harqin--table-enable))
  (when (and harqin-enable-meow (require 'meow nil t))
    (require 'harqin-meow)
    (harqin--meow-enable)))

(defun harqin--disable ()
  "Detach integrations without closing any terminal or stopping Core."
  (remove-variable-watcher 'harqin-enable-rime-minibuffer #'harqin--rime-option-changed)
  (harqin--rime-configure nil)
  (remove-variable-watcher 'harqin-disable-system-input-method #'harqin--im-option-changed)
  (harqin--im-stop)
  (harqin--active-timer nil)
  (when-let* ((active (get-buffer harqin--active-buffer)))
    (with-current-buffer active
      (when harqin-active-preview-mode (harqin-active-preview-mode -1))))
  (remove-hook 'emacs-startup-hook #'harqin--startup)
  (dolist (hook harqin--hooks) (remove-hook (car hook) (cdr hook)))
  (dolist (entry harqin--advice) (advice-remove (car entry) (nth 2 entry)))
  (when (featurep 'harqin-meow) (harqin--meow-disable))
  (harqin--table-disable)
  (harqin--transcript-disable)
  (harqin--menu-disable))

;;;###autoload
(define-minor-mode harqin-global-mode
  "Integrate Harqin with Herdrel and optional local editing modes."
  :global t :group 'harqin
  (if harqin-global-mode
      (condition-case err
          (harqin--enable)
        (error
         (setq harqin-global-mode nil)
         (harqin--disable)
         (signal (car err) (cdr err))))
    (harqin--disable)))

;;;###autoload
(defun harqin ()
  "Open Harqin, enabling Herdrel integration if necessary."
  (interactive)
  (unless harqin-global-mode (harqin-global-mode 1))
  (harqin-home))

(provide 'harqin)
;;; harqin.el ends here
