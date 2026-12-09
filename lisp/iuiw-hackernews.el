;;; iuiw-hackernews.el --- Hacker News in Emacs -*- lexical-binding: t; -*-

;;; Commentary:
;; hackernews 的命令每次都同步重新抓取。q 只是 quit-window，buffer 还在，
;; 所以再次打开时直接切回去，刷新交给 gr。

;;; Code:

(require 'hackernews)

(defun iuiw-hackernews (&optional reload)
  "Show the last Hacker News buffer, loading it only when there is none.
With RELOAD (\\[universal-argument]), fetch the default feed again."
  (interactive "P")
  (if-let* (((not reload))
            (buffer (seq-find (lambda (buffer)
                                (eq (buffer-local-value 'major-mode buffer) 'hackernews-mode))
                              (buffer-list))))
      (pop-to-buffer buffer '(() (category . hackernews)))
    (hackernews)))

(defun iuiw-hackernews-evil-keys (&optional mode _keymaps)
  "Move j/k by story in hackernews, once evil-collection set up MODE.
evil-collection leaves j/k as line motions, which land on the score
column; its RET then finds no button there and fails."
  (when (memq mode '(nil hackernews))
    (evil-define-key* 'normal hackernews-mode-map
      "j" #'hackernews-next-item
      "k" #'hackernews-previous-item)))

(provide 'iuiw-hackernews)
;;; iuiw-hackernews.el ends here
