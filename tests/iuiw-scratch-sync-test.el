;;; iuiw-scratch-sync-test.el --- Shared *scratch* checks -*- lexical-binding: t -*-

(require 'ert)
(require 'iuiw-scratch-sync)

(defmacro iuiw-scratch-sync-test--with-repo (&rest body)
  "Run BODY with a fresh sync folder and a scratch buffer holding \"mine\"."
  (declare (indent 0))
  `(let* ((iuiw-sync-directory (file-name-as-directory (make-temp-file "iuiw-sync" t)))
          (persistent-scratch-save-file (iuiw-scratch-sync-file))
          (persistent-scratch-what-to-save '(major-mode))
          (iuiw-scratch-sync--seen nil)
          (pushed nil))
     (cl-letf (((symbol-function 'iuiw-sync-schedule-push) (lambda () (setq pushed t))))
       (unwind-protect
           (with-current-buffer (get-buffer-create "*scratch*")
             (erase-buffer)
             (insert "mine")
             (make-directory (file-name-directory persistent-scratch-save-file) t)
             (advice-add 'persistent-scratch-save :after #'iuiw-scratch-sync--after-save)
             ,@body)
         (advice-remove 'persistent-scratch-save #'iuiw-scratch-sync--after-save)
         (delete-directory iuiw-sync-directory t)))))

(defun iuiw-scratch-sync-test--write-other (text)
  "Make the save file hold TEXT, as a pull from another machine would."
  (with-temp-buffer
    (insert (format "%S" (list (vector "*scratch*" text nil 'fundamental-mode nil nil))))
    (write-region nil nil persistent-scratch-save-file nil 'silent)))

(ert-deftest iuiw-scratch-sync-pushes-only-changes ()
  (iuiw-scratch-sync-test--with-repo
    (persistent-scratch-save)
    (should pushed)
    (setq pushed nil)
    (persistent-scratch-save)
    (should-not pushed)))

(ert-deftest iuiw-scratch-sync-takes-other-machine ()
  (iuiw-scratch-sync-test--with-repo
    (persistent-scratch-save)
    (iuiw-scratch-sync-test--write-other "theirs")
    (iuiw-scratch-sync--after-sync "network down")
    (should (equal (buffer-string) "mine"))
    (iuiw-scratch-sync--after-sync nil)
    (should (equal (buffer-string) "theirs"))
    (should-not (buffer-modified-p))))

(ert-deftest iuiw-scratch-sync-keeps-unsaved-edits ()
  (iuiw-scratch-sync-test--with-repo
    (persistent-scratch-save)
    (insert " more")
    (iuiw-scratch-sync-test--write-other "theirs")
    (iuiw-scratch-sync--after-sync nil)
    (should (equal (buffer-string) "mine more"))))

(ert-deftest iuiw-scratch-sync-waits-for-clone ()
  (let ((iuiw-sync-directory "/nonexistent/iuiw-sync/"))
    (should (iuiw-scratch-sync--skip-save))
    (should-not (iuiw-scratch-sync--skip-save "/tmp/x"))))
