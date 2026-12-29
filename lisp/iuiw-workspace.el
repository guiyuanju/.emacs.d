;;; iuiw-workspace.el --- Workspaces, projects, projects and repos -*- lexical-binding: t; -*-

;;; Commentary:
;; workspace（~/workspace/me、okj…）→ 项目 projects/<id>/（project.md）→ 若干 repo（各一个 git 仓库）；
;; 每个项目对应一个同名 project（tabspaces 的一个 tab），项目 id 即文件夹名。
;; 位置固定的 repo（如 ~/.emacs.d）不搬进项目文件夹，用 `iuiw-workspace-project-roots' 指过去：
;; project.md 仍在 workspace，看板、agent 以那个目录为项目根。
;; project.md 的 front matter 可用 YAML 兼容的 JSON 数组记录仓库，例如：
;; repos: [
;;   {"path": "app", "url": "git@github.com:owner/app.git"}
;;   ]
;; clone-repo 成功后自动登记；register-repos 登记现有仓库；restore-repos 补齐缺失项。
;; clone 的候选来自 workspace 根下 .remotes 列出的远端，每行一个：
;;   github <owner>   gh 列出 owner 名下未归档的仓库
;;   gitlab <host>    glab 列出该 host 上我是 member 的仓库
;; 也给 overlook 提供项目根，并把所有进行中项目（没有待办的也列名字）的待办放进看板的 Projects 段：
;; 待办是 Todo 段的未完成项（含缩进的子项），加上任意段落里带 #waiting 的未完成项。
;; 项目标题后是 workspace 名。
;; 用 `iuiw-workspace-sync' 手动同步；保存后本地检查非项目改动和未推送提交，以 Projects * 提醒，不 fetch。
;; #now 项连同子项常显在项目下，排在 agent 和 repo 之后，再按到期日排；其余不显示。
;; 每项只占一行，过长的截断，RET 打开 project.md 看全文。
;; 没开 tab 的项目灰色，一项一行；没有 #now 时 TAB 直接展开待办。
;; 项目先列已打开的（active 在前），再列未打开的（有 #now 的在前）；组内按最近切换时间、名字排序。
;; 未打开的 waiting、later、done、dropped 项目按 status 收进各自折叠的「status (n)」行，项目本身也折叠。
;; `iuiw-workspace-filter' 只显示一个 workspace 的项目、project 和 inbox；front matter 的
;; also: [okj] 让项目也算进列出的其他 workspace。
;; status 改成 done 或 dropped 的项目，切换 project（tabspaces 的 tab）或存 project.md 时关掉（当前的除外），连同保存的 agent；
;; 里面还有改过没存的文件或在跑的进程（包括 agent）时先不关。

;;; Code:

(require 'cl-lib)
(require 'crm)
(require 'project)
(require 'json)

(declare-function magit-get "magit-git")
(declare-function magit-git-items "magit-git")
(declare-function magit-gitdir "magit-git")
(declare-function magit-run-git-async "magit-process")
(declare-function magit-status-setup-buffer "magit-status")
(declare-function magit-process-sentinel "magit-process")
(declare-function overlook-agent-forget-project "overlook-agent")
(declare-function overlook-agent-draft-command "overlook-agent")
(declare-function overlook-agent-reference "overlook-agent")
(declare-function overlook-worktree-list "overlook-worktree")
(declare-function overlook-worktree-path "overlook-worktree")
(declare-function overlook-service-hand-off "overlook-service")
(declare-function overlook-project-heading "overlook")
(declare-function overlook-refresh "overlook")
(declare-function overlook-data-id "overlook-data")
(declare-function overlook-section-row "overlook")
(declare-function overlook-row "overlook")
(declare-function overlook-gaps "overlook")
(declare-function overlook-ordered-projects "overlook")
(declare-function overlook-projects "overlook")
(declare-function overlook-project-buffers "overlook")
(declare-function overlook-switch-project "overlook")
(declare-function overlook-close-project "overlook")
(declare-function overlook-current-project "overlook")
(declare-function overlook-project-root "overlook")
(declare-function overlook-main-window "overlook")
(declare-function overlook-show-elsewhere "overlook")
(declare-function overlook-agent-project-root "overlook-agent")
(declare-function overlook-project-guess-root "overlook")
(declare-function consult-denote-find "consult-denote")
(defvar denote-directory)
(defvar overlook-sections)
(defvar overlook-project-functions)
(defvar overlook-closed-projects-functions)
(defvar overlook-project-switch-hook)
(defvar overlook-mode-line-functions)

(defgroup iuiw-workspace nil
  "Project folders under ~/workspace."
  :group 'convenience)

(defcustom iuiw-workspace-directory "~/workspace/"
  "Directory containing workspaces, each with a projects/ folder."
  :type 'directory
  :group 'iuiw-workspace)

(defcustom iuiw-workspace-project-roots nil
  "Alist of project id to its root outside the workspaces.
The project's card stays in its workspace folder; the dashboard lists
the repos of the root, and agents started in the card folder run there."
  :type '(alist :key-type string :value-type directory)
  :group 'iuiw-workspace)

(defcustom iuiw-workspace-filter nil
  "Workspace whose projects the dashboard and `iuiw-workspace-open-project' show.
Nil shows every workspace.  A project also counts for the workspaces in
the also: list of its front matter."
  :type '(choice (const :tag "All" nil) string)
  :group 'iuiw-workspace)

