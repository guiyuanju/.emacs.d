;;; iuiw-image-view-test.el --- Tests for iuiw-image-view -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'iuiw-image-view)

(ert-deftest iuiw-image-view-test-svg-size ()
  (should (equal (iuiw-image-view--svg-size "<svg viewBox=\"0 0 2523 453.5\"><svg viewBox=\"-1 -1 5 5\">")
                 '(2523 . 453.5)))
  (should (equal (iuiw-image-view--svg-size "<svg viewBox='-16,-16,88,930'>") '(88 . 930)))
  (should-not (iuiw-image-view--svg-size "<svg width=\"5\">"))
  (should (equal (iuiw-image-view--svg-size "<svg viewBox=\"0 0 1200 6e2\">") '(1200 . 600.0)))
  (should (equal (iuiw-image-view--svg-size "<svg width=\"100%\" height=\"100%\" viewBox=\"0 0 8 4\">")
                 '(8 . 4)))
  (should (equal (iuiw-image-view--svg-size "<svg stroke-width=\"1\" height=\"2\" viewBox=\"0 0 8 4\">")
                 '(8 . 4))))

(ert-deftest iuiw-image-view-test-svg-size-left-to-webkit ()
  (should-not (iuiw-image-view--svg-size
               "<svg width=\"800\" height=\"400\"><marker viewBox=\"0 0 10 10\"/></svg>"))
  (should-not (iuiw-image-view--svg-size "<svg><marker viewBox=\"0 0 10 10\"/></svg>"))
  (should-not (iuiw-image-view--svg-size
               "<svg width=\"1200px\" height=\"600px\" viewBox=\"0 0 12 6\">")))

(ert-deftest iuiw-image-view-test-negative-prefix ()
  (let (js)
    (cl-letf (((symbol-function 'iuiw-webapp-session) #'ignore)
              ((symbol-function 'xwidget-webkit-execute-script)
               (lambda (_session script) (setq js script))))
      (iuiw-image-view-up -1)
      (should (equal js "View.lines(0, -(-1))")))))

(ert-deftest iuiw-image-view-test-agent-shell-opens-images ()
  "agent-shell replaces the default opener, so the wrapper goes on the variable."
  (require 'agent-shell)
  (let ((agent-shell-markdown-open-file-function agent-shell-markdown-open-file-function)
        (png (make-temp-file "iuiw" nil ".png")) shown)
    (unwind-protect
        (cl-letf (((symbol-function 'iuiw-image-view-file)
                   (lambda (file) (setq shown file) (selected-window))))
          (add-function :around agent-shell-markdown-open-file-function #'iuiw-image-view-open-file)
          (agent-shell-markdown-visit-file :file png)
          (should (equal shown png)))
      (delete-file png))))

(ert-deftest iuiw-image-view-test-page-fills-placeholders ()
  (let ((page (iuiw-image-view--page "<svg viewBox=\"0 0 10 20\"/>" "image/svg+xml")))
    (should (string-search "w: 10, h: 20," page))
    (should (string-search (concat "data:image/svg+xml;base64,"
                                   (base64-encode-string "<svg viewBox=\"0 0 10 20\"/>" t))
                           page))
    (should-not (let ((case-fold-search nil)) (string-match-p "@[A-Z]+@" page)))))

(ert-deftest iuiw-image-view-test-only-takes-images ()
  (let ((png (make-temp-file "iuiw" nil ".PNG")) shown)
    (unwind-protect
        (cl-letf (((symbol-function 'iuiw-image-view-file)
                   (lambda (file) (setq shown file) 'viewer)))
          (should (eq (iuiw-image-view-open-file #'ignore png) 'viewer))
          (should (equal shown png))
          (should (eq (iuiw-image-view-open-file (lambda (_) 'other) "/tmp/a.el") 'other))
          (should (eq (iuiw-image-view-open-file (lambda (_) 'other) "/none/a.png") 'other)))
      (delete-file png))))

;;; iuiw-image-view-test.el ends here
