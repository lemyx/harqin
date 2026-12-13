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

(defconst harqin--advice
  '((herdrel-agents--agent-p :before-until harqin--active-cli-p)
    (herdrel-agents--render :around harqin--active-decoration)
    (herdrel-terminal-group :before-until harqin--active-group)))

(defun harqin--enable ()
  "Install the configured integrations."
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
  (harqin--active-timer nil)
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