(defcustom iuiw-workspace-pull-repos '("~/.emacs.d/")
  "Repos besides the workspaces that `iuiw-workspace-sync' only pulls."
  :type '(repeat directory)
  :group 'iuiw-workspace)

(defcustom iuiw-workspace-sync-agent "claude"
  "Agent `iuiw-workspace-sync' starts in a repo it fails to sync."
  :type 'string
  :group 'iuiw-workspace)

;;; Cache

(defvar iuiw-workspace--cache nil
  "Alist of key to (STAMP . VALUE), see `iuiw-workspace--cached'.")

(defvar iuiw-workspace--snapshot nil
  "Workspace data shared within a dashboard build or project sort.")

(defun iuiw-workspace--with-snapshot (function &rest args)
  "Call FUNCTION with ARGS, sharing workspace reads within this call."
  (let ((iuiw-workspace--snapshot
         (or iuiw-workspace--snapshot (make-hash-table :test #'eq))))
    (apply function args)))

(defun iuiw-workspace--snapshot-value (key compute)
  "Read KEY through COMPUTE once within a workspace snapshot."
  (if (null iuiw-workspace--snapshot)
      (funcall compute)
    (let ((value (gethash key iuiw-workspace--snapshot 'missing)))
      (if (eq value 'missing)
          (puthash key (funcall compute) iuiw-workspace--snapshot)
        value))))

(defun iuiw-workspace--cached (key stamp compute)
  "Value cached under KEY while it was computed at STAMP, else call COMPUTE."
  (let ((entry (alist-get key iuiw-workspace--cache)))
    (if (and entry (equal (car entry) stamp))
        (cdr entry)
      (let ((value (funcall compute)))
        (setf (alist-get key iuiw-workspace--cache) (cons stamp value))
        value))))

(defun iuiw-workspace--mtimes (files)
  "FILES paired with their modification times, nil for missing ones."
  (mapcar (lambda (file) (cons file (file-attribute-modification-time (file-attributes file))))
          files))

;;; Projects

(defun iuiw-workspace--base ()
  "`iuiw-workspace-directory' with symlinks resolved, as a directory name.
Every project path is built from this, so paths compare with `equal'."
  (file-name-as-directory (file-truename iuiw-workspace-directory)))

(defun iuiw-workspace--root (id)
  "Root of project ID from `iuiw-workspace-project-roots', or nil."
  (when-let* ((dir (cdr (assoc id iuiw-workspace-project-roots))))
    (file-name-as-directory (file-truename dir))))

(defun iuiw-workspace--root-id (&optional directory)
  "Id of the project whose root in `iuiw-workspace-project-roots' holds DIRECTORY.
Of nested roots the innermost wins."
  (let ((directory (or directory default-directory)))
    (car (car (sort (seq-filter (lambda (entry) (file-in-directory-p directory (cdr entry)))
                                iuiw-workspace-project-roots)
                    (lambda (a b) (> (length (iuiw-workspace--root (car a)))
                                     (length (iuiw-workspace--root (car b))))))))))

(defun iuiw-workspace--file-id (file)
  "Id of the project whose card is FILE: its folder name."
  (file-name-nondirectory (directory-file-name (file-name-directory file))))

(defun iuiw-workspace-project-root (&optional directory)
  "Return the <workspace>/projects/<id>/ folder containing DIRECTORY, or nil.
Symlinks are resolved first, so a link into a project folder finds it."
  (let ((dir (file-name-as-directory (file-truename (or directory default-directory)))))
    (when (string-match (concat "\\`" (regexp-quote (iuiw-workspace--base)) "[^/]+/projects/[^./][^/]*/")
                        dir)
      (let ((root (match-string 0 dir)))
        (and (file-exists-p (expand-file-name "project.md" root)) root)))))

(defun iuiw-workspace--projects ()
  "Alist of project id to project.md across the workspaces.
Globbed again only when the workspace root, a projects/ folder or a
project folder changes."
  (iuiw-workspace--snapshot-value
   'projects
   (lambda ()
     (let* ((base (iuiw-workspace--base))
            (stamp (cons base (iuiw-workspace--mtimes
                               (append (list base)
                                       (mapcar (lambda (dir) (expand-file-name "projects/" dir))
                                               (directory-files base t "\\`[^.]"))
                                       (file-expand-wildcards
                                        (expand-file-name "*/projects/*/" base)))))))
       (iuiw-workspace--cached
        'projects stamp
        (lambda ()
          (seq-keep (lambda (file)
                      (let ((id (iuiw-workspace--file-id file)))
                        (unless (string-prefix-p "." id) (cons id file))))
                    (file-expand-wildcards (expand-file-name "*/projects/*/project.md" base)))))))))

(defun iuiw-workspace-project-files ()
  "Return every project card of the workspaces."
  (mapcar #'cdr (iuiw-workspace--projects)))

(defun iuiw-workspace--workspaces ()
  "Names of the workspaces, the folders with a projects/ folder."
  (mapcar (lambda (dir) (file-name-nondirectory (directory-file-name (file-name-parent-directory dir))))
          (file-expand-wildcards (expand-file-name "*/projects/" (iuiw-workspace--base)))))

(defun iuiw-workspace--file-workspace (file)
  "Name of the workspace holding project card FILE."
  (file-name-nondirectory (directory-file-name (file-name-parent-directory
                                                (file-name-parent-directory
                                                 (file-name-directory file))))))

(defun iuiw-workspace--shown-p (card)
  "Non-nil when CARD belongs to `iuiw-workspace-filter', or there is no filter."
  (or (null iuiw-workspace-filter)
      (equal iuiw-workspace-filter (plist-get card :workspace))
      (member iuiw-workspace-filter (plist-get card :also))))

(defun iuiw-workspace--card (id)
  "The card of project ID, or nil."
  (seq-find (lambda (card) (equal (plist-get card :id) id)) (iuiw-workspace--cards)))

(defun iuiw-workspace-overlook-shown-p (name)
  "Non-nil unless project NAME is a project hidden by `iuiw-workspace-filter'."
  (let ((card (iuiw-workspace--card name)))
    (or (null card)
        (and (not (member (plist-get card :status) '("done" "dropped")))
             (iuiw-workspace--shown-p card)))))

(defun iuiw-workspace-switch-project (name)
  "Switch to project NAME, offering those shown by `iuiw-workspace-filter'.
Candidates are most recently used first.  Any name works; a new one
creates the project."
  (interactive
   (let ((names (seq-filter #'iuiw-workspace-overlook-shown-p
                            (remove (overlook-current-project)
                                    (overlook-ordered-projects)))))
     (list (completing-read "Project: "
                            (lambda (string pred action)
                              (if (eq action 'metadata)
                                  '(metadata (display-sort-function . identity))
                                (complete-with-action action names string pred)))))))
  (overlook-switch-project name))

(defun iuiw-workspace-cycle-filter ()
  "Cycle `iuiw-workspace-filter' through every workspace, then all."
  (interactive)
  (let ((choices (cons nil (iuiw-workspace--workspaces))))
    (setq iuiw-workspace-filter (or (cadr (member iuiw-workspace-filter choices)) nil))
    (message "Workspace filter: %s" (or iuiw-workspace-filter "all"))
    (force-mode-line-update t)
    (when (fboundp 'overlook-refresh) (overlook-refresh))))

(defun iuiw-workspace-project-dir (id)
  "Folder of project ID, or nil."
  (when-let* ((file (cdr (assoc id (iuiw-workspace--projects)))))
    (file-name-directory file)))

(defun iuiw-workspace--projects-by-mtime ()
  "Return the project.md of every project shown by the filter, newest first."
  (sort (mapcar (lambda (card) (plist-get card :file))
                (seq-filter #'iuiw-workspace--shown-p (iuiw-workspace--cards)))
        #'file-newer-than-file-p))

(defun iuiw-workspace--read-workspace ()
  "Read a workspace name and return its projects folder."
  (let* ((base (iuiw-workspace--base))
         (names (iuiw-workspace--workspaces))
         (name (if (cdr names)
                   (completing-read "Workspace: " names nil t)
                 (or (car names) (user-error "No workspace under %s" iuiw-workspace-directory)))))
    (expand-file-name (concat name "/projects/") base)))

(defun iuiw-workspace--check-new-id (id)
  "Signal a `user-error' unless ID can name a new project."
  (unless (string-match-p "\\`[a-z0-9][a-z0-9-]*\\'" id)
    (user-error "Project id must be lowercase letters, digits and hyphens: %S" id))
  (when (and (fboundp 'overlook-projects) (member id (overlook-projects)))
    (user-error "Project %s exists and is not a project" id)))

(defun iuiw-workspace--template ()
  "Contents of the project template, or a `user-error' when it is missing."
  (let ((file (expand-file-name "project-template.md" iuiw-workspace-directory)))
    (unless (file-readable-p file) (user-error "No project template at %s" file))
    (with-temp-buffer
      (insert-file-contents file)
      (buffer-string))))

(defun iuiw-workspace--create-project (file id title)
  "Create project.md FILE for ID with TITLE from the project template."
  (let ((text (replace-regexp-in-string
               "{{\\(id\\|title\\|date\\)}}"
               (lambda (match)
                 (pcase match
                   ("{{id}}" id)
                   ("{{title}}" title)
                   (_ (format-time-string "%F"))))
               (iuiw-workspace--template) t t)))
    (make-directory (file-name-directory file) t)
    ;; overlook-markers 据此把项目文件夹连同其中所有 clone 当作一个 project。
    (write-region "" nil (expand-file-name ".overlook" (file-name-directory file)))
    (write-region text nil file nil nil nil 'excl)))

(defun iuiw-workspace--new-project (id)
  "Create project ID in a workspace read from the user; return its project.md."
  (iuiw-workspace--check-new-id id)
  (when (assoc id (iuiw-workspace--projects)) (user-error "Project %s exists" id))
  (iuiw-workspace--template)
  (let ((file (expand-file-name (concat id "/project.md") (iuiw-workspace--read-workspace))))
    (iuiw-workspace--create-project file id (read-string "Title: "))
    file))

(defun iuiw-workspace--switch (id file)
  "Switch to the project of project ID; a new one opens its project.md FILE."
  (let ((new (not (member id (overlook-projects)))))
    (overlook-switch-project id)
    (when new (find-file file))))

(defun iuiw-workspace-open-project (id)
  "Switch to the project of project ID, creating the project when it is new.
A new project opens project.md; an existing one keeps its windows.
Only projects shown by `iuiw-workspace-filter' are offered; any id works."
  (interactive (list (string-trim
                      (completing-read "Project: " (mapcar #'iuiw-workspace--file-id
                                                           (iuiw-workspace--projects-by-mtime))))))
  (iuiw-workspace--switch id (or (cdr (assoc id (iuiw-workspace--projects)))
                                (iuiw-workspace--new-project id))))

(defun iuiw-workspace-new-project (id)
  "Create project ID, clone repositories into it and open it in its project.
The repositories are read with `completing-read-multiple'; none is fine."
  (interactive (list (string-trim (read-string "New project id: "))))
  (let* ((file (iuiw-workspace--new-project id))
         (root (file-name-directory file))
         (candidates (condition-case err
                         (iuiw-workspace--clone-candidates root)
                       (user-error (message "Skipping clone: %s" (error-message-string err))
                                   nil)))
         (repos (when candidates
                  (let ((completion-extra-properties
                         (iuiw-workspace--candidate-properties candidates)))
                    ;; A function instead of t lets vertico select the empty prompt.
                    (completing-read-multiple
                     "Clone repositories (empty for none): " candidates nil
                     (lambda (input)
                       (seq-every-p (lambda (repo) (assoc repo candidates))
                                    (split-string input crm-separator t))))))))
    (iuiw-workspace--switch id file)
    (when repos
      (iuiw-workspace--clone-candidates-into root (mapcar (lambda (repo) (assoc repo candidates)) repos)))))

(defun iuiw-workspace-visit-project-md ()
  "Open the project.md of the current project, project folder or root.
From a side window such as the dashboard it opens in the main window."
  (interactive)
  (let ((dir (iuiw-workspace--current-card-root)))
    (when (fboundp 'overlook-main-window) (overlook-main-window))
    (find-file (expand-file-name "project.md" dir))))

(defun iuiw-workspace--cli-output (program &rest args)
  "Stdout of PROGRAM run with ARGS from the home folder, or a `user-error'."
  (let ((default-directory (expand-file-name "~/"))
        (stderr (make-temp-file "iuiw-workspace-cli")))
    (unwind-protect
        (with-temp-buffer
          (let ((status (condition-case nil
                            (apply #'call-process program nil (list t stderr) nil args)
                          (file-missing (user-error "%s is not installed" program)))))
            (unless (eql status 0)
              (user-error "%s %s failed: %s" program (car args)
                          (string-trim (with-temp-buffer
                                         (insert-file-contents stderr)
                                         (buffer-string)))))
            (buffer-string)))
      (delete-file stderr))))

(defun iuiw-workspace--parse-json-arrays (text)
  "Concatenate the JSON arrays in TEXT, as printed page by page by glab."
  (with-temp-buffer
    (insert text)
    (goto-char (point-min))
    (let (items)
      (while (progn (skip-chars-forward " \t\n\r") (not (eobp)))
        (setq items (append items (json-parse-buffer :array-type 'list :object-type 'alist
                                                     :null-object nil))))
      items)))

(defun iuiw-workspace--remotes (root)
  "Remotes of project folder ROOT's workspace, read from its .remotes file.
Each is a list (FORGE ARG) such as (\"github\" \"owner\")."
  (let ((file (expand-file-name "../../.remotes" root)))
    (unless (file-readable-p file)
      (user-error "No remotes configured: %s not found" (abbreviate-file-name file)))
    (with-temp-buffer
      (insert-file-contents file)
      (delq nil (mapcar (lambda (line)
                          (let ((fields (split-string (replace-regexp-in-string "#.*" "" line))))
                            (when fields
                              (unless (= (length fields) 2)
                                (user-error "Bad line in %s: %s" file line))
                              fields)))
                        (split-string (buffer-string) "\n"))))))

(defun iuiw-workspace--remote-repos (forge arg)
  "Repositories of remote FORGE with ARG, as (NAME PATH URL DESCRIPTION).
The URL follows the protocol configured in the forge's CLI."
  (pcase forge
    ("github"
     (let ((ssh (equal (string-trim (iuiw-workspace--cli-output "gh" "config" "get" "git_protocol"))
                       "ssh")))
       (mapcar (lambda (repo)
                 (let ((name (alist-get 'nameWithOwner repo)))
                   (list name (file-name-nondirectory name)
                         (if ssh (alist-get 'sshUrl repo) (concat (alist-get 'url repo) ".git"))
                         (alist-get 'description repo))))
               (json-parse-string
                (iuiw-workspace--cli-output "gh" "repo" "list" arg "--no-archived" "--limit" "1000"
                                           "--json" "nameWithOwner,url,sshUrl,description")
                :array-type 'list :object-type 'alist :null-object nil))))
    ("gitlab"
     (let ((ssh (equal (string-trim (iuiw-workspace--cli-output "glab" "config" "get" "git_protocol"
                                                               "--host" arg))
                       "ssh")))
       (mapcar (lambda (repo)
                 (list (alist-get 'path_with_namespace repo) (alist-get 'path repo)
                       (alist-get (if ssh 'ssh_url_to_repo 'http_url_to_repo) repo)
                       (alist-get 'description repo)))
               (iuiw-workspace--parse-json-arrays
                (iuiw-workspace--cli-output
                 "glab" "api" "--hostname" arg "--paginate"
                 "projects?membership=true&simple=true&archived=false&per_page=100")))))
    (_ (user-error "Unknown forge in .remotes: %s" forge))))

(defun iuiw-workspace--clone-candidates (root)
  "Remote repos to clone into project folder ROOT, as (NAME PATH URL DESCRIPTION).
Repos whose path exists in ROOT or is registered in its project.md are left out."
  (let ((taken (mapcar (lambda (repo) (alist-get 'path repo)) (iuiw-workspace--read-repos root)))
        candidates)
    (pcase-dolist (`(,forge ,arg) (iuiw-workspace--remotes root))
      (dolist (repo (iuiw-workspace--remote-repos forge arg))
        (unless (or (assoc (car repo) candidates)
                    (member (nth 1 repo) taken)
                    (file-exists-p (expand-file-name (nth 1 repo) root)))
          (push repo candidates))))
    (nreverse candidates)))

(defun iuiw-workspace--candidate-properties (candidates)
  "`completion-extra-properties' showing the description of CANDIDATES."
  (list :annotation-function
        (lambda (name)
          (when-let* ((description (nth 3 (assoc name candidates)))
                      ((not (string-empty-p description))))
            (concat "  " (propertize description 'face 'completions-annotations))))))

(defun iuiw-workspace--current-card-root ()
  "Return the current project's card directory, including mapped projects."
  (or (when-let* ((name (and (fboundp 'overlook-current-project)
                             (overlook-current-project))))
        (iuiw-workspace-project-dir name))
      (iuiw-workspace-project-root)
      (when-let* ((id (iuiw-workspace--root-id)))
        (iuiw-workspace-project-dir id))
      (user-error "Not inside a project folder")))

(defun iuiw-workspace--repos-region ()
  "Return bounds of the repos field in the current card's front matter.
Leave point at the closing delimiter if the field is absent."
  (goto-char (point-min))
  (unless (looking-at "---[ \t]*\n")
    (user-error "project.md needs YAML front matter"))
  (forward-line 1)
  (let ((start (point))
        (end (save-excursion
               (unless (re-search-forward "^---[ \t]*$" nil t)
                 (user-error "Unclosed project.md front matter"))
               (line-beginning-position))))
    (if (re-search-forward "^repos:[ \t]*" end t)
        (let ((beg (line-beginning-position)))
          (forward-line 1)
          (while (and (< (point) end) (looking-at "[ \t]+.*$"))
            (forward-line 1))
          (cons beg (point)))
      (goto-char (max start end))
      nil)))

(defun iuiw-workspace--validate-repos (repos root)
  "Validate REPOS and their paths under ROOT, returning REPOS.
Each entry has symbol keys path and url.  Paths are relative directories."
  (unless (listp repos) (user-error "repos must be a JSON array"))
  (let (seen)
    (dolist (repo repos)
      (let ((path (alist-get 'path repo)) (url (alist-get 'url repo)))
        (unless (and (stringp path) (not (string-empty-p path))
                     (not (file-name-absolute-p path))
                     (not (string-prefix-p "~" path))
                     (not (member ".." (split-string path "/")))
                     (not (member ".git" (split-string path "/")))
                     (not (equal (directory-file-name path) "."))
                     (stringp url) (not (string-empty-p url)))
          (user-error "Each repo needs a relative path and nonempty url"))
        (let ((target (directory-file-name (expand-file-name path root))))
          (unless (string-prefix-p (file-name-as-directory (file-truename root))
                                   (file-truename target))
            (user-error "Repo path escapes project: %s" path))
          (when (seq-some (lambda (other)
                           (or (equal target other)
                               (string-prefix-p (file-name-as-directory other) target)
                               (string-prefix-p (file-name-as-directory target) other))) seen)
            (user-error "Overlapping repo path: %s" path))
          (push target seen)))))
  repos)

(defun iuiw-workspace--read-repos (root)
  "Read ROOT's repos array using Emacs's built-in JSON parser.
The JSON array is also valid YAML.  Other front matter is left untouched."
  (with-current-buffer (find-file-noselect (expand-file-name "project.md" root))
    (unless (verify-visited-file-modtime (current-buffer))
      (user-error "Revert project.md before reading repositories"))
    (save-excursion
      (save-restriction
        (widen)
        (let ((region (iuiw-workspace--repos-region)))
          (when region
            (let* ((text (buffer-substring-no-properties (+ (car region) 6) (cdr region)))
                   (repos (condition-case nil
                              (json-parse-string text :array-type 'list :object-type 'alist
                                                 :null-object :null :false-object :false)
                            (error (user-error "repos must be a JSON array of path/url objects")))))
              (unless (string-prefix-p "[" (string-trim-left text))
                (user-error "repos must be a JSON array"))
              (iuiw-workspace--validate-repos repos root))))))))

(defun iuiw-workspace--write-repos (root repos)
  "Save REPOS in ROOT's card, preserving other fields and body.
Refuse to save over unsaved user edits or external file changes."
  (iuiw-workspace--validate-repos repos root)
  (with-current-buffer (find-file-noselect (expand-file-name "project.md" root))
    (when (or (buffer-modified-p) (not (verify-visited-file-modtime (current-buffer))))
      (user-error "Save or revert project.md before registering repositories"))
    (save-excursion
      (save-restriction
        (widen)
        (let ((region (iuiw-workspace--repos-region))
              (json-encoding-pretty-print nil))
          (when region
            (delete-region (car region) (cdr region))
            (goto-char (car region)))
          (insert "repos: [")
          (cl-loop for repo in repos for first = t then nil do
                   (insert (if first "\n" ",\n") "  " (json-encode repo)))
          (insert (if repos "\n  ]\n" "]\n"))
          (save-buffer))))))

(defun iuiw-workspace--add-repo (repos path url)
  "Return REPOS with PATH and URL appended, unchanged when PATH is listed.
Signal a `user-error' when PATH is listed with another URL."
  (if-let* ((entry (seq-find (lambda (repo) (equal (alist-get 'path repo) path)) repos)))
      (if (equal (alist-get 'url entry) url)
          repos
        (user-error "Repo %s already registered with another URL" path))
    (append repos (list `((path . ,path) (url . ,url))))))

(defun iuiw-workspace--register-repo (root path url)
  "Register PATH and URL in ROOT after a successful clone."
  (let* ((repos (iuiw-workspace--read-repos root))
         (new (iuiw-workspace--add-repo repos path url)))
    (unless (eq new repos)
      (iuiw-workspace--write-repos root new))))

(defun iuiw-workspace--clone-entries (root repos &optional register)
  "Clone REPOS into ROOT sequentially, optionally REGISTER on success.
Existing paths are skipped.  Stop on failure and preserve Magit's log."
  (if (null repos)
      (message "Project repositories ready")
    (let* ((entry (car repos))
           (path (alist-get 'path entry))
           (url (alist-get 'url entry))
           (target (expand-file-name path root)))
      (if (or (file-exists-p target) (file-symlink-p target))
          (progn
            (message "Skipping existing path: %s" target)
            (iuiw-workspace--clone-entries root (cdr repos) register))
        (require 'magit-process)
        (make-directory (file-name-directory target) t)
        (let* ((default-directory root)
               (process (magit-run-git-async "clone" "--" url target))
               (sentinel (process-sentinel process)))
          (set-process-sentinel
           process
           (lambda (proc event)
             (unwind-protect
                 (funcall sentinel proc event)
               (when (and (memq (process-status proc) '(exit signal))
                          (not (process-get proc 'iuiw-workspace-handled)))
                 (process-put proc 'iuiw-workspace-handled t)
                 (if (not (zerop (process-exit-status proc)))
                     (message "Clone failed for %s; see Magit process buffer" path)
                   (condition-case err
                       (progn
                         (when register (iuiw-workspace--register-repo root path url))
                         (iuiw-workspace--clone-entries root (cdr repos) register))
                     (error (message "Repository cloned; registration/restore stopped: %s"
                                     (error-message-string err))))))))))))))

(defun iuiw-workspace--clone-candidates-into (root candidates)
  "Clone CANDIDATES from `iuiw-workspace--clone-candidates' into ROOT one by one.
Each is registered in ROOT's project.md after it is cloned."
  (let ((entries (mapcar (lambda (candidate)
                           `((path . ,(nth 1 candidate)) (url . ,(nth 2 candidate))))
                         candidates)))
    (iuiw-workspace--validate-repos (append (iuiw-workspace--read-repos root) entries) root)
    (iuiw-workspace--clone-entries root entries t)))

(defun iuiw-workspace-clone-repo (repo &optional root candidates)
  "Clone remote repository REPO into ROOT and register it after success.
REPO is a name from CANDIDATES, by default `iuiw-workspace--clone-candidates'."
  (interactive
   (let* ((root (iuiw-workspace--current-card-root))
          (candidates (or (iuiw-workspace--clone-candidates root)
                          (user-error "No remote repository left to clone")))
          (completion-extra-properties (iuiw-workspace--candidate-properties candidates)))
     (list (completing-read "Repository: " candidates nil t) root candidates)))
  (let* ((root (or root (iuiw-workspace--current-card-root)))
         (candidate (or (assoc repo (or candidates (iuiw-workspace--clone-candidates root)))
                        (user-error "%s is not a repository to clone" repo))))
    (iuiw-workspace--clone-candidates-into root (list candidate))))

(defun iuiw-workspace-restore-repos (&optional root)
  "Clone missing repositories listed in the current project's project.md.
Existing paths, branches and working trees are left alone."
  (interactive)
  (let ((root (or root (iuiw-workspace--current-card-root))))
    (iuiw-workspace--clone-entries root (iuiw-workspace--read-repos root))))

(defun iuiw-workspace-register-repos (&optional root)
  "Add existing immediate child Git repositories to project.md.
Use this once for projects created before repo manifests were available.
Mapped external roots such as ~/.emacs.d remain configured separately."
  (interactive)
  (require 'magit-process)
  (let* ((root (or root (iuiw-workspace--current-card-root)))
         (repos (iuiw-workspace--read-repos root)))
    (dolist (dir (directory-files root t directory-files-no-dot-files-regexp))
      (when-let* (((file-directory-p dir))
                  ((file-exists-p (expand-file-name ".git" dir)))
                  (url (let ((default-directory (file-name-as-directory dir)))
                         (magit-get "remote.origin.url"))))
        (setq repos (iuiw-workspace--add-repo repos (file-name-nondirectory dir) url))))
    (iuiw-workspace--write-repos root repos)
    (message "Registered %d repositories" (length repos))))

(defun iuiw-workspace--git-chain (steps done fail &optional failures)
  "Run git STEPS, each (DIR . ARGS), one after another through magit.
A failed step skips the rest of its DIR's steps.  Show DONE when all
succeed; otherwise call FAIL with the failures, each (DIR . ARGS)."
  (if (null steps)
      (progn
        (iuiw-workspace-check-sync t)
        (if failures
            (funcall fail (nreverse failures))
          (message "%s" done)))
    (let* ((dir (car (car steps)))
           ;; magit refreshes in the buffer that started git, which fails
           ;; outside a repo; a temp buffer makes it refresh in DIR instead.
           (process (with-temp-buffer
                      (setq default-directory (file-name-as-directory (expand-file-name dir)))
                      (apply #'magit-run-git-async (cdr (car steps))))))
      (set-process-sentinel
       process
       (lambda (proc event)
         (magit-process-sentinel proc event)
         (when (memq (process-status proc) '(exit signal))
           (if (zerop (process-exit-status proc))
               (iuiw-workspace--git-chain (cdr steps) done fail failures)
             (iuiw-workspace--git-chain
              (seq-remove (lambda (step) (equal (car step) dir)) (cdr steps))
              done fail (cons (car steps) failures)))))))))

(defun iuiw-workspace--git-repos ()
  "The workspace repo and each workspace that is a repo of its own."
  (let ((base (iuiw-workspace--base)))
    (cons base
          (seq-filter (lambda (dir) (file-exists-p (expand-file-name ".git" dir)))
                      (mapcar (lambda (name) (file-name-as-directory (expand-file-name name base)))
                              (iuiw-workspace--workspaces))))))

(defun iuiw-workspace--rebasing-p (dir)
  "Non-nil when a rebase or merge is unfinished in repo DIR."
  (let ((gitdir (magit-gitdir dir)))
    (seq-some (lambda (name) (file-exists-p (expand-file-name name gitdir)))
              '("rebase-merge" "rebase-apply" "MERGE_HEAD"))))

(defun iuiw-workspace--changed-files (dir)
  "Paths with uncommitted changes in repo DIR, unquoted.
A rename gives its new path."
  (let ((entries (let ((default-directory dir))
                   (magit-git-items "status" "--porcelain" "-z")))
        files)
    (while entries
      (let ((entry (pop entries)))
        (push (substring entry 3) files)
        (when (memq (aref entry 0) '(?R ?C))
          (pop entries))))
    (nreverse files)))

(defun iuiw-workspace--sync-steps (dir)
  "Git steps syncing workspace repo DIR: commit all, pull, push."
  (let ((files (iuiw-workspace--changed-files dir))
        steps)
    (when files
      (push (list dir "add" "-A") steps)
      (push (list dir "commit" "-m"
                  (truncate-string-to-width
                   (concat "Update " (string-join files ", ")) 72 nil nil "…"))
            steps))
    (when (process-lines "git" "-C" dir "remote")
      (push (list dir "pull" "--rebase") steps)
      (push (list dir "push") steps))
    (nreverse steps)))

(defun iuiw-workspace--sync-failed (failures)
  "Start an agent per failure, each (DIR . ARGS), to finish DIR's sync.
Each task waits unsent at its agent's prompt."
  (let ((pulls (mapcar #'expand-file-name iuiw-workspace-pull-repos)))
    (message
     "%s"
     (mapconcat
      (pcase-lambda (`(,dir . ,args))
        (overlook-service-hand-off
         iuiw-workspace-sync-agent dir
         (format "同步这个仓库时 `git %s` 失败了，它后面的同步步骤被跳过。看 git status 和 git log 找原因；有冲突就解决，两边的改动都保留，拿不准的先问我；完成 rebase%s。"
                 (string-join args " ")
                 (if (member dir pulls) "，不要 push" "，然后 push")))
        (format "git %s failed in %s; an agent waits with it at its prompt"
                (car args) (abbreviate-file-name dir)))
      failures "\n"))))

(defun iuiw-workspace-sync ()
  "Sync the workspace repos and pull `iuiw-workspace-pull-repos'.
A workspace repo has every change committed, then is pulled with rebase
and pushed when it has a remote; code repos inside projects are left
out by its .gitignore.  When a step fails, the rest of that repo's steps
are skipped, the other repos still sync, and an agent is started in that
repo with the fix as an unsent task."
  (interactive)
  (require 'magit-process)
  (let* ((pulls (mapcar #'expand-file-name iuiw-workspace-pull-repos))
         (workspace-repos (iuiw-workspace--git-repos))
         (repos (append workspace-repos pulls)))
    (when-let* ((stuck (seq-find #'iuiw-workspace--rebasing-p repos)))
      (user-error "Finish the rebase or merge in %s first" (abbreviate-file-name stuck)))
    (iuiw-workspace--git-chain
     (append (mapcan #'iuiw-workspace--sync-steps workspace-repos)
             (mapcar (lambda (dir) (list dir "pull" "--rebase" "--autostash")) pulls))
     (format "Synced %s" (mapconcat #'abbreviate-file-name repos ", "))
     #'iuiw-workspace--sync-failed)
    (iuiw-workspace-check-rewrites)))

;;; Rewritten remotes

(defcustom iuiw-workspace-rewrite-url-regexp "github\\.com[:/]guiyuanju/"
  "Remotes that `iuiw-workspace-check-rewrites' looks at."
  :type 'regexp
  :group 'iuiw-workspace)

;; fork-point 从 reflog 找出本地分支当初基于的远端提交；它不在现在的远端历史里，就是被改写过。
(defconst iuiw-workspace--rewrite-script
  "for dir; do
  (cd \"$dir\" && git fetch -q || exit
   fork=$(git merge-base --fork-point '@{u}' HEAD) || exit
   git merge-base --is-ancestor \"$fork\" '@{u}' || printf '%s\\n' \"$dir\"
  ) 2>/dev/null &
done
wait"
  "Shell script printing those of its arguments whose upstream was rewritten.")

(defun iuiw-workspace--rewrite-candidates ()
  "Clones in project folders whose remote is worth checking for a rewrite."
  (seq-filter
   (lambda (dir)
     (string-match-p iuiw-workspace-rewrite-url-regexp
                     (or (car (ignore-errors
                                (process-lines "git" "-C" dir "config" "remote.origin.url")))
                         "")))
   (mapcar #'file-name-directory
           (file-expand-wildcards
            (expand-file-name "*/projects/*/*/.git" (iuiw-workspace--base))))))

(defun iuiw-workspace--find-rewrites (dirs callback)
  "Fetch DIRS, then call CALLBACK with those whose upstream was rewritten."
  (let ((process-environment (cons "GIT_TERMINAL_PROMPT=0" process-environment))
        (output (generate-new-buffer " *iuiw-workspace-rewrites*")))
    (make-process
     :name "iuiw-workspace-rewrites" :buffer output :noquery t :connection-type 'pipe
     :command (append (list "sh" "-c" iuiw-workspace--rewrite-script "sh") dirs)
     :sentinel (lambda (process _event)
                 (when (memq (process-status process) '(exit signal))
                   (let ((found (with-current-buffer output
                                  (split-string (buffer-string) "\n" t))))
                     (kill-buffer output)
                     (funcall callback (sort found #'string<))))))))

(defun iuiw-workspace--offer-rewrites (dirs)
  "Offer to move DIRS, whose upstream was rewritten, onto the new history."
  (when (and dirs
             (y-or-n-p (format "Remote history was rewritten in %s.  Move to it, keeping local work? "
                               (mapconcat #'abbreviate-file-name dirs ", "))))
    (require 'magit-process)
    ;; 没有本地提交时等于 fetch 加 reset；有的话只把它们接到新历史上。
    (iuiw-workspace--git-chain
     (mapcar (lambda (dir) (list dir "pull" "--rebase" "--autostash")) dirs)
     "Moved to the rewritten history"
     (lambda (failures)
       (message "Still on the old history, finish by hand and don't push: %s"
                (mapconcat (lambda (failure) (abbreviate-file-name (car failure)))
                           failures ", "))))))

(defun iuiw-workspace-check-rewrites ()
  "Fetch the projects' clones and offer to follow rewritten remotes.
The workspace repos and `iuiw-workspace-pull-repos' need no check:
`iuiw-workspace-sync' pulls them with rebase, which follows a rewrite."
  (interactive)
  (when-let* ((dirs (iuiw-workspace--rewrite-candidates)))
    (iuiw-workspace--find-rewrites
     dirs
     (lambda (found)
       (when found
         ;; 等停手再问，免得正在打的字被当成回答。
         (run-with-idle-timer 2 nil #'iuiw-workspace--offer-rewrites found))))))

;;; Sync reminder

(defvar iuiw-workspace--unsynced (make-hash-table :test #'equal)
  "Workspace repo to non-nil when it needs the Projects sync reminder.")

(defvar iuiw-workspace--sync-checks (make-hash-table :test #'equal)
  "Workspace repo to its pending local status process.")

(defun iuiw-workspace--unsynced-p (status project-prefixes)
  "Whether local Git STATUS needs a global sync reminder.
STATUS is NUL-separated porcelain with a branch header.  Changes under
PROJECT-PREFIXES are shown on their project headings instead.  Unpushed
commits always need the global reminder."
  (let* ((entries (split-string status "\0" t))
         (header (pop entries))
         (unsynced (and header (string-match-p "\\[ahead [1-9]" header))))
    (while (and entries (not unsynced))
      (let* ((entry (pop entries))
             (paths (list (substring entry 3))))
        (when (or (memq (aref entry 0) '(?R ?C))
                  (memq (aref entry 1) '(?R ?C)))
          (push (pop entries) paths))
        (setq unsynced
              (seq-some
               (lambda (path)
                 (and path
                      (not (seq-some (lambda (prefix) (string-prefix-p prefix path))
                                     project-prefixes))))
               paths))))
    (and unsynced t)))

(defun iuiw-workspace--check-repo (dir)
  "Asynchronously check workspace repo DIR locally, without fetching."
  (if-let* ((pending (gethash dir iuiw-workspace--sync-checks))
            ((process-live-p pending)))
      (process-put pending 'check-again t)
    (let* ((default-directory dir)
           (prefixes
            (delq nil
                  (mapcar (lambda (file)
                            (let ((relative (file-relative-name (file-name-directory file) dir)))
                              (unless (string-prefix-p "../" relative) relative)))
                          (iuiw-workspace-project-files))))
           (output (generate-new-buffer " *iuiw-workspace-check*"))
           (process
            (make-process
             :name "iuiw-workspace-check" :buffer output :noquery t :connection-type 'pipe
             :command '("git" "status" "--porcelain=v1" "--branch" "-z" "--untracked-files=all")
             :sentinel
             (lambda (process _event)
               (when (memq (process-status process) '(exit signal))
                 (unwind-protect
                     (when (zerop (process-exit-status process))
                       (let ((unsynced (iuiw-workspace--unsynced-p
                                        (with-current-buffer output (buffer-string)) prefixes)))
                         (unless (eq unsynced (gethash dir iuiw-workspace--unsynced))
                           (puthash dir unsynced iuiw-workspace--unsynced)
                           (when (fboundp 'overlook-refresh) (overlook-refresh)))))
                   (kill-buffer output)
                   (remhash dir iuiw-workspace--sync-checks))
                 (when (process-get process 'check-again)
                   (iuiw-workspace--check-repo dir)))))))
      (puthash dir process iuiw-workspace--sync-checks))))

(defun iuiw-workspace-check-sync (&optional _now)
  "Refresh local reminders for workspace repos, without fetching."
  (let ((repos (iuiw-workspace--git-repos)))
    (maphash (lambda (dir _value)
               (unless (member dir repos) (remhash dir iuiw-workspace--unsynced)))
             iuiw-workspace--unsynced)
    (dolist (dir repos)
      (when (file-directory-p dir)
        (iuiw-workspace--check-repo dir)))))

(defun iuiw-workspace--check-sync-saved ()
  "Refresh the owning workspace repo after saving a file in it."
  (when buffer-file-name
    (when-let* ((root (locate-dominating-file buffer-file-name ".git"))
                (repo (seq-find (lambda (dir) (file-equal-p root dir))
                                (iuiw-workspace--git-repos))))
      (iuiw-workspace--check-repo repo))))

(defun iuiw-workspace-overlook-mark ()
  "Return a star when workspace changes need a global sync reminder."
  (when (seq-some #'identity (hash-table-values iuiw-workspace--unsynced))
    "*"))

;;; Repository commands

(defun iuiw-workspace-repo-directory (&optional notes)
  "Repository for Git commands run from `default-directory'.
In a project folder outside its clones, the folder's own Git root is the
workspace repository, so pick one of the clones or the root mapped in
`iuiw-workspace-project-roots'; with NOTES, also offer the workspace
repository.  Elsewhere return `default-directory'.  A buffer outside its
project, such as *scratch* in a project's tab, runs from the project root."
  (let ((default-directory
         (if-let* ((project (project-current))
                   (root (project-root project))
                   ((not (file-in-directory-p default-directory root))))
             root
           default-directory)))
    (iuiw-workspace--repo-directory notes)))

(defun iuiw-workspace--repo-directory (notes)
  "Body of `iuiw-workspace-repo-directory', given NOTES."
  (if-let* ((folder (iuiw-workspace-project-root)))
      (let* ((here (file-truename default-directory))
             (clones (seq-filter
                      (lambda (dir) (file-exists-p (expand-file-name ".git" dir)))
                      (directory-files folder t directory-files-no-dot-files-regexp)))
             (candidates
              (append (mapcar (lambda (dir) (cons (file-name-nondirectory dir) dir)) clones)
                      (when-let* ((root (iuiw-workspace--root (iuiw-workspace--file-id
                                                                (expand-file-name "project.md" folder)))))
                        (list (cons (abbreviate-file-name root) root)))
                      (when-let* ((workspace (and notes (locate-dominating-file folder ".git"))))
                        (list (cons "project.md" workspace))))))
        (file-name-as-directory
         (or (seq-find (lambda (dir) (file-in-directory-p here dir)) clones)
             (pcase candidates
               ('() (user-error "No Git repository in %s" (abbreviate-file-name folder)))
               (`((,_ . ,dir)) dir)
               (_ (cdr (assoc (completing-read "Repository: " candidates nil t)
                              candidates)))))))
    default-directory))

(defun iuiw-workspace-call-in-repo (command &optional notes)
  "Call COMMAND interactively in `iuiw-workspace-repo-directory'.
NOTES is passed on.  A transient prefix opened from a project folder is
opened from the repository's Magit status buffer, where its suffixes run."
  (let ((repo (iuiw-workspace-repo-directory notes)))
    (if (and (get command 'transient--prefix)
             (not (file-in-directory-p default-directory repo)))
        (progn (magit-status-setup-buffer repo)
               (call-interactively command))
      (let ((default-directory repo))
        (call-interactively command)))))

;;; Notes

(defun iuiw-workspace-notes-directories ()
  "The notes/ folders for the current project: its workspace and its also: list.
Outside any project, those of `iuiw-workspace-filter', or of every workspace."
  (let* ((root (ignore-error user-error (iuiw-workspace--current-card-root)))
         (card (and root (iuiw-workspace--card
                          (file-name-nondirectory (directory-file-name root)))))
         (workspaces (cond (card (cons (plist-get card :workspace) (plist-get card :also)))
                           (iuiw-workspace-filter (list iuiw-workspace-filter))
                           (t (iuiw-workspace--workspaces)))))
    (seq-filter #'file-directory-p
                (mapcar (lambda (name)
                          (expand-file-name (concat name "/notes/") (iuiw-workspace--base)))
                        (seq-uniq workspaces)))))

(defun iuiw-workspace-find-note ()
  "Find a note in `iuiw-workspace-notes-directories'.
Without any, search `denote-directory' as `consult-denote-find' does."
  (interactive)
  (require 'consult-denote)
  (let ((denote-directory (or (iuiw-workspace-notes-directories) denote-directory)))
    ;; consult 按 `this-command' 取 `consult-customize' 的设置（排序、预览）。
    (setq this-command #'consult-denote-find)
    (call-interactively #'consult-denote-find)))

;;; Overlook

(defun iuiw-workspace-agent-root ()
  "Return the current project's root, whatever buffer is current.
Without one, the project's root when inside its folder or root: a project
in `iuiw-workspace-project-roots' has its root there.  Outside any
project, return the version-control root."
  (or (when-let* ((name (overlook-current-project))
                   (root (overlook-project-root name)))
        (or (iuiw-workspace--worktree-of root) root))
      (if-let* ((folder (iuiw-workspace-project-root)))
          (or (iuiw-workspace--root (iuiw-workspace--file-id folder)) folder)
        (if-let* ((id (iuiw-workspace--root-id)))
            (iuiw-workspace--root id)
          (overlook-agent-project-root)))))

(defun iuiw-workspace--worktree-of (root)
  "The worktree of project ROOT holding `default-directory', or nil."
  (and (fboundp 'overlook-worktree-list)
       (seq-find (lambda (path) (file-in-directory-p default-directory path))
                 (mapcar (lambda (name) (overlook-worktree-path root name))
                         (overlook-worktree-list root)))))

(defun iuiw-workspace-overlook-root (name)
  "Root of project NAME: the root or project folder of that id, else a guess."
  (or (iuiw-workspace--root name)
      (iuiw-workspace-project-dir name)
      (overlook-project-guess-root name)))

(defun iuiw-workspace-overlook-folders (name)
  "Folder of project NAME, whose project.md lives in the workspace repo."
  (when-let* ((dir (iuiw-workspace-project-dir name)))
    (list dir)))

(defun iuiw-workspace-overlook-annotation (name)
  "Workspace of project NAME, or nil."
  (plist-get (iuiw-workspace--card name) :workspace))

(defun iuiw-workspace-overlook-priority (name)
  "Priority of NAME: open projects, active first, then unopened, #now first."
  (let ((card (iuiw-workspace--card name)))
    (if (member name (overlook-projects))
        (if (equal (plist-get card :status) "active") 0 1)
      (if (iuiw-workspace--has-now-p card) 2 3))))

(defun iuiw-workspace-overlook-ongoing-p (name)
  "Non-nil when NAME is an ongoing project."
  (iuiw-workspace--ongoing-p (iuiw-workspace--card name)))

;;; Dashboard todos

(defun iuiw-workspace--todo-parse (file)
  "Parse card FILE into a plist of :id :workspace :status :also :jira :file :todos.
:split is what `iuiw-workspace--todo-take-now' gives of the todos.
The id is the folder name; the status, the also: list of workspace
names and the jira: list of ticket keys come from the front matter.
Each todo is (TEXT LINE DEPTH) for an open checkbox under the Todo heading,
or anywhere when tagged #waiting; DEPTH is its indent in columns."
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (let ((front (looking-at-p "---[ \t]*$"))
          (number 1)
          status also jira todos in-todo in-fence)
      (when front (forward-line 1) (setq number 2))
      (while (not (eobp))
        (let ((line (buffer-substring-no-properties (point) (line-end-position))))
          (cond
           (front
            (cond ((string-match-p "\\`---[ \t]*\\'" line) (setq front nil))
                  ((string-match "\\`status: *\\([a-z]+\\)" line)
                   (setq status (match-string 1 line)))
                  ((string-match "\\`also: *\\[\\([^]]*\\)\\]" line)
                   (setq also (split-string (match-string 1 line) "[ \t,\"']+" t)))
                  ((string-match "\\`jira: *\\[\\([^]]*\\)\\]" line)
                   (setq jira (split-string (match-string 1 line) "[ \t,\"']+" t)))))
           ((string-match-p "\\`[ \t]*```" line) (setq in-fence (not in-fence)))
           (in-fence)
           ((string-prefix-p "## " line) (setq in-todo (string= (string-trim-right line) "## Todo")))
           ((and (string-match "\\`\\( *\\)- \\[ \\] \\(.+\\)" line)
                 (or in-todo (string-match-p "#waiting\\>" line)))
            (push (list (match-string 2 line) number (length (match-string 1 line))) todos))))
        (forward-line 1)
        (cl-incf number))
      (setq todos (nreverse todos))
      (list :id (iuiw-workspace--file-id file) :workspace (iuiw-workspace--file-workspace file)
            :status status :also also :jira jira :file file :todos todos
            :split (iuiw-workspace--todo-take-now todos)))))

(defun iuiw-workspace--cards ()
  "Return every parsed card, re-reading only when a card file changed."
  (iuiw-workspace--snapshot-value
   'cards
   (lambda ()
     (let ((files (iuiw-workspace-project-files)))
       (iuiw-workspace--cached 'cards (iuiw-workspace--mtimes files)
                              (lambda () (mapcar #'iuiw-workspace--todo-parse files)))))))

(defun iuiw-workspace--ongoing-p (card)
  "Non-nil when CARD's status is that of an ongoing project."
  (member (plist-get card :status) '("active" "waiting" "later")))

(defun iuiw-workspace--todo-rank (text)
  "0 for a #now todo TEXT, 1 for #waiting, 2 for the rest.
Tags inside `code' do not count."
  (let ((text (replace-regexp-in-string "`[^`]*`" "" text)))
    (cond ((string-match-p "#now\\>" text) 0)
          ((string-match-p "#waiting\\>" text) 1)
          (t 2))))

(defun iuiw-workspace--todo-mark (text)
  "Dimmed bullet of todo TEXT by its rank."
  (propertize (if (= (iuiw-workspace--todo-rank text) 1) "◷" "☐") 'face 'shadow))

(defun iuiw-workspace--todo-sort (todos)
  "TODOS with #now first, then #waiting, then the rest, among siblings.
A todo moves with its subitems, ranked by the most urgent of them."
  (let (siblings)
    (while todos
      (let* ((todo (pop todos))
             (children (seq-take-while (lambda (child) (> (nth 2 child) (nth 2 todo))) todos)))
        (setq todos (nthcdr (length children) todos))
        (push (cons todo (iuiw-workspace--todo-sort children)) siblings)))
    (mapcan #'copy-sequence
            (seq-sort-by (lambda (group) (apply #'min (mapcar (lambda (todo) (iuiw-workspace--todo-rank (car todo))) group)))
                         #'<
                         (nreverse siblings)))))

(defun iuiw-workspace--todo-due (text)
  "The [due:: DATE] date of todo TEXT, or nil."
  (and (string-match "\\[due:: *\\([0-9-]+\\)\\]" text) (match-string 1 text)))

(defun iuiw-workspace--todo-text (text)
  "TEXT without task tags or inline fields, preserving inline code."
  (string-trim
   (replace-regexp-in-string
    " +" " "
    (replace-regexp-in-string
     "\\(`[^`]*`\\)\\|\\[[a-z]+::[^]]*\\]\\|#[[:alnum:]_-]+"
     (lambda (match) (if (string-prefix-p "`" match) match "")) text t t))))

(defun iuiw-workspace--todo-display (text)
  "Return TEXT without inline fields and tags, with its due date appended.
All dimmed, #waiting also italic."
  (let ((due (iuiw-workspace--todo-due text))
        (face (if (= (iuiw-workspace--todo-rank text) 1) '(italic shadow) 'shadow)))
    (concat (propertize (iuiw-workspace--todo-text text) 'face face)
            (if due (propertize (concat " " due) 'face 'shadow) ""))))

(defun iuiw-workspace--todo-take-now (todos)
  "Split TODOS into (NOW . REST), taking out each outermost #now todo.
NOW lists them as (PARENT . ITEMS): PARENT is the text of the todo it
sits under, or nil, and ITEMS are it and its subitems, depths from 0."
  (let (now rest ancestors)
    (while todos
      (let* ((todo (pop todos))
             (depth (nth 2 todo)))
        (setq ancestors (seq-drop-while (lambda (ancestor) (>= (nth 2 ancestor) depth)) ancestors))
        (if (= (iuiw-workspace--todo-rank (car todo)) 0)
            (let ((children (seq-take-while (lambda (child) (> (nth 2 child) depth)) todos)))
              (setq todos (nthcdr (length children) todos))
              (push (cons (car (car ancestors))
                          (mapcar (lambda (item) (list (car item) (nth 1 item) (- (nth 2 item) depth)))
                                  (cons todo children)))
                    now))
          (push todo ancestors)
          (push todo rest))))
    (cons (nreverse now) (nreverse rest))))

(defun iuiw-workspace--todo-visit (project file line)
  "Return a command that opens FILE at LINE in the main window.
It first switches to PROJECT, creating it if needed, when non-nil."
  (lambda ()
    (overlook-show-elsewhere project
                             (lambda ()
                               (find-file file)
                               (goto-char (point-min))
                               (forward-line (1- line))))))

(defun iuiw-workspace--tick (file line text)
  "Tick item TEXT on LINE of FILE as done, and save FILE."
  (with-current-buffer (find-file-noselect file t)
    (when (buffer-modified-p)
      (user-error "%s has unsaved changes" (buffer-name)))
    (unless (verify-visited-file-modtime (current-buffer))
      (user-error "%s changed on disk; refresh it before completing the task" (buffer-name)))
    (save-excursion
      (goto-char (point-min))
      (forward-line (1- line))
      (unless (looking-at (concat "\\( *- \\)\\(\\[ \\] \\)?" (regexp-quote text) "$"))
        (user-error "%s changed since the dashboard read it" (buffer-name)))
      (if (match-beginning 2)
          (replace-match "[x] " t t nil 2)
        (goto-char (match-end 1))
        (insert "[x] "))
      (save-buffer)))
  (overlook-refresh)
  nil)

(defun iuiw-workspace--done-command (file line text)
  "A command ticking item TEXT on LINE of FILE as done."
  (list :name "done" :label "Done" :run (lambda () (iuiw-workspace--tick file line text))))

(defun iuiw-workspace--todo-prompt (file line last text root)
  "A prompt for an agent in ROOT to carry out item TEXT.
The item is lines LINE to LAST of FILE, named relative to ROOT when in it."
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (forward-line (1- line))
    (unless (looking-at (concat " *- \\(\\[ \\] \\)?" (regexp-quote text) "$"))
      (user-error "%s changed since the dashboard read it" (file-name-nondirectory file)))
    (let ((beg (point)))
      (forward-line (1+ (- last line)))
      (concat "实现这条 todo：\n"
              (overlook-agent-reference (if (file-in-directory-p file root)
                                            (file-relative-name file root)
                                          (abbreviate-file-name file))
                                        beg (point))))))

(defun iuiw-workspace--todo-last (file line)
  "The last line of the item on LINE of FILE, with its subitems."
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (forward-line (1- line))
    (let ((indent (current-indentation))
          (last line))
      (forward-line 1)
      (while (and (not (eobp)) (looking-at-p "[ \t]*[^ \t\n]") (> (current-indentation) indent))
        (setq last (1+ last))
        (forward-line 1))
      last)))

(defun iuiw-workspace--branch-name (text)
  "A branch name from the first English words of todo TEXT, or nil."
  (when-let* ((words (split-string (downcase (iuiw-workspace--todo-text text)) "[^a-z0-9]+" t)))
    (string-join (seq-take words 5) "-")))

(defun iuiw-workspace--note-branch (file line text branch)
  "Note BRANCH as the first subitem of item TEXT on LINE of FILE, and save FILE."
  (with-current-buffer (find-file-noselect file t)
    (when (buffer-modified-p)
      (user-error "%s has unsaved changes" (buffer-name)))
    (unless (verify-visited-file-modtime (current-buffer))
      (user-error "%s changed on disk" (buffer-name)))
    (save-excursion
      (goto-char (point-min))
      (forward-line (1- line))
      (unless (looking-at (concat " *- \\(\\[ \\] \\)?" (regexp-quote text) "$"))
        (user-error "%s changed since the dashboard read it" (buffer-name)))
      (let ((note (format "%s  - 分支 `%s`" (make-string (current-indentation) ?\s) branch)))
        (unless (save-excursion (forward-line 1) (looking-at-p (concat (regexp-quote note) "$")))
          (end-of-line)
          (insert "\n" note)
          (save-buffer)))))
  (overlook-refresh))

(defun iuiw-workspace-worktree-task (item)
  "The task of todo row ITEM, for `overlook-agent-worktree-task-functions'."
  (pcase item
    (`(todo ,file ,line ,text . ,_)
     (list :project (iuiw-workspace--file-id file)
           :branch (iuiw-workspace--branch-name text)
           :prompt (lambda (root)
                     (iuiw-workspace--todo-prompt file line (iuiw-workspace--todo-last file line)
                                                  text root))
           :started (lambda (branch) (iuiw-workspace--note-branch file line text branch))))))

(defun iuiw-workspace--item-rows (items file project mark &optional draft identities)
  "Rows of ITEMS of FILE, each led by MARK of its text.
ITEMS are (TEXT LINE DEPTH BEFORE), deeper ones under the item before
them, with the string BEFORE, if any, ahead of the text.  Visiting one
switches to PROJECT first when it is non-nil.  DRAFT, if any, is what
`overlook-agent-draft-command' gives.  IDENTITIES counts duplicate tasks."
  (let ((identities (or identities (make-hash-table :test #'equal))) rows)
    (while items
      (pcase-let* ((`(,text ,line ,depth ,before) (pop items))
                   (children (seq-take-while (lambda (child) (> (nth 2 child) depth)) items))
                   (indent (make-string depth ?\s))
                   (identity (list (substring-no-properties text) before))
                   (occurrence (1+ (gethash identity identities 0))))
        (puthash identity occurrence identities)
        (setq items (nthcdr (length children) items))
        (push (overlook-row
               :id (list 'todo file line (substring-no-properties text)
                         (and before (substring-no-properties before)) occurrence)
               :content (list indent (funcall mark text)
                              " " (concat before (iuiw-workspace--todo-display text)))
               :action (iuiw-workspace--todo-visit project file line)
               :commands (delq nil
                               (list (and draft
                                          (funcall draft
                                                   (apply-partially
                                                    #'iuiw-workspace--todo-prompt file line
                                                    (apply #'max line (mapcar #'cadr children))
                                                    text)))
                                     (iuiw-workspace--done-command file line text)))
               :children (and children
                              (iuiw-workspace--item-rows children file project mark draft identities)))
              rows)))
    (nreverse rows)))

(defun iuiw-workspace-data (key)
  "Task business data identified by KEY, without Emacs display marks."
  (pcase key
    (`(todo ,file ,_line ,text ,parent . ,rest)
     (let ((due (iuiw-workspace--todo-due text)))
       (list :kind "todo"
             :resourceId (overlook-data-id (list 'todo file text parent (or (car rest) 1)))
             :title (iuiw-workspace--todo-text text)
             :subtitle (and parent (string-trim-right (substring-no-properties parent) "[ ›]+"))
             :due due :status (if (= (iuiw-workspace--todo-rank text) 1) "waiting" "open"))))
    (`(todo-group ,name) (list :kind "tasks" :title name))))

(defun iuiw-workspace--row-data (row)
  "Compatibility adapter for ROW's task data."
  (iuiw-workspace-data (overlook-row-id row)))

(with-eval-after-load 'overlook-data
  (add-hook 'overlook-data-functions #'iuiw-workspace-data))

(defun iuiw-workspace--group-rows (groups)
  "Rows of GROUPS separated by blank lines.
Each group is (NAME FILE ITEMS): a heading NAME that visits FILE, then
ITEMS as `iuiw-workspace--item-rows' takes them, each led by a dimmed box."
  (overlook-gaps
   (mapcar
    (pcase-lambda (`(,name ,file ,items))
      (overlook-row
       :id (list 'todo-group name)
       :content (propertize name 'face 'overlook-heading)
       :heading t
       :action (iuiw-workspace--todo-visit nil file 1)
       :children (iuiw-workspace--item-rows items file nil
                                            (lambda (_) (propertize "☐" 'face 'shadow)))))
    groups)))

(defun iuiw-workspace--now-items (now)
  "Items for `iuiw-workspace--item-rows' of the #now todos NOW.
NOW is as `iuiw-workspace--todo-take-now' gives it.  Soonest due first,
each after the text of its parent todo, if any."
  (seq-mapcat (pcase-lambda (`(,parent ,todo . ,subitems))
                (cons (append todo
                              (list (and parent
                                         (propertize (concat (substring-no-properties
                                                              (iuiw-workspace--todo-display parent))
                                                             " › ")
                                                     'face 'shadow))))
                      subitems))
              (seq-sort-by (lambda (entry) (or (iuiw-workspace--todo-due (car (nth 1 entry))) "~"))
                           #'string<
                           now)))

(defun iuiw-workspace--card-item-rows (card items)
  "Rows of CARD's todo ITEMS, as `iuiw-workspace--item-rows' takes them."
  (iuiw-workspace--item-rows items (plist-get card :file) (plist-get card :id)
                             #'iuiw-workspace--todo-mark
                             (overlook-agent-draft-command (plist-get card :id))))

(defun iuiw-workspace--todo-rows (card)
  "Rows of CARD's #now todos."
  (iuiw-workspace--card-item-rows card (iuiw-workspace--now-items (car (plist-get card :split)))))

(defun iuiw-workspace--project-todo-rows (name)
  "The todo rows under the heading of project NAME, if ongoing."
  (let ((card (iuiw-workspace--card name)))
    (when (iuiw-workspace--ongoing-p card)
      (iuiw-workspace--todo-rows card))))

(defun iuiw-workspace--has-now-p (card)
  "Non-nil when CARD has an outermost #now todo."
  (car (plist-get card :split)))

(defun iuiw-workspace--closed-row (card &optional folded)
  "The dimmed heading of CARD, whose project is not open, over its todos.
With #now todos they show unless FOLDED; otherwise the heading folds all
the todos."
  (let ((id (plist-get card :id))
        (now (and (not folded) (iuiw-workspace--has-now-p card))))
    (overlook-project-heading
     id 'shadow nil
     :id (list 'closed-project id)
     :children (if now
                   (iuiw-workspace--todo-rows card)
                 (iuiw-workspace--card-item-rows
                  card (iuiw-workspace--todo-sort (plist-get card :todos))))
     :folded (not now))))

(defconst iuiw-workspace--folded-statuses '("waiting" "later" "done" "dropped")
  "Statuses whose unopened projects fold under a line of their own.")

(defun iuiw-workspace--closed-rows ()
  "Rows of unopened projects.
Active ones are for the Projects section to sort; then, for each of
`iuiw-workspace--folded-statuses', a folded \"STATUS (N)\" line over
its projects, each folded too."
  (let* ((open (overlook-projects))
         (cards (seq-filter (lambda (card) (and (not (member (plist-get card :id) open))
                                                (iuiw-workspace--shown-p card)))
                            (iuiw-workspace--cards)))
         (of (lambda (status)
               (seq-filter (lambda (card) (equal (plist-get card :status) status)) cards))))
    (append
     (mapcar #'iuiw-workspace--closed-row (funcall of "active"))
     (seq-keep (lambda (status)
                 (when-let* ((group (funcall of status)))
                   (overlook-row
                    :id (list 'project-status status)
                    :content (propertize (format "%s (%d)" status (length group)) 'face 'shadow)
                    :heading t
                    :nest t
                    :folded t
                    :children (mapcar (lambda (id)
                                        (iuiw-workspace--closed-row
                                         (seq-find (lambda (card) (equal (plist-get card :id) id))
                                                   group)
                                         t))
                                      (overlook-sort-projects
                                       (mapcar (lambda (card) (plist-get card :id)) group))))))
               iuiw-workspace--folded-statuses))))

;;; Dashboard inbox

(defun iuiw-workspace--inbox-workspace (file)
  "Name of the workspace holding inbox FILE."
  (file-name-nondirectory (directory-file-name (file-name-directory file))))

(defun iuiw-workspace--inbox-items (file)
  "Open items of inbox FILE, as (TEXT LINE DEPTH) like todos.
Done items are left out together with their subitems."
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (let ((number 1) items done)
      (while (not (eobp))
        (when (looking-at "\\( *\\)- \\(\\[[xX]\\] \\)?\\(?:\\[ \\] \\)?\\(.+\\)")
          (let ((depth (length (match-string 1))))
            (when (and done (<= depth done)) (setq done nil))
            (cond (done)
                  ((match-beginning 2) (setq done depth))
                  (t (push (list (match-string-no-properties 3) number depth) items)))))
        (forward-line 1)
        (cl-incf number))
      (nreverse items))))

(defun iuiw-workspace--inbox-section ()
  "An Inbox section with each workspace's open inbox items.
Only the inbox of `iuiw-workspace-filter' shows when it is set.  The
workspace of the current project comes first."
  (let* ((current (plist-get (iuiw-workspace--card (overlook-current-project)) :workspace))
         (files (seq-filter (lambda (file) (or (null iuiw-workspace-filter)
                                               (equal iuiw-workspace-filter (iuiw-workspace--inbox-workspace file))))
                            (file-expand-wildcards (expand-file-name "*/inbox.md" (iuiw-workspace--base)))))
         (mine (lambda (file) (equal (iuiw-workspace--inbox-workspace file) current)))
         (files (append (seq-filter mine files) (seq-remove mine files))))
    (overlook-section-row
     "Inbox"
     (iuiw-workspace--group-rows
      (seq-keep (lambda (file)
                  (when-let* ((items (iuiw-workspace--inbox-items file)))
                    (list (iuiw-workspace--inbox-workspace file) file items)))
                files))
     nil
     (list (list :name "add" :label "Add"
                 :input "New inbox item"
                 :options (mapcar #'iuiw-workspace--inbox-workspace files)
                 :run (lambda (text workspace)
                        (iuiw-workspace-inbox-add
                         (seq-find (lambda (file)
                                     (equal (iuiw-workspace--inbox-workspace file) workspace))
                                   files)
                         text)))))))

(defun iuiw-workspace-inbox-add (file text)
  "Add TEXT as an item at the end of inbox FILE, and save it."
  (with-current-buffer (find-file-noselect file t)
    (when (buffer-modified-p)
      (user-error "%s has unsaved changes" (buffer-name)))
    (unless (verify-visited-file-modtime (current-buffer))
      (user-error "%s changed on disk; refresh it before completing the task" (buffer-name)))
    (save-excursion
      (goto-char (point-max))
      (unless (bolp) (insert "\n"))
      (insert "- " (string-trim (replace-regexp-in-string "\n+" " " text)) "\n")
      (save-buffer)))
  (overlook-refresh)
  nil)

(defun iuiw-workspace--mode-line ()
  "`iuiw-workspace-filter' for the dashboard's mode line, or nil when unset."
  (and iuiw-workspace-filter (propertize iuiw-workspace-filter 'face 'warning)))

(defun iuiw-workspace--busy-p (name)
  "Non-nil when project NAME holds an unsaved file or a running process."
  (seq-some (lambda (buffer)
              (or (and (buffer-file-name buffer) (buffer-modified-p buffer))
                  (get-buffer-process buffer)))
            (overlook-project-buffers name)))

(defun iuiw-workspace-close-ended (&rest _)
  "Close the projects of ended projects, but the current one and busy ones.
Their saved agents are forgotten."
  (when-let* ((current (overlook-current-project)))
    (let ((ended (mapcar (lambda (card) (plist-get card :id))
                         (seq-filter (lambda (card)
                                       (member (plist-get card :status) '("done" "dropped")))
                                     (iuiw-workspace--cards)))))
      (dolist (name (seq-intersection (overlook-projects) ended))
        (unless (or (equal name current) (iuiw-workspace--busy-p name))
          (when (fboundp 'overlook-agent-forget-project)
            (overlook-agent-forget-project name))
          (overlook-close-project name)
          (message "Closed project %s: the project has ended" name))))))

(defun iuiw-workspace--close-ended-soon (&rest _)
  "Close the projects of ended projects once the current command is done."
  (run-at-time 0 nil #'iuiw-workspace-close-ended))

(defun iuiw-workspace--refresh-after-save ()
  "Re-render the dashboard after saving a project.md or inbox.md.
A project.md may end its project, closing its project."
  (when (and buffer-file-name
             (fboundp 'overlook-refresh)
             (pcase (file-name-nondirectory buffer-file-name)
               ("project.md" (iuiw-workspace-project-root))
               ("inbox.md" (file-in-directory-p buffer-file-name iuiw-workspace-directory))))
    (when (equal (file-name-nondirectory buffer-file-name) "project.md")
      (iuiw-workspace--close-ended-soon))
    (overlook-refresh)))

;;;###autoload
(define-minor-mode iuiw-workspace-dashboard-mode
  "Show ongoing projects, their todos and the inboxes in the agents dashboard.
Also close the projects of ended projects, as `iuiw-workspace-close-ended'."
  :global t
  :group 'iuiw-workspace
  (if iuiw-workspace-dashboard-mode
      (progn
        (add-hook 'overlook-project-functions #'iuiw-workspace--project-todo-rows 60)
        (add-hook 'overlook-closed-projects-functions #'iuiw-workspace--closed-rows)
        (add-hook 'overlook-sections #'iuiw-workspace--inbox-section 60)
        (add-hook 'overlook-mode-line-functions #'iuiw-workspace--mode-line -50)
        (add-hook 'overlook-project-switch-hook #'iuiw-workspace--close-ended-soon)
        (add-hook 'after-save-hook #'iuiw-workspace--refresh-after-save))
    (remove-hook 'overlook-project-functions #'iuiw-workspace--project-todo-rows)
    (remove-hook 'overlook-closed-projects-functions #'iuiw-workspace--closed-rows)
    (remove-hook 'overlook-sections #'iuiw-workspace--inbox-section)
    (remove-hook 'overlook-mode-line-functions #'iuiw-workspace--mode-line)
    (remove-hook 'overlook-project-switch-hook #'iuiw-workspace--close-ended-soon)
    (remove-hook 'after-save-hook #'iuiw-workspace--refresh-after-save)))

(provide 'iuiw-workspace)
;;; iuiw-workspace.el ends here
