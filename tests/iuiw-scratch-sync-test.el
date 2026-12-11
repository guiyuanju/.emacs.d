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

(ert-deftest iuiw-scratch-sync-mode-line-states ()
  (iuiw-scratch-sync-test--with-repo
    (let ((iuiw-scratch-sync-mode t)
          (iuiw-scratch-sync--pending nil)
          (iuiw-scratch-sync--error nil)
          (iuiw-sync--running nil))
      (cl-flet ((state () (string-trim (substring-no-properties
                                        (or (iuiw-scratch-sync-mode-line) "")))))
        (should (equal (state) "unsaved"))
        (set-buffer-modified-p nil)
        (should (equal (state) "synced"))
        (setq iuiw-scratch-sync--pending t)
        (should (equal (state) "unpushed"))
        (setq iuiw-scratch-sync--error "git push: denied")
        (should (equal (state) "sync failed"))
        (with-temp-buffer
          (should-not (iuiw-scratch-sync-mode-line)))))))

(ert-deftest iuiw-scratch-sync-unpushed-follows-git ()
  (iuiw-scratch-sync-test--with-repo
    (let ((default-directory iuiw-sync-directory))
      (call-process "git" nil nil nil "init" "-q")
      (should-not (iuiw-scratch-sync--unpushed-p))
      (persistent-scratch-save)
      (should (iuiw-scratch-sync--unpushed-p)))))

(ert-deftest iuiw-scratch-sync-now-saves-first ()
  (iuiw-scratch-sync-test--with-repo
    (let ((iuiw-scratch-sync-mode t) synced)
      (cl-letf (((symbol-function 'iuiw-sync)
                 (lambda (&optional _cb) (setq synced (file-exists-p persistent-scratch-save-file)))))
        (iuiw-scratch-sync-now)
        (should synced)
        (should-not (buffer-modified-p))))))

(ert-deftest iuiw-scratch-sync-now-pulls-other-machine ()
  "Two clones of one bare repo: what one pushes, the other's sync-now shows."
  (let* ((root (file-name-as-directory (make-temp-file "iuiw-scratch-sync" t)))
         (bare (concat root "remote.git"))
         (other (concat root "other/"))
         (process-environment (append '("GIT_AUTHOR_NAME=t" "GIT_AUTHOR_EMAIL=t@t"
                                        "GIT_COMMITTER_NAME=t" "GIT_COMMITTER_EMAIL=t@t")
                                      process-environment)))
    (unwind-protect
        (cl-flet ((git (dir &rest args)
                    (let ((default-directory dir))
                      (should (zerop (apply #'call-process "git" nil nil nil args))))))
          (git root "init" "-q" "--bare" "-b" "main" bare)
          (git root "clone" "-q" bare other)
          (make-directory (concat other "scratch") t)
          (with-temp-file (concat other "scratch/persistent-scratch") (insert "nil"))
          (git other "add" "-A")
          (git other "commit" "-q" "-m" "init")
          (git other "push" "-q" "origin" "HEAD:main")
          (iuiw-scratch-sync-test--with-repo
            (delete-directory iuiw-sync-directory t)
            (git root "clone" "-q" bare iuiw-sync-directory)
            (let ((iuiw-scratch-sync-mode t) (done nil))
              (persistent-scratch-save)
              (git iuiw-sync-directory "commit" "-qam" "mine")
              (git iuiw-sync-directory "push" "-q")
              (git other "pull" "-q")
              (with-temp-file (concat other "scratch/persistent-scratch")
                (insert (format "%S" (list (vector "*scratch*" "theirs" nil 'fundamental-mode nil nil)))))
              (git other "commit" "-qam" "theirs")
              (git other "push" "-q")
              (add-hook 'iuiw-sync-after-functions #'iuiw-scratch-sync--after-sync)
              (cl-letf (((symbol-function 'iuiw-sync--commit-message) (lambda () "sync"))
                        ((symbol-function 'message)
                         (lambda (fmt &rest _) (when (string-prefix-p "emacs-sync" fmt) (setq done t)))))
                (unwind-protect
                    (progn
                      (setq iuiw-sync--running nil)
                      (iuiw-scratch-sync-now)
                      (with-timeout (20 (error "sync timed out"))
                        (while (not done) (accept-process-output nil 0.1))))
                  (remove-hook 'iuiw-sync-after-functions #'iuiw-scratch-sync--after-sync)))
              (should (equal (buffer-string) "theirs")))))
      (delete-directory root t))))
