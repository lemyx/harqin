;;; harqin-meow.el --- Meow navigation in Herdrel terminals -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Part of Harqin, a local coding agent dashboard for Emacs.

;;; Code:

(require 'cl-lib)
(require 'harqin-core)
(require 'herdrel-session)

;; The main package loads this module only when Meow is available.
;; Keep byte-compilation independent of optional packages.
(defvar meow-mode-state-list)
(defvar meow-cursor-type-normal)
(defvar meow-cursor-type-insert)
(declare-function meow-mode "meow-core" (&optional arg))
(declare-function meow-insert-mode-p "meow-util" ())
(declare-function meow-normal-mode-p "meow-util" ())
(declare-function meow-prev "meow-command" (arg))
(declare-function meow-next "meow-command" (arg))
(declare-function ghostel--mouse-tracking-p "ghostel-module")
(declare-function ghostel--mouse-event "ghostel-module")

;;; Terminal input and navigation

(defvar-local harqin--selection-copy-mode nil
  "Non-nil when Harqin entered Ghostel copy mode for a selection.")

(defun harqin-read-terminal ()
  "Keep output streaming while Meow handles navigation."
  (setq harqin--selection-copy-mode nil)
  (unless (eq ghostel--input-mode 'emacs)
    (let ((inhibit-message t))
      (ghostel-emacs-mode)))
  ;; Ghostel sets its own cursor when entering and leaving read-only mode.
  (setq-local cursor-type meow-cursor-type-normal))

(defun harqin--release-selection ()
  "Resume display only for a selection frozen by Harqin."
  (when harqin--selection-copy-mode
    (setq harqin--selection-copy-mode nil)
    (when (eq ghostel--input-mode 'copy)
      (harqin-read-terminal))))

(defun harqin--sync-selection ()
  "Protect a nonempty normal-state region from Ghostel repaints."
  ;; Mark activation catches mouse selections.  A keyboard selection may
  ;; only become nonempty on a subsequent motion command.
  (unless (eq ghostel--input-mode 'copy)
    (setq harqin--selection-copy-mode nil))
  (if (and (bound-and-true-p meow-mode) (meow-normal-mode-p)
           (use-region-p) (/= (point) (mark)))
      (when (eq ghostel--input-mode 'emacs)
        (let ((inhibit-message t))
          (save-excursion (ghostel-copy-mode)))
        (setq harqin--selection-copy-mode t)
        (setq-local cursor-type meow-cursor-type-normal))
    (harqin--release-selection)))

(defun harqin--selection-after-command ()
  "End automatic copy mode even if the copy command kept the mark."
  (when (and harqin--selection-copy-mode
             (eq this-command 'ghostel-readonly-copy))
    (deactivate-mark))
  (harqin--sync-selection))

(defun harqin-type-in-terminal ()
  "Resume terminal input when entering Meow insert state."
  (harqin--release-selection)
  (unless (bound-and-true-p herdrel-vt--observe-p)
    (ghostel-semi-char-mode)
    (setq-local cursor-type meow-cursor-type-insert)))

(defvar-local harqin--terminal-settings nil
  "Original Ghostel mode and local settings changed by Harqin.")

(defvar harqin--scroll-buffer nil
  "Buffer synchronously sending a native Codex scroll event.")

(defvar harqin--wheel-buffer nil
  "Buffer currently forwarding a physical wheel event to Codex.")

(defun harqin-allow-input-p (input)
  "Guard bridge INPUT, including file drops, while reading a terminal.
Ghostel sends synchronous terminal replies and user input through the
same callback.  Never let a reply in one terminal unlock another."
  (and (not herdrel-vt--observe-p)
       (or (not (bound-and-true-p meow-mode))
           (meow-insert-mode-p)
           (and (stringp input)
                (or (eq herdrel-vt--reply-buffer (current-buffer))
                    (eq harqin--scroll-buffer (current-buffer))
                    ;; Only SGR wheel presses, even if a nested callback
                    ;; tries to send other input during event processing.
                    (and (eq harqin--wheel-buffer (current-buffer))
                         (string-match-p
                          (rx bos "\e[<" (or "64" "65") ";" (+ digit) ";" (+ digit) "M" eos)
                          input)))))))

(defun harqin-focus-input (window)
  "Show the live terminal cursor when WINDOW enters this Herdrel buffer."
  (when (and (eq (window-buffer window) (current-buffer))
             (eq window (selected-window))
             (not (bound-and-true-p herdrel-vt--observe-p))
             (not (eq ghostel--input-mode 'copy)))
    ;; A new attachment can precede the first render.  Follow once, then
    ;; leave normal-mode navigation and scrollback to Ghostel.
    (if (ghostel-cursor-point)
        (progn
          (remove-hook 'pre-redisplay-functions #'harqin-focus-input t)
          (ghostel--anchor-window window t))
      (add-hook 'pre-redisplay-functions #'harqin-focus-input nil t))))

(defun harqin--codex-viewport-p ()
  "Return non-nil for a writable local Codex viewport in normal state."
  (and (meow-normal-mode-p)
       (eq ghostel--input-mode 'emacs)
       (not (region-active-p))
       (ghostel-alt-screen-p)
       (featurep 'herdrel-ui)
       (harqin--local-terminal-p)
       (herdrel-vt--active-transport)
       (let ((rec (harqin--runtime-current herdrel-vt--address)))
         (and (equal (plist-get rec :state) "live")
              (equal (harqin--cli-name rec) "codex")))))

(defun harqin--forward-wheel (forward event button)
  "Let Ghostel FORWARD wheel EVENT as BUTTON through the normal-state guard.
Ghostel has already switched to the event's buffer.  Keep its coordinates,
trackpad accumulation and fallback to local Emacs scrolling."
  (let ((harqin--wheel-buffer
         (and event (memq button '(4 5)) harqin--terminal-settings
              (harqin--codex-viewport-p) (current-buffer))))
    (funcall forward event button)))

(defun harqin-scroll-codex (motion)
  "Handle MOTION in a live fullscreen Codex viewport, or return nil.
Codex owns its alternate-screen history.  Arrow keys recall prompts and
Escape can cancel a running turn, so use wheel ticks and Ctrl-Home/End instead."
  (when (harqin--codex-viewport-p)
    ;; Let Ghostel encode these events and call its existing :send bridge.
    (let ((harqin--scroll-buffer (current-buffer)))
      (pcase motion
        ('page-up   (ghostel--send-encoded "prior" "") t)
        ('page-down (ghostel--send-encoded "next" "") t)
        ('top       (ghostel--send-encoded "home" "ctrl") t)
        ('bottom    (ghostel--send-encoded "end" "ctrl") t)
        ((or 'up 'down)
         ;; Aim inside the conversation, clear of Codex's own left rail
         ;; and footer.  Use terminal cells even after a window resize.
         (when-let* (((ghostel--mouse-tracking-p ghostel--term))
                     (size (ghostel-terminal-size)))
           (ghostel--mouse-event ghostel--term 0 (if (eq motion 'up) 4 5)
                                 (/ (cdr size) 2) (/ (* 2 (car size)) 3) 0)
           t))))))

(defun harqin-previous-page ()
  "Read one page of older terminal output."
  (interactive)
  (unless (harqin-scroll-codex 'page-up)
    (call-interactively #'scroll-down-command)))

(defun harqin-next-page ()
  "Read one page of newer terminal output."
  (interactive)
  (unless (harqin-scroll-codex 'page-down)
    (call-interactively #'scroll-up-command)))

(defun harqin-previous-line ()
  "Read one line of older terminal output."
  (interactive)
  (unless (harqin-scroll-codex 'up)
    (setq this-command #'previous-line)
    (call-interactively #'previous-line)))

(defun harqin-next-line ()
  "Read one line of newer terminal output."
  (interactive)
  (unless (harqin-scroll-codex 'down)
    (setq this-command #'next-line)
    (call-interactively #'next-line)))

(defun harqin-beginning-of-output ()
  "Jump to the oldest available terminal output in Meow normal state."
  (interactive)
  (harqin-scroll-codex 'top)
  (goto-char (point-min)))

(defun harqin-return-to-input ()
  "Return to the live prompt without leaving Meow normal state."
  (interactive)
  (deactivate-mark)
  (when (eq ghostel--input-mode 'copy) (harqin-read-terminal))
  (harqin-scroll-codex 'bottom)
  (ghostel--anchor-window (selected-window) t))

(defvar-keymap harqin-normal-navigation-map
  "M-v" #'harqin-previous-page
  "C-v" #'harqin-next-page
  "M-<" #'harqin-beginning-of-output
  "M->" #'harqin-return-to-input
  ;; Use the Meow commands so region expansion and C-p/C-n share a path.
  "k" #'meow-prev
  "j" #'meow-next
  "C-p" #'harqin-previous-line
  "C-n" #'harqin-next-line)

(defvar harqin-normal-navigation-alist
  `((meow-normal-mode . ,harqin-normal-navigation-map)))

(defun harqin-install-navigation ()
  "Install normal-state navigation only in the current Herdrel terminal."
  (make-local-variable 'emulation-mode-map-alists)
  (cl-pushnew 'harqin-normal-navigation-alist emulation-mode-map-alists))

(defconst harqin--terminal-state-rule (cons 'ghostel-mode 'normal)
  "Locally prefer the normal state when Meow is reinitialized.")

(defconst harqin--terminal-hooks
  '((meow-insert-enter-hook . harqin-type-in-terminal)
    (meow-insert-exit-hook . harqin-read-terminal)
    (activate-mark-hook . harqin--sync-selection)
    (post-command-hook . harqin--selection-after-command)
    (deactivate-mark-hook . harqin--release-selection)
    (window-buffer-change-functions . harqin-focus-input)
    (window-selection-change-functions . harqin-focus-input)))

(defun harqin--install-terminal ()
  "Install local hooks without selecting this terminal or switching Meow states."
  (unless harqin--terminal-settings
    (setq harqin--terminal-settings
          (cons ghostel--input-mode
                (mapcar (lambda (var)
                          (list var (local-variable-p var) (symbol-value var)))
                        '(meow-mode-state-list ghostel-readonly-fast-exit
                          herdrel-vt-hide-cursor-while-streaming
                          ghostel-ignore-cursor-change cursor-type
                          emulation-mode-map-alists))))
    (setq-local meow-mode-state-list (cons harqin--terminal-state-rule meow-mode-state-list)
                ghostel-readonly-fast-exit nil
                herdrel-vt-hide-cursor-while-streaming nil
                ghostel-ignore-cursor-change t)
    (harqin-install-navigation)
    (dolist (hook harqin--terminal-hooks)
      (add-hook (car hook) (cdr hook) nil t)))
  ;; Each attach can replace the :send and :send-files callbacks.  An
  ;; observer has neither.  Installing a callback there would make Ghostel
  ;; treat a read-only attachment as writable.
  (dolist (slot '(ghostel--pty-out-function ghostel--send-files-function))
    (when (symbol-value slot)
      (add-function :before-while (local slot) #'harqin-allow-input-p))))

(defun harqin--uninstall-terminal ()
  "Release the current terminal without detaching its Core stream."
  (when harqin--terminal-settings
    (dolist (slot '(ghostel--pty-out-function ghostel--send-files-function))
      (when (symbol-value slot)
        (remove-function (local slot) #'harqin-allow-input-p)))
    (remove-hook 'pre-redisplay-functions #'harqin-focus-input t)
    (dolist (hook harqin--terminal-hooks)
      (remove-hook (car hook) (cdr hook) t))
    (harqin--release-selection)
    (when (and (eq ghostel--input-mode 'emacs) (not herdrel-vt--observe-p))
      (pcase (car harqin--terminal-settings)
        ('semi-char (ghostel-semi-char-mode))
        ('char (ghostel-char-mode))))
    ;; Do not drop other packages' bindings added during the session.
    (dolist (setting (cdr harqin--terminal-settings))
      (pcase-let* ((`(,var ,local ,original) setting)
                   (value (pcase var
                            ('emulation-mode-map-alists
                             (remq 'harqin-normal-navigation-alist emulation-mode-map-alists))
                            ('meow-mode-state-list
                             (remq harqin--terminal-state-rule meow-mode-state-list))
                            (_ original))))
        (if (or local (not (equal value original)))
            (set var value)
          (kill-local-variable var))))
    (kill-local-variable 'harqin--terminal-settings)))

(defun harqin-terminal-normal-state (buffer)
  "Use Meow normal state when Herdrel attaches or selects BUFFER."
  (with-current-buffer buffer
    (when (and (derived-mode-p 'ghostel-mode) (bound-and-true-p meow-global-mode))
      (harqin--install-terminal)
      (unless (and (bound-and-true-p meow-mode) (meow-normal-mode-p))
        (meow-mode 1))
      (unless (eq ghostel--input-mode 'copy)
        (harqin-read-terminal))
      (harqin-focus-input (selected-window))))
  buffer)

(defun harqin--meow-sync-terminals ()
  "Apply Meow integration to existing attachments, preserving point and state."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (and (derived-mode-p 'ghostel-mode) herdrel-vt--address)
        (if (bound-and-true-p meow-global-mode)
            (harqin--install-terminal)
          (harqin--uninstall-terminal))))))

(defvar harqin--meow-rules nil
  "Major mode rules installed by Harqin, by identity.")

(defun harqin--meow-enable ()
  "Enable Harqin's optional Meow integrations."
  (dolist (mode '(harqin-home-mode harqin-sidebar-mode harqin-transcript-mode))
    (unless (assq mode (default-value 'meow-mode-state-list))
      (let ((rule (cons mode 'motion)))
        (push rule harqin--meow-rules)
        (push rule (default-value 'meow-mode-state-list)))))
  (advice-add 'ghostel--forward-scroll-event :around #'harqin--forward-wheel)
  ;; Reconnects can attach without opening a window.  Switching to an
  ;; existing terminal can open a window without attaching again.
  (advice-add 'herdrel-vt-attach :filter-return #'harqin-terminal-normal-state)
  (advice-add 'herdrel-open-terminal :filter-return #'harqin-terminal-normal-state)
  (add-hook 'meow-global-mode-hook #'harqin--meow-sync-terminals)
  (harqin--meow-sync-terminals))

(defun harqin--meow-disable ()
  "Remove Harqin's Meow hooks, navigation maps and state overrides."
  (remove-hook 'meow-global-mode-hook #'harqin--meow-sync-terminals)
  (advice-remove 'ghostel--forward-scroll-event #'harqin--forward-wheel)
  (advice-remove 'herdrel-vt-attach #'harqin-terminal-normal-state)
  (advice-remove 'herdrel-open-terminal #'harqin-terminal-normal-state)
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (harqin--uninstall-terminal)))
  (dolist (rule harqin--meow-rules)
    (setq-default meow-mode-state-list (remq rule (default-value 'meow-mode-state-list))))
  (setq harqin--meow-rules nil))

(provide 'harqin-meow)
;;; harqin-meow.el ends here
