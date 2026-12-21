;;; iuiw-scratch.el --- Temporary projects outside the workspaces -*- lexical-binding: t; -*-

;;; Commentary:
;; 验证想法用的临时项目：`iuiw-scratch-directory'/<id>/，一个 git 仓库，不建 project.md，
;; 不进 workspace。打开时和普通项目一样是一个 project（tabspaces 的 tab），看板上标 temp；
;; 重启时不恢复它的 tab，看板上就没了，文件夹还在，用 `iuiw-scratch-open' 再打开。
;; `iuiw-scratch-save' 把它转成正式项目：文件夹整个搬成 <workspace>/projects/<id>/<id>/
;; 这个仓库，旁边按模板建 project.md。项目里空闲的 agent 先关掉、存下会话，搬完在新项目
;; 里恢复；agent 自己 mv 文件夹的话，Emacs 里的项目和 agent 都还指着旧路径。

;;; Code:

(require 'seq)
(require 'iuiw-workspace)

(declare-function overlook-projects "overlook-model")
(declare-function overlook-current-project "overlook-model")
(declare-function overlook-switch-project "overlook-model")
(declare-function overlook-close-project "overlook-model")
(declare-function overlook-project-guess-root "overlook-model")
(declare-function overlook-agent-forget-project "overlook-agent-session")
(declare-function overlook-project-buffers "overlook-model")
(declare-function overlook-agent-buffers "overlook-agent-core")
(declare-function overlook-agent-project "overlook-agent-core")
(declare-function overlook-agent-ready-p "overlook-agent-core")
(declare-function overlook-agent-session "overlook-agent-core")
(declare-function overlook-agent-get "overlook-agent-core")
(declare-function overlook-agent-close "overlook-agent-session")
(declare-function overlook-agent-resume "overlook-agent-session")
(declare-function overlook-agent-save "overlook-agent-session")
(declare-function overlook-agent-load-saved "overlook-agent-session")
(defvar overlook-agent-saved)

(defcustom iuiw-scratch-directory "~/scratch/"
  "Directory holding the temporary projects, one folder each."
  :type 'directory
  :group 'iuiw-workspace)

(defun iuiw-scratch-root (name)
  "Folder of temporary project NAME, or nil when there is none."
  (let ((dir (file-name-as-directory
              (expand-file-name name (file-truename iuiw-scratch-directory)))))
    (and (not (string-prefix-p "." name))
         (not (string-search "/" name))
         (file-directory-p dir)
         dir)))

(defun iuiw-scratch--names ()
  "Names of the temporary projects, most recently changed first."
  (when (file-directory-p iuiw-scratch-directory)
    (mapcar #'file-name-nondirectory
            (sort (seq-filter #'file-directory-p
                              (directory-files iuiw-scratch-directory t "\\`[^.]"))
                  #'file-newer-than-file-p))))

(defun iuiw-scratch--check-id (id &optional self)
  "Signal a `user-error' unless ID can name a new project.
SELF is a project name ID may equal, the one being renamed."
  (unless (string-match-p "\\`[a-z0-9][a-z0-9-]*\\'" id)
    (user-error "Project id must be lowercase letters, digits and hyphens: %S" id))
  (when (assoc id (iuiw-workspace--projects))
    (user-error "Workspace project %s exists" id))
  (unless (equal id self)
    (when (member id (overlook-projects))
      (user-error "Project %s is open" id))
    (when (iuiw-scratch-root id)
      (user-error "Temporary project %s exists" id))))

(defun iuiw-scratch--open (name)
  "Switch to temporary project NAME; a new project shows its folder."
  (let ((new (not (member name (overlook-projects)))))
    (overlook-switch-project name)
    (when new (dired (iuiw-scratch-root name)))))

