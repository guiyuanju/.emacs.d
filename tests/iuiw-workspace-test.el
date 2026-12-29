;;; iuiw-workspace-test.el --- Workspace project checks -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'iuiw-workspace)
(require 'overlook)
(require 'overlook-agent)

(defmacro iuiw-workspace-test--with-workspace (&rest body)
  "Run BODY with `iuiw-workspace-directory' bound to a fresh temporary folder."
  (declare (indent 0))
  `(let* ((iuiw-workspace-directory (file-name-as-directory (make-temp-file "iuiw-ws" t)))
          (overlook-project-annotation #'iuiw-workspace-overlook-annotation)
          (overlook-project-priority-function #'iuiw-workspace-overlook-priority)
          (overlook-project-switch-times nil)
          (iuiw-workspace-project-roots nil)
          (iuiw-workspace--cache nil))
     (unwind-protect (progn ,@body)
       (delete-directory iuiw-workspace-directory t))))

(defun iuiw-workspace-test--write (path text)
  "Write TEXT to PATH under the workspace, creating folders; return the file."
  (let ((file (expand-file-name path iuiw-workspace-directory)))
    (make-directory (file-name-directory file) t)
    (write-region text nil file nil 'silent)
    file))

(defconst iuiw-workspace-test--card
  "---
title: Demo
status: active
---

## Todo
- [ ] first
  - [ ] child
- [x] done
```
- [ ] fenced
## Not a heading
```
- [ ] after fence

## 日志
status: done
- [ ] plain log item
- [ ] ask ops #waiting
")

(ert-deftest iuiw-workspace-todo-parse ()
  (iuiw-workspace-test--with-workspace
    (let* ((file (iuiw-workspace-test--write "me/projects/demo/project.md" iuiw-workspace-test--card))
           (card (iuiw-workspace--todo-parse file)))
      ;; 没有 id 字段时用文件夹名；日志里的 status: done 不算。
      (should (equal (plist-get card :id) "demo"))
      (should (equal (plist-get card :status) "active"))
      (should (equal (plist-get card :todos)
                     '(("first" 7 0) ("child" 8 2) ("after fence" 14 0) ("ask ops #waiting" 19 0)))))))

(ert-deftest iuiw-workspace-todo-parse-without-front-matter ()
  (iuiw-workspace-test--with-workspace
    (let ((card (iuiw-workspace--todo-parse
                 (iuiw-workspace-test--write "me/projects/bare/project.md"
                                            "id: other\nstatus: active\n## Todo\n- [ ] x\n"))))
      (should (equal (plist-get card :id) "bare"))
      (should-not (plist-get card :status))
      (should (equal (plist-get card :todos) '(("x" 4 0)))))))

(defun iuiw-workspace-test--text (rows)
  "The text of ROWS as the dashboard draws them, with folded parts removed."
  (with-temp-buffer
    (magit-section-mode)
    (let ((inhibit-read-only t))
      (magit-insert-section (overlook-section)
        (overlook-insert-rows rows))
      (magit-section-show magit-root-section))
    (concat (seq-keep (lambda (pos) (unless (invisible-p pos) (char-after pos)))
                      (number-sequence (point-min) (1- (point-max)))))))

(ert-deftest iuiw-workspace-closed-project-folds-its-todos ()
  (iuiw-workspace-test--with-workspace
    (iuiw-workspace-test--write "me/projects/demo/project.md" iuiw-workspace-test--card)
    (iuiw-workspace-test--write "me/projects/empty/project.md" "---\nstatus: active\n---\n")
    (iuiw-workspace-test--write "me/inbox.md" "- [ ] call\n")
    (cl-letf (((symbol-function 'overlook-projects) (lambda () '("main")))
              ((symbol-function 'overlook-current-project) (lambda () "main")))
      (let ((rows (iuiw-workspace--closed-rows)))
        (should (equal (iuiw-workspace-test--text rows) "demo me\nempty me\n"))
        (setf (overlook-row-folded (car rows)) nil)
        (should (equal (iuiw-workspace-test--text rows)
                       (concat "demo me\n◷ ask ops\n☐ first\n  ☐ child\n"
                               "☐ after fence\nempty me\n"))))
      (should (equal (iuiw-workspace-test--text (list (iuiw-workspace--inbox-section)))
                     "Inbox\nme\n☐ call\n\n")))))

(ert-deftest iuiw-workspace-open-project-shows-only-now ()
  (iuiw-workspace-test--with-workspace
    (iuiw-workspace-test--write
     "me/projects/one/project.md"
     "---\nstatus: active\n---\n## Todo\n- [ ] x #now\n- [ ] y\n  - [ ] y1 #now [due:: 2026-10-30]\n- [ ] z\n")
    (let ((rows (iuiw-workspace--project-todo-rows "one")))
      (should (equal (iuiw-workspace-test--text rows)
                     "☐ y › y1 2026-10-30\n☐ x\n")))
    (should (equal (iuiw-workspace-overlook-annotation "one") "me"))
    (should-not (iuiw-workspace--project-todo-rows "other"))))

(ert-deftest iuiw-workspace-todo-sort ()
  (should (equal (mapcar #'car (iuiw-workspace--todo-sort
                                '(("a" 1 0) ("a1" 2 2) ("b" 3 0) ("b1" 4 2) ("b2 #now" 5 2)
                                  ("c #waiting" 6 0))))
                 '("b" "b2 #now" "b1" "c #waiting" "a" "a1"))))

(ert-deftest iuiw-workspace-todo-take-now ()
  (should (equal (iuiw-workspace--todo-take-now
                  '(("a" 1 0) ("a1 #now" 2 2) ("a11 #now" 3 4) ("a2" 4 2)
                    ("b #now" 5 0) ("b1" 6 2) ("c" 7 0)))
                 '((("a" ("a1 #now" 2 0) ("a11 #now" 3 2)) (nil ("b #now" 5 0) ("b1" 6 2)))
                   . (("a" 1 0) ("a2" 4 2) ("c" 7 0))))))

(ert-deftest iuiw-workspace-closed-project-offers-its-commands ()
  (iuiw-workspace-test--with-workspace
    (iuiw-workspace-test--write "me/projects/demo/project.md" iuiw-workspace-test--card)
    (let ((overlook-project-command-functions
           (list (lambda (name) (list (list :name "new-agent" :label name))))))
      (cl-letf (((symbol-function 'overlook-projects) (lambda () nil)))
        (should (equal (overlook-row-commands (car (iuiw-workspace--closed-rows)))
                       '((:name "new-agent" :label "demo"))))))))

(ert-deftest iuiw-workspace-todo-prompt ()
  (iuiw-workspace-test--with-workspace
    (let ((file (iuiw-workspace-test--write
                 "me/projects/demo/project.md"
                 "## Todo\n- [ ] one #now\n  - detail\n- [ ] two\n")))
      (should (equal (iuiw-workspace--todo-prompt file 2 3 "one #now" (file-name-directory file))
                     (concat "实现这条 todo：\nproject.md:2-3\n```\n"
                             "- [ ] one #now\n  - detail\n```\n")))
      (should (equal (iuiw-workspace--todo-prompt file 4 4 "two" (expand-file-name "elsewhere/" iuiw-workspace-directory))
                     (format "实现这条 todo：\n%s:4\n```\n- [ ] two\n```\n"
                             (abbreviate-file-name file))))
      (should-error (iuiw-workspace--todo-prompt file 2 2 "two" "/")))))

