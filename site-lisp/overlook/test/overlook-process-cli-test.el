;;; overlook-process-cli-test.el --- Tests for bin/overlook-process's Emacs side -*- lexical-binding: t; -*-

(require 'ert)
(require 'overlook-process-cli)

(defmacro overlook-process-cli-test--with (&rest body)
  "Run BODY with projects shop and blog at temporary folders `root' and `blog'."
  (declare (indent 0))
  `(let* ((root (file-name-as-directory (make-temp-file "overlook-cli" t)))
          (blog (file-name-as-directory (make-temp-file "overlook-cli-blog" t)))
          (overlook-projects-function (lambda () '("shop" "blog")))
          (overlook-current-project-function (lambda () "blog"))
          (overlook-project-root-function
           (lambda (name) (cdr (assoc name (list (cons "shop" root) (cons "blog" blog))))))
          (overlook-add-to-project-function #'ignore)
          (overlook-worktrees-functions nil)
          (overlook-refresh-hook nil)
          (overlook-process-run-function #'overlook-process-run-compilation)
          (compilation-start-hook nil)
          (compilation-finish-functions nil)
          (overlook-process-mode nil))
     (overlook-process-mode 1)
     (unwind-protect (progn ,@body)
       (overlook-process-mode -1)
       (dolist (buffer (overlook-process-buffers))
         (overlook-process-kill buffer))
       (delete-directory root t)
       (delete-directory blog t))))

(defvar overlook-process-cli-test--environment nil
  "The caller's environment, NUL separated, the calls pass.")

(defun overlook-process-cli-test--call (directory &rest args)
  "Run bin/overlook-process's Emacs side with ARGS in DIRECTORY.
Returns (CODE ID TEXT)."
  (let ((output (make-temp-file "overlook-cli-out"))
        (encode (lambda (text) (base64-encode-string (encode-coding-string text 'utf-8) t))))
    (unwind-protect
        (progn
          (apply #'overlook-process-cli output (funcall encode "") (funcall encode directory)
                 (funcall encode (or overlook-process-cli-test--environment ""))
                 (mapcar encode args))
          (with-temp-buffer
            (insert-file-contents output)
            (goto-char (point-min))
            (looking-at "\\([0-9]+\\)\t\\(.*\\)\n")
            (list (string-to-number (match-string 1))
                  (let ((id (match-string 2))) (and (not (string-empty-p id)) id))
                  (string-trim-right (buffer-substring (match-end 0) (point-max))))))
      (delete-file output))))

(defun overlook-process-cli-test--finish (buffer)
  "Wait until program BUFFER's command finished."
  (with-timeout (10 (error "%s did not finish" (buffer-name buffer)))
    (while (overlook-process-running-p buffer)
      (accept-process-output nil 0.05))))

(ert-deftest overlook-process-cli-runs-once-reads-and-waits ()
  (overlook-process-cli-test--with
    (pcase-let ((`(,code ,id ,text) (overlook-process-cli-test--call
                                     root "run" "--label" "ask" "--" "read a; echo got $a; exit 3")))
      (should (= code 0))
      (should (equal id "*shop: ask*"))
      (should (string-prefix-p "Started ask" text))
      (let ((buffer (get-buffer id)))
        (should (equal (overlook-process-get buffer 'project) "shop"))
        (should (equal (nth 2 (overlook-process-cli-test--call root "state" "ask")) "running"))
        (should (string-match-p "left alone"
                                (nth 2 (overlook-process-cli-test--call
                                        root "run" "--label" "ask" "--" "read a; echo got $a; exit 3"))))
        (should (equal (nth 2 (overlook-process-cli-test--call root "send" "ask" "hello"))
                       "Sent to *shop: ask*."))
        (overlook-process-cli-test--finish buffer)
        (should (equal (nth 2 (overlook-process-cli-test--call root "state" "ask")) "exit 3"))
        (should (string-match-p "got hello" (nth 2 (overlook-process-cli-test--call root "capture" "ask"))))
        (should (string-match-p "\\`ask  finished 3  shop  \\*shop: ask\\*"
                                (nth 2 (overlook-process-cli-test--call root "ps"))))
        (let ((fields (aref (json-read-from-string
                             (nth 2 (overlook-process-cli-test--call root "ps" "--json")))
                            0)))
          (should (equal (alist-get 'label fields) "ask"))
          (should (equal (alist-get 'exit fields) 3)))
        ;; Run again once finished: the same buffer, the new command.
        (should (string-prefix-p "Started"
                                 (nth 2 (overlook-process-cli-test--call
                                         root "run" "--label" "ask" "--" "echo again"))))
        (should (eq (get-buffer "*shop: ask*") buffer))
        (overlook-process-cli-test--finish buffer)
        (should (equal (nth 2 (overlook-process-cli-test--call root "state" "ask")) "exit 0"))))))

(ert-deftest overlook-process-cli-names-a-label-or-an-id ()
  (overlook-process-cli-test--with
    (overlook-process-cli-test--call root "run" "--" "sleep 30")
    (overlook-process-cli-test--call blog "run" "--" "sleep 30")
    (should (get-buffer "*shop: sleep*"))
    (should (get-buffer "*blog: sleep*"))
    ;; The project's own first; from no project, the label is ambiguous.
    (should (equal (nth 1 (overlook-process-cli-test--call root "state" "sleep")) "*shop: sleep*"))
    (overlook-process-kill (get-buffer "*blog: sleep*"))
    (overlook-process-cli-test--call (expand-file-name "~/") "run" "--cwd" root "--label" "sleep"
                                     "--" "sleep 30")
    (pcase-let ((`(,code ,_ ,text) (overlook-process-cli-test--call "/" "state" "sleep")))
      (should (= code 0))
      (should (equal text "running")))
    (should (equal (nth 1 (overlook-process-cli-test--call "/" "state" "*shop: sleep*")) "*shop: sleep*"))
    (pcase-let ((`(,code ,_ ,text) (overlook-process-cli-test--call root "capture" "nope")))
      (should (= code 3))
      (should (string-prefix-p "error: No program nope" text)))
    (should (equal (nth 2 (overlook-process-cli-test--call root "stop" "sleep")) "Interrupted *shop: sleep*."))
    (overlook-process-cli-test--finish (get-buffer "*shop: sleep*"))
    (should (equal (nth 2 (overlook-process-cli-test--call root "state" "sleep")) "exit 130"))))

(ert-deftest overlook-process-cli-ambiguous-labels-list-the-candidates ()
  (overlook-process-cli-test--with
    (overlook-process-cli-test--call root "run" "--label" "w" "--" "sleep 30")
    (overlook-process-cli-test--call blog "run" "--label" "w" "--" "sleep 30")
    (pcase-let ((`(,code ,_ ,text) (overlook-process-cli-test--call "/" "kill" "w")))
      (should (= code 3))
      (should (string-match-p "ambiguous" text))
      (should (string-match-p "\\*shop: w\\*" text))
      (should (string-match-p "\\*blog: w\\*" text)))))

(ert-deftest overlook-process-cli-refuses-bad-usage ()
  (overlook-process-cli-test--with
    (dolist (args '(("bogus") ("run") ("run" "--nope" "--" "x") ("capture") ("capture" "x" "--tail" "y")
                    ("send" "x") ("key" "x") ("ps" "extra")))
      (should (= (car (apply #'overlook-process-cli-test--call root args)) 2)))
    (should (= (car (overlook-process-cli-test--call root "run" "--cwd" "/no/such/dir" "--" "true")) 1))))

(ert-deftest overlook-process-cli-keys-are-terminal-bytes ()
  (should (equal (overlook-process-cli--key "enter") "\r"))
  (should (equal (overlook-process-cli--key "ctrl+c") "\C-c"))
  (should (equal (overlook-process-cli--key "Ctrl+D") "\C-d"))
  (should (equal (overlook-process-cli--key "up") "\e[A"))
  (should-error (overlook-process-cli--key "hyper+x") :type 'overlook-process-cli-error))

(ert-deftest overlook-process-cli-labels-a-command-by-its-program ()
  (should (equal (overlook-process-label-of "npm run dev") "npm"))
  (should (equal (overlook-process-label-of "PORT=3000 ./bin/server --x") "server"))
  (should (equal (overlook-process-cli--command '("go" "test" "./...")) "go test ./..."))
  (should (equal (overlook-process-cli--command '("echo a | tr a b")) "echo a | tr a b")))

(ert-deftest overlook-process-cli-label-taken-by-another-command-is-refused ()
  (overlook-process-cli-test--with
    (overlook-process-cli-test--call root "run" "--" "sleep 30")
    (pcase-let ((`(,code ,_ ,text) (overlook-process-cli-test--call root "run" "--" "sleep 31")))
      (should (= code 3))
      (should (string-match-p "sleep runs sleep 30 already" text))
      (should (string-match-p "another --label" text)))
    (should (= (car (overlook-process-cli-test--call root "run" "--label" "nap" "--" "sleep 31")) 0))
    (should (get-buffer "*shop: nap*"))))

(ert-deftest overlook-process-cli-a-live-process-is-never-run-over ()
  (overlook-process-cli-test--with
    (pcase-let ((`(,_ ,id ,_) (overlook-process-cli-test--call root "run" "--label" "w" "--" "sleep 30")))
      (let ((buffer (get-buffer id)))
        ;; Running, though no longer reported as running.
        (with-current-buffer buffer (setq overlook-process-status 'idle))
        (should (overlook-process-live-p buffer))
        (should (= (car (overlook-process-cli-test--call root "run" "--label" "w" "--" "sleep 30")) 3))
        (should (process-live-p (get-buffer-process buffer)))))))

(ert-deftest overlook-process-cli-outside-projects-belongs-to-none ()
  (overlook-process-cli-test--with
    (pcase-let ((`(,code ,id ,_) (overlook-process-cli-test--call "/" "run" "--label" "w" "--" "sleep 30")))
      (should (= code 0))
      (should (equal id "*w*"))
      (should-not (overlook-process-get (get-buffer id) 'project))
      ;; Whichever project the user looks at, it is found, not started again.
      (let ((overlook-current-project-function (lambda () "shop")))
        (should (string-match-p "left alone"
                                (nth 2 (overlook-process-cli-test--call "/" "run" "--label" "w"
                                                                        "--" "sleep 30"))))))))

(ert-deftest overlook-process-cli-runs-in-the-callers-environment ()
  (overlook-process-cli-test--with
    (let ((overlook-process-cli-test--environment
           (concat "PATH=" (getenv "PATH") "\0OVERLOOK_PROBE=from caller\0COURIER_ID=claude@x\0OVERLOOK_AGENT=claude@x\0")))
      (pcase-let ((`(,_ ,id ,_) (overlook-process-cli-test--call
                                 root "run" "--label" "env" "--"
                                 "echo probe=$OVERLOOK_PROBE agent=${OVERLOOK_AGENT:-none}${COURIER_ID:-none}")))
        (overlook-process-cli-test--finish (get-buffer id))
        (let ((text (nth 2 (overlook-process-cli-test--call root "capture" "env"))))
          (should (string-match-p "probe=from caller" text))
          (should (string-match-p "agent=nonenone" text)))))))

;;; overlook-process-cli-test.el ends here
