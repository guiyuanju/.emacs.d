;;; overlook-process-test.el --- Tests for programs on the dashboard -*- lexical-binding: t; -*-

(require 'ert)
(require 'overlook-process)
(require 'overlook-process-ghostel)

(defvar ghostel-identity)
(defvar ghostel-title)
(defvar ghostel--event-buf)

(defmacro overlook-process-test--with-projects (projects &rest body)
  "Run BODY with fake PROJECTS, an alist of name to root, the first current."
  (declare (indent 1))
  `(let* ((projects ,projects)
          (overlook-projects-function (lambda () (mapcar #'car projects)))
          (overlook-current-project-function (lambda () (caar projects)))
          (overlook-project-root-function (lambda (name) (alist-get name projects nil nil #'equal)))
          (overlook-add-to-project-function #'ignore)
          (overlook-worktrees-functions nil)
          (overlook-orphan-project nil)
          (overlook-refresh-hook nil))
     ,@body))

(defun overlook-process-test--buffer (root &optional identity)
  "A program buffer working in ROOT, registered with IDENTITY."
  (let ((buffer (generate-new-buffer "*program*")))
    (overlook-process-register buffer (append identity `((root . ,root) (label . "server"))))
    buffer))

(defun overlook-process-test--text (row)
  "ROW's text, without properties."
  (substring-no-properties (overlook-row-text row)))

