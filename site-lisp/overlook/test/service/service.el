;;; service.el --- overlook-service.el against the real daemon -*- lexical-binding: t; -*-

;; Run by run.sh: a batch Emacs with the real agent-shell, a daemon of its
;; own and the fake agent.  $DIR is the daemon's directory, $BIN the programs'.

(require 'ert)
(require 'overlook)
(require 'overlook-agent-shell)
(require 'overlook-service)

(defvar test-dir (getenv "DIR"))
(defvar test-bin (getenv "BIN"))
(defvar test-projects '("main" "shop"))
(defvar test-ensured nil)

(setq overlook-session-host-program (expand-file-name "overlook-sessiond" test-bin)
      overlook-session-host-socket (expand-file-name "s" test-dir)
      overlook-projects-function (lambda () test-projects)
      overlook-current-project-function (lambda () "main")
      overlook-switch-project-function (lambda (name) (push name test-ensured) (cl-pushnew name test-projects :test #'equal))
      overlook-agent-notify-function #'ignore
      overlook-agent-saved-file (expand-file-name "saved.eld" test-dir)
      overlook-agent-forks-file (expand-file-name "forks.eld" test-dir)
      agent-shell-session-strategy 'new
      agent-shell-session-restore-verbosity 'full
      agent-shell-dot-subdir-function (lambda (name) (expand-file-name name test-dir))
      kill-buffer-query-functions nil
      overlook-agent-shell-configs '(("fake" . test-config)))

(defun test-config ()
  (agent-shell-make-agent-config
   :identifier 'fake :mode-line-name "Fake" :buffer-name "Fake"
   :shell-prompt "Fake> " :shell-prompt-regexp "Fake> "
   :default-model-id (lambda () "not to be asked for")
   :client-maker (lambda (buffer)
                   (agent-shell--make-acp-client :command "not-to-be-run" :command-params nil
                                                 :environment-variables '("EXTRA=passed" "OVERLOOK_AGENT=wrong")
                                                 :context-buffer buffer))))

(defun test-until (what ok)
  (let ((end (+ (float-time) 15)))
    (while (not (funcall ok))
      (when (> (float-time) end)
        (error "Not %s; service: %S; buffers: %S" what (cons overlook-agent-saved overlook-service--view) (overlook-agent-buffers)))
      (accept-process-output nil 0.05))))

(defun test-run (program &rest args)
  "Exit status of PROGRAM with ARGS, with Emacs going on meanwhile."
  (let* ((default-directory test-dir)
         (done nil)
         (process (make-process :name program :buffer (generate-new-buffer (format " *%s*" program))
                                :command (cons (expand-file-name program test-bin) args)
                                :sentinel (lambda (&rest _) (setq done t)))))
    (test-until (concat program " done") (lambda () done))
    (process-exit-status process)))

(defun test-overlook (from &rest args)
  "Run overlook as FROM."
  (let ((process-environment (append (list (concat "OVERLOOK_AGENT=" from)
                                           (concat "OVERLOOKD_SOCKET=" overlook-session-host-socket))
                                     process-environment)))
    (should (eq 0 (apply #'test-run "overlook" args)))))

(defun test-agent (id)
  (seq-find (lambda (agent) (equal (alist-get 'id agent) id)) (overlook-service--agents)))

(ert-deftest service ()
  (overlook-agent-mode 1)
  (overlook-agent-shell-mode 1)
  (overlook-service-mode 1)
  (setq overlook-service--opening t)
  (test-until "connected" (lambda () (alist-get 'kinds overlook-service--view)))
  ;; The Claude accounts are the service's.
  (should (equal (overlook-agent-shell-claude-current-account) "login"))
  (overlook-agent-shell-claude-switch-account "home")
  (test-until "switched" (lambda () (equal (overlook-agent-shell-claude-current-account) "home")))
  (let* ((shop (file-name-as-directory (expand-file-name "ws/projects/shop" test-dir)))
         (first (overlook-agent-start "fake" shop nil t)))
    ;; Emacs asks for an agent by name; the service names it.
    (test-until "started" (lambda () (overlook-service--agent first)))
    (should (equal (alist-get 'id (overlook-service--agent first)) "fake@shop"))
    (test-until "ready" (lambda () (overlook-agent-ready-p first)))
    (should (eq first (overlook-service-buffer "fake@shop")))
    ;; One it spawns opens here, in the project of its folder, marked with its parent.
    (test-overlook "fake@shop" "spawn" "fake" "ws/projects/shop" "dig")
    (test-until "child open" (lambda () (overlook-service-buffer "fake@shop-2")))
    (let ((child (overlook-service-buffer "fake@shop-2")))
      (should (string-search "← fake@shop" (overlook-service--mark child)))
      (test-until "child's report" (lambda () (with-current-buffer first
                                                (string-search "fake@shop-2: dig) is done" (buffer-string)))))
      (should (equal (overlook-agent-project child) "shop"))
      ;; Moving it here tells the service, and the other way round.
      (overlook-agent-set-project child "main")
      (test-until "moved there" (lambda () (equal (alist-get 'project (test-agent "fake@shop-2")) "main")))
      (test-overlook "fake@shop-2" "project" "move" "far")
      (test-until "moved here" (lambda () (equal (overlook-agent-project child) "far")))
      (should (member "far" test-ensured))
      ;; Leaving it does not end it; joining it again finds the conversation.
      (kill-buffer child)
      (should (seq-find (lambda (saved) (equal (alist-get 'courier saved) "fake@shop-2")) overlook-agent-saved))
      (accept-process-output nil 1)
      (should (test-agent "fake@shop-2"))
      (should-not (overlook-service-buffer "fake@shop-2"))
      (overlook-agent-resume (seq-find (lambda (saved) (equal (alist-get 'courier saved) "fake@shop-2")) overlook-agent-saved))
      (test-until "back" (lambda () (when-let* ((buffer (overlook-service-buffer "fake@shop-2")))
                                      (with-current-buffer buffer (string-search "echo: " (buffer-string))))))
      ;; Ending it does.
      (overlook-agent-kill (overlook-service-buffer "fake@shop-2"))
      (test-until "ended" (lambda () (not (test-agent "fake@shop-2"))))
      (should-not overlook-agent-saved)
      (should-not (alist-get 'saved overlook-service--view)))
    ;; A task handed off waits at the prompt.  The id just freed is kept a while for a restart.
    (test-overlook "fake@shop" "spawn" "--handoff" "fake" "ws/projects/shop" "do this")
    (test-until "drafted" (lambda () (when-let* ((buffer (overlook-service-buffer "fake@shop-3")))
                                       (with-current-buffer buffer (equal (agent-shell--prompt-input) "do this")))))
    (should-not (alist-get 'parent (test-agent "fake@shop-3")))
    (with-current-buffer (overlook-service-buffer "fake@shop-3") (shell-maker-submit))
    (test-until "draft gone" (lambda () (not (alist-get 'draft (test-agent "fake@shop-3")))))
    ;; A restarted shell keeps the id, and leaves no agent behind.
    (with-current-buffer first (agent-shell-restart))
    (test-until "restarted" (lambda () (and (overlook-service-buffer "fake@shop")
                                            (not (eq first (overlook-service-buffer "fake@shop"))))))
    (accept-process-output nil 1)
    (should (= 2 (length (overlook-service--agents))))
    ;; One closed is the service's to keep; forgetting it here is forgetting it there.
    (let ((buffer (overlook-service-buffer "fake@shop-3")))
      (test-until "turn over" (lambda () (overlook-agent-ready-p buffer)))
      ;; Its end was not seen, until it is.
      (test-until "unseen" (lambda () (alist-get 'unseen (test-agent "fake@shop-3"))))
      (should (eq (buffer-local-value 'overlook-agent-status buffer) 'done))
      (with-current-buffer buffer (overlook-agent--set-status 'idle))
      (test-until "seen" (lambda () (not (alist-get 'unseen (test-agent "fake@shop-3")))))
      (overlook-agent-close buffer))
    (test-until "saved" (lambda () (alist-get 'saved overlook-service--view)))
    (test-until "listed" (lambda () (equal (mapcar (lambda (saved) (alist-get 'courier saved)) overlook-agent-saved)
                                           '("fake@shop-3"))))
    (overlook-agent-resume (car overlook-agent-saved))
    (test-until "resumed" (lambda () (and (overlook-service-buffer "fake@shop-3")
                                          (not (alist-get 'saved overlook-service--view)))))
    (should-not overlook-agent-saved)
    (test-until "resumed one ready" (lambda () (overlook-agent-ready-p (overlook-service-buffer "fake@shop-3"))))
    (overlook-agent-close (overlook-service-buffer "fake@shop-3"))
    (test-until "saved again" (lambda () (alist-get 'saved overlook-service--view)))
    (overlook-agent-forget (car overlook-agent-saved))
    (should-not overlook-agent-saved)
    (accept-process-output nil 1)
    (should-not (alist-get 'saved overlook-service--view))
    ;; Personas are listed, start, and stay out of the projects.
    (should (overlook-service--personas-section))
    (overlook-service--start-persona "owl")
    (test-until "persona" (lambda () (overlook-service-buffer "owl")))
    (should (buffer-local-value 'overlook-detached (overlook-service-buffer "owl")))
    (should (overlook-service--persona-p (cons 'agent (overlook-service-buffer "owl"))))
    (should (overlook-service--personas-section))))

(ert-run-tests-batch-and-exit)
