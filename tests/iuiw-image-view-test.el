;;; iuiw-image-view-test.el --- Tests for iuiw-image-view -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'iuiw-image-view)

(ert-deftest iuiw-image-view-test-svg-size ()
  (should (equal (iuiw-image-view--svg-size "<svg viewBox=\"0 0 2523 453.5\"><svg viewBox=\"-1 -1 5 5\">")
                 '(2523 . 453.5)))
  (should (equal (iuiw-image-view--svg-size "<svg viewBox='-16,-16,88,930'>") '(88 . 930)))
  (should-not (iuiw-image-view--svg-size "<svg width=\"5\">")))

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
