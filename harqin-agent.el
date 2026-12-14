;;; harqin-agent.el --- Launch, resume and transfer sessions -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Part of Harqin, a local coding agent dashboard for Emacs.

;;; Code:

(require 'harqin-core)
(require 'harqin-history)
(require 'harqin-transcript)

(declare-function harqin--icon "harqin-dashboard" (row))
(declare-function harqin--terminal-project "harqin-dashboard" (rec))

;;; Agent launcher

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

(defun harqin--launch-argv (spec program args)
  "Apply the launch policy for SPEC to PROGRAM and ARGS only at startup."
  (cons program
        (if (and spec (or (eq harqin-yolo-agents t)
                          (memq (intern (car spec)) harqin-yolo-agents)))
            (append args (list (nth 4 spec)))
          args)))

(defun harqin-start-agent (program &rest args)
  "Run PROGRAM with ARGS in the chosen workspace or local editing project.
Exact built-in launch commands follow `harqin-yolo-agents'."
  (when (file-remote-p default-directory)
    (user-error "Open a local directory to start %s" program))
  (require 'herdrel)
  (let* ((executable (or (executable-find program)
                         (user-error "Cannot find %s in Emacs exec-path" program)))
         ;; Only modify known menu commands, never arbitrary user arguments.
         (spec (cl-find (cons program args) harqin--launchers
                        :key (lambda (entry) (nth 2 entry)) :test #'equal))
         (context (transient-scope 'harqin-start-agent-menu))
         (root (unless context (herdrel-project-root))))
    (harqin--create-terminal (plist-get context :id)
                           :argv (harqin--launch-argv spec executable args)
                           :cwd (if context (harqin--start-directory context)
                                  (or root default-directory))
                           :group (or (plist-get context :name)
                                      (when root (herdrel-project-name root))))))

(defun harqin-codex ()
  "Start Codex in Herdrel."
  (interactive)
  (harqin-start-agent "codex"))

(defun harqin-kiro ()
  "Start Kiro CLI in Herdrel."
  (interactive)
  (harqin-start-agent "kiro-cli" "chat"))

(defun harqin-antigravity ()
  "Start Antigravity CLI in Herdrel."
  (interactive)
  (harqin-start-agent "agy"))

(defun harqin-claude-code ()
  "Start Claude Code in Herdrel."
  (interactive)
  (harqin-start-agent "claude"))

(defun harqin-agent-label (icon name &optional face)
  "Prefix NAME with ICON, a bundled icon name or an absolute SVG path.
Optionally display the icon on a padded FACE."
  (let* ((file (if (file-name-absolute-p icon) icon
                 (expand-file-name (format "icons/%s.svg" icon)
                                   harqin--package-directory)))
         (margin (if face 1 0))
         (image (and harqin-enable-icons (display-images-p) (image-type-available-p 'svg)
                     (file-readable-p file)
                     (create-image file 'svg nil :ascent 'center :scale 1.0
                                   :margin margin
                                   :height (- (default-font-height) (* 2 margin))))))
    (if image (concat (propertize "  " 'display image 'face face) " " name) name)))

(defconst harqin-agent-choices
  '(("g" "agy" "Antigravity" "antigravity-color" harqin-antigravity)
    ("o" "codex" "Codex" "openai" harqin-codex (:foreground "black" :background "white"))
    ("k" "kiro" "Kiro" "kiro-color" harqin-kiro)
    ("a" "claude" "Claude Code" "claudecode-color" harqin-claude-code))
  "Agent key, ID, name, icon, start command and optional icon face.")

(defun harqin-agent-items (&optional action method)
  "Build agent suffixes for the current frame.
ACTION overrides the start commands.  METHOD maps agent IDs to hints."
  (mapcar
   (lambda (entry)
     (pcase-let ((`(,key ,id ,name ,icon ,start . ,face) entry))
       (let ((label (harqin-agent-label icon name (car face))))
         (list key (if method
                       (concat label (make-string (max 2 (- 14 (string-width name))) ?\s)
                               (propertize (funcall method id) 'face 'shadow))
                     label)
               (or action start)))))
   (delq nil (mapcar (lambda (agent)
                       (seq-find (lambda (entry) (equal (cadr entry) (symbol-name agent)))
                                 harqin-agent-choices))
                     harqin-agents))))