(ert-deftest iuiw-workspace-closed-projects-order ()
  (iuiw-workspace-test--with-workspace
    (dolist (project '(("a" "active" "- [ ] a1\n")
                       ("b" "later" "- [ ] b1 #now\n")
                       ("c" "later" "- [ ] c1\n")
                       ("d" "done" "")
                       ("e" "active" "- [ ] e1\n")
                       ("f" "later" "")))
      (pcase-let ((`(,id ,status ,todos) project))
        (iuiw-workspace-test--write (format "me/projects/%s/project.md" id)
                                    (format "---\nstatus: %s\n---\n## Todo\n%s" status todos))))
    (cl-letf (((symbol-function 'overlook-projects) (lambda () '("e" "f"))))
      (let ((rows (iuiw-workspace--closed-rows)))
        (should (equal (iuiw-workspace-test--text rows) "a me\nlater (2)\ndone (1)\n"))
        (setf (overlook-row-folded (nth 1 rows)) nil)
        (should (equal (iuiw-workspace-test--text rows)
                       "a me\nlater (2)\n   b me\n   c me\ndone (1)\n"))))))

(ert-deftest iuiw-workspace-project-root ()
  (iuiw-workspace-test--with-workspace
    (iuiw-workspace-test--write "me/projects/demo/project.md" "")
    (iuiw-workspace-test--write "me/projects/.hidden/project.md" "")
    (make-directory (expand-file-name "me/projects/empty/" iuiw-workspace-directory) t)
    (make-directory (expand-file-name "me/projects/demo/repo/src/" iuiw-workspace-directory) t)
    (let ((demo (file-truename (expand-file-name "me/projects/demo/" iuiw-workspace-directory))))
      (should (equal (iuiw-workspace-project-root
                      (expand-file-name "me/projects/demo/repo/src/" iuiw-workspace-directory))
                     demo))
      (should-not (iuiw-workspace-project-root (expand-file-name "me/projects/empty/" iuiw-workspace-directory)))
      (should-not (iuiw-workspace-project-root (expand-file-name "me/projects/.hidden/" iuiw-workspace-directory)))
      (should (equal (mapcar #'car (iuiw-workspace--projects)) '("demo")))
      ;; 新项目要能在缓存之后被找到。
      (iuiw-workspace-test--write "me/projects/later/project.md" "")
      (should (iuiw-workspace-project-dir "later")))))

;; 当前项目决定搜哪些 notes；不在项目里时看过滤器，没有过滤器就搜全部。
(ert-deftest iuiw-workspace-notes-directories ()
  (iuiw-workspace-test--with-workspace
    (iuiw-workspace-test--write "me/projects/mine/project.md" "---\nstatus: active\n---\n")
    (iuiw-workspace-test--write "okj/projects/work/project.md" "---\nstatus: active\n---\n")
    (iuiw-workspace-test--write "me/projects/both/project.md"
                                "---\nstatus: active\nalso: [okj]\n---\n")
    (iuiw-workspace-test--write "me/notes/a.md" "")
    (iuiw-workspace-test--write "okj/notes/b.md" "")
    (let ((default-directory iuiw-workspace-directory)
          (iuiw-workspace-filter nil)
          current)
      (cl-letf (((symbol-function 'overlook-current-project) (lambda () current)))
        (dolist (case '(("mine" nil "me") ("work" "me" "okj") ("both" nil "me" "okj")
                        (nil nil "me" "okj") (nil "okj" "okj") ("no-card" nil "me" "okj")))
          (setq current (car case)
                iuiw-workspace-filter (cadr case))
          (should (equal (iuiw-workspace-notes-directories)
                         (mapcar (lambda (name)
                                   (expand-file-name (concat name "/notes/")
                                                     (iuiw-workspace--base)))
                                 (cddr case)))))))))

(ert-deftest iuiw-workspace-agent-and-overlook-roots-agree ()
  (iuiw-workspace-test--with-workspace
    (iuiw-workspace-test--write "me/projects/demo/project.md" "")
    (iuiw-workspace-test--write "me/projects/mapped/project.md" "")
    (let* ((outside (make-temp-file "iuiw-root" t))
           (iuiw-workspace-project-roots `(("mapped" . ,outside))))
      (unwind-protect
          (dolist (id '("demo" "mapped"))
            (let ((default-directory (expand-file-name (concat "me/projects/" id "/")
                                                       iuiw-workspace-directory)))
              (should (equal (iuiw-workspace-agent-root) (iuiw-workspace-overlook-root id)))))
        (delete-directory outside t))
      (should (equal (iuiw-workspace-overlook-root "mapped")
                     (file-name-as-directory (file-truename outside))))
      (should (equal (iuiw-workspace-overlook-annotation "demo") "me")))))

(ert-deftest iuiw-workspace-agent-root-inside-mapped-root ()
  ;; agent 的 buffer 在映射的根里而不在卡片文件夹里，也要算出同一个根；嵌套时取最内层。
  (iuiw-workspace-test--with-workspace
    (let* ((outer (file-name-as-directory (file-truename (make-temp-file "iuiw-root" t))))
           (inner (expand-file-name "site/inner/" outer))
           (iuiw-workspace-project-roots `(("outer" . ,outer) ("inner" . ,inner))))
      (unwind-protect
          (progn
            (make-directory (expand-file-name "src/" inner) t)
            (let ((default-directory (expand-file-name "src/" inner)))
              (should (equal (iuiw-workspace-agent-root) inner)))
            (let ((default-directory (expand-file-name "site/" outer)))
              (should (equal (iuiw-workspace-agent-root) outer))))
        (delete-directory outer t)))))

(ert-deftest iuiw-workspace-inbox-items ()
  (iuiw-workspace-test--with-workspace
    (should (equal (iuiw-workspace--inbox-items
                    (iuiw-workspace-test--write "me/inbox.md"
                                               (concat "# Inbox\n- [ ] open\n- [x] done\n  - under done\n"
                                                       "- [X] DONE\n  - [ ] also under\n- plain\n  - [ ] sub\n")))
                   '(("open" 2 0) ("plain" 7 0) ("sub" 8 2))))))

(ert-deftest iuiw-workspace-create-project-from-template ()
  (iuiw-workspace-test--with-workspace
    (let ((file (expand-file-name "me/projects/new-1/project.md" iuiw-workspace-directory)))
      (should-error (iuiw-workspace--create-project file "new-1" "T") :type 'user-error)
      (should-not (file-exists-p file))
      (iuiw-workspace-test--write "project-template.md" "id: {{id}}\ntitle: {{title}}\nstart: {{date}}\n")
      (iuiw-workspace--create-project file "new-1" "A {{id}} title")
      (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string))
                     (format "id: new-1\ntitle: A {{id}} title\nstart: %s\n" (format-time-string "%F"))))
      (should (file-exists-p (expand-file-name "me/projects/new-1/.overlook" iuiw-workspace-directory))))))

(ert-deftest iuiw-workspace-new-project-id ()
  (iuiw-workspace-test--with-workspace
    (iuiw-workspace-test--write "project-template.md" "")
    (cl-letf (((symbol-function 'overlook-projects) (lambda () '("main")))
              ((symbol-function 'overlook-switch-project) #'ignore))
      (dolist (id '("" "Bad" "a_b" "-x" "a b" "main"))
        (should-error (iuiw-workspace-open-project id) :type 'user-error))
      (iuiw-workspace--check-new-id "ool-123")
      (should-not (file-exists-p (expand-file-name "me" iuiw-workspace-directory))))))

;; 新项目建在所选 workspace，候选取该 workspace 的 .remotes，克隆在切到 project 之后。
(ert-deftest iuiw-workspace-new-project ()
  (iuiw-workspace-test--with-workspace
    (iuiw-workspace-test--write "project-template.md" "---\nid: {{id}}\n---\n")
    (iuiw-workspace-test--write "me/projects/.keep" "")
    (iuiw-workspace-test--write "okj/projects/.keep" "")
    (let ((candidates '(("g/svc" "svc" "git@host:g/svc.git" "Service")))
          events)
      (cl-letf (((symbol-function 'overlook-projects) (lambda () '("main")))
                ((symbol-function 'overlook-switch-project) (lambda (name) (push (list 'switch name) events)))
                ((symbol-function 'find-file) (lambda (file) (push (list 'find file) events)))
                ((symbol-function 'completing-read)
                 (lambda (_prompt names &rest _)
                   (should (equal (sort (copy-sequence names) #'string<) '("me" "okj")))
                   "okj"))
                ((symbol-function 'read-string) (lambda (&rest _) "T"))
                ((symbol-function 'iuiw-workspace--clone-candidates)
                 (lambda (root)
                   (should (equal root (expand-file-name "okj/projects/svc-fix/" (iuiw-workspace--base))))
                   candidates))
                ((symbol-function 'completing-read-multiple)
                 (lambda (_prompt names _pred match &rest _)
                   (should (equal names candidates))
                   (should (equal (funcall (plist-get completion-extra-properties :annotation-function)
                                           "g/svc")
                                  "  Service"))
                   (should (funcall match ""))
                   (should (funcall match "g/svc"))
                   (should-not (funcall match "g/svc,nope"))
                   '("g/svc")))
                ((symbol-function 'iuiw-workspace--clone-entries)
                 (lambda (root entries register)
                   (should register)
                   (push (list 'clone entries root) events))))
        (iuiw-workspace-new-project "svc-fix")
        (let* ((root (expand-file-name "okj/projects/svc-fix/" (iuiw-workspace--base)))
               (file (expand-file-name "project.md" root)))
          (should (equal (nreverse events)
                         `((switch "svc-fix") (find ,file)
                           (clone (((path . "svc") (url . "git@host:g/svc.git"))) ,root))))
          (should-error (iuiw-workspace-new-project "svc-fix") :type 'user-error)
          (when-let* ((buffer (get-file-buffer file))) (kill-buffer buffer)))))))

