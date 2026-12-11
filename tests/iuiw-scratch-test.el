;;; iuiw-scratch-test.el --- Temporary project checks -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'iuiw-scratch)

(defmacro iuiw-scratch-test--with-dirs (&rest body)
  "Run BODY with a fresh workspace and scratch folder, and fake projects.
`open' holds the names of the open projects."
  (declare (indent 0))
  `(let* ((iuiw-workspace-directory (file-name-as-directory (make-temp-file "iuiw-ws" t)))
          (iuiw-scratch-directory (file-name-as-directory (make-temp-file "iuiw-scratch" t)))
          (iuiw-workspace-project-roots nil)
          (iuiw-workspace--cache nil)
          (open (list "main")))
     (make-directory (expand-file-name "me/projects/" iuiw-workspace-directory) t)
     (write-region "---\nid: {{id}}\ntitle: {{title}}\nstatus: active\n---\n" nil
                   (expand-file-name "project-template.md" iuiw-workspace-directory))
     (cl-letf (((symbol-function 'overlook-projects) (lambda () open))
               ((symbol-function 'overlook-current-project) (lambda () (car open)))
               ((symbol-function 'overlook-switch-project)
                (lambda (name) (setq open (cons name (delete name open)))))
               ((symbol-function 'overlook-close-project)
                (lambda (name) (setq open (delete name open))))
               ((symbol-function 'overlook-project-buffers) #'ignore)
               ((symbol-function 'dired) #'ignore)
               ((symbol-function 'find-file) #'ignore))
       (unwind-protect (progn ,@body)
         (delete-directory iuiw-workspace-directory t)
         (delete-directory iuiw-scratch-directory t)))))

(ert-deftest iuiw-scratch-new-creates-repo-and-opens ()
  (iuiw-scratch-test--with-dirs
    (iuiw-scratch-new "idea")
    (should (file-directory-p (expand-file-name "idea/.git" iuiw-scratch-directory)))
    (should (equal (car open) "idea"))
    (should (equal (iuiw-scratch-overlook-annotation "idea") "temp"))
    (should-not (iuiw-scratch-restored-p "idea"))
    (should (iuiw-scratch-restored-p "main"))
    (should-error (iuiw-scratch-new "idea") :type 'user-error)
    (should-error (iuiw-scratch-new "Bad id") :type 'user-error)))

(ert-deftest iuiw-scratch-save-moves-into-workspace ()
  (iuiw-scratch-test--with-dirs
    (iuiw-scratch-new "idea")
    (write-region "x" nil (expand-file-name "idea/main.py" iuiw-scratch-directory))
    (cl-letf (((symbol-function 'read-string)
               (lambda (prompt &rest _) (if (string-prefix-p "Title" prompt) "Idea" "kept"))))
      (iuiw-scratch-save "idea"))
    (let ((root (expand-file-name "me/projects/kept/" iuiw-workspace-directory)))
      (should (file-exists-p (expand-file-name "kept/main.py" root)))
      (should (file-exists-p (expand-file-name "project.md" root)))
      (should (file-exists-p (expand-file-name ".overlook" root))))
    (should-not (file-exists-p (expand-file-name "idea" iuiw-scratch-directory)))
    (should (equal open '("kept" "main")))
    (should (iuiw-scratch-restored-p "kept"))))

;;; iuiw-scratch-test.el ends here
