;;; harqin-preview.el --- Inline Active screen snapshots -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Keep screen text out of the dashboard buffer, search and history index.
;; Replace the overlay on selection changes so a late reply cannot update
;; even a second visit to the same terminal.

;;; Code:

(require 'harqin-core)

(defvar-local harqin--preview nil)
(defvar-local harqin--preview-timer nil)

(defun harqin--preview-clear ()
  "Cancel pending work and invalidate any outstanding response."
  (when harqin--preview-timer (cancel-timer harqin--preview-timer))
  (when harqin--preview (delete-overlay harqin--preview))
  (setq harqin--preview nil harqin--preview-timer nil))

(defun harqin--preview-target ()
  "Identify the selected terminal and turn, excluding project and group rows."
  (when-let* ((row (harqin--at-point t))
              (rec (plist-get row :live))
              (key (harqin--runtime-screen-key rec)))
    (list key (plist-get rec :turn) (plist-get rec :status_ms)
          (plist-get row :state) harqin--width)))

(defun harqin--preview-valid-p (overlay)
  (and (eq overlay harqin--preview)
       (get-buffer-window (current-buffer) t)
       (equal (overlay-get overlay 'target) (harqin--preview-target))))

(defun harqin--preview-show (overlay text)
  "Display the last few lines of plain TEXT under the row at OVERLAY."
  (let* ((win (get-buffer-window (current-buffer) t))
         (limit (max 1 (min 8 (/ (window-body-height win) 3))))
         (lines (last (split-string (string-trim-right text) "\n") limit))
         (left (if (>= harqin--width 96) 31 2))
         (indent (concat "\n" (make-string left ?\s)))
         (title (format "Preview · %s" (plist-get (harqin--at-point) :uid))))
    (overlay-put overlay 'after-string
                 (concat indent (propertize title 'face 'font-lock-keyword-face)
                         (mapconcat (lambda (line)
                                      (concat indent "  "
                                              (harqin--clean line (- harqin--width left 3))))
                                    lines "")))
    ;; Make room for a preview on the bottom row without changing point.
    (when (and (eq win (selected-window))
               (not (pos-visible-in-window-p (1+ (line-end-position)) win)))
      (with-selected-window win (recenter 1)))))

(defun harqin--preview-result (overlay text)
  "Handle a response for OVERLAY, discarding late or hidden screen TEXT."
  (when-let* ((buffer (overlay-buffer overlay)))
    (with-current-buffer buffer
      (if (harqin--preview-valid-p overlay)
          (harqin--preview-show
           overlay (cond ((not text) "Screen unavailable · g Retry")
                         ((string-blank-p text) "Empty screen")
                         (t text)))
        (when (eq overlay harqin--preview) (harqin--preview-clear))))))

(defun harqin--preview-read (overlay)
  "Read one screen after navigation has settled on OVERLAY."
  (when-let* ((buffer (overlay-buffer overlay)))
    (with-current-buffer buffer
      (setq harqin--preview-timer nil)
      (if (not (harqin--preview-valid-p overlay))
          (harqin--preview-clear)
        (harqin--runtime-read-screen
         (plist-get (harqin--at-point) :uid)
         (lambda (text) (harqin--preview-result overlay text)))))))

(defun harqin--preview-sync ()
  "Follow navigation and redraws without reading again for an unchanged row."
  (let ((target (harqin--preview-target)))
    (unless (and harqin--preview (equal target (overlay-get harqin--preview 'target)))
      (harqin--preview-clear))
    (when target
      (let ((pos (line-end-position)))
        (if harqin--preview
            (move-overlay harqin--preview pos pos)
          (setq harqin--preview (make-overlay pos pos))
          (overlay-put harqin--preview 'target target)
          (setq harqin--preview-timer
                (run-at-time 0.15 nil #'harqin--preview-read harqin--preview)))))))

(define-minor-mode harqin-active-preview-mode
  "Toggle inline read-only screen previews in the Active dashboard."
  :group 'harqin
  (if harqin-active-preview-mode
      (progn
        (unless harqin--active-home
          (setq harqin-active-preview-mode nil)
          (user-error "Open Harqin Active first"))
        (add-hook 'post-command-hook #'harqin--preview-sync nil t)
        (add-hook 'kill-buffer-hook #'harqin--preview-clear nil t)
        (add-hook 'change-major-mode-hook #'harqin--preview-clear nil t)
        (harqin--preview-sync))
    (remove-hook 'post-command-hook #'harqin--preview-sync t)
    (remove-hook 'kill-buffer-hook #'harqin--preview-clear t)
    (remove-hook 'change-major-mode-hook #'harqin--preview-clear t)
    (harqin--preview-clear)))

(provide 'harqin-preview)
;;; harqin-preview.el ends here
