;;; iuiw-eww-ai-test.el --- AI summary in eww pages -*- lexical-binding: t; -*-

(require 'ert)
(require 'iuiw-eww-ai)

(ert-deftest iuiw-eww-ai-decodes-the-fetched-bytes ()
  (let ((bytes (encode-coding-string "<p>a — b</p>" 'utf-8))
        (latin (encode-coding-string
                "<meta charset=\"iso-8859-1\"><p>café</p>" 'iso-8859-1)))
    (should-not (multibyte-string-p bytes))
    (should (equal (iuiw-eww-ai--decode bytes) "<p>a — b</p>"))
    (should (equal (iuiw-eww-ai--decode latin) "<meta charset=\"iso-8859-1\"><p>café</p>"))
    (should (equal (iuiw-eww-ai--decode "<p>已解码</p>") "<p>已解码</p>"))))

;;; iuiw-eww-ai-test.el ends here
