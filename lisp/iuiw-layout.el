;;; iuiw-layout.el --- Windows by purpose -*- lexical-binding: t; -*-

;;; Commentary:
;; 窗口按用途（role）分配，调用方只说用途：
;;
;;   main       主区：agent、代码、要长时间看的 buffer，互相替换，q 回到上一个
;;   dashboard  左 side：overlook，常驻
;;   bound      右 side：跟着主区的，如 agent 的 diff（跟随由 overlook-agent-diff 做）
;;   aside      右 side：不跟着主区的，如 x、instagram，切 tab 也带过去
;;   popup      下 side：help、xref、terminal，显示时选中，不自动收起；
;;              C-` 开关，M-` 换下一个，当前项目的优先
;;   focus      主区加右边：临时的，如 dired、放大的图，退出后复原原来的布局
;;
;; 右边只有一个窗口，后显示的盖住前面的，q 之后露出前面的。
;;
;; 大小跟作用范围走，范围大的在外层：左右两条跨 tab 留着，占满整个高度；
;; 底部是当前 tab 的工作，只在左右两条之间（`window-sides-vertical'）；依附
;; 某个 agent 的（agent-ui 画布）贴着它的窗口。总共只留三列，所以 bound 和
;; aside 共用右边一条，不再给 diff 单开一列。
;;
;; 自己的代码用 `iuiw-layout-display'；只接受 display action 的包用
;; `iuiw-layout-action'；不归我们管的 buffer（dired、magit）在
;; `iuiw-layout-rules' 里按条件分配用途。尺寸都在 `iuiw-layout-roles'。
;;
;; 从 side window 里打开文件（diff 的 RET、底部 xref 和 compilation 的跳转）
;; 时，Emacs 默认会切开主区的窗口，这里改为替换主区的窗口。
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

;;; Roles

