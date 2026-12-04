;;; iuiw-layout.el --- Main area of the frame layout -*- lexical-binding: t; -*-

;;; Commentary:
;; 布局：左边 overlook、右边的 diff（agent 的，看板上打开的 VC、Magit diff）都是
;; side window，底部的临时
;; buffer 交给 popper；其余普通窗口是主区，放 agent，或代码和要长时间看的
;; buffer（assistant 聊天、elfeed 摘要），它们互相替换。从 side window 里
;; 打开文件（diff 的 RET、底部 xref 和 compilation 的跳转）时，Emacs 默认会
;; 切开主区的窗口，这里改为替换主区的窗口。
;;
;; 跳转按区域而不按方向：方向移动从底部往上会落到正上方的 side window，
;; 主区分屏时还要多按几次；区域没显示时先打开它。

;;; Code:

(require 'seq)

(declare-function overlook-last-main-window "overlook" ())

(defun iuiw-layout-main-window ()
  "The window of the main area to show a buffer in.
The selected window when it is not a side window, else the most
recently used window that is not."
  (if (window-parameter (selected-window) 'window-side)
      (overlook-last-main-window)
    (selected-window)))

(defun iuiw-layout-display-in-main (buffer alist)
  "Show BUFFER in place of what the main area shows.
A `display-buffer' action function; `quit-window' brings back what it
replaced."
  (when-let* ((window (iuiw-layout-main-window)))
    (window--display-buffer buffer window 'reuse alist)))

(defconst iuiw-layout-right-action
  '((display-buffer-reuse-window display-buffer-in-side-window)
    (side . right) (slot . 0) (window-width . 0.3)
    (preserve-size . (t . nil)))
  "Display action for diffs: the agent's, VC's and Magit's share one window.")

(defconst iuiw-layout-main-action
  '((display-buffer-reuse-window iuiw-layout-display-in-main))
  "Display action for buffers read at length, like code.")

;;; Jumping between regions

(declare-function overlook "overlook" ())
(declare-function overlook-agent-p "overlook-agent-core" (buffer))
(declare-function overlook-agent-diff-show "overlook-agent-diff" (agent))
(declare-function popper-toggle "popper" ())

(defun iuiw-layout--side-window (side)
  "The side window on SIDE of the selected frame, or nil."
  (seq-find (lambda (window) (eq (window-parameter window 'window-side) side))
            (window-list nil 'nomini)))

;; NS 版应用菜单的「Hide Emacs」占着 ⌘H，菜单先于 Emacs 收到按键，s-h 到不了
;; Emacs；用 macOS 的应用快捷键把它挪到 ⌃⌥⌘H。菜单在启动时生成，所以要重启一次。
(defconst iuiw-layout--hide-shortcut '("org.gnu.Emacs" "Hide Emacs" "@~^h")
  "Domain, menu item and new shortcut that free ⌘H for Emacs.")

(defun iuiw-layout-free-cmd-h ()
  "Move this Mac's Hide Emacs menu shortcut off ⌘H, once.
Says to restart Emacs when it changes it."
  (pcase-let ((`(,domain ,item ,keys) iuiw-layout--hide-shortcut))
    (unless (string-match-p (regexp-quote (format "\"%s\" = \"%s\"" item keys))
                            (with-output-to-string
                              (call-process "defaults" nil standard-output nil
                                            "read" domain "NSUserKeyEquivalents")))
      (call-process "defaults" nil nil nil
                    "write" domain "NSUserKeyEquivalents" "-dict-add" item keys)
      (message "⌘H 已从「%s」让给 Emacs，重启 Emacs 后 s-h 才生效" item))))

(defun iuiw-layout-goto-left ()
  "Select the left side window, showing the dashboard when it is hidden."
  (interactive)
  (if-let* ((window (iuiw-layout--side-window 'left)))
      (select-window window)
    (overlook)))

(defun iuiw-layout-goto-right ()
  "Select the right side window, showing the shown agent's diff when hidden."
  (interactive)
  (if-let* ((window (iuiw-layout--side-window 'right)))
      (select-window window)
    (let ((agent (seq-find (lambda (buffer)
                             (and (fboundp 'overlook-agent-p) (overlook-agent-p buffer)))
                           (mapcar #'window-buffer (window-list nil 'nomini)))))
      (unless agent (user-error "No right side window"))
      (when-let* ((window (overlook-agent-diff-show agent)))
        (select-window window)))))

(defun iuiw-layout-goto-bottom ()
  "Select the bottom side window, showing the latest popup when hidden."
  (interactive)
  (if-let* ((window (iuiw-layout--side-window 'bottom)))
      (select-window window)
    (popper-toggle)))

(defun iuiw-layout-goto-main ()
  "Select the main window showing an agent, else the main window last used.
The main area can hold other windows beside the agent, as a magit diff
split off it."
  (interactive)
  (when-let* ((window (or (seq-find (lambda (window)
                                      (and (not (window-parameter window 'window-side))
                                           (fboundp 'overlook-agent-p)
                                           (overlook-agent-p (window-buffer window))))
                                    (sort (window-list nil 'nomini)
                                          :key #'window-use-time :reverse t))
                          (iuiw-layout-main-window))))
    (select-window window)))

;;; Bottom popups

(defun iuiw-layout--delete-bottom (frame)
  "Delete FRAME's bottom side windows."
  (when (frame-live-p frame)
    (dolist (window (window-list frame 'nomini))
      (when (eq (window-parameter window 'window-side) 'bottom)
        (ignore-errors (delete-window window))))))

(defun iuiw-layout--hide-bottom (frame)
  "Delete FRAME's bottom side windows once the selection leaves them.
For `window-selection-change-functions'.  Only on leaving, so a popup
shown without being selected, like compilation output, stays up; not
for the minibuffer, used from the popup."
  (let ((old (frame-old-selected-window frame))
        (new (frame-selected-window frame)))
    (when (and (window-live-p old)
               (eq (window-parameter old 'window-side) 'bottom)
               (not (eq (window-parameter new 'window-side) 'bottom))
               (not (window-minibuffer-p new)))
      ;; Windows deleted inside window change functions do not run
      ;; `window-configuration-change-hook', so popper would go on
      ;; counting the popup as open and fail on the next toggle.
      (run-at-time 0 nil #'iuiw-layout--delete-bottom frame))))

(define-minor-mode iuiw-layout-auto-hide-bottom-mode
  "Hide the bottom popups when the cursor leaves them; s-j brings them back."
  :global t
  :group 'windows
  (if iuiw-layout-auto-hide-bottom-mode
      (add-hook 'window-selection-change-functions #'iuiw-layout--hide-bottom)
    (remove-hook 'window-selection-change-functions #'iuiw-layout--hide-bottom)))

;;; Maximizing

(defun iuiw-layout-maximize-toggle ()
  "Show the selected window's buffer alone; again, bring the layout back.
Works from side windows too, which `delete-other-windows' refuses: the
buffer moves into a main window and every other window goes."
  (interactive)
  (if-let* ((saved (frame-parameter nil 'iuiw-layout-maximized)))
      (progn
        (set-frame-parameter nil 'iuiw-layout-maximized nil)
        (set-window-configuration saved))
    (when (one-window-p 'nomini)
      (user-error "Already the only window"))
    (let ((config (current-window-configuration))
          (buffer (current-buffer))
          (point (point))
          (start (window-start)))
      (select-window (or (seq-find (lambda (window)
                                     (not (window-parameter window 'window-side)))
                                   (window-list nil 'nomini))
                         (selected-window)))
      (let ((ignore-window-parameters t))
        (delete-other-windows))
      (set-window-dedicated-p nil nil)
      (switch-to-buffer buffer nil t)
      (set-window-start nil start)
      (goto-char point)
      (set-frame-parameter nil 'iuiw-layout-maximized config))))

(defun iuiw-layout-file-from-side-p (buffer _action)
  "Non-nil when file BUFFER is being shown from a side window.
A `display-buffer-alist' condition."
  (and (window-parameter (selected-window) 'window-side)
       (buffer-file-name (get-buffer buffer))))

(provide 'iuiw-layout)
;;; iuiw-layout.el ends here
