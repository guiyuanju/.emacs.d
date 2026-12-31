;;; iuiw-agent-shell-d2-test.el --- Tests for iuiw-agent-shell-d2 -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'agent-shell)
(require 'iuiw-agent-shell-d2)

(defun iuiw-agent-shell-d2-test--convert (markdown)
  "Render MARKDOWN with the d2 renderer on, as if images could be shown."
  (clrhash iuiw-agent-shell-d2--cache)
  (cl-letf (((symbol-function 'display-images-p) #'always))
    (let ((agent-shell-markdown-render-functions '(iuiw-agent-shell-d2-render)))
      (agent-shell-markdown-convert markdown))))

(ert-deftest iuiw-agent-shell-d2-test-renders-block-as-image ()
  (skip-unless (and (executable-find iuiw-agent-shell-d2-program) (executable-find "d2")))
  (let* ((s (iuiw-agent-shell-d2-test--convert
             "Before\n\n```d2\na: 开始\na -> b\n```\nAfter **bold**\n"))
         (pos (string-search "```d2" s))
         (image (get-text-property pos 'display s)))
    (should (eq (car image) 'image))
    (should (eq (plist-get (cdr image) :type) 'svg))
    (should (equal (get-text-property pos 'agent-shell-markdown-source s)
                   "```d2\na: 开始\na -> b\n```"))
    ;; The image stops before the newline; later markdown still renders.
    (should-not (get-text-property (string-search "\nAfter" s) 'display s))
    (should (string-suffix-p "After bold\n" (substring-no-properties s)))))

(ert-deftest iuiw-agent-shell-d2-test-leaves-invalid-block-as-code ()
  (skip-unless (and (executable-find iuiw-agent-shell-d2-program) (executable-find "d2")))
  (let ((s (iuiw-agent-shell-d2-test--convert "```d2\na -> {\n```\n")))
    (should-not (string-search "```" s))
    (should-not (get-text-property (string-search "a -> {" s) 'display s))))

(ert-deftest iuiw-agent-shell-d2-test-skips-open-block ()
  (let ((iuiw-agent-shell-d2-program "/nonexistent/d2-must-not-run"))
    (cl-letf (((symbol-function 'executable-find) #'always))
      (let ((s (iuiw-agent-shell-d2-test--convert "```d2\na -> b\n")))
        (should-not (get-text-property 0 'display s))))))

;;; iuiw-agent-shell-d2-test.el ends here