;; 没有 .remotes 时新项目照建，只跳过 clone。
(ert-deftest iuiw-workspace-new-project-without-remotes ()
  (iuiw-workspace-test--with-workspace
    (iuiw-workspace-test--write "project-template.md" "---\nid: {{id}}\n---\n")
    (iuiw-workspace-test--write "me/projects/.keep" "")
    (let (switched)
      (cl-letf (((symbol-function 'overlook-projects) (lambda () '("main")))
                ((symbol-function 'overlook-switch-project) (lambda (name) (setq switched name)))
                ((symbol-function 'find-file) #'ignore)
                ((symbol-function 'read-string) (lambda (&rest _) "T"))
                ((symbol-function 'completing-read-multiple)
                 (lambda (&rest _) (error "Should not ask for repositories"))))
        (iuiw-workspace-new-project "solo")
        (should (equal switched "solo"))
        (should (file-exists-p (expand-file-name "me/projects/solo/project.md"
                                                 iuiw-workspace-directory)))))))

;; 候选合并 .remotes 各行，按协议取 URL，去掉已存在或已登记的路径。
(ert-deftest iuiw-workspace-clone-candidates ()
  (iuiw-workspace-test--with-workspace
    (iuiw-workspace-test--write "me/.remotes" "# comment\ngithub owner\n\ngitlab git.example.com  # company\n")
    (let* ((file (iuiw-workspace-test--write
                  "me/projects/demo/project.md"
                  "---\nrepos: [\n  {\"path\": \"registered\", \"url\": \"u\"}\n  ]\n---\n"))
           (root (file-name-directory file))
           calls)
      (make-directory (expand-file-name "present" root))
      (should (equal (iuiw-workspace--remotes root)
                     '(("github" "owner") ("gitlab" "git.example.com"))))
      (cl-letf (((symbol-function 'iuiw-workspace--cli-output)
                 (lambda (program &rest args)
                   (push (cons program args) calls)
                   (pcase (list program (car args))
                     ('("gh" "config") "https\n")
                     ('("glab" "config") "ssh\n")
                     ('("gh" "repo")
                      "[{\"nameWithOwner\":\"owner/app\",\"url\":\"https://github.com/owner/app\",\"sshUrl\":\"git@github.com:owner/app.git\",\"description\":\"App\"},
                        {\"nameWithOwner\":\"owner/present\",\"url\":\"https://github.com/owner/present\",\"sshUrl\":\"s\",\"description\":\"\"}]")
                     ('("glab" "api")
                      "[{\"path_with_namespace\":\"g/sub/svc\",\"path\":\"svc\",\"ssh_url_to_repo\":\"git@git.example.com:g/sub/svc.git\",\"http_url_to_repo\":\"h\",\"description\":null}]
[{\"path_with_namespace\":\"g/registered\",\"path\":\"registered\",\"ssh_url_to_repo\":\"r\",\"http_url_to_repo\":\"h\",\"description\":null}]")))))
        (should (equal (iuiw-workspace--clone-candidates root)
                       '(("owner/app" "app" "https://github.com/owner/app.git" "App")
                         ("g/sub/svc" "svc" "git@git.example.com:g/sub/svc.git" nil))))
        (should (member '("gh" "repo" "list" "owner" "--no-archived" "--limit" "1000"
                          "--json" "nameWithOwner,url,sshUrl,description")
                        calls)))
      (should-error (iuiw-workspace--remotes (expand-file-name "okj/projects/x/" iuiw-workspace-directory))
                    :type 'user-error)
      (when-let* ((buffer (get-file-buffer file))) (kill-buffer buffer)))))

;; 先按 project 找项目，即使当前 buffer 是别的项目的文件；不是项目的 project 再按 buffer 所在文件夹和 project-roots。
(ert-deftest iuiw-workspace-visit-project-md ()
  (iuiw-workspace-test--with-workspace
    (let* ((card (iuiw-workspace-test--write "okj/projects/demo/project.md" ""))
           (other (iuiw-workspace-test--write "okj/projects/other/project.md" ""))
           (emacs (iuiw-workspace-test--write "me/projects/emacs/project.md" ""))
           (iuiw-workspace-project-roots `(("emacs" . ,temporary-file-directory)))
           (default-directory temporary-file-directory)
           (name "demo"))
      (cl-letf (((symbol-function 'overlook-current-project) (lambda () name))
                ((symbol-function 'find-file) #'identity))
        (should (equal (iuiw-workspace-visit-project-md) (file-truename card)))
        (let ((default-directory (file-name-directory other)))
          (should (equal (iuiw-workspace-visit-project-md) (file-truename card)))
          (setq name "main")
          (should (equal (iuiw-workspace-visit-project-md) (file-truename other))))
        (should (equal (iuiw-workspace-visit-project-md) (file-truename emacs)))))))

(ert-deftest iuiw-workspace-repos-roundtrip ()
  (iuiw-workspace-test--with-workspace
    (let* ((file (iuiw-workspace-test--write "me/projects/demo/project.md" iuiw-workspace-test--card))
           (root (file-name-directory file))
           (repos '(((path . "app") (url . "ssh://host/a b.git")))))
      (should-not (iuiw-workspace--read-repos root))
      (iuiw-workspace--write-repos root repos)
      (should (equal (iuiw-workspace--read-repos root) repos))
      (iuiw-workspace--register-repo root "app" "ssh://host/a b.git")
      (should (equal (iuiw-workspace--read-repos root) repos))
      (should-error (iuiw-workspace--register-repo root "app" "different") :type 'user-error)
      (with-current-buffer (find-file-noselect file)
        (should (equal (save-excursion
                         (let ((region (iuiw-workspace--repos-region)))
                           (concat (buffer-substring-no-properties (point-min) (car region))
                                   (buffer-substring-no-properties (cdr region) (point-max)))))
                       iuiw-workspace-test--card))
        (let ((text (buffer-string)))
          (iuiw-workspace--write-repos root repos)
          (should (equal text (buffer-string))))
        (goto-char (point-max))
        (insert "unsaved")
        (should-error (iuiw-workspace--write-repos root nil) :type 'user-error)
        (should (buffer-modified-p))
        (set-buffer-modified-p nil)
        (kill-buffer)))))

(ert-deftest iuiw-workspace-repos-path-validation ()
  (iuiw-workspace-test--with-workspace
    (let ((root iuiw-workspace-directory))
      (dolist (path '("../outside" "/tmp/outside" "~/.emacs.d" "." "a/../../b" "a/.git" ""))
        (should-error (iuiw-workspace--validate-repos `(((path . ,path) (url . "x"))) root)
                      :type 'user-error))
      (should-error (iuiw-workspace--validate-repos
                     '(((path . "a") (url . "x")) ((path . "a/b") (url . "y"))) root)
                    :type 'user-error)
      (make-symbolic-link temporary-file-directory (expand-file-name "link" root))
      (should-error (iuiw-workspace--validate-repos '(((path . "link/escape") (url . "x"))) root)
                    :type 'user-error))))

(ert-deftest iuiw-workspace-repos-malformed ()
  (iuiw-workspace-test--with-workspace
    (dolist (value '("null" "{}" "[broken]" "[{\"path\":\"../bad\",\"url\":\"x\"}]"))
      (let* ((file (iuiw-workspace-test--write "me/projects/demo/project.md"
                                               (concat "---\nrepos: " value "\n---\n")))
             (root (file-name-directory file)))
        (should-error (iuiw-workspace--read-repos root))
        (when-let* ((buffer (get-file-buffer file))) (kill-buffer buffer))))))

(ert-deftest iuiw-workspace-repos-local-clone ()
  (require 'magit-process)
  ;; Exercise real asynchronous Git: success registers, failure stops the queue,
  ;; existing non-repo directories survive, and retry only clones missing paths.
  (iuiw-workspace-test--with-workspace
    (let* ((file (iuiw-workspace-test--write "me/projects/demo/project.md" iuiw-workspace-test--card))
           (root (file-name-directory file))
           (source (expand-file-name "origin/app" iuiw-workspace-directory))
           processes)
      (should (zerop (call-process "git" nil nil nil "init" "--bare" source)))
      (should (zerop (call-process "git" nil nil nil "-C" source "remote" "add" "origin" source)))
      (cl-letf (((symbol-function 'magit-run-git-async)
                 (lambda (&rest args)
                   (let ((proc (make-process :name "workspace-test-git" :buffer nil
                                             :command (cons "git" args) :sentinel #'ignore)))
                     (push proc processes)
                     proc))))
        (iuiw-workspace-clone-repo "o/app" root `(("o/app" "app" ,source nil)))
        (while (seq-some #'process-live-p processes) (accept-process-output nil 0.05))
        (should (file-directory-p (expand-file-name "app/.git" root)))
        (should (equal (iuiw-workspace--read-repos root) `(((path . "app") (url . ,source)))))
        (make-directory (expand-file-name "existing" root))
        (iuiw-workspace--write-repos
         root `(((path . "app") (url . ,source))
                ((path . "existing") (url . ,source))
                ((path . "nested/new") (url . ,source))))
        (iuiw-workspace-restore-repos root)
        (while (seq-some #'process-live-p processes) (accept-process-output nil 0.05))
        (should (= (length processes) 2))
        (should-not (file-exists-p (expand-file-name "existing/.git" root)))
        (should (file-directory-p (expand-file-name "nested/new/.git" root)))
        (iuiw-workspace--clone-entries
         root `(((path . "failure") (url . ,(concat source "-missing")))
                ((path . "never") (url . ,source))) t)
        (while (seq-some #'process-live-p processes) (accept-process-output nil 0.05))
        (should-not (file-exists-p (expand-file-name "never" root)))
        (should (= (length (iuiw-workspace--read-repos root)) 3))
        (iuiw-workspace--clone-entries root `(((path . "old") (url . ,source))))
        (while (seq-some #'process-live-p processes) (accept-process-output nil 0.05))
        (iuiw-workspace-register-repos root)
        (should (= (length (iuiw-workspace--read-repos root)) 4)))
      (when-let* ((buffer (get-file-buffer file))) (kill-buffer buffer)))))

;;; iuiw-workspace-test.el ends here

(ert-deftest iuiw-workspace-project-priority-and-visibility ()
  (iuiw-workspace-test--with-workspace
    (dolist (project '(("active-now" "active" "- [ ] do #now\n")
                       ("active" "active" "- [x] done #now\n- [ ] `#now`\n")
                       ("waiting-now" "waiting" "- [ ] do #now\n")
                       ("later" "later" "")
                       ("done" "done" "")
                       ("dropped" "dropped" "")))
      (pcase-let ((`(,id ,status ,todos) project))
        (iuiw-workspace-test--write (format "me/projects/%s/project.md" id)
                                    (format "---\nstatus: %s\n---\n## Todo\n%s" status todos))))
    (cl-letf (((symbol-function 'overlook-projects) (lambda () '("active" "later"))))
      (should (equal (mapcar #'iuiw-workspace-overlook-priority
                             '("active" "later" "active-now" "waiting-now" "done"))
                     '(0 1 2 2 3))))
    (should (iuiw-workspace-overlook-shown-p "active"))
    (should-not (iuiw-workspace-overlook-shown-p "done"))
    (should-not (iuiw-workspace-overlook-shown-p "dropped"))))

(ert-deftest iuiw-workspace-projects-merge-open-and-closed-priorities ()
  (iuiw-workspace-test--with-workspace
    (dolist (project '(("open-old" "active" "")
                       ("open-new" "active" "")
                       ("open-now" "active" "- [ ] task #now\n")
                       ("closed-now" "active" "- [ ] task #now\n")
                       ("closed-active" "active" "")
                       ("open-waiting" "waiting" "")))
      (pcase-let ((`(,id ,status ,todos) project))
        (iuiw-workspace-test--write (format "me/projects/%s/project.md" id)
                                    (format "---\nstatus: %s\n---\n## Todo\n%s" status todos))))
    (let ((overlook-project-switch-times '(("open-new" . 100) ("open-old" . 50)
                                          ("open-now" . 1) ("open-waiting" . 200)))
          (overlook-projects-function (lambda () '("open-old" "open-new" "open-now" "open-waiting")))
          (overlook-current-project-function (lambda () "open-waiting"))
          (overlook-project-functions '(iuiw-workspace--project-todo-rows))
          (overlook-closed-projects-functions '(iuiw-workspace--closed-rows))
          (overlook-show-empty-projects t))
      (should
       (equal (mapcar (lambda (row) (overlook-row-id row))
                      (overlook-row-rows (overlook--projects-section)))
              '((project . "open-waiting") (project . "open-new")
                (project . "open-old") (project . "open-now")
                (closed-project "closed-now") (closed-project "closed-active")))))))

(ert-deftest iuiw-workspace-snapshot-shares-reads-and-expires ()
  (iuiw-workspace-test--with-workspace
    (let* ((file (iuiw-workspace-test--write
                  "me/projects/demo/project.md" "---\nstatus: active\n---\n"))
           (reads 0)
           (mtimes (symbol-function 'iuiw-workspace--mtimes)))
      (cl-letf (((symbol-function 'iuiw-workspace--mtimes)
                 (lambda (files) (cl-incf reads) (funcall mtimes files))))
        (iuiw-workspace--with-snapshot
         (lambda ()
           (dotimes (_ 10)
             (should (equal (plist-get (iuiw-workspace--card "demo") :status) "active"))
             (should (assoc "demo" (iuiw-workspace--projects))))))
        (should (= reads 2))
        (write-region "---\nstatus: waiting\n---\n" nil file nil 'silent)
        (iuiw-workspace--with-snapshot
         (lambda ()
           (should (equal (plist-get (iuiw-workspace--card "demo") :status) "waiting"))))
        (should (= reads 4))))))

(ert-deftest iuiw-workspace-sync-reminder-partitions-changes ()
  (let ((prefixes '("me/projects/demo/")))
    (dolist (record '(" M me/knowledge/a.md" "?? inbox.md" " D CLAUDE.md"
                      "?? me/projects/demo-extra/a.md"))
      (should (iuiw-workspace--unsynced-p (concat "## main\0" record "\0") prefixes)))
    (dolist (record '(" M me/projects/demo/project.md"
                      "?? me/projects/demo/new note.md"))
      (should-not (iuiw-workspace--unsynced-p (concat "## main\0" record "\0") prefixes)))
    (should (iuiw-workspace--unsynced-p "## main...origin/main [ahead 1]\0" prefixes))
    (should-not (iuiw-workspace--unsynced-p "## main...origin/main [behind 1]\0" prefixes))
    (should (iuiw-workspace--unsynced-p
             "## main\0R  me/projects/demo/new.md\0me/knowledge/old.md\0" prefixes))
    (should (iuiw-workspace--unsynced-p
             "## main\0R  me/knowledge/new.md\0me/projects/demo/old.md\0" prefixes))))

(ert-deftest iuiw-workspace-sync-reminder-real-local-git ()
  (iuiw-workspace-test--with-workspace
    (let ((default-directory iuiw-workspace-directory)
          (iuiw-workspace--unsynced (make-hash-table :test #'equal))
          (iuiw-workspace--sync-checks (make-hash-table :test #'equal)))
      (should (zerop (process-file "git" nil nil nil "init" "-q")))
      (iuiw-workspace-test--write "me/projects/demo/project.md" iuiw-workspace-test--card)
      (cl-letf (((symbol-function 'overlook-refresh) #'ignore))
        (iuiw-workspace-check-sync)
        (while (> (hash-table-count iuiw-workspace--sync-checks) 0)
          (accept-process-output nil 0.05))
        (should-not (iuiw-workspace-overlook-mark))
        (let ((buffer-file-name (iuiw-workspace-test--write "me/knowledge/new.md" "notes")))
          (iuiw-workspace--check-sync-saved)
          (while (> (hash-table-count iuiw-workspace--sync-checks) 0)
            (accept-process-output nil 0.05))
          (should (equal "*" (iuiw-workspace-overlook-mark)))
          (delete-file buffer-file-name)
          (iuiw-workspace-check-sync)
          (while (> (hash-table-count iuiw-workspace--sync-checks) 0)
            (accept-process-output nil 0.05))
          (should-not (iuiw-workspace-overlook-mark)))))))

(ert-deftest iuiw-workspace-finds-rewritten-remotes ()
  (let* ((base (file-name-as-directory (make-temp-file "iuiw-rewrite-" t)))
         (process-environment
          (append '("GIT_CONFIG_GLOBAL=/dev/null" "GIT_AUTHOR_NAME=t" "GIT_AUTHOR_EMAIL=t@t"
                    "GIT_COMMITTER_NAME=t" "GIT_COMMITTER_EMAIL=t@t")
                  process-environment))
         (git (lambda (dir &rest args)
                (should (zerop (apply #'call-process "git" nil nil nil
                                      "-C" (expand-file-name dir base) args)))))
         (find (lambda ()
                 (let ((found 'pending))
                   (iuiw-workspace--find-rewrites
                    (mapcar (lambda (dir) (expand-file-name dir base)) '("behind" "local"))
                    (lambda (dirs) (setq found dirs)))
                   (with-timeout (20 (ert-fail "Timed out"))
                     (while (eq found 'pending) (accept-process-output nil 0.05)))
                   (mapcar #'file-name-nondirectory found)))))
    (unwind-protect
        (progn
          (funcall git "" "init" "-q" "--bare" "-b" "main" "origin")
          (funcall git "" "init" "-q" "-b" "main" "source")
          (funcall git "source" "remote" "add" "origin" (expand-file-name "origin" base))
          (funcall git "source" "commit" "-q" "--allow-empty" "-m" "one")
          (funcall git "source" "push" "-q" "origin" "main")
          (dolist (dir '("behind" "local"))
            (funcall git "" "clone" "-q" "origin" dir))
          (funcall git "local" "commit" "-q" "--allow-empty" "-m" "mine")
          ;; An ordinary new commit is no rewrite, even with local commits.
          (funcall git "source" "commit" "-q" "--allow-empty" "-m" "two")
          (funcall git "source" "push" "-q" "origin" "main")
          (should-not (funcall find))
          (funcall git "source" "commit" "-q" "--amend" "--allow-empty" "-m" "changed")
          (funcall git "source" "push" "-qf" "origin" "main")
          ;; Neither clone has taken "two", which is what was rewritten.
          (should-not (funcall find))
          (funcall git "source" "checkout" "-q" "--orphan" "fresh")
          (funcall git "source" "commit" "-q" "--allow-empty" "-m" "fresh")
          (funcall git "source" "push" "-qf" "origin" "fresh:main")
          (should (equal (funcall find) '("behind" "local")))
          ;; Found again until the clone moves over.
          (funcall git "behind" "pull" "-q" "--rebase" "--autostash")
          (should (equal (funcall find) '("local"))))
      (delete-directory base t))))

(ert-deftest iuiw-workspace-sync-save-excludes-code-repos ()
  (iuiw-workspace-test--with-workspace
    (let ((default-directory iuiw-workspace-directory) checked)
      (should (zerop (process-file "git" nil nil nil "init" "-q")))
      (let* ((buffer-file-name (iuiw-workspace-test--write "me/projects/demo/code/a.el" "code"))
             (default-directory (file-name-directory buffer-file-name)))
        (should (zerop (process-file "git" nil nil nil "init" "-q")))
        (cl-letf (((symbol-function 'iuiw-workspace--check-repo)
                   (lambda (repo) (push repo checked))))
          (iuiw-workspace--check-sync-saved)
          (should-not checked))))))

(ert-deftest iuiw-workspace-task-data-has-no-display-marks ()
  (let* ((rows (iuiw-workspace--item-rows
                '(("Review `#code` #now [due:: 2026-11-20]" 10 0 nil))
                "/tmp/project.md" nil (lambda (_) "☐")))
         (row (car rows))
         (data (iuiw-workspace--row-data row)))
    (should (equal (plist-get data :kind) "todo"))
    (should (equal (plist-get data :title) "Review `#code`"))
    (should (equal (plist-get data :due) "2026-11-20"))
    (should (equal (plist-get data :status) "open"))
    (should (overlook-row-command row "done"))
    (should (equal (run-hook-with-args-until-success 'overlook-data-functions (overlook-row-id row)) data))))

(ert-deftest iuiw-workspace-task-identity-ignores-source-line-and-display ()
  (let* ((first (car (iuiw-workspace--item-rows '(("Task #now" 10 0 nil))
                                              "/tmp/project.md" nil (lambda (_) "☐"))))
         (moved (car (iuiw-workspace--item-rows '(("Task #now" 20 0 nil))
                                              "/tmp/project.md" nil (lambda (_) "different icon"))))
         (one (overlook-data (overlook-row-id first)))
         (two (overlook-data (overlook-row-id moved))))
    (should (equal (plist-get one :resourceId) (plist-get two :resourceId)))))

(ert-deftest iuiw-workspace-duplicate-tasks-have-distinct-identities ()
  (let* ((rows (iuiw-workspace--item-rows '(("Task" 10 0 nil) ("Task" 11 0 nil))
                                         "/tmp/project.md" nil (lambda (_) "☐")))
         (ids (mapcar (lambda (row) (plist-get (overlook-data (overlook-row-id row)) :resourceId)) rows)))
    (should-not (equal (car ids) (cadr ids)))))

(ert-deftest iuiw-workspace-stale-task-command-does-not-modify-file ()
  (let* ((file (make-temp-file "workspace-task" nil ".md" "- [ ] Changed\n"))
         (command (iuiw-workspace--done-command file 1 "Original")))
    (unwind-protect
        (progn
          (should-error (funcall (plist-get command :run)) :type 'user-error)
          (with-temp-buffer
            (insert-file-contents file)
            (should (equal (buffer-string) "- [ ] Changed\n"))))
      (when-let* ((buffer (get-file-buffer file))) (kill-buffer buffer))
      (delete-file file))))

(ert-deftest iuiw-workspace-task-command-preserves-external-edits ()
  (let* ((file (make-temp-file "workspace-task" nil ".md" "- [ ] Task\n"))
         (buffer (find-file-noselect file))
         (command (iuiw-workspace--done-command file 1 "Task")))
    (unwind-protect
        (progn
          (write-region "- [ ] Task\nExternal content\n" nil file nil 'silent)
          (should-error (funcall (plist-get command :run)) :type 'user-error)
          (with-temp-buffer
            (insert-file-contents file)
            (should (string-suffix-p "External content\n" (buffer-string)))))
      (kill-buffer buffer)
      (delete-file file))))
