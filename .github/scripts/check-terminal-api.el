;;; check-terminal-api.el --- Check upstream call shapes before loading Harqin -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'herdrel)
(require 'ghostel)

;; Run without Harqin advice, so wrappers cannot mask a changed signature.
;; Each pair is a function and the number of arguments Harqin passes.
(dolist (entry
         (append '((ghostel-write-output 2)
                   (herdrel-terminal-status-word 1)
                   (herdrel-agents--agent-p 1 3)
                   (herdrel-agents--build-groups 8)
                   (herdrel-agents--status-duration 2)
                   (herdrel-agents--render 0)
                   (herdrel--schedule-reconnect 0))
                 (if (equal (getenv "HARQIN_PROFILE") "legacy")
                     '((herdrel-state-terminal 2)
                       (herdrel-state-terminals-list 2)
                       (herdrel-rename-terminal 2))
                   '((herdrel-terminals 2)
                     (herdrel-terminal-set-field 3)
                     (herdrel-compose 2)
                     (herdrel-compose-send 0)
                     (herdrel-compose-change-target 1)))))
  (let ((fn (car entry)))
    (unless (fboundp fn) (error "Missing upstream function: %s" fn))
    (pcase-let ((`(,min . ,max) (func-arity fn)))
      (dolist (n (cdr entry))
        (unless (and (<= min n) (or (eq max 'many) (<= n max)))
          (error "Upstream %s accepts %s..%s arguments, Harqin passes %s" fn min max n))))))

(message "Verified upstream call signatures (%s)" (getenv "HARQIN_PROFILE"))
;;; check-terminal-api.el ends here