(defun harqin-agent-prompt ()
  "Show agent shortcuts and logos in the echo area for both menus."
  (let ((message-log-max nil))
    (message "%s"
             (mapconcat
              (lambda (item)
                (concat (propertize (format "[%s]" (car item)) 'face 'minibuffer-prompt)
                        " " (cadr item)))
              (harqin-agent-items) "    "))))

(transient-define-prefix harqin-start-agent-menu ()
  "Choose a local coding agent to start in Herdrel."
  [:description (lambda ()
                  (if-let* ((name (plist-get (transient-scope) :name)))
                      (concat "Start agent · " name)
                    "Start agent"))
   :class transient-column
   :setup-children (lambda (_)
                     (transient-parse-suffixes 'harqin-start-agent-menu
                                               (harqin-agent-items)))]
  (interactive)
  (transient-setup 'harqin-start-agent-menu nil nil :scope (harqin--start-context))
  (harqin-agent-prompt))

(defun harqin--directory (dir)
  (unless (and (stringp dir) (file-name-absolute-p dir) (not (file-remote-p dir))
               (file-directory-p dir))
    (setq dir (read-directory-name "Choose a local working directory · " "~/" nil t)))
  (when (file-remote-p dir) (user-error "Local workspaces only"))
  (file-name-as-directory (expand-file-name dir)))

(defun harqin--active-record ()
  "Return the terminal at point in the dashboard's Active buffer."
  (when-let* (((buffer-live-p harqin--active-home))
              ((not harqin--project-focus))
              (addr (get-text-property (line-beginning-position) 'herdrel-address))
              (herdrel--state))
    (herdrel-state-terminal herdrel--state addr)))

(defun harqin--start-context ()
  "Capture the dashboard selection for the lifetime of the agent menu."
  (when-let* ((home (harqin--home-buffer)))
    (let ((rec (harqin--active-record)))
      (with-current-buffer home
        (let ((id (if rec (harqin--terminal-project rec) harqin--project)))
          (if (and id (not (equal id "inbox")))
              (or (harqin--project-by-id id) (user-error "Unknown project. Refresh with g"))
            (list :id id :name (when id (harqin--project-name id))
                  :cwd (or (and rec (herdrel-terminal-cwd rec))
                           (plist-get (harqin--at-point t) :cwd) default-directory))))))))

(defun harqin--start-directory (context)
  "Resolve CONTEXT only after the user has chosen an agent."
  (let ((dirs (plist-get context :workspaces))
        (default (plist-get context :default)))
    (harqin--directory
     (cond ((plist-member context :cwd) (plist-get context :cwd))
           ((equal 1 (plist-get context :archived))
            (user-error "Unarchive this project before starting a new session"))
           ((cdr dirs)
            (completing-read "Workspace · " dirs nil t nil nil default))
           (dirs (car dirs))
           (t
            (let ((dir (plist-get context :scratch)))
              (unless (and dir (file-name-absolute-p dir) (not (file-remote-p dir)))
                (user-error "Invalid local project directory"))
              (with-file-modes #o700 (make-directory dir t))
              dir))))))

(defun harqin-new ()
  "Start an agent using the current dashboard selection."
  (interactive)
  (call-interactively #'harqin-start-agent-menu))

(defun harqin--argv (agent &optional sid)
  (let ((spec (assoc agent harqin--launchers)))
    (unless spec (user-error "Unknown agent"))
    (append (nth 2 spec) (and sid (nth 3 spec)) (and sid (list sid)))))

(defun harqin--resume-id (rec agent)
  "Return the session ID of an exact native AGENT resume command in REC.
Accept launches with or without the agent's flag regardless of current
settings.  Fork commands must never identify their parent as live."
  (when-let* ((spec (assoc agent harqin--launchers))
              (argv (append (plist-get rec :argv) nil))
              (args (if (equal (car (last argv)) (nth 4 spec)) (butlast argv) argv))
              (sid (car (last args))))
    (when (equal (cons (file-name-nondirectory (car args)) (cdr args))
                 (harqin--argv agent sid))
      sid)))

(defvar harqin--inherit-project nil
  "Project ID to pass to a new fork or migration, never a native resume.")

(defun harqin--launch-derived (row agent &optional fork new-id)
  "Start an AGENT transfer or FORK of ROW.  NEW-ID is an existing ACP fork."
  (let ((harqin--inherit-project
         (unless (equal (plist-get row :project_source) "inbox")
           (plist-get row :project)))
        (cwd (plist-get row :cwd)))
    (cond (new-id (harqin--launch agent cwd new-id))
          (fork (harqin--launch agent cwd (plist-get row :sid) nil t))
          (t (harqin--launch agent cwd nil (plist-get row :uid))))))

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
               (record (and herdrel--state (herdrel-state-terminal herdrel--state address)))
               (identity (plist-get record :identity))
               (pid (plist-get record :pid))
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
           (unless (and retry identity pid (sit-for 0.5)
                        (eq connection herdrel--conn) (herdrel-connected-p)
                        (buffer-live-p buffer)
                        (with-current-buffer buffer
                          (and (eq herdrel-vt--conn connection)
                               (equal herdrel-vt--address address)
                               (not herdrel-vt--last-user-input-time)))
                        (let ((now (herdrel-state-terminal herdrel--state address)))
                          (and (equal (plist-get now :state) "live")
                               (equal (plist-get now :identity) identity)
                               (equal (plist-get now :pid) pid))))
             (user-error "Context not sent. Check %s for startup or authorization prompts" address))
           (setq retry nil)))))))

