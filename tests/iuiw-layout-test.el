;;; iuiw-layout-test.el --- Tests for iuiw-layout -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'iuiw-layout)
(require 'overlook)

(ert-deftest iuiw-layout-file-from-a-side-window-replaces-the-main-window ()
  (let ((agent (generate-new-buffer "layout-agent"))
        (side (generate-new-buffer "layout-side"))
        (file (generate-new-buffer "layout-file"))
        (config (current-window-configuration))
        (display-buffer-alist
         '((iuiw-layout-file-from-side-p iuiw-layout-display-in-main))))
    (unwind-protect
        (progn
          (with-current-buffer file (setq buffer-file-name "/tmp/layout-file.el"))
          (delete-other-windows)
          (switch-to-buffer agent)
          (let ((main (selected-window)))
            (select-window (display-buffer-in-side-window side '((side . right))))
            (should (eq (display-buffer file) main))
            (should (= 2 (length (window-list nil 'nomini))))
            ;; Quitting brings back what the file replaced.
            (quit-window nil main)
            (should (eq (window-buffer main) agent))))
      (set-window-configuration config)
      (with-current-buffer file (setq buffer-file-name nil))
      (mapc #'kill-buffer (list agent side file)))))

(ert-deftest iuiw-layout-goes-to-a-region-and-opens-it-when-hidden ()
  (let ((main-buffer (generate-new-buffer "layout-main"))
        (side (generate-new-buffer "layout-side"))
        (config (current-window-configuration))
        (opened nil))
    (unwind-protect
        (cl-letf (((symbol-function 'popper-toggle) (lambda () (setq opened 'bottom))))
          (delete-other-windows)
          (switch-to-buffer main-buffer)
          (let ((main (selected-window))
                (left (display-buffer-in-side-window side '((side . left)))))
            (iuiw-layout-goto-left)
            (should (eq (selected-window) left))
            (iuiw-layout-goto-main)
            (should (eq (selected-window) main))
            (iuiw-layout-goto-bottom)
            (should (eq opened 'bottom))))
      (set-window-configuration config)
      (mapc #'kill-buffer (list main-buffer side)))))

(ert-deftest iuiw-layout-hides-the-bottom-on-leaving-it-only ()
  (let ((main-buffer (generate-new-buffer "layout-main"))
        (popup (generate-new-buffer "layout-popup"))
        (config (current-window-configuration)))
    (unwind-protect
        (progn
          (delete-other-windows)
          (switch-to-buffer main-buffer)
          (let ((main (selected-window))
                (bottom (display-buffer-in-side-window popup '((side . bottom)))))
            ;; Batch Emacs runs no window change functions; give the old window.
            (cl-letf (((symbol-function 'frame-old-selected-window) (lambda (_) main)))
              (iuiw-layout--hide-bottom (selected-frame)))
            (should (window-live-p bottom))
            (select-window bottom)
            (cl-letf (((symbol-function 'frame-old-selected-window) (lambda (_) bottom))
                      ((symbol-function 'run-at-time)
                       (lambda (_time _repeat function &rest args) (apply function args))))
              (select-window main)
              (iuiw-layout--hide-bottom (selected-frame)))
            (should-not (window-live-p bottom))))
      (set-window-configuration config)
      (mapc #'kill-buffer (list main-buffer popup)))))

(ert-deftest iuiw-layout-goto-main-prefers-the-agent ()
  (let ((agent (generate-new-buffer "layout-agent"))
        (other (generate-new-buffer "layout-other"))
        (config (current-window-configuration)))
    (unwind-protect
        (cl-letf (((symbol-function 'overlook-agent-p) (lambda (buffer) (eq buffer agent))))
          (delete-other-windows)
          (switch-to-buffer agent)
          (let ((agent-window (selected-window)))
            (select-window (split-window-right))
            (switch-to-buffer other)
            (iuiw-layout-goto-main)
            (should (eq (selected-window) agent-window))))
      (set-window-configuration config)
      (mapc #'kill-buffer (list agent other)))))

(ert-deftest iuiw-layout-shows-diffs-in-the-right-side-window ()
  (let ((main-buffer (generate-new-buffer "layout-main"))
        (diff (with-current-buffer (generate-new-buffer "layout-diff") (diff-mode) (current-buffer)))
        (config (current-window-configuration))
        (display-buffer-alist
         (list (cons '(derived-mode . diff-mode) iuiw-layout-right-action))))
    (unwind-protect
        (progn
          (delete-other-windows)
          (switch-to-buffer main-buffer)
          (let ((window (display-buffer diff)))
            (should (eq (window-parameter window 'window-side) 'right))
            (should (eq (window-buffer (iuiw-layout-main-window)) main-buffer))))
      (set-window-configuration config)
      (mapc #'kill-buffer (list main-buffer diff)))))

;;; iuiw-layout-test.el ends here