(ert-deftest overlook-process-belongs-to-the-project-holding-its-folder ()
  (overlook-process-test--with-projects '(("main" . "/main/") ("shop" . "/work/shop/"))
    (let ((buffer (overlook-process-test--buffer "/work/shop/api/")))
      (unwind-protect
          (progn
            (should (equal (overlook-process-project buffer) "shop"))
            (should (equal (mapcar #'overlook-row-id (overlook-process--rows "shop"))
                           (list (cons 'process buffer))))
            (should-not (overlook-process--rows "main")))
        (kill-buffer buffer)))))

(ert-deftest overlook-process-commands-run-finish-and-get-seen ()
  (overlook-process-test--with-projects '(("shop" . "/shop/"))
    (let ((buffer (overlook-process-test--buffer "/shop/")))
      (unwind-protect
          (progn
            (overlook-process-report buffer 'started)
            (should (eq (buffer-local-value 'overlook-process-status buffer) 'working))
            (with-current-buffer buffer
              (setcar overlook-process-run (- (float-time) 125)))
            (should (string-match-p "2m" (overlook-process-test--text (overlook-process--row buffer))))
            (overlook-process-report buffer 'finished 2)
            (should (eq (buffer-local-value 'overlook-process-status buffer) 'done))
            (let ((row (overlook-process--row buffer)))
              (should (overlook-row-attention row))
              (should (eq (overlook-row-face row) 'overlook-agent-waiting))
              (should (string-match-p "exit 2" (overlook-process-test--text row))))
            (save-window-excursion
              (switch-to-buffer buffer)
              (overlook-process--acknowledge))
            (should (eq (buffer-local-value 'overlook-process-status buffer) 'idle))
            (should-not (overlook-row-attention (overlook-process--row buffer)))
            (overlook-process-report buffer 'started)
            (should-not (buffer-local-value 'overlook-process-exit buffer))
            (overlook-process-report buffer 'finished 0)
            (should (eq (overlook-row-face (overlook-process--row buffer)) 'overlook-agent-done)))
        (kill-buffer buffer)))))

(ert-deftest overlook-process-bell-waits-only-when-unseen-and-keeps-it-running ()
  (overlook-process-test--with-projects '(("shop" . "/shop/"))
    (let ((buffer (overlook-process-test--buffer "/shop/")))
      (unwind-protect
          (progn
            (overlook-process-report buffer 'started)
            (save-window-excursion
              (switch-to-buffer buffer)
              (overlook-process-report buffer 'bell))
            (should-not (buffer-local-value 'overlook-process-bell buffer))
            (overlook-process-report buffer 'bell)
            (should (buffer-local-value 'overlook-process-bell buffer))
            (should (overlook-row-attention (overlook-process--row buffer)))
            (should (eq (overlook-row-face (overlook-process--row buffer)) 'overlook-agent-waiting))
            (should (overlook-process-running-p buffer))
            (save-window-excursion
              (switch-to-buffer buffer)
              (overlook-process--acknowledge))
            (should-not (buffer-local-value 'overlook-process-bell buffer))
            (should (overlook-process-running-p buffer))
            (should-not (overlook-row-attention (overlook-process--row buffer))))
        (kill-buffer buffer)))))

(ert-deftest overlook-process-a-killed-buffer-redraws-after-a-mode-change ()
  (overlook-process-test--with-projects '(("shop" . "/shop/"))
    (let ((buffer (overlook-process-test--buffer "/shop/")))
      (with-current-buffer buffer
        (fundamental-mode)
        (should (memq #'overlook-process--killed kill-buffer-hook))
        (should (overlook-process-p buffer)))
      (kill-buffer buffer))))

(ert-deftest overlook-process-finishing-refreshes-once ()
  (overlook-process-test--with-projects '(("shop" . "/shop/"))
    (let* ((buffer (overlook-process-test--buffer "/shop/"))
           (count 0)
           (overlook-refresh-hook (list (lambda () (cl-incf count)))))
      (unwind-protect
          (progn
            (overlook-process-report buffer 'started)
            (setq count 0)
            (overlook-process-report buffer 'finished 0)
            (should (= count 1))
            (overlook-process-report buffer 'finished 1)
            (should (= count 2)))
        (kill-buffer buffer)))))

(ert-deftest overlook-process-row-offers-what-the-frontend-can-do ()
  (overlook-process-test--with-projects '(("shop" . "/shop/"))
    (let* ((interrupted nil)
           (buffer (overlook-process-test--buffer
                    "/shop/" `((interrupt . ,(lambda () (setq interrupted (current-buffer))))
                               (brief . "npm run dev"))))
           (names (lambda () (mapcar (lambda (command) (plist-get command :name))
                                     (overlook-row-commands (overlook-process--row buffer))))))
      (unwind-protect
          (progn
            (should (equal (funcall names) '("interrupt" "kill")))
            (should (string-match-p "server  npm run dev"
                                    (overlook-process-test--text (overlook-process--row buffer))))
            (overlook-process-interrupt buffer)
            (should (eq interrupted buffer))
            (save-window-excursion
              (switch-to-buffer buffer)
              (overlook-process-report buffer 'exited 0))
            (should (equal (funcall names) '("kill")))
            (should (string-match-p "server exited"
                                    (overlook-process-test--text (overlook-process--row buffer))))
            (should (overlook-row-dim (overlook-process--row buffer)))
            (overlook-process-kill buffer)
            (should-not (buffer-live-p buffer)))
        (when (buffer-live-p buffer) (kill-buffer buffer))))))

(ert-deftest overlook-process-tracks-compilations-but-not-searches ()
  (overlook-process-test--with-projects `(("shop" . ,(file-name-as-directory temporary-file-directory)))
    (let ((default-directory temporary-file-directory)
          (compilation-start-hook nil)
          (compilation-finish-functions nil)
          (overlook-process-mode nil))
      (overlook-process-mode 1)
      (unwind-protect
          (let ((buffer (compilation-start "exit 3" nil (lambda (_) "*overlook-compile*"))))
            (unwind-protect
                (progn
                  (should (overlook-process-p buffer))
                  (should (equal (overlook-process-get buffer 'label) "overlook-compile"))
                  (should (equal (overlook-process--brief buffer) "exit 3"))
                  (should (eq (buffer-local-value 'overlook-process-status buffer) 'working))
                  (with-timeout (10 (error "Compilation did not finish"))
                    (while (overlook-process-running-p buffer)
                      (accept-process-output nil 0.05)))
                  (should (eql (buffer-local-value 'overlook-process-exit buffer) 3))
                  (let ((grep (compilation-start "true" 'grep-mode (lambda (_) "*overlook-grep*"))))
                    (unwind-protect (should-not (overlook-process-p grep))
                      (let ((kill-buffer-query-functions nil)) (kill-buffer grep)))))
              (let ((kill-buffer-query-functions nil)) (kill-buffer buffer))))
        (overlook-process-mode -1)))))

(ert-deftest overlook-process-ghostel-reads-exit-status-from-sentinel-events ()
  (should (eql (overlook-process-ghostel--exit-status "finished\n") 0))
  (should (eql (overlook-process-ghostel--exit-status "exited abnormally with code 7\n") 7))
  (should-not (overlook-process-ghostel--exit-status "killed\n")))

(ert-deftest overlook-process-ghostel-describes-programs-and-shells ()
  (with-temp-buffer
    (rename-buffer "*shop-ghostel*" t)
    (let ((ghostel-identity '((kind . exec) (command "/usr/bin/npm" "run" "dev")))
          (ghostel-title "~/shop"))
      (let ((identity (overlook-process-ghostel--identity)))
        (should (equal (alist-get 'label identity) "npm"))
        (should (equal (alist-get 'brief identity) "/usr/bin/npm run dev"))
        (should (alist-get 'restart identity)))
      (setq ghostel-identity '((kind . term) (instance . 1)))
      (let ((identity (overlook-process-ghostel--identity)))
        (should (equal (alist-get 'label identity) "shop-ghostel"))
        (should (equal (funcall (alist-get 'brief identity)) "~/shop"))
        (should-not (alist-get 'restart identity))))))

(ert-deftest overlook-process-text-prefers-what-the-terminal-holds ()
  (with-temp-buffer
    (insert "stale\nframe\n\n")
    (should (equal (overlook-process-text (current-buffer)) "stale\nframe"))
    (let ((overlook-process-text-functions
           (list #'ignore (lambda () (format "%s\nlive 1\nlive 2\n" (buffer-name))))))
      (should (equal (overlook-process-text (current-buffer) 2) "live 1\nlive 2")))))

;; A native PTY's pipe says "finished" whatever the status; the status ends its output.
(ert-deftest overlook-process-ghostel-keeps-the-native-exit-status ()
  (let ((pipe (make-pipe-process :name "overlook-native" :noquery t)))
    (unwind-protect
        (progn
          (overlook-process-ghostel--note-exit pipe "2")
          (should-not (process-get pipe 'overlook-process-exit))
          (process-put pipe 'ghostel--native-pid 1)
          (overlook-process-ghostel--note-exit pipe "(ghostel--set-title \"x 12\")")
          (should-not (process-get pipe 'overlook-process-exit))
          (overlook-process-ghostel--note-exit pipe "(ghostel--set-title \"x\")\n137")
          (should (eql (process-get pipe 'overlook-process-exit) 137))
          (overlook-process-ghostel--note-exit pipe "2")
          (should (eql (process-get pipe 'overlook-process-exit) 2))
          ;; A form cut short by the chunk is no number, however it ends.
          (process-put pipe 'overlook-process-exit nil)
          (overlook-process-ghostel--note-exit pipe "(ghostel--x 12")
          (should-not (process-get pipe 'overlook-process-exit))
          (let ((ghostel--event-buf "(ghostel--x "))
            (overlook-process-ghostel--note-exit pipe "1)\n9")
            (should (eql (process-get pipe 'overlook-process-exit) 9))))
      (delete-process pipe))))

;;; overlook-process-test.el ends here
