;;; harqin-table.el --- Align mixed-font transcript tables -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Part of Harqin, a local coding agent dashboard for Emacs.

;;; Code:

(require 'cl-lib)

(declare-function markdown-ts-appear-table--glyphs "markdown-ts-appear-table" (text))
(declare-function markdown-ts-appear-table--width "markdown-ts-appear-table" (text))

(defvar harqin--table-pixel-window nil
  "Window currently rendering a table with pixel measurements.")
(defvar harqin--table-pixel-unit nil
  "Pixel width of a table column in the current render.")
(defvar harqin--table-pixel-widths nil
  "Cell widths, in columns, for the current table row.")
(defvar harqin--table-pixel-aligns nil
  "Column alignments for the current table row.")

(defun harqin--table-text-pixels (text &optional header)
  "Measure TEXT using the table face, optionally as a HEADER."
  (let ((text (copy-sequence text)))
    (add-face-text-property
     0 (length text)
     (if header '(markdown-ts-appear-table-header markdown-ts-appear-table default)
       '(markdown-ts-appear-table default)) t text)
    (string-pixel-width text (current-buffer))))

(defun harqin--table-pixel-render (function table windows)
  "Call table renderer FUNCTION for TABLE in each of WINDOWS.
Bind measurements separately for each graphical window's font metrics."
  (if (not (derived-mode-p 'harqin-transcript-mode))
      (funcall function table windows)
    (dolist (record windows)
      (let ((window (or (car record) (get-buffer-window (current-buffer) t))))
        (if (not (and (window-live-p window)
                      (display-graphic-p (window-frame window))))
            (funcall function table (list record))
          (with-selected-window window
            (let ((harqin--table-pixel-window window)
                  (harqin--table-pixel-unit
                   (window-font-width window 'markdown-ts-appear-table))
                  harqin--table-pixel-widths harqin--table-pixel-aligns)
              (funcall function table (list record)))))))))

(defun harqin--table-pixel-width (function text)
  "Measure TEXT for table FUNCTION, using pixels during GUI rendering."
  (if (not harqin--table-pixel-window)
      (funcall function text)
    ;; Reserve enough space for both normal cells and bold headers.  The
    ;; final padding uses the exact face, rather than rounding each CJK glyph.
    (ceiling (max (harqin--table-text-pixels text)
                  (harqin--table-text-pixels text t))
             harqin--table-pixel-unit)))

(defun harqin--table-pixel-minimum (function text)
  "Find TEXT's widest glyph for FUNCTION in the current render."
  (if (not harqin--table-pixel-window)
      (funcall function text)
    (apply #'max 1
           (mapcar #'markdown-ts-appear-table--width
    (markdown-ts-appear-table--glyphs text)))))

(defun harqin--table-pixel-split (function word width)
  "Split WORD for FUNCTION at WIDTH columns without splitting display glyphs."
  (if (not harqin--table-pixel-window)
      (funcall function word width)
    (let ((beg 0) (offset 0) (used 0) parts)
      ;; Also measure ASCII: inline-code fonts can have a different advance.
      (dolist (glyph (markdown-ts-appear-table--glyphs word))
        (let ((size (markdown-ts-appear-table--width glyph)))
          (when (and (> used 0) (> (+ used size) width))
            (push (substring word beg offset) parts)
            (setq beg offset used 0))
          (setq offset (+ offset (length glyph)) used (+ used size))))
      (push (substring word beg) parts)
      (nreverse parts))))

(defun harqin--table-remember-widths (function cells widths aligns &optional window)
  "Call row FUNCTION with CELLS, WIDTHS, ALIGNS and WINDOW.
Remember column geometry until the resulting row receives its final faces."
  (when harqin--table-pixel-window
    (setq harqin--table-pixel-widths widths
          harqin--table-pixel-aligns aligns))
  (funcall function cells widths aligns window))

(defun harqin--table-source-p (text position)
  "Return non-nil if TEXT at POSITION belongs to a cell's content."
  (or (get-text-property position 'markdown-ts-appear-table--source text)
      (get-text-property position 'markdown-ts-appear-table--math text)))

(defun harqin--table-pad-cell (text beg end width align)
  "Align cell TEXT between BEG and END to WIDTH columns with ALIGN.
Only generated padding receives display properties; source glyphs keep
all of their original faces, sizes and source positions."
  (let ((first beg) (last end))
    (while (and (< first end) (not (harqin--table-source-p text first)))
      (setq first (1+ first)))
    (while (and (> last first) (not (harqin--table-source-p text (1- last))))
      (setq last (1- last)))
    (when (= first end)
      ;; Empty cells still have two margin spaces to hold their padding.
      (setq first (1+ beg) last first))
    (let* ((content (string-pixel-width (substring text first last) (current-buffer)))
           (free (max 0 (- (* width harqin--table-pixel-unit) content)))
           (left (pcase align ('right free) ('center (/ free 2)) (_ 0))))
      (put-text-property beg first 'display
                         `(space :width (,(+ harqin--table-pixel-unit left))) text)
      (put-text-property last end 'display
                         `(space :width (,(+ harqin--table-pixel-unit (- free left)))) text))))

(defun harqin--table-pixel-padding (function &rest args)
  "Call display-string FUNCTION with ARGS and align generated cell padding."
  (let ((text (apply function args)))
    (when (and harqin--table-pixel-window harqin--table-pixel-widths)
      (let ((position 0) (column 0) previous)
        (while (< position (length text))
          (pcase (aref text position)
            (?\n (setq previous nil column 0))
            (?│
             ;; A literal box-drawing glyph in a cell is ordinary source.
             (unless (harqin--table-source-p text position)
               (when previous
                 (harqin--table-pad-cell
                  text (1+ previous) position
                  (nth column harqin--table-pixel-widths)
                  (nth column harqin--table-pixel-aligns))
                 (setq column (1+ column)))
               (setq previous position))))
          (setq position (1+ position)))))
    text))

(defconst harqin--table-advice
  '((markdown-ts-appear-table--render-table . harqin--table-pixel-render)
    (markdown-ts-appear-table--width . harqin--table-pixel-width)
    (markdown-ts-appear-table--minimum-width . harqin--table-pixel-minimum)
    (markdown-ts-appear-table--split-word . harqin--table-pixel-split)
    (markdown-ts-appear-table--row-lines . harqin--table-remember-widths)
    (markdown-ts-appear-table--display-string . harqin--table-pixel-padding)))

(defun harqin--table-enable ()
  "Use per-window pixel measurements for Harqin transcript tables."
  (dolist (entry harqin--table-advice)
    (advice-add (car entry) :around (cdr entry))))

(defun harqin--table-disable ()
  "Remove Harqin's table measurements."
  (dolist (entry harqin--table-advice)
    (advice-remove (car entry) (cdr entry))))

(provide 'harqin-table)
;;; harqin-table.el ends here
