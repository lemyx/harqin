;;; harqin-input-tests.el --- Check Meow and Ghostel input -*- lexical-binding: t; no-byte-compile: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; emacs -Q --batch -l tests/harqin-input-tests.el -f ert-run-tests-batch-and-exit
(require 'harqin-test-helper (expand-file-name "test-helper" (file-name-directory load-file-name)))

(ert-deftest harqin-test-agent-logos-in-menu-and-prompt ()
  "Check rendered Transient labels, the echo prompt and text-only fallback."
  (let (menu prompt)
    (unwind-protect
        (cl-letf (((symbol-function 'message)
                   (lambda (fmt &rest args)
                     (when (equal fmt "%s") (setq prompt (car args))))))
          (harqin-start-agent-menu)
          (should (transient-active-prefix 'harqin-start-agent-menu))
          (setq menu (with-current-buffer transient--buffer (buffer-string))))
      (when (transient-active-prefix) (execute-kbd-macro (kbd "C-q"))))
    (dolist (entry '(("g" "Antigravity" "antigravity-color.svg")
                     ("o" "Codex" "openai.svg")
                     ("k" "Kiro" "kiro-color.svg")
                     ("a" "Claude Code" "claudecode-color.svg")))
      (pcase-let ((`(,key ,name ,file) entry))
        (should (file-readable-p (expand-file-name (concat "icons/" file)
                                                   harqin-test-root)))
        (dolist (text (list menu prompt))
          (let* ((hint (if (eq text menu) key (format "[%s]" key)))
                 (start (string-search (concat hint " ") text))
                 (pos (+ start (length hint) 1))
                 (spec (get-text-property pos 'display text)))
            (should (string-search name text pos))
            (if (and (display-images-p) (image-type-available-p 'svg))
                (progn
                  (should (equal file (file-name-nondirectory (plist-get (cdr spec) :file))))
                  (should (> (car (image-size spec t)) 0))
                  (when (equal key "o")
                    (should (equal (plist-get (get-text-property pos 'face text) :background)
                                   "white"))))
              (should-not spec))))))
    (should (equal (harqin-agent-label "missing" "Test") "Test"))))

(ert-deftest harqin-test-agent-menu-customization ()
  "Keep the requested order and shortcuts when disabling SVG labels."
  (let ((harqin-agents '(kiro codex)) (harqin-enable-icons nil))
    (should (equal (harqin-agent-items)
                   '(("k" "Kiro" harqin-kiro) ("o" "Codex" harqin-codex))))
    (should (equal (mapcar #'car (harqin-agent-items #'ignore #'identity))
                   '("k" "o")))))

(ert-deftest harqin-test-agent-menu-from-ghostel ()
  "Use the native transient in both Meow states without sending terminal input."
  (skip-unless (featurep 'meow))
  (ghostel-ensure-module)
  (save-window-excursion
    (let* (sent launched
           (buf (ghostel-make-terminal "*herdrel menu test*"
                                       :send (lambda (bytes) (push bytes sent))))
           ;; The keypad help popup waits for physical input in batch mode.
           (meow-keypad-describe-keymap-function nil))
      (unwind-protect
          (progn
            (switch-to-buffer buf)
            (harqin-terminal-normal-state buf)
            (should (eq (lookup-key (alist-get 'leader meow-keymap-alist) "h")
                        'herdrel-menu))
            (should-not (eq (global-key-binding (kbd "C-c H")) 'herdrel-menu))
            (harqin-test-menu-mode 1)
            (cl-letf (((symbol-function 'harqin-start-agent)
                       (lambda (&rest args) (push args launched))))
              (execute-kbd-macro (kbd "SPC h a C-g"))
              (should (transient-active-prefix 'herdrel-menu))
              (execute-kbd-macro (kbd "a o"))
              (should (meow-normal-mode-p))
              (execute-kbd-macro (kbd "i C-c t a k"))
              (should (meow-insert-mode-p))
              (should (equal launched '(("kiro-cli" "chat") ("codex"))))
              (should-not sent)))
        (kill-buffer buf)))))

(ert-deftest harqin-test-agent-menu-launches-in-project ()
  "Check transient dispatch and argv without starting a Core or any agents."
  (require 'herdrel)
  (let ((default-directory "/tmp/project/src/")
        (items (transient-suffixes 'harqin-start-agent-menu)))
    (cl-letf (((symbol-function 'executable-find)
               (lambda (name) (concat "/test/bin/" name)))
              ((symbol-function 'herdrel-project-root) (lambda () "/tmp/project/"))
              ((symbol-function 'herdrel-create-terminal) (lambda (&rest args) args)))
      (dolist (binding '(("a" . harqin-start-agent-menu)
                         ("K" . herdrel-project-run-agent)
                         ("D" . herdrel-duplicate)
                         ("e" . herdrel-show-events)
                         ("N" . herdrel-next-attention)
                         ("n" . herdrel-next)
                         ("M-p" . herdrel-prev)
                         ("p" . harqin-project-menu)
                         ("k" . herdrel-kill)
                         ("m" . herdrel-machines)))
        (should (equal (transient-get-suffix 'herdrel-menu (car binding))
                       (transient-get-suffix 'herdrel-menu (cdr binding)))))
      (dolist (entry '(("o" "/test/bin/codex")
                       ("k" "/test/bin/kiro-cli" "chat")
                       ("g" "/test/bin/agy")
                       ("a" "/test/bin/claude")))
        (let* ((binding (cl-find (car entry) items :key (lambda (s) (oref s key)) :test #'equal))
               (args (call-interactively (oref binding command))))
          (should (equal (plist-get args :argv) (cdr entry)))
          (should (equal (plist-get args :cwd) "/tmp/project/"))
          (should (equal (plist-get args :group) "project"))))
      (cl-letf (((symbol-function 'herdrel-project-root) #'ignore))
        (should (equal (harqin-kiro)
                       (list :argv '("/test/bin/kiro-cli" "chat")
                             :cwd default-directory :group nil)))))))

(ert-deftest harqin-test-cursor-follows-meow ()
  "Keep the Meow cursor across Ghostel mode switches and terminal redraws."
  (skip-unless (featurep 'meow))
  (ghostel-ensure-module)
  (save-window-excursion
    (let ((buf (ghostel-make-terminal "*herdrel cursor shape test*" :send #'ignore)))
      (unwind-protect
          (progn
            (switch-to-buffer buf)
            (harqin-terminal-normal-state buf)
            (should (equal cursor-type meow-cursor-type-normal))
            (execute-kbd-macro (kbd "i"))
            (should (equal cursor-type meow-cursor-type-insert))
            ;; A TUI can request a block cursor, then hide it during repaint.
            (dolist (seq '("\e[2 q" "\e[?25l" "\e[?25h"))
              (ghostel-write-output seq)
              (ghostel-force-redraw)
              (should (equal cursor-type meow-cursor-type-insert)))
            (execute-kbd-macro (kbd "<escape>"))
            (should (equal cursor-type meow-cursor-type-normal)))
        (kill-buffer buf)))))

(ert-deftest harqin-test-input-follows-meow-state ()
  "Check the actual byte stream without starting an agent or a shell."
  (skip-unless (featurep 'meow))
  (ghostel-ensure-module)
  (save-window-excursion
    (let* (sent files
           (buf (ghostel-make-terminal "*herdrel input test*"
                                       :send (lambda (bytes) (push bytes sent))
                                       :send-files (lambda (paths) (push paths files)))))
      (unwind-protect
          (progn
            (switch-to-buffer buf)
            (should (meow-insert-mode-p))
            (harqin-terminal-normal-state buf)
            (should (meow-normal-mode-p))
            (should (eq ghostel--input-mode 'emacs))
            (should buffer-read-only)
            (should (eq (key-binding " ") 'meow-keypad))
            (ghostel-send-string "x")
            (ghostel-send-key "return")
            (ghostel-paste-string "paste")
            (ghostel--dnd-send-files '("/tmp/example"))
            (should-not files)
            (should-not sent)
            (should (eq ghostel--input-mode 'emacs))
            (execute-kbd-macro (kbd "i a SPC h"))
            (ghostel--dnd-send-files '("/tmp/example"))
            (should (equal files '(("/tmp/example"))))
            (should (equal (apply #'concat (reverse sent)) "a h"))
            (execute-kbd-macro (kbd "<escape>"))
            (should (meow-normal-mode-p))
            (should (eq ghostel--input-mode 'emacs))
            (setq sent nil)
            (ghostel-paste-string "after exit")
            (should-not sent))
        (kill-buffer buf)))))

(ert-deftest harqin-test-focus-live-input-after-render ()
  "Follow the prompt above the footer on entry, then let the user roam."
  (skip-unless (featurep 'meow))
  (ghostel-ensure-module)
  (save-window-excursion
    (let ((buf (ghostel-make-terminal "*herdrel cursor test*" :size '(60 . 10)
                                      :send #'ignore)))
      (unwind-protect
          (progn
            (switch-to-buffer buf)
            (harqin-terminal-normal-state buf)
            ;; Simulate a delayed first frame with a status line below input.
            (ghostel-write-output "history\r\n> draft\r\nstatus\e[2;3H")
            (ghostel-force-redraw)
            (run-hook-with-args 'pre-redisplay-functions (selected-window))
            (should (= (point) (ghostel-cursor-point)))
            (should (= (line-number-at-pos) 2))
            (should (= (current-column) 2))
            (goto-char (point-min))
            (run-hook-with-args 'pre-redisplay-functions (selected-window))
            (should (= (point) (point-min)))
            (harqin-terminal-normal-state buf)
            (should (= (point) (ghostel-cursor-point)))
            (should (meow-normal-mode-p))
            (should buffer-read-only))
        (kill-buffer buf)))))

(ert-deftest harqin-test-meow-bridge-replies-and-reattach ()
  "Keep replies and observation isolated as the same buffer is reattached."
  (skip-unless (featurep 'meow))
  (ghostel-ensure-module)
  (save-window-excursion
    (let* (sent buf
           (conn (herdrel-rpc-make-connection
                  :name "harqin-bridge-test"
                  :send-fn (lambda (frame)
                             (let ((kind (aref frame 4)))
                               (when (memq kind (list herdrel-frame-data
                                                      herdrel-frame-automatic-input))
                                 (push (cons kind (substring frame herdrel-frame-header-size))
                                       sent)))))))
      (setf (herdrel-rpc-hello-result conn) '(:features ["automatic_input"]))
      (herdrel-transport-set-framed (herdrel-rpc--transport conn))
      (unwind-protect
          (cl-letf (((symbol-function 'herdrel-rpc-request)
                     (lambda (_conn _method _params)
                       '(:channel 42 :automatic_input t
                         :terminal (:address "t7" :rows 12 :cols 60)))))
            (setq buf (herdrel-vt-attach conn "t7"))
            (switch-to-buffer buf)
            (should (meow-normal-mode-p))
            (should (equal (ghostel-terminal-size) '(60 . 12)))
            (herdrel-vt--feed-vt-chunk "\e[6n")
            (should (equal sent (list (cons herdrel-frame-automatic-input "\e[1;1R"))))
            (should-not herdrel-vt--last-user-input-time)
            (setq sent nil)
            (let ((herdrel-vt--reply-buffer (get-buffer "*scratch*"))
                  (harqin--scroll-buffer (get-buffer "*scratch*")))
              (ghostel-send-string "blocked" t))
            (should-not sent)
            (herdrel-vt-attach conn "t7" :buffer buf :observe t)
            (should buffer-read-only)
            (should-not ghostel--pty-out-function)
            (should-not ghostel--send-files-function)
            (herdrel-vt--feed-vt-chunk "\e[6n")
            (should-not sent)
            (herdrel-vt-attach conn "t7" :buffer buf)
            (ghostel-send-string "blocked" t)
            (should-not sent)
            (execute-kbd-macro (kbd "i z"))
            (should (equal sent (list (cons herdrel-frame-data "z")))))
        (when (buffer-live-p buf) (kill-buffer buf))
        (jsonrpc-shutdown conn)))))

(ert-deftest harqin-test-codex-normal-navigation ()
  "Exercise Meow and Ghostel on an isolated, in-memory Herdrel transport."
  (require 'herdrel)
  (skip-unless (featurep 'meow))
  (ghostel-ensure-module)
  (save-window-excursion
    (let* ((buf (herdrel-vt--make-terminal "*herdrel scroll test*" 19 92))
           (sent nil)
           (herdrel--conn (herdrel-rpc-make-connection
                           :name "herdrel-scroll-test"
                           :send-fn (lambda (frame) (push frame sent))))
           (herdrel--state (herdrel-state-create :channel 1))
           (records (herdrel-state-terminals herdrel--state)))
      (unwind-protect
          (progn
            (switch-to-buffer buf)
            (setq-local herdrel-vt--address "t1" herdrel-vt--channel 7
                        herdrel-vt--conn herdrel--conn)
            (puthash "t1" '(:state "live" :status (:app "codex")) records)
            (harqin-terminal-normal-state buf)
            (ghostel-write-output
             "\e[?1049h\e[?1000h\e[?1006hresponse\r\n> draft\r\nfooter\e[2;3H")
            (ghostel-force-redraw)
            (execute-kbd-macro (kbd "M-<"))
            (should (= (point) (point-min)))
            (should (meow-normal-mode-p))
            (execute-kbd-macro (kbd "M-v C-v k C-p j C-n M->"))
            (should (meow-normal-mode-p))
            (should (= (point) (ghostel-cursor-point)))
            (should (= (line-number-at-pos) 2))
            (should (equal (reverse sent)
                           (mapcar (lambda (bytes)
                                     (herdrel-transport-encode-frame 7 herdrel-frame-data bytes))
                                   '("\e[1;5H" "\e[5~" "\e[6~"
                                     "\e[<64;2;2M" "\e[<64;2;2M"
                                     "\e[<65;2;2M" "\e[<65;2;2M" "\e[1;5F"))))
            (setq sent nil)
            (ghostel-paste-string "blocked")
            (ghostel-send-key "return")
            (should-not sent)
            (execute-kbd-macro (kbd "i j k"))
            (should (meow-insert-mode-p))
            (should-not (eq (key-binding (kbd "M-v")) 'harqin-previous-page))
            (should-not (eq (key-binding (kbd "M-<")) 'harqin-beginning-of-output))
            (should (equal (mapcar (lambda (frame) (substring frame herdrel-frame-header-size))
                                   (reverse sent)) '("j" "k")))
            (execute-kbd-macro (kbd "<escape>"))
            (setq sent nil)
            ;; Observers and other full-screen programs retain local motion.
            (setq-local herdrel-vt--observe-p t)
            (execute-kbd-macro (kbd "M-< M-> k C-n"))
            (should-not (harqin-scroll-codex 'page-up))
            (setq-local herdrel-vt--observe-p nil)
            (ghostel-write-output "\e[?1000l")
            (ghostel-force-redraw)
            (execute-kbd-macro (kbd "C-p j"))
            (should-not sent)
            (ghostel-write-output "\e[?1000h")
            (ghostel-force-redraw)
            (puthash "t1" '(:state "live" :argv ["less"]) records)
            (execute-kbd-macro (kbd "k C-n M->"))
            (should-not sent))
        (kill-buffer buf)
        (jsonrpc-shutdown herdrel--conn)))))

(ert-deftest harqin-test-normal-local-scrollback ()
  "Page over regular Ghostel scrollback and return above the footer."
  (skip-unless (featurep 'meow))
  (ghostel-ensure-module)
  (save-window-excursion
    (let* (sent
           (buf (ghostel-make-terminal "*herdrel local scroll test*" :size '(60 . 12)
                                       :send (lambda (bytes) (push bytes sent)))))
      (unwind-protect
          (progn
            (switch-to-buffer buf)
            (should-not (memq 'harqin-normal-navigation-alist emulation-mode-map-alists))
            (harqin-terminal-normal-state buf)
            (harqin-install-navigation)
            (should (= 1 (cl-count 'harqin-normal-navigation-alist emulation-mode-map-alists)))
            (ghostel-write-output
             (concat (apply #'concat (make-list 140 "line\r\n"))
                     "> draft\r\nfooter\e[1A\r\e[2C"))
            (ghostel-force-redraw)
            (execute-kbd-macro (kbd "M->"))
            (let ((start (window-start)) (line (line-number-at-pos)))
              (execute-kbd-macro (kbd "k C-p"))
              (should (= (line-number-at-pos) (- line 2)))
              (execute-kbd-macro (kbd "j C-n"))
              (should (= (line-number-at-pos) line))
              (execute-kbd-macro (kbd "M-v"))
              (should (< (window-start) start))
              (let ((older (window-start)))
                (execute-kbd-macro (kbd "C-v"))
                (should (> (window-start) older))))
            (execute-kbd-macro (kbd "M-<"))
            (should (= (point) (point-min)))
            (should (looking-at "line"))
            (execute-kbd-macro (kbd "M->"))
            (should (= (point) (ghostel-cursor-point)))
            (should (looking-at "draft"))
            (should (meow-normal-mode-p))
            (should-not sent))
        (kill-buffer buf)))))

(ert-deftest harqin-test-meow-lifecycle ()
  "Toggle Harqin on an existing attachment without leaking bindings or hooks."
  (skip-unless (featurep 'meow))
  (ghostel-ensure-module)
  (save-window-excursion
    (let ((buf (ghostel-make-terminal "*harqin lifecycle test*" :send #'ignore)))
      (unwind-protect
          (progn
            (switch-to-buffer buf)
            (setq-local herdrel-vt--address "t1")
            (harqin--meow-enable)
            (harqin--meow-enable)
            (should (meow-insert-mode-p))
            (should (= 1 (cl-count 'harqin-normal-navigation-alist emulation-mode-map-alists)))
            (harqin-terminal-normal-state buf)
            (should (meow-normal-mode-p))
            (harqin--meow-disable)
            (should-not (memq 'harqin-normal-navigation-alist emulation-mode-map-alists))
            (should-not (memq #'harqin-read-terminal meow-insert-exit-hook))
            (should (eq ghostel--pty-out-function #'ignore))
            (should (eq ghostel--input-mode 'semi-char)))
        (kill-buffer buf)
        (harqin--meow-enable)))))

;;; harqin-input-tests.el ends here
