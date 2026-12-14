;;; iuiw-goal.el --- Today's denote journal on the dashboard -*- lexical-binding: t; -*-

;;; Commentary:

;; overlook 上的 Goal 段：显示当天 denote journal 的正文（去掉 front matter）。
;; 当天还没有 journal 时显示一行提示，RET 用 denote-journal 新建并打开。
;; 保存 journal 和过了零点时重绘看板。

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(defvar denote-journal-directory)
(declare-function denote-journal-new-or-existing-entry "denote-journal")
(declare-function overlook-refresh "overlook")
(declare-function overlook-row "overlook-row")
(declare-function overlook-section-row "overlook-row")
(declare-function overlook-show-elsewhere "overlook")

(defgroup iuiw-goal nil
  "Today's denote journal on the dashboard."
  :group 'applications)

(defun iuiw-goal--directory ()
  "The journal directory, or nil when denote-journal is not set up."
  (when (or (boundp 'denote-journal-directory)
            (require 'denote-journal nil t))
    (bound-and-true-p denote-journal-directory)))

(defun iuiw-goal-today-file ()
  "Today's denote journal file, or nil when there is none yet."
  (when-let* ((dir (iuiw-goal--directory))
              ((file-directory-p dir)))
    (car (directory-files
          dir t (concat "\\`" (format-time-string "%Y%m%d")
                        "T[0-9]\\{6\\}.*__\\(?:.*_\\)?journal\\b")))))

(defun iuiw-goal--lines (file)
  "The lines of FILE after its front matter, as (TEXT . LINE).
Blank lines at the start and end are left out."
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (when (looking-at "---[ \t]*\n")
      (forward-line 1)
      (if (re-search-forward "^---[ \t]*$" nil t)
          (forward-line 1)
        (goto-char (point-min))))
    (let ((number (line-number-at-pos))
          lines)
      (while (not (eobp))
        (push (cons (buffer-substring-no-properties (point) (line-end-position)) number)
              lines)
        (forward-line 1)
        (cl-incf number))
      (let ((blank (lambda (line) (string-blank-p (car line)))))
        (seq-drop-while blank (nreverse (seq-drop-while blank lines)))))))

(defun iuiw-goal-open (&optional line)
  "Open today's journal, creating it when missing, at LINE when given."
  (interactive)
  (overlook-show-elsewhere
   nil (lambda ()
         (require 'denote-journal)
         (denote-journal-new-or-existing-entry)
         (when line
           (goto-char (point-min))
           (forward-line (1- line))))))

(defun iuiw-goal--section ()
  "The Goal section: today's journal, or a row creating it."
  (let ((file (iuiw-goal-today-file)))
    (overlook-section-row
     (concat "Goal " (propertize (format-time-string "%Y-%m-%d") 'face 'shadow))
     (or (and file
              (mapcar (pcase-lambda (`(,text . ,line))
                        (overlook-row :id (list 'goal line)
                                      :content text
                                      :action (lambda () (iuiw-goal-open line))
                                      :wrap "  "))
                      (iuiw-goal--lines file)))
         (list (overlook-row :id '(goal new)
                             :content (propertize (if file "Empty, RET to write"
                                                    "No journal today, RET to create")
                                                  'face 'shadow)
                             :action #'iuiw-goal-open)))
     #'iuiw-goal-open)))

(defun iuiw-goal--refresh-after-save ()
  "Redraw the dashboard after saving today's journal."
  (when (and buffer-file-name
             (fboundp 'overlook-refresh)
             (equal buffer-file-name (iuiw-goal-today-file)))
    (overlook-refresh)))

(defvar iuiw-goal--timer nil
  "Timer redrawing the dashboard at the next midnight.")

(defun iuiw-goal--at-midnight ()
  "Redraw the dashboard for the new day, then wait for the next midnight."
  (when (fboundp 'overlook-refresh) (overlook-refresh))
  (iuiw-goal--schedule))

(defun iuiw-goal--schedule ()
  "Run `iuiw-goal--at-midnight' at the next midnight."
  (when (timerp iuiw-goal--timer) (cancel-timer iuiw-goal--timer))
  (let ((now (decode-time)))
    (setq iuiw-goal--timer
          (run-at-time (encode-time (list 1 0 0 (1+ (decoded-time-day now))
                                          (decoded-time-month now)
                                          (decoded-time-year now)
                                          nil -1 (decoded-time-zone now)))
                       nil #'iuiw-goal--at-midnight))))

;;;###autoload
(define-minor-mode iuiw-goal-mode
  "Show today's denote journal as the Goal section of the dashboard."
  :global t
  :group 'iuiw-goal
  (when (timerp iuiw-goal--timer) (cancel-timer iuiw-goal--timer))
  (setq iuiw-goal--timer nil)
  (if iuiw-goal-mode
      (progn
        (add-hook 'overlook-sections #'iuiw-goal--section -10)
        (add-hook 'after-save-hook #'iuiw-goal--refresh-after-save)
        (iuiw-goal--schedule))
    (remove-hook 'overlook-sections #'iuiw-goal--section)
    (remove-hook 'after-save-hook #'iuiw-goal--refresh-after-save))
  (when (fboundp 'overlook-refresh) (overlook-refresh)))

(provide 'iuiw-goal)
;;; iuiw-goal.el ends here
