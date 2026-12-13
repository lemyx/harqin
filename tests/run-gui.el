;;; run-gui.el --- Run the integration tests in a real frame -*- lexical-binding: t; no-byte-compile: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

(setq debug-on-error nil confirm-kill-emacs nil)
(add-hook 'emacs-startup-hook
          (lambda ()
            (run-at-time
             0.4 nil
             (lambda ()
               (unless (display-graphic-p) (kill-emacs 2))
               (let ((stats (ert-run-tests
                             t (lambda (event &rest args)
                                 (when (and (eq event 'test-ended)
                                            (ert-test-failed-p (nth 2 args)))
                                   (princ (format "%S %S\n" (ert-test-name (cadr args))
                                                  (ert-test-failed-condition (nth 2 args)))
                                          #'external-debugging-output))))))
                 (princ (format "GUI tests: %s total, %s unexpected, %s skipped\n"
                                (ert-stats-total stats) (ert-stats-completed-unexpected stats)
                                (ert-stats-skipped stats))
                        #'external-debugging-output)
                 (kill-emacs (ert-stats-completed-unexpected stats)))))))
(run-at-time 60 nil (lambda () (kill-emacs 3)))