(defun harqin--launch (agent dir &optional sid transfer-uid fork)
  "Resume SID, explicitly FORK a native session, or transfer TRANSFER-UID."
  (require 'herdrel)
  (let* ((project harqin--inherit-project)
         (harqin--inherit-project nil)
         (spec (assoc agent harqin--launchers))
         (argv (if fork
                   (pcase agent
                     ("codex" (list "codex" "fork" sid))
                     ("claude" (list "claude" "--resume" sid "--fork-session"))
                     (_ (user-error "Unsupported CLI fork")))
                 (harqin--argv agent sid)))
         (program (or (executable-find (car argv)) (user-error "Cannot find %s" (car argv))))
         (cwd (harqin--directory dir))
         (default-directory cwd)
         (root (herdrel-project-root)))
    (herdrel-ensure-connected)
    (let ((live (and sid (not fork)
                     (seq-find
                      (lambda (rec)
                        (and (not (herdrel-address-machine (plist-get rec :address)))
                             (equal sid (harqin--resume-id rec agent))))
                      (herdrel-state-terminals-list herdrel--state t)))))
      (if live (herdrel-open-terminal (plist-get live :address))
        (let* ((plan (when transfer-uid
                       (with-temp-message
                           (format "Preparing history for %s…" (cadr spec))
                         (harqin--call "migrate" transfer-uid agent cwd program))))
               (args (plist-get plan :args))
               (task (plist-get plan :task)))
          (when (and transfer-uid (not (xor args task)))
            (user-error "Expected one history transfer method"))
          (when-let* ((reason (plist-get plan :fallback)))
            (message "History import unavailable (%s) · Sending context instead" reason))
          ;; Record only known *new* IDs.  A native fork command contains
          ;; its parent's ID and a Claude import contains a staging path.
          (when-let* ((project)
                      ((not fork))
                      (id (or sid (and (equal agent "codex")
                                       (equal (car args) "resume") (cadr args)))))
            (condition-case err
                (harqin--call "project-inherit" (concat agent ":" id) project)
              (error (message "Could not save the new session project · %s"
                              (error-message-string err)))))
          ;; Keep the address even when delivery fails. Never re-run the
          ;; import or open a second terminal to retry terminal.send.
          (let ((terminal (harqin--create-terminal
                           project :argv (harqin--launch-argv spec program (or args (cdr argv)))
                           :cwd cwd
                           :group (when root (herdrel-project-name root)))))
            (when task (harqin--send-context terminal task))
            (when (and args (equal agent "codex"))
              (message "Codex · History imported as context. Read it with M-x harqin-view-terminal"))
            terminal))))))

(defun harqin--native-p (row agent)
  (and (equal (plist-get row :agent) agent) (equal 1 (plist-get row :native))))

(defun harqin--writer (row)
  "Return the active local process for ROW when ownership is known."
  (let ((source (plist-get row :agent)))
    (when (and (eq system-type 'gnu/linux)
               (or (harqin--native-p row source) (equal source "agy-desktop")))
      (let ((pid (harqin--call "owner" source (plist-get row :sid))))
        (and (integerp pid) (> pid 0) pid)))))

(defvar harqin--fork-process nil)

(defun harqin--fork-finished (proc row cwd)
  "Open the new session only after the ACP helper has released it."
  (when (memq (process-status proc) '(exit signal))
    (let ((log (process-buffer proc)) (agent (plist-get row :agent)) new)
      (unwind-protect
          (condition-case err
              (progn
                (with-current-buffer log
                  (unless (zerop (process-exit-status proc))
                    (error "%s" (string-trim (buffer-string))))
                  (let ((id (json-parse-string (buffer-string))))
                    (unless (and (stringp id) (not (string-empty-p id))
                                 (not (equal id (plist-get row :sid))))
                      (error "Missing new session ID"))
                    (setq new id)))
                (harqin--launch-derived (plist-put (copy-sequence row) :cwd cwd) agent t new))
            (error
             (if new
                 (message "Created fork %s but could not open it · %s"
                          new (error-message-string err))
               (message "%s · %s. Try %s in the original CLI"
                        (harqin--agent row) (error-message-string err)
                        (if (equal agent "agy") "/fork" "/rewind")))))
        (when (buffer-live-p log) (kill-buffer log))))))

(defun harqin--fork-acp (row)
  "Request a native fork in the background. Never submit a prompt on failure."
  (when (process-live-p harqin--fork-process)
    (user-error "A session fork is already in progress"))
  (let* ((agent (plist-get row :agent))
         (sid (plist-get row :sid))
         (cwd (harqin--directory (plist-get row :cwd)))
         (exe (car (harqin--argv agent)))
         (binary (or (executable-find exe) (user-error "Cannot find %s" exe)))
         (default-directory harqin--package-directory)
         (log (generate-new-buffer " *herdrel-fork*")))
    (message "Forking %s history…" (harqin--agent row))
    (condition-case err
        (progn
          (setq harqin--fork-process
                (make-process :name "herdrel-fork" :buffer log :noquery t
                              :connection-type 'pipe :coding 'utf-8-unix
                              :command (list harqin-python-command "-B" harqin--script "fork" "--stdin")
                              :sentinel (lambda (proc _) (harqin--fork-finished proc row cwd))))
          (process-send-string harqin--fork-process (json-serialize (vector agent sid cwd binary)))
          (process-send-eof harqin--fork-process))
      (error (kill-buffer log) (signal (car err) (cdr err))))))

(defun harqin-fork (&optional selected)
  "Branch the selected native session without submitting a new message."
  (interactive)
  (let* ((row (or selected (harqin--saved-row))) (agent (plist-get row :agent)))
    (unless (harqin--native-p row agent)
      (user-error "No native CLI session available for this history"))
    (if (member agent '("kiro" "agy"))
        (harqin--fork-acp row)
      (harqin--launch-derived row agent t))))

(defun harqin--target (row)
  (let ((source (plist-get row :agent)))
    (if (equal source "agy-desktop") "agy" source)))

(transient-define-suffix harqin--busy-action ()
  "Keep the original selection even if the library refreshed."
  (interactive)
  (let ((row (transient-scope 'harqin--busy)))
    (pcase (oref (transient-suffix-object) key)
      ("f" (harqin-fork row))
      ("r" (harqin-resume row)
       (when (and (equal (plist-get row :agent) "codex") (derived-mode-p 'ghostel-mode))
         (message "If Codex still shows ‘press R’, enter insert mode with i and press R")))
      ("i" (harqin--launch-derived row (harqin--target row)))
      ("v" (harqin-view row)))))

(transient-define-prefix harqin--busy (row)
  "Choose how to continue when a session is active elsewhere."
  [:description (lambda ()
                  (let ((item (transient-scope)))
                    (concat (harqin--icon item) (harqin--agent item) " · Session in use")))
   ("r" "Retry original after closing it in the other app" harqin--busy-action
    :if (lambda () (equal 1 (plist-get (transient-scope) :native))))
   ("f" "Fork history into a new native session" harqin--busy-action
    :if (lambda () (equal 1 (plist-get (transient-scope) :native))))
   ("i" "Send context to a new CLI session (uses tokens)" harqin--busy-action
    :if (lambda () (member (harqin--target (transient-scope)) '("kiro" "agy"))))
   ("v" "Read local history" harqin--busy-action)
   ("q" "Cancel" transient-quit-one)]
  (interactive (list (harqin--at-point)))
  (transient-setup 'harqin--busy nil nil :scope row))

(defun harqin--terminal-writer-p (rec agent writer)
  "Match WRITER to REC, including the native child of a Codex launcher."
  (let ((pid (plist-get rec :pid)))
    (or (equal writer pid)
        (equal writer (plist-get (plist-get rec :foreground) :pid))
        (and pid (equal agent "codex")
             (equal "codex" (file-name-nondirectory
                             (or (car (append (plist-get rec :argv) nil)) "")))
             (equal pid (alist-get 'ppid (process-attributes writer)))))))

(defun harqin--in-use (row writer)
  "Reconnect the actual owner when it is a local Herdrel terminal."
  (require 'herdrel)
  (herdrel-ensure-connected)
  (if-let* ((live (seq-find
                   (lambda (rec)
                     (and (not (herdrel-address-machine (plist-get rec :address)))
                          (harqin--terminal-writer-p rec (plist-get row :agent) writer)))
                   (herdrel-state-terminals-list herdrel--state t))))
    (herdrel-open-terminal (plist-get live :address))
    (transient-setup 'harqin--busy nil nil :scope row)))

(defun harqin-resume (&optional row target)
  (interactive)
  (let* ((item (or row (harqin--at-point)))
         (agent (or target (harqin--target item)))
         (owner (and (equal agent (harqin--target item)) (harqin--writer item))))
    (cond ((plist-get item :temporary)
           (let* ((rec (plist-get item :live))
                  (addr (plist-get rec :address))
                  (current (and (herdrel-connected-p) (herdrel-state-terminal herdrel--state addr))))
             (unless (and (equal (plist-get current :state) "live")
                          (equal (plist-get current :identity) (plist-get rec :identity))
                          (equal (plist-get current :pid) (plist-get rec :pid)))
               (user-error "This terminal changed or closed. Refresh with g"))
             (herdrel-open-terminal addr)))
          (owner (harqin--in-use item owner))
          ((harqin--native-p item agent)
           (harqin--launch agent (plist-get item :cwd) (plist-get item :sid)))
          (t (harqin--launch-derived item agent)))))

(defun harqin--continue-method (row agent)
  "Return the preferred transfer method for ROW and AGENT."
  (cond ((and row (equal agent (harqin--target row)) (harqin--writer row)) "In use")
        ((and row (harqin--native-p row agent)) "Resume")
        ((member agent '("codex" "claude")) "Import history")
        (t "Auto context")))

(transient-define-suffix harqin--continue-agent ()
  "Continue the session selected when the menu opened."
  (interactive)
  (let* ((row (transient-scope 'harqin-choose))
         (key (oref (transient-suffix-object) key))
         (agent (cadr (assoc key harqin-agent-choices))))
    (unless (and row agent) (user-error "Select a session and an agent"))
    (harqin-resume row agent)))

(transient-define-prefix harqin-choose ()
  "Continue the selected session with a coding agent."
  ["Continue with"
   :class transient-column
   :setup-children
   (lambda (_)
     (let ((row (transient-scope)))
       (transient-parse-suffixes
        'harqin-choose
        (harqin-agent-items 'harqin--continue-agent
                                (lambda (agent) (harqin--continue-method row agent))))))]
  (interactive)
  (transient-setup 'harqin-choose nil nil :scope (harqin--saved-row))
  (harqin-agent-prompt))

(provide 'harqin-agent)
;;; harqin-agent.el ends here
