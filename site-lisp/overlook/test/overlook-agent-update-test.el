;;; overlook-agent-update-test.el --- Agent update checks -*- lexical-binding: t; -*-

(require 'ert)
(require 'overlook-agent-update)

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

;;; overlook-agent-update-test.el ends here
