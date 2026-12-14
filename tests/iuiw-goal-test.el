;;; iuiw-goal-test.el --- Goal section checks -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'overlook-row)
(require 'iuiw-goal)

(defvar denote-journal-directory nil)

(defmacro iuiw-goal-test--with-dir (&rest body)
  "Run BODY with an empty journal directory bound to `dir'."
  (declare (indent 0))
  `(let* ((dir (file-name-as-directory (make-temp-file "iuiw-goal" t)))
          (denote-journal-directory dir))
     (unwind-protect (progn ,@body)
       (delete-directory dir t))))

(defun iuiw-goal-test--texts (section)
  (mapcar (lambda (row) (substring-no-properties (overlook-row-content row)))
          (overlook-row-children section)))

(ert-deftest iuiw-goal-section-without-journal ()
  (iuiw-goal-test--with-dir
    (should-not (iuiw-goal-today-file))
    (let ((rows (overlook-row-children (iuiw-goal--section))))
      (should (= 1 (length rows)))
      (should (eq (overlook-row-action (car rows)) #'iuiw-goal-open)))))

(ert-deftest iuiw-goal-section-shows-body ()
  (iuiw-goal-test--with-dir
    (write-region "---\ntitle: \"x\"\n---\n\n- ship goal\n\n  more\n\n" nil
                  (expand-file-name (format-time-string "%Y%m%dT101010--%Y-%m-%d__journal.md") dir))
    (write-region "old" nil (expand-file-name "19990101T101010--old__journal.md" dir))
    (should (iuiw-goal-today-file))
    (should (equal (iuiw-goal-test--texts (iuiw-goal--section))
                   '("- ship goal" "" "  more")))
    (should (equal (mapcar #'cdr (iuiw-goal--lines (iuiw-goal-today-file)))
                   '(5 6 7)))))

;;; iuiw-goal-test.el ends here
