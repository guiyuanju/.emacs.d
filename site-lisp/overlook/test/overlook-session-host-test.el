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

(defun overlook-session-host-test--settled (state id result)
  "Tell STATE's shell that request ID got RESULT elsewhere."
  (overlook-session-host--ask-settled
   `((:state . ,state)
     (:acp-notification (method . "_overlook/ask_settled")
                        (params (sessionId . "s") (requestId . ,id) (result . ,result))))))

(ert-deftest overlook-session-host-leaves-a-killed-agent-dead ()
  (let ((on overlook-session-host-mode)
        (process (start-process "osh-agent" nil "sleep" "60"))
        (asked 0))
    (set-process-query-on-exit-flag process nil)
    (unwind-protect
        (with-temp-buffer
          (overlook-session-host-mode 1)
          (setq-local agent-shell--state
                      `((:supports-session-list . t) (:session . ((:id . "s")))
                        (:client . ((:process . ,process)))))
          (cl-letf (((symbol-function 'acp-send-request)
                     (lambda (&rest _) (setq asked (1+ asked)))))
            (agent-shell--refresh-session-title)
            (should (= asked 1))
            (delete-process process)
            (agent-shell--refresh-session-title)
            (should (= asked 1))))
      (delete-process process)
      (overlook-session-host-mode (if on 1 -1)))))

(ert-deftest overlook-session-host-takes-down-a-permission-answered-elsewhere ()
  (let* (answers
         (state (list (cons :client 'client)
                      (cons :tool-calls '(("other" (:title . "x"))
                                          ("t1" (:permission-request-id . "ask-1")))))))
    (cl-letf (((symbol-function 'agent-shell--send-permission-response)
               (lambda (&rest args) (push args answers))))
      (should (overlook-session-host-test--settled
               state "ask-1" '((outcome (outcome . "selected") (optionId . "yes")))))
      (should (overlook-session-host-test--settled state "ask-1" nil))
      (should (overlook-session-host-test--settled state "ask-gone" nil))
      (should-not (overlook-session-host--ask-settled
                   `((:state . ,state) (:acp-notification (method . "session/update"))))))
    (should (equal (mapcar (lambda (args) (mapcar (lambda (key) (plist-get args key))
                                                  '(:request-id :tool-call-id :option-id :cancelled)))
                           (nreverse answers))
                   '(("ask-1" "t1" "yes" nil) ("ask-1" "t1" nil t))))))

(ert-deftest overlook-session-host-takes-down-a-form-answered-elsewhere ()
  (with-temp-buffer
    (let* (events
           (form (lambda () (list (cons :status 'pending)
                                  (cons :fields '(((:key . "q") (:type . single-select))
                                                  ((:key . "m") (:type . multi-select)))))))
           (state (list (cons :buffer (current-buffer)) (cons :client nil) (cons :active-requests nil)
                        (cons :tool-calls nil)
                        (cons :elicitations (list (cons "ask-1" (funcall form))
                                                  (cons "ask-2" (funcall form)))))))
      (cl-letf (((symbol-function 'acp-send-response) #'ignore)
                ((symbol-function 'agent-shell-elicitation--settle) #'ignore)
                ((symbol-function 'agent-shell-elicitation--render) #'ignore)
                ((symbol-function 'agent-shell--jump-to-latest-pending-prompt-in-all-buffers) #'ignore)
                ((symbol-function 'agent-shell--cancel-idle-timer) #'ignore)
                ((symbol-function 'agent-shell--append-transcript) #'ignore)
                ((symbol-function 'agent-shell-elicitation--make-settled-text) (lambda (_) ""))
                ((symbol-function 'agent-shell--emit-event)
                 (lambda (&rest args) (push (plist-get args :data) events))))
        (overlook-session-host-test--settled
         state "ask-1" '((action . "accept") (content (q . "red") (m . ["a" "b"]))))
        (overlook-session-host-test--settled state "ask-2" nil))
      (should (equal (mapcar (lambda (data) (map-elt data :action)) events) '(cancel accept)))
      (let ((values (map-elt (cadr events) :values)))
        (should (equal (map-elt values "q") "red"))
        (should (equal (map-elt values "m") '("a" "b")))))))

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

(ert-deftest overlook-session-host-rejoins-as-the-loaded-configuration-says ()
  (let ((overlook-session-host-rejoin-function #'ignore) (got nil))
    (cl-letf* ((require (symbol-function 'require))
               ((symbol-function 'overlook-session-host--list)
                (lambda (callback) (funcall callback '(session))))
               ((symbol-function 'require)
                (lambda (feature &rest args)
                  (if (eq feature 'overlook)
                      (setq overlook-session-host-rejoin-function (lambda (sessions) (setq got sessions)))
                    (apply require feature args)))))
      (overlook-session-host-rejoin))
    (should (equal got '(session)))))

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
