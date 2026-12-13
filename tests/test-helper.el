;;; test-helper.el --- Standalone Harqin ERT test setup -*- lexical-binding: t; no-byte-compile: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'ert-x)
(require 'package)

(defconst harqin-test-root (expand-file-name "../" (file-name-directory load-file-name)))
(when-let* ((dir (getenv "EMACS_PACKAGE_DIR")))
  (setq package-user-dir (expand-file-name dir)))
(package-initialize)
(add-to-list 'load-path harqin-test-root)
(when (boundp 'treesit-extra-load-path)
  (let ((dir (or (getenv "HARQIN_TREESIT_DIR")
                 (expand-file-name "../tree-sitter" package-user-dir))))
    (when (file-directory-p dir)
      (add-to-list 'treesit-extra-load-path dir))))

(require 'herdrel)
(require 'ghostel)
;; Tests must never offer to install or rebuild a terminal module.
(setq ghostel-module-auto-install nil)

;; A minimal example layout.  Neither the leader nor the insert shortcut
;; should be provided by Harqin or require a particular user configuration.
(when (require 'meow nil t)
  (setf (alist-get ?h meow-keypad-start-keys nil t) nil
        (alist-get 'leader meow-keymap-alist) (make-sparse-keymap))
  (meow-leader-define-key '("h" . herdrel-menu))
  (meow-motion-define-key '("j" . meow-next) '("k" . meow-prev))
  (meow-normal-define-key '("i" . meow-insert) '("v" . meow-visit)
                          '("j" . meow-next) '("k" . meow-prev))
  (add-to-list 'meow-mode-state-list '(ghostel-mode . insert))
  (add-to-list 'meow-mode-state-list '(herdrel-agents-mode . motion))
  (meow-global-mode 1))

(define-minor-mode harqin-test-menu-mode
  "Give one test buffer a user-defined Herdrel shortcut."
  :keymap (define-keymap "C-c t" #'herdrel-menu))

(defun harqin-test-menu (keys)
  "Open a Herdrel menu with or without Meow and press KEYS."
  (if (featurep 'meow)
      (execute-kbd-macro (kbd (concat "SPC h " keys)))
    (call-interactively #'herdrel-menu)
    (execute-kbd-macro (kbd keys))))

(require 'harqin)
(setq harqin-open-at-startup nil
      harqin-enable-meow (featurep 'meow)
      harqin-transcript-renderer 'auto
      harqin-enable-icons t)
(harqin-global-mode 1)

(provide 'harqin-test-helper)
;;; test-helper.el ends here