;;;###autoload
(defun iuiw-scratch-new (id)
  "Create temporary project ID and open it.
It is a git repo under `iuiw-scratch-directory'.  An empty ID is made from the current time."
  (interactive (list (string-trim (read-string "Temp project (empty for time): "))))
  (let ((id (if (string-empty-p id) (format-time-string "t%m%d-%H%M") id)))
    (iuiw-scratch--check-id id)
    (let ((dir (expand-file-name id (file-truename iuiw-scratch-directory))))
      (make-directory dir t)
      (let ((default-directory (file-name-as-directory dir)))
        (unless (zerop (call-process "git" nil nil nil "init" "--quiet"))
          (user-error "git init failed in %s" dir))))
    (iuiw-scratch--open id)))

;;;###autoload
(defun iuiw-scratch-open (name)
  "Open temporary project NAME."
  (interactive (list (completing-read "Temp project: "
                                      (or (iuiw-scratch--names)
                                          (user-error "No temporary project"))
                                      nil t)))
  (iuiw-scratch--open name))

;; Claude Code 按工作目录存会话：~/.claude/projects/<路径里非字母数字都换成 -> /<id>.jsonl，
;; 子 agent 等在同名目录里；换了目录就找不到，要复制过去。Codex 的会话不按目录存。
(defun iuiw-scratch--claude-session-dir (root)
  "Folder Claude Code keeps the sessions started in ROOT in."
  (expand-file-name (replace-regexp-in-string
                     "[^a-zA-Z0-9]" "-" (directory-file-name (expand-file-name root)))
                    "~/.claude/projects/"))

(defun iuiw-scratch--move-claude-session (session from to)
  "Copy Claude session SESSION kept for root FROM to where root TO keeps it."
  (let ((source (iuiw-scratch--claude-session-dir from))
        (target (iuiw-scratch--claude-session-dir to)))
    (when (file-exists-p (expand-file-name (concat session ".jsonl") source))
      (make-directory target t)
      (copy-file (expand-file-name (concat session ".jsonl") source)
                 (expand-file-name (concat session ".jsonl") target) t t)
      (when (file-directory-p (expand-file-name session source))
        (copy-directory (expand-file-name session source)
                        (expand-file-name session target) t t)))))

(defun iuiw-scratch--project-agents (name)
  "Agent buffers of project NAME."
  (when (fboundp 'overlook-agent-buffers)
    (overlook-agent-buffers (lambda (buffer) (equal (overlook-agent-project buffer) name)))))

(defun iuiw-scratch--busy-p (name)
  "Non-nil when project NAME has an unsaved file, a working agent or a process."
  (let ((agents (iuiw-scratch--project-agents name)))
    (or (seq-remove #'overlook-agent-ready-p agents)
        (seq-some (lambda (buffer)
                    (and (not (memq buffer agents))
                         (or (and (buffer-file-name buffer) (buffer-modified-p buffer))
                             (get-buffer-process buffer))))
                  (overlook-project-buffers name)))))

(defun iuiw-scratch--close-agents (name)
  "Close the agents of project NAME; return the saved entries of their sessions."
  (delq nil (mapcar (lambda (buffer)
                      (let ((session (overlook-agent-session buffer)))
                        (overlook-agent-close buffer)
                        (and session
                             (seq-find (lambda (saved) (equal (alist-get 'session saved) session))
                                       overlook-agent-saved))))
                    (iuiw-scratch--project-agents name))))

(defun iuiw-scratch--rehome-agent (saved source repo id)
  "Point SAVED agent from folder SOURCE to REPO in project ID; copy its session."
  (let ((root (file-name-as-directory (expand-file-name (alist-get 'root saved)))))
    (when (string-prefix-p source root)
      (let ((new (concat repo (substring root (length source)))))
        (when (equal (alist-get 'agent saved) "claude")
          (iuiw-scratch--move-claude-session (alist-get 'session saved) root new))
        (setf (alist-get 'root saved) new))))
  (setf (alist-get 'project saved) id))

;;;###autoload
(defun iuiw-scratch-save (name)
  "Turn temporary project NAME into a workspace project.
Its folder becomes the repo <id>/ of the new project folder, next to a
project.md from the template.  Its idle agents move along and resume in
the new project; unsaved files, working agents or other running processes
stop it."
  (interactive
   (list (let ((current (overlook-current-project)))
           (if (and current (iuiw-scratch-root current))
               current
             (completing-read "Save temp project: "
                              (or (iuiw-scratch--names) (user-error "No temporary project"))
                              nil t)))))
  (let ((source (or (iuiw-scratch-root name) (user-error "No temporary project %s" name))))
    (when (and (member name (overlook-projects)) (iuiw-scratch--busy-p name))
      (user-error "Project %s has unsaved files, working agents or running processes" name))
    (iuiw-workspace--template)
    (let* ((projects (iuiw-workspace--read-workspace))
           (id (string-trim (read-string (format-prompt "Project id" name) nil nil name)))
           (_ (iuiw-scratch--check-id id name))
           (title (read-string "Title: "))
           (root (expand-file-name (concat id "/") projects))
           (repo (file-name-as-directory (expand-file-name id root)))
           (file (expand-file-name "project.md" root))
           (agents nil))
      (when (file-exists-p root) (user-error "%s exists" root))
      (when (member name (overlook-projects))
        (when (fboundp 'overlook-agent-forget-project)
          (overlook-agent-load-saved)
          (overlook-agent-forget-project name))
        (setq agents (iuiw-scratch--close-agents name))
        (overlook-close-project name))
      (iuiw-workspace--create-project file id title)
      (rename-file (directory-file-name source) (directory-file-name repo))
      (dolist (saved agents) (iuiw-scratch--rehome-agent saved source repo id))
      (iuiw-workspace--switch id file)
      (dolist (saved agents)
        (with-demoted-errors "Resuming agent: %S" (overlook-agent-resume saved)))
      (when agents (overlook-agent-save))
      (message "Saved %s as project %s; register its repo once it has a remote" name id))))

(defun iuiw-scratch-overlook-root (name)
  "Root of project NAME: its temporary folder, else the workspace's root."
  (or (iuiw-scratch-root name) (iuiw-workspace-overlook-root name)))

(defun iuiw-scratch-overlook-annotation (name)
  "\"temp\" for a temporary project NAME, else its workspace."
  (if (and (not (assoc name (iuiw-workspace--projects))) (iuiw-scratch-root name))
      "temp"
    (iuiw-workspace-overlook-annotation name)))

(defun iuiw-scratch-restored-p (name)
  "Non-nil unless NAME is a temporary project, whose tab is not restored."
  (or (assoc name (iuiw-workspace--projects))
      (not (iuiw-scratch-root name))))

(provide 'iuiw-scratch)
;;; iuiw-scratch.el ends here
