;;; overlook-session-host-test.el --- Tests for overlook-session-host -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'agent-shell)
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

;;; overlook-session-host-test.el ends here
