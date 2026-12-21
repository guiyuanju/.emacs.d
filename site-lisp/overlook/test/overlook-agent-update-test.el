;;; overlook-agent-update-test.el --- Agent update checks -*- lexical-binding: t; -*-

(require 'ert)
(require 'overlook-agent-update)

(defvar elpaca-sources-directory)
(defvar elpaca-builds-directory)

(ert-deftest overlook-agent-update-test-npm-findings ()
  "Missing, outdated and half-installed packages are offered; sound ones are not."
  (let ((overlook-agent-update-npm-packages '(("a" "ok" "old" "gone" "broken"))))
    (cl-letf (((symbol-function 'executable-find)
               (lambda (name &optional _remote) (not (equal name "broken-bin")))))
      (should (equal
               (overlook-agent-update--npm-findings
                '((ok (bin (ok-bin . "x.js")))
                  (old (bin (old-bin . "x.js")))
                  (broken (bin (broken-bin . "x.js")))
                  (gone-not . nil))
                '((old (current . "1.0") (latest . "1.1"))))
               '((npm "old" "1.0→1.1" "old")
                 (npm "gone" "not installed" "gone")
                 (npm "broken" "broken" "broken")))))))

(ert-deftest overlook-agent-update-test-ignore ()
  "Ignored names are left out of the offer; with nothing else left, nothing is offered."
  (let ((overlook-agent-update-ignore '("antigravity-acp"))
        (overlook-agent-update--busy t)
        (overlook-agent-update--verbose nil)
        offered)
    (cl-letf (((symbol-function 'overlook-agent-update--offer)
               (lambda (findings) (setq offered findings))))
      (let ((overlook-agent-update--pending 1)
            (overlook-agent-update--findings
             '((acp "antigravity-acp" "1.0→1.1" nil) (npm "codex-acp" "1→2" "x"))))
        (overlook-agent-update--settle)
        (should (equal offered '((npm "codex-acp" "1→2" "x")))))
      (setq offered nil)
      (let ((overlook-agent-update--pending 1)
            (overlook-agent-update--findings '((acp "antigravity-acp" "1.0→1.1" nil))))
        (overlook-agent-update--settle)
        (should-not offered)
        (should-not overlook-agent-update--busy)))))

;; 运行中只记下要更新的包；启动时合并、删掉 build，elpaca 再整个重编。
(ert-deftest overlook-agent-update-test-elpaca-deferred-to-start ()
  "Accepted Emacs packages are merged and their builds dropped at the next start."
  (let* ((root (make-temp-file "overlook-elpaca" t))
         (elpaca-sources-directory (expand-file-name "sources/" root))
         (elpaca-builds-directory (expand-file-name "builds/" root))
         (overlook-agent-update-elpaca-pending-file (expand-file-name "pending.eld" root))
         (upstream (expand-file-name "upstream" root))
         (source (expand-file-name "pkg" elpaca-sources-directory))
         (build (expand-file-name "pkg" elpaca-builds-directory))
         (overlook-agent-update--busy t)
         (git (lambda (dir &rest args)
                (let ((default-directory (file-name-as-directory dir)))
                  (should (zerop (apply #'call-process "git" nil nil nil args)))))))
    (unwind-protect
        (progn
          (make-directory upstream t)
          (make-directory elpaca-sources-directory t)
          (make-directory build t)
          (funcall git upstream "init" "--quiet" "--initial-branch=main")
          (funcall git upstream "-c" "user.name=t" "-c" "user.email=t@t"
                   "commit" "--quiet" "--allow-empty" "-m" "one")
          (funcall git root "clone" "--quiet" upstream source)
          (funcall git upstream "-c" "user.name=t" "-c" "user.email=t@t"
                   "commit" "--quiet" "--allow-empty" "-m" "two")
          (funcall git source "fetch" "--quiet")
          (cl-letf (((symbol-function 'message) #'ignore))
            (overlook-agent-update--install '((elpaca "pkg" "+1 commit" pkg))))
          (should (equal (overlook-agent-update--elpaca-pending) '(pkg)))
          (should (file-directory-p build))
          (overlook-agent-update-apply-pending)
          (should-not (file-directory-p build))
          (should-not (file-exists-p overlook-agent-update-elpaca-pending-file))
          (let ((default-directory (file-name-as-directory source)))
            (should (equal (string-trim (shell-command-to-string "git log -1 --format=%s"))
                           "two"))))
      (delete-directory root t))))

;;; overlook-agent-update-test.el ends here
