;;; overlook-service-test.el --- Tests for overlook-service -*- lexical-binding: t; -*-

;;; Commentary:

;; The service itself is played here; its own repository tests this with the real one.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'overlook)
(require 'overlook-service)

(defmacro overlook-service-test--agent (entry &rest body)
  "Run BODY in the buffer of an agent the service lists as ENTRY, its session s.
BODY sees the `calls' made to the service, latest first, and the `project'."
  (declare (indent 1))
  `(with-temp-buffer
     (let* ((buffer (current-buffer)) calls project
            (overlook-service--view `((kinds "claude") (agents ((session . "s") ,@,entry)))))
       (cl-letf (((symbol-function 'overlook-agent-buffers) (lambda (&rest _) (list buffer)))
                 ((symbol-function 'overlook-agent-session) (lambda (_) "s"))
                 ((symbol-function 'overlook-agent-project) (lambda (_) project))
                 ((symbol-function 'overlook-agent-set-project) (lambda (_ name) (setq project name)))
                 ((symbol-function 'overlook-ensure-project) #'ignore)
                 ((symbol-function 'overlook-service-call)
                  (lambda (op args &rest _) (push (cons op (alist-get 'args args)) calls))))
         ,@body))))

(ert-deftest overlook-service-is-installed-with-its-courier ()
  (let* ((dir (make-temp-file "osv" t))
         (overlook-session-host-program (expand-file-name "overlook-sessiond" dir)))
    (unwind-protect
        (progn
          (should-not (overlook-service-installed-p))
          (with-temp-file overlook-session-host-program (insert "#!/bin/sh\n"))
          (set-file-modes overlook-session-host-program #o755)
          (should-not (overlook-service-installed-p))
          (make-symbolic-link "overlook-sessiond" (expand-file-name "courier" dir))
          (should (overlook-service-installed-p)))
      (delete-directory dir t))))

(ert-deftest overlook-service-project-follows-the-side-that-changed ()
  (overlook-service-test--agent '((id . "a") (project . "shop"))
    (let ((agent (car (overlook-service--agents))))
      (overlook-service--sync-project buffer agent)
      (should (equal project "shop"))
      (setq project "far")
      (overlook-service--sync-project buffer agent)
      (should (equal calls '(("move" (id . "a") (project . "far")))))
      (should (equal project "far"))
      (overlook-service--sync-project buffer '((id . "a") (session . "s") (project . "near")))
      (should (equal project "near"))
      (should (= (length calls) 1)))))

(ert-deftest overlook-service-has-the-claude-accounts ()
  (overlook-service-test--agent '((id . "a") (kind . "claude") (account . "home"))
    (should-not (overlook-service--accounts))
    (push '(accounts (claude (current . "home") (names "login" "home"))) overlook-service--view)
    (should (equal (overlook-service--accounts) '("home" "login" "home")))
    (overlook-service--sync-account buffer (car (overlook-service--agents)))
    (should (equal overlook-agent-shell--claude-account "home"))
    (overlook-service--accounts "login")
    (should (equal calls '(("account" (kind . "claude") (name . "login")))))))

(ert-deftest overlook-service-is-not-told-of-the-project-for-orphans ()
  (overlook-service-test--agent '((id . "a"))
    (cl-letf (((symbol-function 'overlook-orphan-project) (lambda () "main")))
      (setq project "main")
      (overlook-service--sync-project buffer (car (overlook-service--agents)))
      (should-not calls))))

(ert-deftest overlook-service-puts-a-draft-at-the-prompt-once ()
  (overlook-service-test--agent '((id . "a") (draft . "Do it"))
    (let (inserted (ready nil) (overlook-service--draft-timer nil))
      (cl-letf (((symbol-function 'overlook-agent-get) (lambda (&rest _) t))
                ((symbol-function 'overlook-agent-ready-p) (lambda (_) ready))
                ((symbol-function 'overlook-agent-call) (lambda (_ _ text) (push text inserted)))
                ((symbol-function 'run-at-time) #'ignore))
        (let ((agent (car (overlook-service--agents))))
          (overlook-service--sync-draft buffer agent)
          (should-not inserted)
          (setq ready t)
          (overlook-service--sync-draft buffer agent)
          (overlook-service--sync-draft buffer agent)
          (should (equal inserted '("Do it"))))))))

(ert-deftest overlook-service-marks-the-parent-and-the-mail ()
  (overlook-service-test--agent '((id . "a") (parent . "boss") (mail . 2))
    (should (equal (substring-no-properties (overlook-service--mark buffer)) " ← boss ✉2"))))

(ert-deftest overlook-service-ends-an-agent-only-when-killed-as-one ()
  (overlook-service-test--agent '((id . "a"))
    (let ((overlook-agent-saved nil))
      (cl-letf (((symbol-function 'overlook-agent-p) #'always)
                ((symbol-function 'overlook-agent--saved-entry) (lambda (_) '((session . "s")))))
        (overlook-service--left)
        (should (equal overlook-agent-saved '(((session . "s")))))
        (setq overlook-agent-saved nil)
        (overlook-service--end buffer)
        (should (equal (caar calls) "close"))
        (overlook-service--left)
        (should-not overlook-agent-saved)))))

(ert-deftest overlook-service-knows-a-buffer-whose-session-still-loads ()
  (overlook-service-test--agent '((id . "a"))
    (cl-letf (((symbol-function 'overlook-agent-session) #'ignore))
      (should-not (overlook-service--agent buffer))
      (setq overlook-service--opened "s")
      (should (eq (overlook-service-buffer "a") buffer)))))

(ert-deftest overlook-service-shows-the-persona-asked-once-it-opens ()
  (overlook-service-test--agent '((id . "sage"))
    (let (shown (overlook-service--asked nil) (opened nil))
      (cl-letf (((symbol-function 'overlook-service-call)
                 (lambda (op args callback) (push (cons op (alist-get 'args args)) calls) (funcall callback nil)))
                ((symbol-function 'overlook-service-buffer) (lambda (_) (and opened buffer)))
                ((symbol-function 'display-buffer) (lambda (buffer &rest _) (push buffer shown))))
        (overlook-service-ask "sage" "why?")
        (should (equal calls '(("courier" (args . ["send" "sage" "why?"])))))
        (should-not shown)
        (setq opened t)
        (overlook-service--show-asked)
        (overlook-service--show-asked)
        (should (equal shown (list buffer)))
        (should-error (overlook-service-ask "sage" " ") :type 'user-error)))))

;;; overlook-service-test.el ends here
