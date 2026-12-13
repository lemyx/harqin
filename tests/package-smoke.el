;;; package-smoke.el --- Clean installation checks -*- lexical-binding: t; no-byte-compile: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'package)
(require 'ert)
(require 'ert-x)
(setq package-user-dir (getenv "EMACS_PACKAGE_DIR"))
(package-initialize)
(require 'herdrel)

(ert-deftest harqin-package-smoke ()
  "Exercise the compiled package without loading a user's configuration."
  (let ((binding (global-key-binding (kbd "C-c H")))
        (previous (copy-tree (transient-get-suffix 'herdrel-menu 'herdrel-prev)))
        (attention (copy-tree (transient-get-suffix 'herdrel-menu 'herdrel-next-attention))))
    (require 'harqin)
    (should-not (featurep 'meow))
    (should-not (featurep 'markdown-ts-appear))
    (should-not (memq #'harqin--startup emacs-startup-hook))
    (should-not (advice-member-p #'harqin--active-decoration 'herdrel-agents--render))
    (should (equal previous (transient-get-suffix 'herdrel-menu 'herdrel-prev)))
    (let ((harqin-open-at-startup t) (harqin-enable-icons nil)
          (harqin-transcript-renderer 'plain))
      (unwind-protect
          (progn
            (harqin-global-mode 1)
            (harqin-global-mode 1)
            (should (memq #'harqin--startup emacs-startup-hook))
            (should (equal (transient-get-suffix 'herdrel-menu "H")
                           (transient-get-suffix 'herdrel-menu 'harqin-home)))
            (should (equal binding (global-key-binding (kbd "C-c H"))))
            (should (file-readable-p harqin--script))
            (should (file-readable-p (expand-file-name "icons/openai.svg" harqin--package-directory)))
            (should (equal "Codex" (harqin-agent-label "openai" "Codex")))
            (ert-with-temp-directory dir
              (let ((process-environment (copy-sequence process-environment)))
                (setenv "XDG_DATA_HOME" dir)
                (should (plist-member (harqin--call "dashboard" "") :rows))))
            (with-temp-buffer
              (harqin-home-mode)
              (should (eq (key-binding "j") 'harqin--next-session))
              (should (eq (key-binding "k") 'harqin--previous-session))
              (harqin--prepare-reader)
              (should (derived-mode-p 'special-mode))))
        (harqin-global-mode -1))
      (should-not (memq #'harqin--startup emacs-startup-hook))
      (should-not (advice-member-p #'harqin--active-decoration 'herdrel-agents--render))
      (should-error (transient-get-suffix 'herdrel-menu 'harqin-home))
      (should (equal previous (transient-get-suffix 'herdrel-menu 'herdrel-prev)))
      (should (equal attention (transient-get-suffix 'herdrel-menu 'herdrel-next-attention)))
      (should (equal binding (global-key-binding (kbd "C-c H")))))))
