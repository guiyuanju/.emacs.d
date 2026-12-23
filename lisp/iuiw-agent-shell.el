;;; iuiw-agent-shell.el --- Personal agent-shell look and data location -*- lexical-binding: t; -*-

;;; Commentary:
;; agent-shell 的个人设置：极简 header，以及把会话数据放在 ~/.emacs.d/agent-shell/<项目>/。
;; agent 的管理与看板在 overlook 包里。

;;; Code:

(require 'agent-shell)

(declare-function overlook-agent-shell-claude-account-identity "overlook-agent-shell" (account))
(declare-function overlook-agent-project "overlook-agent")
(declare-function overlook-agent-show "overlook-agent")
(declare-function overlook-current-project "overlook")
(declare-function overlook-agent-worktree-command "overlook-agent-worktree" (name))
(declare-function modus-themes-get-color-value "modus-themes")

(defun iuiw-agent-shell-toggle (&optional arg)
  "Show the most recently used agent in the current project.
Assistant shells, which overlook ignores, are skipped.  Inside an
agent, with prefix ARG, or without a project agent, delegate to
`agent-shell' to keep its toggle and startup behavior."
  (interactive "P")
  (require 'overlook-agent)
  (let* ((project (overlook-current-project))
         (buffer
          (and (not arg)
               (not (derived-mode-p 'agent-shell-mode
                                    'agent-shell-viewport-view-mode
                                    'agent-shell-viewport-edit-mode))
               project
               (seq-find (lambda (buffer)
                           (equal project (overlook-agent-project buffer)))
                         (agent-shell-buffers)))))
    (if buffer
        (overlook-agent-show buffer)
      (agent-shell arg))))

(defun iuiw-agent-shell--worktree (name)
  "Read a branch and start agent NAME in that worktree of the current project."
  (require 'overlook-agent-worktree)
  (call-interactively (overlook-agent-worktree-command name)))

(defun iuiw-agent-shell-claude ()
  "Start Claude in a worktree of the current project, read a branch first."
  (interactive)
  (iuiw-agent-shell--worktree "claude"))

(defun iuiw-agent-shell-codex ()
  "Start Codex in a worktree of the current project, read a branch first."
  (interactive)
  (iuiw-agent-shell--worktree "codex"))

(defun iuiw-agent-shell-pi ()
  "Start Pi in a worktree of the current project, read a branch first."
  (interactive)
  (iuiw-agent-shell--worktree "pi"))

(defcustom iuiw-agent-shell-header-separator "·"
  "Glyph separating fields in the agent-shell header line.
agent-shell hardcodes a heavy arrowhead (➤); this replaces it.  Other
candidates: ›, /, │."
  :type 'string
  :group 'agent-shell)

(defface iuiw-agent-shell-header-separator '((t :inherit shadow))
  "Face of the separator between agent-shell header fields."
  :group 'agent-shell)

(defun iuiw-agent-shell--account-header (model)
  "Add the agent's default account to the name in header MODEL."
  (let* ((id (map-nested-elt (agent-shell--state) '(:agent-config :identifier)))
         (account (if (eq id 'claude-code)
                      (and (fboundp 'overlook-agent-shell-claude-current-account)
                           (overlook-agent-shell-claude-account-identity
                            (or (bound-and-true-p overlook-agent-shell--claude-account)
                                (overlook-agent-shell-claude-current-account))))
                    (and (boundp 'overlook-usage-accounts)
                         (alist-get (symbol-name id) overlook-usage-accounts
                                    nil nil #'equal)))))
    (when account
      (setf (alist-get :buffer-name model)
            (concat (alist-get :buffer-name model) " @" account)))
    model))

(advice-add 'agent-shell--make-header-model :filter-return
            #'iuiw-agent-shell--account-header)

(defun iuiw-agent-shell--refresh-account-headers (&rest _)
  "Refresh all agent headers after the default account changes."
  (dolist (buffer (agent-shell-buffers))
    (with-current-buffer buffer
      (agent-shell--update-header-and-mode-line))))

(advice-add 'overlook-agent-shell-claude-switch-account :after
            #'iuiw-agent-shell--refresh-account-headers)

(defun iuiw-agent-shell--minimal-header (header)
  "Return HEADER with a quiet separator and its field faces made visible.
agent-shell tints fields with `font-lock-face', which header lines ignore,
so copy it to `face' for the agent name to stand out over dimmed fields."
  (if (not (stringp header))
      header
    (let ((header (copy-sequence header))
          (pos 0))
      (while pos
        (let ((next (next-single-property-change pos 'font-lock-face header)))
          (when-let* ((face (get-text-property pos 'font-lock-face header)))
            (put-text-property pos (or next (length header)) 'face face header))
          (setq pos next)))
      (replace-regexp-in-string
       " ➤ " (concat " " (propertize iuiw-agent-shell-header-separator
                                     'face 'iuiw-agent-shell-header-separator)
                     " ")
       header t t))))

(advice-add 'agent-shell--render-header-model-uncached :filter-return
            #'iuiw-agent-shell--minimal-header
            '((name . iuiw-agent-shell-minimal-header)))

(defun iuiw-agent-shell--quiet-header-line ()
  "Draw this buffer's header line on the buffer background, with breathing room."
  (let* ((bg (face-background 'default nil t))
         (spec `(:background ,bg :box (:line-width (1 . 4) :color ,bg))))
    (face-remap-add-relative 'header-line spec)
    (face-remap-add-relative 'header-line-inactive spec)))

(add-hook 'agent-shell-mode-hook #'iuiw-agent-shell--quiet-header-line)

;; agent-shell tints its header with font-lock colors; only the agent name stands out.
(defun iuiw-agent-shell-flat-faces ()
  "Match the agent-shell header faces to the flat mode line."
  (let ((fg-main (modus-themes-get-color-value 'fg-main t))
        (fg-dim (modus-themes-get-color-value 'fg-dim t)))
    (set-face-attribute 'agent-shell-buffer-name nil
                        :inherit 'bold :foreground fg-main)
    (dolist (face '(agent-shell-model agent-shell-thought-level
                    agent-shell-session-mode agent-shell-session-directory
                    agent-shell-container-indicator))
      (set-face-attribute face nil :inherit nil :foreground fg-dim))))

(iuiw-agent-shell-flat-faces)
(add-hook 'modus-themes-after-load-theme-hook #'iuiw-agent-shell-flat-faces)

(defcustom iuiw-agent-shell-apple-mcp-server
  '((name . "mobilebuildmcp")
    (command . "mobilebuildmcp")
    (args . ("mcp"))
    (env . (((name . "MOBILEBUILDMCP_ENABLED_WORKFLOWS")
             (value . "simulator,ui-automation"))
            ((name . "MOBILEBUILDMCP_SENTRY_DISABLED") (value . "true")))))
  "MCP server given to agents working on an Xcode or Swift package project."
  :type 'sexp
  :group 'agent-shell)

(defun iuiw-agent-shell--apple-project-p (dir)
  "Return non-nil if DIR or a folder directly under it holds an Apple project."
  (seq-some (lambda (pattern) (file-expand-wildcards (expand-file-name pattern dir)))
            '("*.xcodeproj" "*.xcworkspace" "Package.swift"
              "*/*.xcodeproj" "*/*.xcworkspace" "*/Package.swift")))

(defun iuiw-agent-shell--add-apple-mcp (servers)
  "Append `iuiw-agent-shell-apple-mcp-server' to SERVERS in Apple projects."
  (if (and iuiw-agent-shell-apple-mcp-server
           (iuiw-agent-shell--apple-project-p (agent-shell-cwd)))
      (vconcat servers
               (list (agent-shell--make-mcp-server
                      :overrides iuiw-agent-shell-apple-mcp-server)))
    servers))

(advice-add 'agent-shell--mcp-servers :filter-return
            #'iuiw-agent-shell--add-apple-mcp)

(declare-function agent-shell-ui--block-range "agent-shell-ui")
(declare-function evil-ret "evil-commands")

(defun iuiw-agent-shell--fragment-at-point ()
  "Return the start of the fragment whose title or body holds point, or nil.
Unlike `agent-shell-ui-toggle-fragment', never reach for the next
fragment when point is on plain output."
  (if (get-text-property (point) 'agent-shell-ui-state)
      (point)
    (let ((pos (point)))
      (save-excursion
        (when-let* ((match (text-property-search-backward
                            'agent-shell-ui-state nil
                            (lambda (_ state) (and state t)) t))
                    (start (prop-match-beginning match))
                    (block (agent-shell-ui--block-range :position start))
                    ((<= (map-elt block :start) pos (map-elt block :end))))
          start)))))

(defun iuiw-agent-shell--ret-command-at-point ()
  "Return the command the `keymap' property at point binds to RET, or nil.
agent-shell binds only RET (C-m) on its question form controls, permission
buttons and links.  The Return key sends `return', which the normal state
binding of `iuiw-agent-shell-ret' catches before it is translated to RET,
so those bindings are never reached in normal state without this."
  (when-let* ((map (get-char-property (point) 'keymap))
              (command (lookup-key map (kbd "RET")))
              ((commandp command)))
    command))

(defun iuiw-agent-shell-ret ()
  "Run the RET binding of the control at point, or fold the fragment at point.
Elsewhere act like RET normally does.  agent-shell only puts its fold
keymap on the arrow and the labels, so in normal state RET on a tool
call's description or an unfolded body fell through to evil-collection's
comint `newline' on read-only text."
  (interactive)
  (if-let* ((command (iuiw-agent-shell--ret-command-at-point)))
      (call-interactively command)
    (cond
     ((comint-after-pmark-p) (call-interactively #'newline))
     ((iuiw-agent-shell--fragment-at-point)
      (call-interactively #'agent-shell-ui-toggle-fragment))
     (t (call-interactively #'evil-ret)))))

(defun iuiw-agent-shell--mark-other-fields (args)
  "Mark the unmarked \"Other\" field of each question in ARGS as its free-text answer.
ARGS holds the field list `agent-shell-elicitation--link-custom-answers'
is called with.  claude-agent-acp sends AskUserQuestion's free-text box
of `question_N' as the text field `question_N_custom', but marks it as
belonging to that question only for JetBrains AIR.  Unmarked, agent-shell
draws it as a separate \"Other: (empty)\" field after the options instead
of as one more option of the question."
  (let* ((fields (car args))
         (selects (seq-keep (lambda (field)
                              (when (memq (map-elt field :type) '(single-select multi-select))
                                (map-elt field :key)))
                            fields)))
    (list (mapcar (lambda (field)
                    (let ((key (map-elt field :key)))
                      (if-let* (((eq (map-elt field :type) 'string))
                                ((not (map-elt field :custom-answer-for)))
                                ((string-suffix-p "_custom" key))
                                (select (string-remove-suffix "_custom" key))
                                ((member select selects)))
                          (cons (cons :custom-answer-for select)
                                (assq-delete-all :custom-answer-for (copy-alist field)))
                        field)))
                  fields))))

(defun iuiw-agent-shell-dot-subdir (subdir)
  "Return SUBDIR of this project's agent-shell data, kept out of the repository.
The data directory is named after the project's base name and a hash of
its full path; one named after the base name alone is moved into it."
  (let* ((cwd (directory-file-name (expand-file-name (agent-shell-cwd))))
         (name (file-name-nondirectory cwd))
         (parent (locate-user-emacs-file "agent-shell/"))
         (dir (expand-file-name (format "%s-%s" name (substring (sha1 cwd) 0 8)) parent))
         (legacy (expand-file-name name parent)))
    (when (and (not (file-exists-p dir)) (file-directory-p legacy))
      (rename-file legacy dir))
    (expand-file-name subdir dir)))

;; 上游 bug（2026-12-23 的 9e8538d 仍有）：图片说明里有换行时（`![a\nb](x.png)'），换行符也带上
;; preview 属性，`agent-shell-markdown--pad-previews' 原地死循环，卡死 Emacs。这里把换行换成
;; 空格，图片只占一行；复制时仍得到原文。上游修复后删除。
(defun iuiw-agent-shell--join-preview-lines (&rest _)
  "Turn newlines inside rendered image previews into spaces.
:after advice for the agent-shell passes that render images from markup."
  (save-excursion
    (let ((pos (point-min)))
      (while (setq pos (text-property-any pos (point-max)
                                          'agent-shell-markdown-preview t))
        (let ((end (next-single-property-change
                    pos 'agent-shell-markdown-preview nil (point-max))))
          (subst-char-in-region pos end ?\n ?\s t)
          (setq pos end))))))

(dolist (pass '(agent-shell-markdown--replace-images
                ;; 2026-12-22 起才有：独占一行的链接指向本地图片时显示成图片。
                agent-shell-markdown--replace-image-link-lines))
  (advice-add pass :after #'iuiw-agent-shell--join-preview-lines))

(provide 'iuiw-agent-shell)
;;; iuiw-agent-shell.el ends here
