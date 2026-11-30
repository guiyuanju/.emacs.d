;;; iuiw-diff.el --- diff-mode and diff-hl settings -*- lexical-binding: t; -*-

;;; Code:

;;;###autoload
(defun iuiw-diff-wrap-at-code ()
  "Wrap diff lines under their code, past the + or - and the indentation."
  ;; The default regexp takes - and space as a fill prefix but not +.
  (setq-local adaptive-fill-regexp "[-+ ][ \t]*"
              ;; Every line's prefix then gets a `min-width'.  A context line
              ;; would otherwise go without one and, its space moved to the
              ;; fringe by `diff-font-lock-prettify', start a column left.
              adaptive-fill-first-line-regexp nil)
  (visual-wrap-prefix-mode 1))

;;;###autoload
(defun iuiw-diff-hl-bitmap (type _pos)
  "diff-hl's fringe bitmap for a change of TYPE: diff-hl's wedge for a
deletion, else the thin `iuiw-fringe-bar' defined in init.el."
  (if (eq type 'delete) 'diff-hl-bmp-delete 'iuiw-fringe-bar))

(provide 'iuiw-diff)
;;; iuiw-diff.el ends here