(defconst iuiw-layout--right
  '((display-buffer-reuse-window display-buffer-in-side-window)
    (side . right) (slot . 0) (window-width . 0.3)
    ;; Else, with `window-combination-resize', it takes a share of the
    ;; width each time the dashboard beside it closes and opens.
    (preserve-size . (t . nil)))
  "The right side window's action: one window, the latest buffer on top.")

(defcustom iuiw-layout-roles
  `((main (display-buffer-reuse-window iuiw-layout-display-in-main))
    (dashboard (display-buffer-reuse-window display-buffer-in-side-window)
               (side . left) (slot . -1) (window-width . 0.2)
               (preserve-size . (t . nil)))
    (bound ,@iuiw-layout--right)
    (aside ,@iuiw-layout--right)
    (popup (display-buffer-reuse-window iuiw-layout-display-in-bottom)
           (side . bottom) (slot . 0) (window-height . 0.35))
    (focus (display-buffer-reuse-window iuiw-layout-display-in-focus)))
  "Each role's `display-buffer' action, as (ROLE FUNCTIONS . ALIST)."
  :type '(alist :key-type symbol :value-type sexp)
  :group 'windows)

(defcustom iuiw-layout-rules
  '((iuiw-layout-file-from-side-p . main)
    ((or (derived-mode . diff-mode) (derived-mode . magit-diff-mode)) . bound)
    ((derived-mode . dired-mode) . focus)
    ((or "\\*Messages\\*" "\\*Warnings\\*" "\\*Backtrace\\*"
         "\\*Async Shell Command\\*" "\\*eldoc\\*" "Output\\*$" "\\*quickrun\\*"
         "\\*Compile-Log\\*" "\\*Flymake log\\*" "\\*agent update\\*"
         (derived-mode help-mode apropos-mode occur-mode eshell-mode compilation-mode
                       iuiw-assistant-result-mode xref--xref-buffer-mode
                       flymake-diagnostics-buffer-mode ghostel-mode))
     . popup))
  "Roles of buffers shown by code that does not ask for one, as (CONDITION . ROLE).
CONDITION is a `buffer-match-p' condition.  Takes effect through
`iuiw-layout-install'."
  :type '(alist :key-type sexp :value-type symbol)
  :group 'windows)

(defvar-local iuiw-layout-role nil
  "The role the buffer was last shown in by `iuiw-layout-display'.")
(put 'iuiw-layout-role 'permanent-local t)

(defun iuiw-layout-action (role)
  "The `display-buffer' action of ROLE."
  (or (alist-get role iuiw-layout-roles)
      (error "Unknown layout role: %s" role)))

(defun iuiw-layout-display (buffer role &optional alist)
  "Show BUFFER in the window for ROLE and return that window.
ALIST adds to or overrides the role's action alist, like a smaller
`window-height'.  The role wins over `display-buffer-alist'."
  (let* ((buffer (window-normalize-buffer-to-switch-to buffer))
         (action (iuiw-layout-action role))
         (display-buffer-overriding-action
          (cons (car action) (append alist (cdr action)))))
    (with-current-buffer buffer (setq iuiw-layout-role role))
    (display-buffer buffer)))

(defvar iuiw-layout--installed nil
  "The `display-buffer-alist' entries `iuiw-layout-install' added.")

(defun iuiw-layout-install ()
  "Put `iuiw-layout-rules' into `display-buffer-alist', in front.
Again after changing the rules or roles replaces what it put there."
  (iuiw-layout--uninstall)
  (setq iuiw-layout--installed
        (mapcar (pcase-lambda (`(,condition . ,role))
                  (cons condition (iuiw-layout-action role)))
                iuiw-layout-rules)
        display-buffer-alist (append iuiw-layout--installed display-buffer-alist)))

(defun iuiw-layout--uninstall ()
  "Take out of `display-buffer-alist' what `iuiw-layout-install' put there."
  (setq display-buffer-alist
        (seq-remove (lambda (entry) (memq entry iuiw-layout--installed))
                    display-buffer-alist)
        iuiw-layout--installed nil))

;;; Focus

;; 进入时把窗口配置存在显示它的那个主区窗口的参数里：切 tab 时窗口配置连同
;; 参数一起存走、带回来，每个 tab 各管各的。那个窗口换成不该 focus 的
;; buffer（q、kill、从 dired 打开文件）就复原，再把那个 buffer 放回主区。

(defun iuiw-layout-buffer-role-p (buffer role)
  "Non-nil when BUFFER has ROLE.
Shown in it with `iuiw-layout-display', or matched by a rule for it,
as a dired of the next directory down in the focus area."
  (or (eq (buffer-local-value 'iuiw-layout-role buffer) role)
      (seq-some (pcase-lambda (`(,condition . ,rule-role))
                  (and (eq rule-role role)
                       (buffer-match-p condition (buffer-name buffer) nil)))
                iuiw-layout-rules)))

(defun iuiw-layout--focus-window (&optional frame)
  "FRAME's window holding the focus area, or nil."
  (seq-find (lambda (window) (window-parameter window 'iuiw-layout-focus))
            (window-list frame 'nomini)))

(defun iuiw-layout-display-in-focus (buffer alist)
  "Show BUFFER over the main area and the right side.
A `display-buffer' action function.  The left side and the bottom stay;
the layout comes back once the window no longer shows a focus buffer."
  (if-let* ((window (iuiw-layout--focus-window)))
      (window--display-buffer buffer window 'reuse alist)
    (when-let* ((main (iuiw-layout-main-window)))
      (let ((config (current-window-configuration)))
        (dolist (window (window-list nil 'nomini))
          (unless (or (eq window main)
                      (memq (window-parameter window 'window-side) '(left top bottom)))
            (ignore-errors (delete-window window))))
        (set-window-parameter main 'iuiw-layout-focus config)
        (window--display-buffer buffer main 'reuse alist)))))

(defun iuiw-layout--focus-restore (frame window config)
  "Bring back FRAME's layout CONFIG; WINDOW then shows what it shows now."
  (when (frame-live-p frame)
    (with-selected-frame frame
      (let ((buffer (and (window-live-p window) (window-buffer window)))
            (selected (eq (selected-window) window)))
        (set-window-configuration config)
        (when (and (window-live-p window) (buffer-live-p buffer))
          (set-window-buffer window buffer)
          (when selected (select-window window)))))))

(defun iuiw-layout-focus-follow (frame)
  "End FRAME's focus area once its window shows another kind of buffer.
For `window-buffer-change-functions'."
  (when-let* ((window (iuiw-layout--focus-window frame))
              ((not (iuiw-layout-buffer-role-p (window-buffer window) 'focus))))
    (let ((config (window-parameter window 'iuiw-layout-focus)))
      (set-window-parameter window 'iuiw-layout-focus nil)
      ;; Not from inside the window change functions.
      (run-at-time 0 nil #'iuiw-layout--focus-restore frame window config))))

;;; Aside across tabs

;; 每个 tab（tabspaces）有自己的窗口布局，切过去右侧的 aside 就没了。这里记下
;; 最后显示着的 aside，切 tab 后在新 tab 的右侧显示它；已经关掉（或右侧换成了
;; 别的）就把新 tab 里残留的也关掉。切 tab 时先运行 post-select 函数，窗口变化
;; 函数在之后的重绘才运行，所以记下的状态不会先被新 tab 的布局冲掉。

(defvar iuiw-layout--aside nil
  "The aside buffer last shown in the frame, or nil when none is.")

(defvar iuiw-tabspaces--inhibit)

(defun iuiw-layout--aside-windows (frame)
  "FRAME's windows showing an aside buffer."
  (seq-filter (lambda (window)
                (eq (buffer-local-value 'iuiw-layout-role (window-buffer window)) 'aside))
              (window-list frame 'nomini)))

(defun iuiw-layout-track-aside (frame)
  "Note which aside buffer FRAME shows.  For `window-buffer-change-functions'."
  (when (eq frame (selected-frame))
    (setq iuiw-layout--aside
          (when-let* ((window (car (iuiw-layout--aside-windows frame))))
            (window-buffer window)))))

(defun iuiw-layout-aside-follow-tab (&rest _)
  "Show the aside buffer shown before the tab switch, or close stale ones.
For `tab-bar-tab-post-select-functions'.  Not while tabspaces visits
tabs to save them, so saved layouts stay as they were."
  (unless (bound-and-true-p iuiw-tabspaces--inhibit)
    (let ((shown (and (buffer-live-p iuiw-layout--aside) iuiw-layout--aside)))
      (dolist (window (iuiw-layout--aside-windows nil))
        (unless (eq (window-buffer window) shown)
          (ignore-errors (delete-window window))))
      (when (and shown (not (get-buffer-window shown)))
        (save-selected-window
          (iuiw-layout-display shown 'aside))))))

(define-minor-mode iuiw-layout-mode
  "Show buffers by role: rules in `display-buffer-alist', focus, aside."
  :global t
  :group 'windows
  (if iuiw-layout-mode
      (progn
        (iuiw-layout-install)
        (add-hook 'window-buffer-change-functions #'iuiw-layout-focus-follow)
        (add-hook 'window-buffer-change-functions #'iuiw-layout-track-aside)
        (add-hook 'tab-bar-tab-post-select-functions #'iuiw-layout-aside-follow-tab 90))
    (iuiw-layout--uninstall)
    (remove-hook 'window-buffer-change-functions #'iuiw-layout-focus-follow)
    (remove-hook 'window-buffer-change-functions #'iuiw-layout-track-aside)
    (remove-hook 'tab-bar-tab-post-select-functions #'iuiw-layout-aside-follow-tab)))

;;; Popups

(defun iuiw-layout-display-in-bottom (buffer alist)
  "Show BUFFER in the bottom side window and select it.
A `display-buffer' action function; selected, so help and xref take
the keys at once.  Code showing output it does not want selected, as
compilation, keeps the selection itself."
  (when-let* ((window (display-buffer-in-side-window buffer alist)))
    (select-window window)
    window))

(declare-function project-root "project" (project))

(defun iuiw-layout--popups ()
  "Live popup buffers, latest first, the current project's before the rest."
  (let* ((popups (seq-filter (lambda (buffer) (iuiw-layout-buffer-role-p buffer 'popup))
                             (buffer-list)))
         (root (when-let* ((project (project-current)))
                 (expand-file-name (project-root project))))
         (mine (and root
                    (seq-filter (lambda (buffer)
                                  (file-in-directory-p
                                   (buffer-local-value 'default-directory buffer) root))
                                popups))))
    (append mine (seq-difference popups mine #'eq))))

(defun iuiw-layout--bottom-windows ()
  "The selected frame's bottom side windows."
  (seq-filter (lambda (window) (eq (window-parameter window 'window-side) 'bottom))
              (window-list nil 'nomini)))

(defun iuiw-layout-popup-toggle ()
  "Hide the bottom popups, or show the latest one."
  (interactive)
  (if-let* ((windows (iuiw-layout--bottom-windows)))
      (dolist (window windows)
        (ignore-errors (delete-window window)))
    (iuiw-layout--show-popup (car (iuiw-layout--popups)))))

(defun iuiw-layout-popup-cycle ()
  "Show the next popup in the bottom window; the one shown goes last."
  (interactive)
  (let ((shown (seq-find (lambda (buffer) (iuiw-layout-buffer-role-p buffer 'popup))
                         (mapcar #'window-buffer (iuiw-layout--bottom-windows)))))
    (when shown
      (bury-buffer-internal shown))
    (iuiw-layout--show-popup (seq-find (lambda (buffer) (not (eq buffer shown)))
                                       (iuiw-layout--popups)))))

(defun iuiw-layout--show-popup (buffer)
  "Show popup BUFFER at the bottom, or say there is none."
  (if buffer
      (iuiw-layout-display buffer 'popup)
    (message "No popups")))

;;; Jumping between regions

(declare-function overlook "overlook" ())
(declare-function overlook-agent-p "overlook-agent-core" (buffer))
(declare-function overlook-agent-diff-show "overlook-agent-diff" (agent))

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
    (iuiw-layout-popup-toggle)))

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
