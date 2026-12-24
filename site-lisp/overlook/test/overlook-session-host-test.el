;;; overlook-session-host-test.el --- Tests for overlook-session-host -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'agent-shell)
(require 'overlook)
(require 'overlook-session-host)

(defmacro overlook-session-host-test--shell (serving &rest body)
  "Run BODY in a shell's buffer, with the daemon running if SERVING."
  (declare (indent 1))
  `(with-temp-buffer
     (setq major-mode 'agent-shell-mode)
     (cl-letf (((symbol-function 'executable-find) (lambda (&rest _) "/bin/x"))
               ((symbol-function 'overlook-session-host--serving-p) (lambda () ,serving)))
       ,@body)))

(ert-deftest overlook-session-host-wraps-a-shells-agent ()
  (overlook-session-host-test--shell t
    (let* ((overlook-session-host-program "sessiond")
           (overlook-session-host-socket "/s")
           (args (list :command "agent" :command-params '("-x") :environment-variables '("A=1")
                       :context-buffer (current-buffer)))
           (wrapped (overlook-session-host--wrap args)))
      (should (equal (plist-get wrapped :command) "sessiond"))
      (should (equal (plist-get wrapped :command-params)
                     '("attach" "-socket" "/s" "--" "agent" "-x")))
      (should (equal (plist-get wrapped :environment-variables) '("A=1")))
      (should (equal (plist-get args :command) "agent")))))

(ert-deftest overlook-session-host-starts-agents-directly-without-the-daemon ()
  (overlook-session-host-test--shell nil
    (let ((args (list :command "agent" :context-buffer (current-buffer))))
      (should (eq (overlook-session-host--wrap args) args)))))

(ert-deftest overlook-session-host-leaves-other-clients-and-remote-shells ()
  (let ((args (list :command "agent")))
    (should (eq (overlook-session-host--wrap args) args)))
  (overlook-session-host-test--shell t
    (let* ((default-directory "/ssh:host:/tmp/")
           (args (list :command "agent" :context-buffer (current-buffer))))
      (should (eq (overlook-session-host--wrap args) args)))))

(ert-deftest overlook-session-host-announces-turns-from-elsewhere ()
  (with-temp-buffer
    (let* (log
           (state (list (cons :buffer (current-buffer))
                        (cons :active-requests '(((:method . "session/push") (:id . "host-1")))))))
      (cl-letf (((symbol-function 'agent-shell--emit-event)
                 (lambda (&rest args)
                   (push (cons (plist-get args :event)
                               (map-elt (plist-get args :data) :prompt))
                         log)))
                ((symbol-function 'agent-shell--prompt-queue-process-next)
                 (lambda () (push 'queue log))))
        (overlook-session-host--push-started
         :state state :acp-request '((id . "host-1") (params (prompt . [((type . "text") (text . "hi"))]))))
        (overlook-session-host--push-started
         :state state :acp-request '((id . "refused") (params (prompt . []))))
        (overlook-session-host--push-ended
         (lambda (&rest args) (push 'end log) (funcall (plist-get args :on-finished)))
         :state state :on-finished (lambda () (agent-shell--prompt-queue-process-next))))
      (should (equal (nreverse log) '((input-submitted . "hi") end (turn-complete) queue))))))

(defmacro overlook-session-host-test--rejoin (saved sessions &rest body)
  "Run BODY after rejoining SAVED agents given the daemon's SESSIONS.
BODY sees the sessions `resumed' and projects `opened', latest first."
  (declare (indent 2))
  `(let ((overlook-agent-saved ,saved) (overlook-agent-mode t) resumed opened)
     (cl-letf (((symbol-function 'overlook-agent-load-saved) #'ignore)
               ((symbol-function 'overlook-ensure-project) (lambda (name) (push name opened)))
               ((symbol-function 'overlook-agent-resume)
                (lambda (saved)
                  (when (equal (alist-get 'session saved) "bad") (user-error "Gone"))
                  (push (alist-get 'session saved) resumed)
                  (current-buffer))))
       (overlook-session-host--resume-left ,sessions)
       ,@body)))

(ert-deftest overlook-session-host-rejoins-only-agents-left-alone ()
  (overlook-session-host-test--rejoin
      '(((session . "bad")) ((session . "mine") (project . "p")) ((session . "ended")) ((session . "other")))
      '(((id . "bad") (clients . 0)) ((id . "mine") (clients . 0))
        ((id . "other") (clients . 1)) ((id . "unknown") (clients . 0)))
    (should (equal resumed '("mine")))
    (should (equal opened '("p")))))

(ert-deftest overlook-session-host-notifies-once-of-a-rejoined-agent-waiting ()
  (with-temp-buffer
    (setq-local overlook-agent-status 'waiting)
    (let ((overlook-agent-notify 'unfocused) (overlook-agent--focused-function #'always) (sent 0))
      (overlook-session-host-test--rejoin
          '(((session . "a"))) '(((id . "a") (status . "waiting") (clients . 0)))
        (cl-letf (((symbol-function 'run-at-time) (lambda (_time _repeat fn &rest args) (apply fn args)))
                  ((symbol-function 'overlook-agent--notify)
                   (lambda (_) (should (eq overlook-agent-notify t)) (setq sent (1+ sent)))))
          (run-hooks 'overlook-agent-attention-hook)
          (run-hooks 'overlook-agent-attention-hook)
          (should (= sent 1)))))))

(ert-deftest overlook-session-host-lists-sessions ()
  (let* ((dir (make-temp-file "/tmp/osh" t))
         (overlook-session-host-socket (expand-file-name "s" dir))
         (got 'none)
         (server (make-network-process
                  :name "osh" :server t :family 'local :service overlook-session-host-socket
                  :coding 'utf-8 :noquery t
                  :filter (lambda (client request)
                            (should (equal request "{\"op\":\"list\"}\n"))
                            (process-send-string client "{\"sessions\":[{\"id\":\"a\",\"title\":\"标题\"}]}\n")
                            (delete-process client)))))
    (unwind-protect
        (progn
          (overlook-session-host--list (lambda (sessions) (setq got sessions)))
          (with-timeout (5) (while (eq got 'none) (accept-process-output nil 0.05)))
          (should (equal got '(((id . "a") (title . "标题")))))
          (should-not (get-buffer " *overlook-session-host*")))
      (delete-process server)
      (delete-directory dir t))))

;;; overlook-session-host-test.el ends here
