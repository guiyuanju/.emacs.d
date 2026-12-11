;;; iuiw-scratch-sync.el --- Share the *scratch* buffer across machines -*- lexical-binding: t; -*-

;;; Commentary:
;; persistent-scratch 的存档放进 `iuiw-sync' 仓库的 scratch/，随它推到 GitHub，几台 Mac
;; 共用一份 *scratch*。只存内容和 major mode，不存光标：光标每台不同，存了每次自动保存
;; 都会产生一个提交。
;;
;; 两台都改过时以先推上去的为准（仓库对非 jsonl 文件用 pull -X theirs）。同步拉来别处的
;; 版本后，本机 *scratch* 没有未保存的改动才换成新内容；有改动就留着，下次自动保存时
;; 覆盖回去，所以不会丢掉正在写的东西。

;;; Code:

(require 'seq)
(require 'iuiw-sync)
(require 'persistent-scratch)

(defvar iuiw-scratch-sync--seen nil
  "Save file contents as last written or restored here.
A sync that leaves the file different has brought another machine's version.")

(defvar iuiw-scratch-sync--pending nil
  "Non-nil while saved scratch changes have not reached the remote.")

(defvar iuiw-scratch-sync--error nil
  "Message of the last failed sync, or nil.")

(defconst iuiw-scratch-sync--old-file (locate-user-emacs-file ".persistent-scratch")
  "Where persistent-scratch saved before the file moved into the sync repository.")

(defun iuiw-scratch-sync-file ()
  "The persistent-scratch save file inside the sync repository."
  (iuiw-sync-file "scratch" "persistent-scratch"))

(defun iuiw-scratch-sync--contents ()
  "Contents of the save file, or nil when there is none."
  (let ((file (iuiw-scratch-sync-file)))
    (when (file-readable-p file)
      (with-temp-buffer
        (let ((coding-system-for-read 'utf-8-unix))
          (insert-file-contents file))
        (buffer-string)))))

(defun iuiw-scratch-sync--skip-save (&optional file)
  "Non-nil when saving to the default FILE must wait for the sync clone.
Writing into a missing clone directory would stop the clone."
  (and (null file) (not (file-directory-p iuiw-sync-directory))))

(defun iuiw-scratch-sync--after-save (&optional file)
  "Schedule a push when the default save FILE has changed."
  (unless file
    (let ((now (iuiw-scratch-sync--contents)))
      (unless (equal now iuiw-scratch-sync--seen)
        (setq iuiw-scratch-sync--seen now
              iuiw-scratch-sync--pending t)
        (iuiw-sync-schedule-push)
        (force-mode-line-update t)))))

(defun iuiw-scratch-sync--modified-p ()
  "Non-nil when a scratch buffer has changes not yet saved."
  (seq-some (lambda (buffer)
              (with-current-buffer buffer
                (and (funcall persistent-scratch-scratch-buffer-p-function)
                     (buffer-modified-p))))
            (buffer-list)))

(defun iuiw-scratch-sync--restore ()
  "Load the save file into the scratch buffers, keeping point where it can."
  (let ((points (mapcar (lambda (w) (cons w (window-point w)))
                        (get-buffer-window-list "*scratch*" nil t)))
        (point (when-let* ((b (get-buffer "*scratch*")))
                 (with-current-buffer b (point)))))
    (persistent-scratch-restore)
    (when-let* ((b (get-buffer "*scratch*")))
      (with-current-buffer b
        (set-buffer-modified-p nil)
        (when point (goto-char (min point (point-max))))
        (dolist (wp points)
          (set-window-point (car wp) (min (cdr wp) (point-max))))))))

(defun iuiw-scratch-sync--unpushed-p ()
  "Non-nil when scratch/ has changes not committed, or commits not pushed.
A save during a sync can miss that sync's commit, so ask git."
  (let ((default-directory iuiw-sync-directory))
    (with-temp-buffer
      (or (not (zerop (call-process "git" nil t nil "status" "--porcelain" "-b" "--" "scratch")))
          (progn (goto-char (point-min))
                 (or (re-search-forward "^## .*\\[ahead " (line-end-position) t)
                     (progn (forward-line 1) (not (eobp)))))))))

(defun iuiw-scratch-sync--after-sync (err)
  "Take another machine's scratch after a sync without ERR.
Not while this machine has unsaved scratch changes."
  (setq iuiw-scratch-sync--error err
        iuiw-scratch-sync--pending (and (file-directory-p iuiw-sync-directory)
                                        (iuiw-scratch-sync--unpushed-p)))
  (force-mode-line-update t)
  (unless err
    (let ((now (iuiw-scratch-sync--contents)))
      (when (and now (not (equal now iuiw-scratch-sync--seen))
                 (not (iuiw-scratch-sync--modified-p)))
        (setq iuiw-scratch-sync--seen now)
        (condition-case e
            (iuiw-scratch-sync--restore)
          (error (message "scratch sync: %s" (error-message-string e))))))))

(defun iuiw-scratch-sync--on-window-change (frame)
  "Sync when the selected window of FRAME shows a scratch buffer."
  (with-current-buffer (window-buffer (frame-selected-window frame))
    (when (funcall persistent-scratch-scratch-buffer-p-function)
      (iuiw-sync-soon))))

(defun iuiw-scratch-sync--migrate ()
  "Copy the old local save file into the sync repository once."
  (let ((file (iuiw-scratch-sync-file)))
    (when (and (file-directory-p iuiw-sync-directory)
               (not (file-exists-p file))
               (file-exists-p iuiw-scratch-sync--old-file))
      (make-directory (file-name-directory file) t)
      (copy-file iuiw-scratch-sync--old-file file))))

;;;###autoload
(defun iuiw-scratch-sync-now ()
  "Save the scratch buffers, then sync the sync repository right away."
  (interactive)
  (when iuiw-scratch-sync-mode
    (persistent-scratch-save))
  (iuiw-sync (lambda (err)
               (message "emacs-sync: %s" (or err "synced")))))

;;; Mode line

(defun iuiw-scratch-sync-mode-line ()
  "Sync state of a scratch buffer for the mode line, nil elsewhere."
  (when (and iuiw-scratch-sync-mode
             (funcall persistent-scratch-scratch-buffer-p-function))
    (pcase-let ((`(,text ,face ,help)
                 (cond
                  ((not (file-directory-p iuiw-sync-directory))
                   '("no sync" error "The sync repository is not cloned yet."))
                  ((buffer-modified-p)
                   '("unsaved" warning "Saved after 30 idle seconds, then pushed."))
                  ((bound-and-true-p iuiw-sync--running)
                   '("syncing" shadow "Pushing and pulling the sync repository."))
                  (iuiw-scratch-sync--error
                   `("sync failed" error ,iuiw-scratch-sync--error))
                  (iuiw-scratch-sync--pending
                   '("unpushed" warning "Saved; pushed after 2 idle minutes."))
                  (t '("synced" success "Same as the sync repository on GitHub.")))))
      (concat "  " (propertize text 'face face 'help-echo help)))))

(defvar iuiw-scratch-sync-mode-line '(:eval (iuiw-scratch-sync-mode-line))
  "Mode line construct showing the sync state of *scratch*.")
(put 'iuiw-scratch-sync-mode-line 'risky-local-variable t)

;;;###autoload
(define-minor-mode iuiw-scratch-sync-mode
  "Keep the *scratch* buffer in the sync repository and restore it from there."
  :global t
  (if iuiw-scratch-sync-mode
      (progn
        (iuiw-scratch-sync--migrate)
        (setq persistent-scratch-save-file (iuiw-scratch-sync-file))
        (let ((dir (file-name-directory persistent-scratch-save-file)))
          (when (file-directory-p iuiw-sync-directory)
            (make-directory dir t)))
        (setq iuiw-scratch-sync--seen (iuiw-scratch-sync--contents)
              iuiw-scratch-sync--pending (and (file-directory-p iuiw-sync-directory)
                                              (iuiw-scratch-sync--unpushed-p)))
        (advice-add 'persistent-scratch-save :before-until #'iuiw-scratch-sync--skip-save)
        (advice-add 'persistent-scratch-save :after #'iuiw-scratch-sync--after-save)
        (add-hook 'iuiw-sync-after-functions #'iuiw-scratch-sync--after-sync)
        (add-hook 'window-buffer-change-functions #'iuiw-scratch-sync--on-window-change)
        (add-hook 'window-selection-change-functions #'iuiw-scratch-sync--on-window-change)
        (persistent-scratch-setup-default))
    (advice-remove 'persistent-scratch-save #'iuiw-scratch-sync--skip-save)
    (advice-remove 'persistent-scratch-save #'iuiw-scratch-sync--after-save)
    (remove-hook 'iuiw-sync-after-functions #'iuiw-scratch-sync--after-sync)
    (remove-hook 'window-buffer-change-functions #'iuiw-scratch-sync--on-window-change)
    (remove-hook 'window-selection-change-functions #'iuiw-scratch-sync--on-window-change)))

(provide 'iuiw-scratch-sync)
;;; iuiw-scratch-sync.el ends here
