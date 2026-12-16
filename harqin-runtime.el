;;; harqin-runtime.el --- Terminal operations for Harqin -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Keep Core transport, terminal identity and agent status here.  Passive
;; reads never start a server.  The views still use native Herdrel commands,
;; keymaps and folding state, and History owns native conversation IDs.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'herdrel)

(defun harqin--runtime-connection ()
  "Report connection state separately from agent activity.
Herdrel runs its disconnect hook before scheduling the first retry.
The previous snapshot survives unexpected loss until reconnection."
  (cond ((herdrel-connected-p) 'online)
        (herdrel--manual-disconnect 'manual)
        ((or herdrel--reconnect-timer (and herdrel-auto-reconnect herdrel--state))
         'retrying)
        (t 'offline)))

(defun harqin--runtime-reconnect ()
  "Try now without losing a pending automatic retry if the attempt fails."
  (let ((retrying (eq (harqin--runtime-connection) 'retrying)))
    (unwind-protect
        (herdrel-ensure-connected)
      ;; Connecting cancels Herdrel's timer even when the request fails.
      (when (and retrying (not (herdrel-connected-p)))
        (herdrel--schedule-reconnect)))))

(defun harqin--runtime-terminals (live)
  "Read cached records in snapshot order, optionally restricting to LIVE ones."
  (if (fboundp 'herdrel-terminals)
      (herdrel-terminals :live live)
    (when herdrel--state (herdrel-state-terminals-list herdrel--state live))))

(defun harqin--runtime-rename (address name)
  "Write NAME to ADDRESS using the field API when available."
  (if (fboundp 'herdrel-terminal-set-field)
      (herdrel-terminal-set-field address 'name name)
    (herdrel-rename-terminal address name)))

(defun harqin--runtime-terminal (address)
  "Look up ADDRESS in the last Core snapshot, without connecting."
  (when address
    (if (fboundp 'herdrel-terminals)
        (car (herdrel-terminals :address address))
      (when herdrel--state (herdrel-state-terminal herdrel--state address)))))

(defun harqin--runtime-current (address)
  "Return the current record for ADDRESS only with an active subscription."
  (and (herdrel-connected-p) (harqin--runtime-terminal address)))

(defun harqin--runtime-screen-key (rec)
  "Identify REC within one connection, rejecting stale terminal addresses."
  (let* ((address (plist-get rec :address))
         (current (harqin--runtime-current address)))
    (when (and current (harqin--same-terminal-p rec current))
      (list herdrel--conn address (plist-get rec :identity) (plist-get rec :pid)
            (plist-get rec :created_ms) (plist-get rec :state)))))

(defun harqin--runtime-read-screen (address callback)
  "Request only ADDRESS's screen and call CALLBACK with plain text or nil.
Never attach, scroll through application history, or retry a failed read."
  (let ((fail (lambda (&rest _) (funcall callback nil))))
    (condition-case nil
        (herdrel-rpc-async-request
         herdrel--conn 'terminal.read (list :terminal address :lines 0)
         :timeout 3 :timeout-fn fail :error-fn fail
         :success-fn (lambda (result)
                       (let ((text (plist-get result :text)))
                         (funcall callback (and (stringp text)
                                                (substring-no-properties text))))))
      (error (funcall fail)))))

(defun harqin--runtime-find-local (predicate)
  "Find a local live record matching PREDICATE after explicit connection."
  (seq-find (lambda (rec)
              (and (not (herdrel-address-machine (plist-get rec :address)))
                   (funcall predicate rec)))
            (harqin--runtime-terminals t)))

(defun harqin--runtime-open (address &optional same-window)
  "Attach to ADDRESS, optionally in the SAME-WINDOW."
  (if same-window
      (herdrel-open-terminal address :display-action '((display-buffer-same-window)))
    (herdrel-open-terminal address)))

(defun harqin--runtime-active-records ()
  "Collect records for the native overview filters, or nil offline."
  (when (herdrel-connected-p)
    (seq-filter (lambda (rec)
                  (herdrel-agents--agent-p rec herdrel-agents--show-all
                                           herdrel-agents--show-finished))
                (harqin--runtime-terminals (not herdrel-agents--show-finished)))))

(defun harqin--runtime-groups (records now)
  "Group RECORDS at NOW using Herdrel's priority and helper relationships."
  (herdrel-agents--build-groups records now :grouping herdrel-agents--sort
                               :include-all herdrel-agents--show-all
                               :include-finished herdrel-agents--show-finished))

(defun harqin--runtime-status (rec)
  "Map Herdrel's public status word to Harqin's Active and Sidebar fields."
  (pcase (if (equal (plist-get rec :state) "finished")
             'finished
           (herdrel-terminal-status-word rec))
    ('finished '(:state "finished" :status-label "Finished" :status-face herdrel-status-idle))
    ((or "blocked" "error")
     '(:state "blocked" :status-label "Needs you" :status-face herdrel-status-blocked))
    ("done" '(:state "done" :status-label "Done" :status-face herdrel-status-done))
    ("working" '(:state "working" :status-label "Working" :status-face herdrel-status-working))
    (_ '(:state "idle" :status-label "Idle" :status-face herdrel-status-idle))))

(defun harqin--runtime-duration (rec now)
  "Show the native duration for REC at NOW when the formatter is available."
  (if (fboundp 'herdrel-agents--status-duration)
      (herdrel-agents--status-duration rec now)
    ""))

(defun harqin--runtime-each-buffer (function)
  "Call FUNCTION with each attached buffer and its current record."
  (when (herdrel-connected-p)
    (maphash (lambda (address buffer)
               (when-let* (((buffer-live-p buffer))
                           (rec (harqin--runtime-terminal address)))
                 (funcall function buffer rec)))
             herdrel--buffers)))

(defun harqin--runtime-core-id ()
  "Return the Core identity used to guard deferred operations."
  herdrel--core-id)

(defun harqin--connect-running-core ()
  "Subscribe to an existing local Core. History also works offline."
  (condition-case err
      (progn
        (require 'herdrel)
        ;; Leave reconnect timing and the saved target to Herdrel.  A
        ;; manual disconnect must also survive opening History or Sidebar.
        (when (and (eq (harqin--runtime-connection) 'offline) (not herdrel--state))
          (when (zerop (call-process (herdrel-transport-find-hc) nil nil nil
                                     "server" "status" "--json"))
            (herdrel-ensure-connected))))
    (error (message "Harqin Active unavailable · %s" (error-message-string err)))))

(defun harqin--terminal-instance (rec)
  "Snapshot the fields identifying REC independently of its changing status."
  (list (plist-get rec :address) (plist-get rec :identity)
        (plist-get rec :pid) (plist-get rec :created_ms)))

(defun harqin--same-terminal-p (old current)
  "Reject reused addresses, including reuse of a PID by a newer process."
  (equal (harqin--terminal-instance old) (harqin--terminal-instance current)))

(defun harqin--cli-name (rec)
  "Recognize local CLI launches before their first Core status report."
  (let ((name (herdrel-terminal-field rec 'agent)))
    (seq-some
     (lambda (program)
       (when (stringp program)
         (pcase (downcase (file-name-nondirectory program))
           ("codex" "codex") ((or "agy" "antigravity") "agy")
           ((or "claude" "claude-code" "claude code") "claude")
           ((or "kiro" "kiro-cli") "kiro"))))
     (list name (plist-get rec :template) (herdrel-terminal-field rec 'process)
           (car (append (plist-get rec :argv) nil))))))

(defun harqin--live-agent (rec)
  (or (harqin--cli-name rec)
      (and (herdrel-agents--agent-p rec)
           (or (plist-get rec :template) (herdrel-terminal-field rec 'agent)))))

(defun harqin--live-records ()
  (when (and (featurep 'herdrel-ui) (herdrel-connected-p))
    (seq-filter #'harqin--live-agent (harqin--runtime-terminals t))))

(defun harqin--local-terminal-p ()
  "Return non-nil for the attached local Herdrel terminal in this buffer."
  (and (derived-mode-p 'ghostel-mode)
       (bound-and-true-p herdrel-vt--address)
       (bound-and-true-p herdrel-vt--conn)
       (eq herdrel-vt--conn herdrel--conn)
       (herdrel-connected-p)
       (not (herdrel-address-machine herdrel-vt--address))))

(defun harqin--set-terminal-project (address id)
  "Store the stable project ID on ADDRESS, or clear the label for nil."
  (herdrel--rpc 'terminal.label
                (list :terminal address :labels (list :herdrel.home-project (or id "")))))

(defun harqin--create-terminal (project &rest args)
  "Start a terminal with ARGS and record its logical PROJECT in Core.
The stable ID lets the indexer inherit the project once a new CLI
publishes its session ID.  A labeling failure must never rerun the CLI."
  (let ((terminal (apply #'herdrel-create-terminal args)))
    (when (and project (stringp (car-safe terminal)) (bufferp (cdr terminal)))
      (condition-case err
          (harqin--set-terminal-project (car terminal) project)
        (error (message "Terminal opened, could not save project · %s"
                        (error-message-string err)))))
    terminal))

(defvar-local harqin--draft-target nil
  "Original terminal key for a Harqin draft, or `unverified' until rebound.")

(defun harqin--draft-key (address)
  "Snapshot ADDRESS without retaining the mutable terminal record."
  (let* ((rec (harqin--runtime-current address))
         (pid (plist-get rec :pid))
         (id (plist-get rec :identity))
         (created (plist-get rec :created_ms)))
    (when (and herdrel--conn herdrel--core-id address
               (equal address (plist-get rec :address))
               (equal (plist-get rec :state) "live")
               (integerp pid) (> pid 0)
               (or (and (stringp id) (not (string-empty-p id)))
                   (and (integerp created) (> created 0))))
      (list herdrel--conn herdrel--core-id (harqin--terminal-instance rec)))))

(defun harqin--check-draft-target ()
  "Refuse delivery to a stale target, leaving the editable draft intact."
  (when harqin--draft-target
    (let ((now (harqin--draft-key herdrel-compose--target)))
      (unless (and now (eq (car now) (car-safe harqin--draft-target))
                   (equal now harqin--draft-target))
        (user-error "Draft not sent. Check the terminal and reselect it with C-c C-t")))))

(defun harqin--rebind-draft-target (address)
  "Capture a new key only after an explicit Compose change to ADDRESS."
  (when harqin--draft-target
    (setq harqin--draft-target (or (harqin--draft-key address) 'unverified))))

(defun harqin--release-draft ()
  "Remove temporary Compose advice when the last Harqin draft closes."
  (setq harqin--draft-target nil)
  (unless (seq-some (lambda (buf) (buffer-local-value 'harqin--draft-target buf))
                    (buffer-list))
    (advice-remove 'herdrel-compose-send #'harqin--check-draft-target)
    (advice-remove 'herdrel-compose-change-target #'harqin--rebind-draft-target)))

(defun harqin--open-context-draft (compose address task)
  "Snapshot ADDRESS before COMPOSE opens TASK for editing.
Keep guarding the draft even if Harqin global mode is later disabled."
  (let* ((key (harqin--draft-key address))
         (draft (funcall compose address task)))
    (with-current-buffer draft
      ;; Reserve a separate buffer so reopening native Compose cannot reset
      ;; the mode and its local protection while the draft is still pending.
      (rename-buffer (format "*Harqin review: %s*" address) t)
      (setq-local harqin--draft-target (or key 'unverified))
      (add-hook 'kill-buffer-hook #'harqin--release-draft nil t)
      (add-hook 'change-major-mode-hook #'harqin--release-draft nil t)
      (advice-add 'herdrel-compose-send :before #'harqin--check-draft-target)
      (advice-add 'herdrel-compose-change-target :after #'harqin--rebind-draft-target))))

(defun harqin--context-starting-p (err)
  "Recognize only Core's explicit refusal before any text was entered."
  (let ((data (alist-get 'jsonrpc-error-data (cdr err))))
    (and (equal (alist-get 'jsonrpc-error-code (cdr err)) -32000)
         (equal (plist-get data :kind) "unavailable")
         (string-match-p "still starting" (or (alist-get 'jsonrpc-error-message (cdr err)) ""))
         (string-prefix-p "nothing was typed" (or (plist-get data :hint) "")))))

(defun harqin--send-context (terminal task)
  "Send TASK to TERMINAL.  Retry one confirmed startup refusal, never a timeout."
  (pcase-let* ((`(,address . ,buffer) terminal)
               (connection herdrel--conn)
               (record (harqin--runtime-terminal address))
               (instance (and (plist-get record :identity) (plist-get record :pid)
                              (harqin--terminal-instance record)))
               (retry t))
    (catch 'done
      (while t
        (condition-case err
            (throw 'done (herdrel-send-text address task))
          (jsonrpc-error
           (unless (harqin--context-starting-p err)
             (user-error "Context delivery to %s unconfirmed. Check the terminal before retrying (%s)"
                         address (or (alist-get 'jsonrpc-error-message (cdr err)) "RPC failure")))
           ;; Never force input through a login, trust prompt, or user draft.
           (unless (and retry instance (sit-for 0.5)
                        (eq connection herdrel--conn) (herdrel-connected-p)
                        (buffer-live-p buffer)
                        (with-current-buffer buffer
                          (and (eq herdrel-vt--conn connection)
                               (equal herdrel-vt--address address)
                               (not herdrel-vt--last-user-input-time)))
                        (let ((now (harqin--runtime-terminal address)))
                          (and (equal (plist-get now :state) "live")
                               (equal (harqin--terminal-instance now) instance))))
             (user-error "Context not sent. Check %s for startup or authorization prompts" address))
           (setq retry nil)))))))

(provide 'harqin-runtime)
;;; harqin-runtime.el ends here
