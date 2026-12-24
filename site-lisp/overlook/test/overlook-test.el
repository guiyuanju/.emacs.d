;;; overlook-test.el --- Tests for the overlook dashboard -*- lexical-binding: t; -*-

(require 'ert)
(require 'overlook)
(require 'overlook-agent)
(require 'overlook-repo)
(require 'overlook-markers)
(require 'overlook-usage)
(require 'overlook-agent-courier)
(require 'overlook-agent-worktree)

(ert-deftest overlook-fit-skips-hidden-text ()
  (cl-letf (((symbol-function 'overlook-char-width) (lambda () 8))
            ((symbol-function 'overlook-pixel-width)
             (lambda (_) (ert-fail "Measured a hidden segment"))))
    (dolist (pixels '(-8 0 4 31))
      (should-not (overlook-fit "hidden" pixels)))))

(ert-deftest overlook-fit-shrinks-budget-when-width-stalls ()
  (let (limits)
    (cl-letf (((symbol-function 'overlook-char-width) (lambda () 8))
              ((symbol-function 'overlook-pixel-width)
               (lambda (s) (if (equal s "x") 8 (* 10 (length s)))))
              ((symbol-function 'truncate-string-to-width)
               (lambda (_ limit &rest _args)
                 (when (memq limit limits) (ert-fail "Repeated column limit"))
                 (push limit limits)
                 (if (> limit 2) "abc…" "a…"))))
      (should (equal (overlook-fit "abcdef" 32) "a…"))
      (should (equal limits '(2 3 4))))))

(defvar overlook-test--projects nil
  "Alist of project name to its buffers, for the fake backend.")

(defvar overlook-test--current nil)

(defmacro overlook-test-with-dashboard (projects current &rest body)
  "Run BODY in a rendered dashboard over the fake PROJECTS, CURRENT selected.
Agents are listed; usage and repos are not."
  (declare (indent 2))
  `(let* ((overlook-test--projects ,projects)
          (overlook-test--current ,current)
          (overlook--shown nil)
          (overlook-show-empty-projects t)
          (overlook-projects-function (lambda () (mapcar #'car overlook-test--projects)))
          (overlook-current-project-function (lambda () overlook-test--current))
          (overlook-switch-project-function (lambda (name) (setq overlook-test--current name)))
          (overlook-project-buffers-function
           (lambda (name) (alist-get name overlook-test--projects nil nil #'equal)))
          (overlook-project-root-function #'ignore)
          (overlook-sections (list #'overlook--projects-section))
          (overlook-project-functions (list #'overlook--checkout-rows))
          (overlook-worktrees-functions nil)
          (overlook-worktree-functions (list #'overlook-agent--rows))
          (dashboard (get-buffer-create overlook-buffer-name)))
     (pcase-dolist (`(,name . ,buffers) (reverse overlook-test--projects))
       (dolist (buffer buffers)
         (when (overlook-agent-p buffer)
           (with-current-buffer buffer
             (setf (alist-get 'project overlook-agent-identity) name)))))
     (unwind-protect
         (with-current-buffer dashboard
           (overlook-mode)
           (overlook--render)
           ,@body)
       (kill-buffer dashboard))))

(defun overlook-test--agent (name)
  "A fake agent buffer called NAME."
  (with-current-buffer (generate-new-buffer name)
    (setq overlook-agent-identity `((agent . ,name) (root . "/project/")))
    (current-buffer)))

(defun overlook-test--line-of (text)
  "Line number of the first line containing TEXT."
  (save-excursion
    (goto-char (point-min))
    (search-forward text)
    (line-number-at-pos)))

(ert-deftest overlook-projects-current-first-then-recent ()
  (let ((overlook-project-switch-times
         `(("one" . ,(- (float-time) 7200))
           ("two" . ,(float-time))
           ("three" . ,(- (float-time) 60)))))
    (overlook-test-with-dashboard '(("one") ("two") ("three") ("four")) "three"
      (should (< (overlook-test--line-of "three") (overlook-test--line-of "two")
                 (overlook-test--line-of "one") (overlook-test--line-of "four"))))
    (let ((overlook-project-order 'backend))
      (overlook-test-with-dashboard '(("one") ("two") ("three") ("four")) "three"
        (should (< (overlook-test--line-of "one") (overlook-test--line-of "two")
                   (overlook-test--line-of "three") (overlook-test--line-of "four")))))))

(ert-deftest overlook-sections-follow-hook-depth ()
  (let ((overlook-sections nil)
        (overlook-usage--rows '(("claude" ("5h" 10 nil))))
        (dashboard (get-buffer-create overlook-buffer-name)))
    (add-hook 'overlook-sections #'overlook--projects-section)
    (add-hook 'overlook-sections #'overlook-usage--section -50)
    (add-hook 'overlook-sections
              (lambda () (overlook-section-row "Todo" (list (overlook-row :content "x"))))
              50)
    (unwind-protect
        (with-current-buffer dashboard
          (overlook-mode)
          (overlook--render)
          (let ((text (buffer-string)))
            (should (string-search "Usage" text))
            (should (string-search "Todo" text))
            (should (< (string-search "Usage" text) (string-search "Todo" text)))))
      (kill-buffer dashboard))))

(ert-deftest overlook-section-order-overrides-hook-depth ()
  (let ((overlook-sections nil)
        (overlook-section-order '(c a)))
    (add-hook 'overlook-sections 'a -10)
    (add-hook 'overlook-sections 'b -20)
    (add-hook 'overlook-sections 'c 10)
    (add-hook 'overlook-sections 'd -30)
    (should (equal (overlook--sections) '(c a d b)))))

(ert-deftest overlook-agents-sit-under-their-project ()
  (let ((alpha (overlook-test--agent "alpha"))
        (beta (overlook-test--agent "beta"))
        (stray (overlook-test--agent "stray"))
        (overlook-project-order 'backend))
    (unwind-protect
        (overlook-test-with-dashboard `(("one" ,alpha) ("two" ,beta)) "two"
          (should (< (overlook-test--line-of "one")
                     (overlook-test--line-of "alpha")
                     (overlook-test--line-of "two")
                     (overlook-test--line-of "beta")
                     (overlook-test--line-of "stray")))
          (goto-char (point-min))
          (search-forward "two")
          (should (eq (get-text-property (line-beginning-position) 'face)
                      'overlook-heading-current)))
      (mapc #'kill-buffer (list alpha beta stray)))))

(ert-deftest overlook-agent-stays-in-its-project-when-shown-elsewhere ()
  (let ((alpha (overlook-test--agent "alpha"))
        (overlook-project-order 'backend))
    (unwind-protect
        (overlook-test-with-dashboard `(("one" ,alpha) ("two" ,alpha)) "two"
          (should (equal (overlook-agent-project alpha) "one"))
          (with-current-buffer alpha (setq overlook-detached t))
          (should-not (overlook-agent-project alpha))
          (with-current-buffer alpha (setq overlook-detached nil))
          (overlook-agent-set-project alpha "gone")
          (should-not (overlook-agent-project alpha)))
      (kill-buffer alpha))))

(ert-deftest overlook-agent-registers-into-the-project-it-starts-for ()
  (let ((alpha (overlook-test--agent "alpha"))
        (beta (overlook-test--agent "beta"))
        (overlook-agent-changed-hook nil))
    (unwind-protect
        (overlook-test-with-dashboard '(("one") ("two")) "two"
          (let ((overlook-agent-starting-project "one"))
            (overlook-agent-register alpha "alpha"))
          (should (equal (overlook-agent-project alpha) "one"))
          (overlook-agent-register beta "beta")
          (should (equal (overlook-agent-project beta) "two")))
      (mapc #'kill-buffer (list alpha beta)))))

(ert-deftest overlook-project-annotation-after-heading ()
  (let ((overlook-project-annotation (lambda (name) (and (equal name "one") "me")))
        (overlook-project-order 'backend))
    (overlook-test-with-dashboard '(("one") ("two")) "two"
      (goto-char (point-min))
      (search-forward "one me")
      (should (eq (get-text-property (1- (point)) 'face) 'shadow))
      (should (equal (get-text-property (point) 'overlook-item) '(project . "one")))
      (search-forward "two")
      (should (eolp)))))

(ert-deftest overlook-project-filter-hides-unless-current-or-needing-you ()
  (let ((alpha (overlook-test--agent "alpha"))
        (overlook-project-filter (lambda (name) (equal name "one")))
        (overlook-project-order 'backend))
    (unwind-protect
        (overlook-test-with-dashboard `(("one") ("two") ("three") ("four" ,alpha)) "three"
          (should (string-search "one" (buffer-string)))
          (should-not (string-search "two" (buffer-string)))
          (should (string-search "three" (buffer-string)))
          (should-not (string-search "four" (buffer-string)))
          (with-current-buffer alpha (setq overlook-agent-status 'waiting))
          (overlook--render)
          (should (string-search "four" (buffer-string))))
      (kill-buffer alpha))))

(ert-deftest overlook-empty-orphan-project-is-left-out ()
  (let ((alpha (overlook-test--agent "alpha"))
        (overlook-orphan-project "main")
        (overlook-project-order 'backend))
    (unwind-protect
        (overlook-test-with-dashboard `(("one" ,alpha) ("main")) "one"
          (setq-local overlook-show-empty-projects nil)
          (overlook--render)
          (should-not (string-search "main" (buffer-string)))
          (should (string-suffix-p "project\n\n" (buffer-string)))
          (setq overlook-test--current "main")
          (overlook--render)
          (should (string-search "main" (buffer-string))))
      (kill-buffer alpha))))

(ert-deftest overlook-orphans-sit-under-the-orphan-project ()
  (let ((alpha (overlook-test--agent "alpha"))
        (beta (overlook-test--agent "beta"))
        (overlook-orphan-project "main"))
    (unwind-protect
        (overlook-test-with-dashboard `(("one" ,alpha) ("main")) "one"
          (should (> (overlook-test--line-of "beta") (overlook-test--line-of "main")))
          (goto-char (point-min))
          (search-forward "beta")
          (save-window-excursion (overlook-visit))
          (should (equal overlook-test--current "main")))
      (kill-buffer alpha)
      (kill-buffer beta))))

(ert-deftest overlook-redraw-keeps-point-on-its-row ()
  (let ((alpha (overlook-test--agent "alpha"))
        (beta (overlook-test--agent "beta")))
    (unwind-protect
        (overlook-test-with-dashboard `(("one" ,alpha) ("two" ,beta)) "one"
          (goto-char (point-min))
          (search-forward "beta")
          (should (equal (overlook-item-at-point) (cons 'agent beta)))
          ;; A new agent above it shifts every line down.
          (let ((gamma (overlook-test--agent "gamma")))
            (unwind-protect
                (progn
                  (setf (alist-get "one" overlook-test--projects nil nil #'equal)
                        (list alpha gamma))
                  (overlook--render)
                  (should (equal (overlook-item-at-point) (cons 'agent beta))))
              (kill-buffer gamma))))
      (mapc #'kill-buffer (list alpha beta)))))

(ert-deftest overlook-switch-moves-point-to-the-current-project ()
  (let ((alpha (overlook-test--agent "alpha")))
    (unwind-protect
        (save-window-excursion
          (overlook-test-with-dashboard `(("one" ,alpha) ("two")) "one"
            (set-window-buffer (selected-window) (current-buffer))
            (goto-char (point-min))
            (search-forward "alpha")
            (setq overlook-test--current "two")
            (overlook-project-switched)
            ;; Redrawn right after the command, without waiting for idle time.
            (should (equal (timer--function overlook--timer) #'overlook--render-now))
            (should (<= (float-time (time-subtract (timer--time overlook--timer) nil)) 0))
            (funcall (timer--function overlook--timer))
            (should-not overlook--timer)
            (should (equal (overlook-item-at-point) '(project . "two")))
            (should (bolp))
            ;; Later redraws keep point where it is.
            (search-forward "one")
            (overlook--render)
            (should (equal (overlook-item-at-point) '(project . "one")))))
      (kill-buffer alpha))))

(ert-deftest overlook-redraw-keeps-the-window-still ()
  (overlook-test-with-dashboard (mapcar (lambda (i) (list (format "p%02d" i))) (number-sequence 1 60)) "p01"
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      (delete-other-windows)
      (let ((window (selected-window)))
        (set-window-start window (save-excursion (goto-char (point-min)) (search-forward "p20")
                                                 (line-beginning-position)))
        (goto-char (point-min))
        (search-forward "p25")
        (set-window-point window (point))
        (overlook--render)
        (should (equal (overlook-item-at-point) '(project . "p25")))
        (should (= (window-start window) (save-excursion (goto-char (point-min)) (search-forward "p20")
                                                         (line-beginning-position))))
        ;; A row added above the window leaves it showing the same rows.
        (setq overlook-test--projects (cons '("p00") overlook-test--projects))
        (overlook--render)
        (should (equal (overlook-item-at-point) '(project . "p25")))
        (should (= (window-start window) (save-excursion (goto-char (point-min)) (search-forward "p20")
                                                         (line-beginning-position))))))))

(ert-deftest overlook-redraw-keeps-every-window-on-its-row ()
  (overlook-test-with-dashboard (mapcar (lambda (i) (list (format "p%02d" i))) (number-sequence 1 60)) "p01"
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      ;; Fixed width keeps the window from being split side by side.
      (setq-local window-size-fixed nil)
      (delete-other-windows)
      (let ((one (selected-window))
            (two (split-window-right)))
        (dolist (pair `((,one . "p10") (,two . "p40")))
          (with-selected-window (car pair)
            (goto-char (point-min))
            (search-forward (cdr pair))))
        (overlook--render)
        (dolist (pair `((,one . "p10") (,two . "p40")))
          (with-selected-window (car pair)
            (should (equal (overlook-item-at-point) (cons 'project (cdr pair))))))))))

(ert-deftest overlook-restored-window-configuration-keeps-the-row ()
  (overlook-test-with-dashboard (mapcar (lambda (i) (list (format "p%02d" i))) (number-sequence 1 60)) "p01"
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      ;; Fixed width keeps the window from being split side by side.
      (setq-local window-size-fixed nil)
      (delete-other-windows)
      (let ((window (selected-window)))
        (goto-char (point-min))
        (search-forward "p25")
        (overlook--remember-point)
        (select-window (split-window-right))
        (switch-to-buffer "*scratch*")
        (let ((config (current-window-configuration)))
          (delete-other-windows)
          ;; The redraw sends the configuration's saved point to the top.
          (overlook--render)
          (set-window-configuration config)
          (should (equal (with-selected-window window (overlook-item-at-point))
                         '(project . "p25"))))))))

(ert-deftest overlook-model-is-data-for-every-view ()
  (let* ((alpha (overlook-test--agent "alpha"))
         (beta (overlook-test--agent "beta"))
         (brief (concat "Running " (make-string 200 ?x)))
         (overlook-test--projects `(("one" ,alpha) ("hidden" ,beta)))
         (overlook-test--current "one")
         (overlook-project-order 'backend)
         (overlook-project-filter (lambda (name) (equal name "one")))
         (overlook-projects-function (lambda () (mapcar #'car overlook-test--projects)))
         (overlook-current-project-function (lambda () overlook-test--current))
         (overlook-project-buffers-function
          (lambda (name) (alist-get name overlook-test--projects nil nil #'equal)))
         (overlook-project-root-function #'ignore)
         (overlook-project-functions (list #'overlook--checkout-rows))
         (overlook-worktrees-functions nil)
         (overlook-worktree-functions (list #'overlook-agent--rows))
         (asked 0)
         (overlook-sections
          (list (lambda ()
                  (overlook-section-row
                   "Extra"
                   (list (overlook-row :content "folded" :folded t
                                       :children (lambda ()
                                                   (setq asked (1+ asked))
                                                   (list (overlook-row :content "deep")))))))
                (lambda () (overlook-section-row "Empty" nil))
                #'overlook--projects-section)))
    (unwind-protect
        (progn
          (with-current-buffer alpha
            (setq overlook-agent-status 'working)
            (push (cons 'brief (lambda () brief)) overlook-agent-identity))
          (pcase-let (((and sections `(,extra ,projects)) (overlook-model)))
            ;; A section with no rows is left out.
            (should (= (length sections) 2))
            (should-not (get-buffer overlook-buffer-name))
            (should (equal (overlook-row-text extra) "Extra"))
            (should (overlook-row-heading extra))
            (should (overlook-row-gap extra))
            ;; Rows put off until shown are gathered once.
            (pcase-let ((`(,folded) (overlook-row-children extra)))
              (should (overlook-row-folded folded))
              (should (= asked 0))
              (should (equal (mapcar #'overlook-row-text (overlook-row-rows folded)) '("deep")))
              (should (equal (mapcar #'overlook-row-text (overlook-row-rows folded)) '("deep")))
              (should (= asked 1)))
            ;; The filtered project is gone; the agent's brief is whole.
            (pcase-let* ((`(,one) (overlook-row-children projects))
                         (`(,row) (overlook-row-children one)))
              (should (equal (overlook-row-id one) '(project . "one")))
              (should-not (overlook-row-gap one))
              (should (equal (overlook-row-id row) (cons 'agent alpha)))
              (should (string-search brief (overlook-row-text row))))))
      (kill-buffer alpha)
      (kill-buffer beta))))

(ert-deftest overlook-model-keeps-a-hidden-project-needing-you ()
  (let* ((alpha (overlook-test--agent "alpha"))
         (beta (overlook-test--agent "beta")))
    (with-current-buffer beta (setq overlook-agent-status 'waiting))
    (unwind-protect
        (overlook-test-with-dashboard `(("one" ,alpha) ("two") ("three" ,beta)) "one"
          (let* ((overlook-project-order 'backend)
                 (overlook-project-filter (lambda (name) (equal name "one")))
                 (rows (overlook--projects)))
            (should (equal (mapcar #'overlook-row-id rows)
                           '((project . "one") (project . "three"))))
            ;; Each but the last ends with a blank line.
            (should (equal (mapcar #'overlook-row-gap rows) '(t nil)))
            (should (overlook-row-attention-p (car (last rows))))
            (should-not (overlook-row-attention-p (car rows)))))
      (mapc #'kill-buffer (list alpha beta)))))

(ert-deftest overlook-rows-draw-dimmed-faced-and-lazily ()
  (let ((asked 0))
    (with-temp-buffer
      (overlook-insert-rows
       (list (overlook-row :id 'dim :content (propertize "dim" 'face 'bold) :dim t
                           :nest t
                           :children (list (overlook-row :content "child" :wrap "")))
             (overlook-row :id 'faced :content (list "faced" (overlook-align-right "9m" 6))
                           :face '(shadow error) :gap t)
             (overlook-row :content "lazy" :folded t
                           :children (lambda ()
                                       (setq asked (1+ asked))
                                       (list (overlook-row :content "deep")))))
       " ")
      (goto-char (point-min))
      (should (equal (get-text-property (point) 'overlook-item) 'dim))
      (should (equal (get-text-property (1+ (point)) 'face) '(shadow bold)))
      (search-forward "child")
      ;; Nested a step more, and continued under that indent.
      (should (equal (buffer-substring-no-properties (line-beginning-position) (point))
                     "    child"))
      (should (equal (get-text-property (point) 'wrap-prefix) "    "))
      (search-forward "faced")
      (should (equal (get-text-property (1- (point)) 'face) '(shadow error)))
      (should-not (get-text-property (line-beginning-position) 'face))
      (should (get-text-property (point) 'display))
      (forward-line 1)
      (should (looking-at-p "$"))
      (forward-line 1)
      (should (looking-at-p " lazy"))
      ;; Folded, its rows wait until it is first shown.
      (should (= asked 0))
      (magit-section-show (magit-current-section))
      (should (= asked 1))
      (should (search-forward "deep" nil t)))))

(ert-deftest overlook-heading-switches-project ()
  (overlook-test-with-dashboard '(("one") ("two")) "one"
    (goto-char (point-min))
    (search-forward "two")
    (overlook-visit)
    (should (equal overlook-test--current "two"))))

(defun overlook-test--hidden-p (text)
  "Whether the first line containing TEXT is folded away."
  (save-excursion
    (goto-char (point-min))
    (search-forward text)
    (invisible-p (line-beginning-position))))

(ert-deftest overlook-tab-folds-a-heading-and-keeps-it-folded ()
  (let ((alpha (overlook-test--agent "alpha"))
        (beta (overlook-test--agent "beta"))
        (overlook-project-order 'backend))
    (unwind-protect
        (overlook-test-with-dashboard `(("one" ,alpha) ("two" ,beta)) "one"
          (goto-char (point-min))
          (search-forward "one")
          (call-interactively #'magit-section-toggle)
          (should (overlook-test--hidden-p "alpha"))
          (should-not (overlook-test--hidden-p "two"))
          (should-not (overlook-test--hidden-p "beta"))
          (overlook--render)
          (should (overlook-test--hidden-p "alpha"))
          (call-interactively #'magit-section-toggle)
          (should-not (overlook-test--hidden-p "alpha")))
      (mapc #'kill-buffer (list alpha beta)))))

(ert-deftest overlook-ret-folds-a-section-title ()
  (overlook-test-with-dashboard '(("one") ("two")) "one"
    (goto-char (point-min))
    (overlook-visit)
    (should (overlook-test--hidden-p "one"))
    (should (overlook-test--hidden-p "two"))))

(ert-deftest overlook-hidden-rows-start-folded-and-nest ()
  (let ((overlook-sections
         (list (lambda ()
                 (overlook-section-row
                  "Todo"
                  (list (overlook-row
                         :content "proj"
                         :children
                         (list (overlook-row :content "   now")
                               (overlook-row
                                :content "   2 more"
                                :folded t
                                :children
                                (list (overlook-row :content "   later"
                                                    :children (list (overlook-row :content "     sub")))
                                      (overlook-row :content "   last"))))))))))
        (dashboard (get-buffer-create overlook-buffer-name)))
    (unwind-protect
        (with-current-buffer dashboard
          (overlook-mode)
          (overlook--render)
          (should-not (overlook-test--hidden-p "now"))
          (should-not (overlook-test--hidden-p "2 more"))
          (should (overlook-test--hidden-p "later"))
          (should (overlook-test--hidden-p "sub"))
          (should (overlook-test--hidden-p "last"))
          (goto-char (point-min))
          (search-forward "2 more")
          (call-interactively #'magit-section-toggle)
          (should-not (overlook-test--hidden-p "later"))
          (should-not (overlook-test--hidden-p "last"))
          (search-forward "later")
          (call-interactively #'magit-section-toggle)
          (should (overlook-test--hidden-p "sub"))
          (should-not (overlook-test--hidden-p "last"))
          (overlook--render)
          (should (overlook-test--hidden-p "sub"))
          (should-not (overlook-test--hidden-p "later")))
      (kill-buffer dashboard))))

(ert-deftest overlook-highlights-the-section-at-point ()
  (overlook-test-with-dashboard '(("one") ("two")) "one"
    (goto-char (point-min))
    (search-forward "two")
    (magit-section-update-highlight t)
    (should (eq (get-char-property (point) 'face) 'magit-section-highlight))))

(ert-deftest overlook-highlight-survives-global-font-lock ()
  (let ((was global-font-lock-mode))
    (global-font-lock-mode 1)
    (unwind-protect
        (overlook-test-with-dashboard '(("one") ("two")) "one"
          (goto-char (point-min))
          (search-forward "two")
          (magit-section-update-highlight t)
          (should (eq (get-char-property (point) 'face) 'magit-section-highlight)))
      (global-font-lock-mode (if was 1 -1)))))

(ert-deftest overlook-blank-line-belongs-to-the-section-above ()
  (overlook-test-with-dashboard '(("one") ("two")) "one"
    (goto-char (point-min))
    (search-forward "two")
    (forward-line -1)
    (should (equal (oref (magit-current-section) value) '(project . "one")))
    (magit-section-update-highlight t)
    (should (eq (get-char-property (point) 'face) 'magit-section-highlight))))

(ert-deftest overlook-empty-project-folds-its-blank-line ()
  (overlook-test-with-dashboard '(("one") ("two")) "one"
    (goto-char (point-min))
    (search-forward "one")
    (let ((section (magit-current-section)))
      (should (oref section content))
      (should-not (invisible-p (oref section content)))
      (magit-section-toggle section)
      (should (invisible-p (oref section content)))
      (should-not (overlook-test--hidden-p "two"))
      (overlook--render)
      (goto-char (point-min))
      (search-forward "one")
      (setq section (magit-current-section))
      (should (invisible-p (oref section content)))
      (magit-section-toggle section)
      (should-not (invisible-p (oref section content))))))

(ert-deftest overlook-highlight-covers-wrap-prefixes ()
  (let ((alpha (overlook-test--agent "alpha")))
    (unwind-protect
        (overlook-test-with-dashboard `(("one" ,alpha)) "one"
          (goto-char (point-min))
          (search-forward "one")
          (magit-section-update-highlight t)
          (search-forward "alpha")
          (should (eq (get-text-property 0 'face (get-char-property (point) 'wrap-prefix))
                      'magit-section-highlight)))
      (kill-buffer alpha))))

(ert-deftest overlook-heading-navigation-wraps ()
  (overlook-test-with-dashboard '(("one") ("two")) "one"
    (goto-char (point-min))
    (overlook-next-heading)
    (should (equal (overlook-item-at-point) '(project . "one")))
    (overlook-next-heading)
    (should (equal (overlook-item-at-point) '(project . "two")))
    (overlook-next-heading)
    (should (looking-at-p "Projects$"))
    (overlook-previous-heading)
    (should (equal (overlook-item-at-point) '(project . "two")))))

(ert-deftest overlook-heading-navigation-stops-at-section-titles ()
  (overlook-test-with-dashboard '(("one")) "one"
    (add-hook 'overlook-sections
              (lambda () (overlook-section-row "Extra" (list (overlook-row :content "row"))))
              10)
    (overlook--render)
    (goto-char (point-min))
    (overlook-next-heading)
    (overlook-next-heading)
    (should (looking-at-p "Extra$"))))

(ert-deftest overlook-attention-stops-at-waiting-agents ()
  (let ((alpha (overlook-test--agent "alpha"))
        (beta (overlook-test--agent "beta")))
    (with-current-buffer beta (setq overlook-agent-status 'waiting))
    (unwind-protect
        (overlook-test-with-dashboard `(("one" ,alpha ,beta)) "one"
          (goto-char (point-min))
          (overlook-next-attention)
          (should (equal (overlook-item-at-point) (cons 'agent beta))))
      (mapc #'kill-buffer (list alpha beta)))))

(ert-deftest overlook-next-agent-stops-at-each-agent-once ()
  (let ((alpha (overlook-test--agent "alpha"))
        (beta (overlook-test--agent "beta")))
    (with-current-buffer beta
      (setq overlook-agent-status 'waiting)
      (setf (alist-get 'choices overlook-agent-identity)
            (lambda () `(("y" "Allow" ,#'ignore)))))
    (unwind-protect
        (overlook-test-with-dashboard `(("one" ,alpha ,beta)) "one"
          (goto-char (point-min))
          (overlook-next-agent)
          (should (equal (overlook-item-at-point) (cons 'agent alpha)))
          (overlook-next-agent)
          (should (equal (overlook-item-at-point) (cons 'agent beta)))
          ;; Past the choices line under beta, back round to alpha.
          (overlook-next-agent)
          (should (equal (overlook-item-at-point) (cons 'agent alpha)))
          (overlook-previous-agent)
          (should (equal (overlook-item-at-point) (cons 'agent beta)))
          (should (= (line-number-at-pos) (overlook-test--line-of "beta"))))
      (mapc #'kill-buffer (list alpha beta)))))

(ert-deftest overlook-agent-choices-sit-under-the-row-and-take-keys ()
  (let* ((agent (overlook-test--agent "claude"))
         (asked t)
         (given nil))
    (with-current-buffer agent
      (setq overlook-agent-status 'waiting)
      (setf (alist-get 'choices overlook-agent-identity)
            (lambda () (when asked
                         `(("y" "Allow" ,(lambda () (push "y" given) (setq asked nil)))
                           ("n" "Reject" ,(lambda () (push "n" given))))))))
    (unwind-protect
        (overlook-test-with-dashboard `(("one" ,agent)) "one"
          (goto-char (point-min))
          (overlook-next-attention)
          (should (equal (overlook-item-at-point) (cons 'agent agent)))
          ;; The choices line is part of the row, but not a stop of its own.
          (overlook-next-attention)
          (should (= (line-number-at-pos) (overlook-test--line-of "claude")))
          (forward-line 1)
          (should (looking-at-p " *y Allow  n Reject$"))
          (should (equal (overlook-item-at-point) (cons 'agent agent)))
          (search-forward "Reject")
          (backward-char)
          (funcall (keymap-lookup (get-text-property (point) 'keymap) "RET"))
          (should (equal given '("n")))
          (goto-char (point-min))
          (overlook-next-attention)
          (funcall (keymap-lookup (get-text-property (point) 'keymap) "y"))
          (should (equal given '("y" "n")))
          ;; Answered: the agent works again and offers nothing.
          (should (eq (buffer-local-value 'overlook-agent-status agent) 'working))
          (overlook--render)
          (should-not (string-match-p "Allow" (buffer-string)))
          (should-error (overlook-agent-choose agent "y") :type 'user-error))
      (kill-buffer agent))))

(ert-deftest overlook-failed-agents-need-attention ()
  (let ((agent (overlook-test--agent "codex")))
    (unwind-protect
        (progn
          (with-current-buffer agent
            (setq overlook-agent-status 'failed
                  overlook-agent-error "Request failed"))
          (overlook-test-with-dashboard `(("one" ,agent)) "one"
            (goto-char (point-min))
            (overlook-next-attention)
            (should (equal (overlook-item-at-point) (cons 'agent agent)))
            (should (get-text-property (point) 'overlook-attention))
            (should (string-match-p "codex failed" (buffer-string)))
            (should (string-match-p "Request failed" (buffer-string)))
            (should (string-match-p
                     (regexp-quote (concat (overlook-mode-line-icon "nf-cod-bell" "attention") " 1"))
                     (overlook-agent--mode-line)))))
      (kill-buffer agent))))

(ert-deftest overlook-agent-notifies-when-it-needs-you ()
  (let* ((agent (overlook-test--agent "claude"))
         (sent nil)
         (overlook-agent-notify t)
         (overlook-agent-notify-function (lambda (title body _buffer) (push (cons title body) sent)))
         (overlook-project-buffers-function
          (lambda (name) (and (equal name "checkout") (list agent))))
         (overlook-projects-function (lambda () (list "checkout")))
         (overlook-current-project-function #'ignore))
    (unwind-protect
        (with-current-buffer agent
          (setf (alist-get 'project overlook-agent-identity) "checkout")
          (overlook-agent-report 'working)
          (should-not sent)
          (overlook-agent-report 'attention)
          (should (equal sent '(("claude needs you" . "checkout"))))
          (let ((overlook-agent-notify nil))
            (overlook-agent-report 'finished))
          (should (= (length sent) 1)))
      (kill-buffer agent))))

(ert-deftest overlook-agent-notification-finds-a-renamed-agent ()
  (let* ((agent (overlook-test--agent "claude"))
         (name (buffer-name agent))
         visited)
    (unwind-protect
        (cl-letf (((symbol-function 'overlook-agent-visit) (lambda (buffer) (push buffer visited)))
                  ((symbol-function 'overlook-agent-buffers) (lambda (&rest _) (list agent)))
                  ((symbol-function 'overlook-agent-session) (lambda (_) "s1")))
          (with-current-buffer agent (rename-buffer (concat name ": title")))
          (overlook-agent--visit-session "s1" name)
          (should-error (overlook-agent--visit-session nil name) :type 'user-error)
          (overlook-agent--visit-session nil (buffer-name agent))
          (should (equal visited (list agent agent))))
      (kill-buffer agent))))

(ert-deftest overlook-agent-notifies-each-request-and-while-unfocused ()
  (let* ((agent (overlook-test--agent "claude"))
         (sent 0)
         (overlook-agent-notify 'unfocused)
         (overlook-agent--focused-function #'ignore)
         (overlook-agent-notify-function (lambda (&rest _) (setq sent (1+ sent))))
         (overlook-projects-function #'ignore)
         (overlook-current-project-function #'ignore))
    (unwind-protect
        (save-window-excursion
          (switch-to-buffer agent)
          (with-current-buffer agent
            (overlook-agent-report 'working)
            (overlook-agent-report 'attention)
            (should (eq overlook-agent-status 'waiting))
            (should (= sent 1))
            (overlook-agent-report 'working)
            (overlook-agent-report 'attention)
            (should (= sent 2))
            (let ((overlook-agent--focused-function #'always))
              (overlook-agent--acknowledge)
              (should (eq overlook-agent-status 'idle))
              (overlook-agent-report 'attention)
              (should (eq overlook-agent-status 'idle)))
            (should (= sent 2))))
      (kill-buffer agent))))

(ert-deftest overlook-agent-saved-survive-a-restart ()
  (let* ((overlook-agent-saved-file (make-temp-file "overlook-agents"))
         (agent (overlook-test--agent "claude"))
         (pending '((agent . "codex") (root . "/other/") (session . "s2") (project . "two")))
         (overlook-agent-saved (list pending))
         (overlook-agent--saved-written nil)
         (overlook-agent--saved-loaded nil)
         (overlook-projects-function (lambda () (list "one")))
         (overlook-current-project-function (lambda () "one"))
         (overlook-project-buffers-function (lambda (_) (list agent))))
    (unwind-protect
        (progn
          (with-current-buffer agent
            (push '(session . (lambda () "s1")) overlook-agent-identity)
            (push '(project . "one") overlook-agent-identity))
          (overlook-agent-save)
          (should (equal (overlook-agent--to-save) overlook-agent--saved-written))
          (setq overlook-agent-saved nil)
          (overlook-agent-load-saved)
          (should (equal overlook-agent-saved (list pending)))
          (kill-buffer agent)
          (setq overlook-agent--saved-loaded nil)
          (overlook-agent-load-saved)
          (should (equal (mapcar (lambda (saved) (alist-get 'session saved)) overlook-agent-saved)
                         '("s1" "s2")))
          (should (equal (alist-get 'project (car overlook-agent-saved)) "one")))
      (when (buffer-live-p agent) (kill-buffer agent))
      (delete-file overlook-agent-saved-file))))

(ert-deftest overlook-agent-saved-rows-resume-their-session ()
  (let* ((kept '((agent . "claude") (root . "/tmp/") (session . "s1") (project . "one")))
         (lost '((agent . "codex") (root . "/tmp/") (session . "s2") (project . "gone")))
         (overlook-agent-saved (list kept lost))
         (started nil)
         (resumed nil)
         (overlook-agent-start-function
          (lambda (name root &rest args)
            (setq started (cons name (cons root args)))
            (setq resumed (overlook-test--agent name)))))
    (unwind-protect
        (overlook-test-with-dashboard '(("one")) "one"
          (should (< (overlook-test--line-of "one")
                     (overlook-test--line-of "claude saved")
                     (overlook-test--line-of "codex saved")))
          (goto-char (point-min))
          (search-forward "claude saved")
          (should (equal (overlook-item-at-point) (cons 'saved kept)))
          (overlook-agent--resume kept)
          (should (equal started '("claude" "/tmp/" nil "s1")))
          (should (equal overlook-agent-saved (list lost))))
      (when resumed (kill-buffer resumed)))))

;; A fork sits under its parent; one apart from its parent is marked.
(ert-deftest overlook-agent-forks-sit-under-their-parent ()
  (let* ((overlook-agent-forks nil)
         (parent (overlook-test--agent "claude"))
         (child (overlook-test--agent "child"))
         (stray (overlook-test--agent "stray"))
         (saved '((agent . "codex") (root . "/project/") (session . "s4") (project . "one")))
         (overlook-agent-saved (list saved))
         (overlook-project-order 'backend))
    (with-current-buffer parent
      (push '(session . (lambda () "s1")) overlook-agent-identity))
    (with-current-buffer child
      (push '(session . (lambda () "s2")) overlook-agent-identity)
      (push '(forked-from . (lambda () "s1")) overlook-agent-identity))
    (with-current-buffer stray
      (push '(session . (lambda () "s3")) overlook-agent-identity)
      (push '(forked-from . (lambda () "gone")) overlook-agent-identity))
    (push '("s4" . "s2") overlook-agent-forks)
    (unwind-protect
        (overlook-test-with-dashboard `(("one" ,stray ,child ,parent)) "one"
          (should (equal (overlook-agent-fork-parent "s2") "s1"))
          (should (< (overlook-test--line-of "claude")
                     (overlook-test--line-of "child")
                     (overlook-test--line-of "codex saved")))
          (goto-char (point-min))
          (search-forward "child")
          (should (string-prefix-p "└ " (buffer-substring (line-beginning-position) (point))))
          (search-forward "codex saved")
          (should (string-prefix-p "  └ " (buffer-substring (line-beginning-position) (point))))
          (goto-char (point-min))
          (search-forward "stray")
          (should (looking-at " fork"))
          (should-not (string-search "└" (buffer-substring (line-beginning-position) (point)))))
      (mapc #'kill-buffer (list parent child stray)))))

(ert-deftest overlook-agent-forks-survive-a-restart ()
  (let* ((overlook-agent-saved-file (make-temp-file "overlook-agents"))
         (overlook-agent-forks-file (make-temp-file "overlook-forks"))
         (overlook-agent-forks nil)
         (overlook-agent--forks-written nil)
         (overlook-agent-saved nil)
         (overlook-agent--saved-written nil)
         (overlook-agent--saved-loaded nil)
         (agent (overlook-test--agent "claude")))
    (unwind-protect
        (progn
          (with-current-buffer agent
            (push '(session . (lambda () "s2")) overlook-agent-identity)
            (push '(forked-from . (lambda () "s1")) overlook-agent-identity))
          (overlook-agent-save)
          (kill-buffer agent)
          (setq overlook-agent-forks nil)
          (overlook-agent-load-saved)
          (should (equal overlook-agent-forks '(("s2" . "s1")))))
      (when (buffer-live-p agent) (kill-buffer agent))
      (delete-file overlook-agent-saved-file)
      (delete-file overlook-agent-forks-file))))

(ert-deftest overlook-agent-courier-spawns-and-reports-back ()
  (let* ((overlook-courier--agents (make-hash-table :test #'equal))
         (overlook-agent-changed-hook nil)
         (overlook-agent-environment-functions nil)
         (overlook-agent-turn-start-hook nil)
         (overlook-agent-turn-end-hook nil)
         (overlook-agent-row-marks nil)
         (overlook-courier-changed-hook nil)
         (overlook-courier-spawn-function nil)
         (overlook-projects-function #'ignore)
         (overlook-current-project-function #'ignore)
         (prompts nil)
         (environments nil)
         (efforts nil)
         (overlook-agent-start-function
          (lambda (name root &rest args)
            (let ((environment (overlook-agent-make-environment name root)))
              (push (cons environment args) environments)
              (push overlook-agent-effort efforts)
              (with-current-buffer (generate-new-buffer name)
                (setq overlook-agent-identity
                      `((agent . ,name) (root . ,root) (environment . ,environment)
                        (submit . ,(lambda (text) (push (cons name text) prompts)))
                        (ready . always)
                        (reply . ,(lambda () (format "%s says done" name)))))
                (overlook-agent-register (current-buffer) name)
                (current-buffer)))))
         (root (file-name-as-directory (expand-file-name "shop" (make-temp-file "courier" t))))
         (parent nil))
    (make-directory root)
    (unwind-protect
        (progn
          (overlook-agent-courier-mode 1)
          (setq parent (overlook-agent-start "claude" root))
          (should (equal (buffer-local-value 'overlook-agent-courier-id parent) "claude@shop"))
          (should (member "COURIER_ID=claude@shop" (car (car environments))))
          (let* ((id (overlook-courier-spawn "codex" root "review it" "claude@shop" "high"))
                 (child (overlook-courier-agent-buffer (overlook-courier-agent id))))
            (should (equal id "codex@shop"))
            (should (equal (cdr (car environments)) '(t)))
            (should (equal efforts '("high" nil)))
            (should (string-search "← claude@shop" (overlook-agent-courier--mark child)))
            (overlook-courier-deliver)
            (should (string-suffix-p "review it" (alist-get "codex" prompts nil nil #'equal)))
            (with-current-buffer child
              (overlook-agent-report 'working)
              (overlook-agent-report 'attention)
              (overlook-agent-report 'finished))
            (overlook-courier-deliver)
            (let ((prompt (alist-get "claude" prompts nil nil #'equal)))
              (should (string-search "codex@shop is waiting for the user" prompt))
              (should (string-search "codex says done" prompt)))))
      (overlook-agent-courier-mode -1)
      (dolist (buffer (overlook-agent-buffers)) (kill-buffer buffer))
      (delete-directory (file-name-directory (directory-file-name root)) t))))

(ert-deftest overlook-agent-courier-spawns-into-the-project-project ()
  (require 'overlook-agent-courier)
  (let* ((root (file-name-as-directory (file-truename (make-temp-file "courier" t))))
         (shop (expand-file-name "shop/" root))
         (overlook-projects-function (lambda () '("main" "all" "shop")))
         (overlook-project-root-function
          (lambda (name) (pcase name ("all" root) ("shop" shop)))))
    (unwind-protect
        (progn
          (make-directory (expand-file-name ".worktrees/fix" shop) t)
          (should (equal (overlook-agent-project-holding (expand-file-name ".worktrees/fix" shop))
                         "shop"))
          (should (equal (overlook-agent-project-holding root) "all"))
          (should-not (overlook-agent-project-holding temporary-file-directory)))
      (delete-directory root t))))

;; overlook-test-with-dashboard binds the backend for visiting too.
(ert-deftest overlook-agent-visit-keeps-the-project-for-a-detached-agent ()
  (let* ((agent (overlook-test--agent "agent"))
         (persona (overlook-test--agent "persona"))
         (detached nil)
         (overlook-detach-function (lambda (buffer) (push buffer detached)))
         (overlook-orphan-project "main"))
    (unwind-protect
        (overlook-test-with-dashboard `(("main" ,persona) ("one" ,agent)) "two"
          (cl-letf (((symbol-function 'overlook-main-window) #'ignore)
                    ((symbol-function 'overlook-agent-show) #'ignore))
            (overlook-detach persona)
            (should (equal detached (list persona)))
            (overlook-agent-visit persona)
            (should (equal overlook-test--current "two"))
            (overlook-agent-visit agent)
            (should (equal overlook-test--current "one"))))
      (mapc #'kill-buffer (list agent persona)))))

(ert-deftest overlook-agent-courier-spawns-past-a-persona-s-project ()
  (require 'overlook-agent-courier)
  (let* ((overlook-courier--agents (make-hash-table :test #'equal))
         (personas (make-temp-file "personas" t))
         (overlook-courier-persona-directories (list personas))
         (root (file-name-as-directory (file-truename (make-temp-file "courier" t))))
         (shop (expand-file-name "shop/" root))
         (elsewhere (expand-file-name "elsewhere/" root))
         (overlook-orphan-project "main")
         (overlook-projects-function (lambda () '("main" "shop" "parent")))
         (overlook-current-project-function (lambda () "parent"))
         (overlook-project-root-function (lambda (name) (and (equal name "shop") shop)))
         (overlook-project-buffers-function (lambda (_) nil))
         (added nil)
         (overlook-add-to-project-function (lambda (name buffer) (push (cons name buffer) added)))
         (overlook-detach-function #'ignore)
         (overlook-agent-changed-hook nil)
         (overlook-agent-start-function
          (lambda (name root &rest _)
            (with-current-buffer (generate-new-buffer name)
              (setq overlook-agent-identity
                    `((agent . ,name) (root . ,root)
                      (environment . ,(overlook-agent-make-environment name root))
                      (submit . ignore)))
              (overlook-agent-register (current-buffer) name)
              (current-buffer))))
         (overlook-agent-environment-functions (list #'overlook-agent-courier--environment)))
    (unwind-protect
        (progn
          (make-directory shop t)
          (make-directory elsewhere t)
          (make-directory (expand-file-name "router" personas))
          (write-region "---\nengine: claude\n---\n" nil (expand-file-name "router/persona.md" personas))
          (should (equal (overlook-agent-courier--spawn "claude" root nil nil "router") "router"))
          (let ((router (overlook-courier-agent-buffer (overlook-courier-agent "router"))))
            (should-not added)
            (should (buffer-local-value 'overlook-detached router)))
          (overlook-agent-courier--spawn "claude" (expand-file-name "fix/" shop) "router")
          (should (equal (car (car added)) "shop"))
          (overlook-agent-courier--spawn "claude" elsewhere "router")
          (should (equal (car (car added)) "main"))
          ;; An ordinary parent still passes on its project.
          (let ((parent (overlook-agent-courier--spawn "claude" elsewhere nil)))
            (cl-letf (((symbol-function 'overlook-agent-project) (lambda (_) "parent")))
              (overlook-agent-courier--spawn "claude" elsewhere parent)))
          (should (equal (car (car added)) "parent"))
          (should-not (buffer-local-value 'overlook-detached (cdr (car added)))))
      (dolist (buffer (overlook-agent-buffers)) (kill-buffer buffer))
      (delete-directory root t)
      (delete-directory personas t))))

(ert-deftest overlook-agent-courier-gives-a-resumed-agent-its-id-back ()
  (require 'overlook-agent-courier)
  (let ((overlook-courier--agents (make-hash-table :test #'equal))
        (overlook-agent-resuming '((courier . "claude@p-2"))))
    (should (member "COURIER_ID=claude@p-2" (overlook-agent-courier--environment "claude" "/w/p/")))
    (overlook-courier-register "claude@p-2")
    (should (member "COURIER_ID=claude@p" (overlook-agent-courier--environment "claude" "/w/p/")))
    (let ((overlook-agent-courier--as "reviewer"))
      (should (member "COURIER_ID=reviewer" (overlook-agent-courier--environment "claude" "/w/p/"))))))

(ert-deftest overlook-agent-courier-refuses-to-resume-a-running-persona ()
  (require 'overlook-agent-courier)
  (let* ((root (make-temp-file "personas" t))
         (overlook-courier-persona-directories (list root))
         (overlook-courier--agents (make-hash-table :test #'equal)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "reviewer" root))
          (write-region "---\nengine: codex\n---\n" nil (expand-file-name "reviewer/persona.md" root))
          (overlook-agent-courier--check-resume '((courier . "reviewer")))
          (overlook-courier-register "reviewer")
          (should-error (overlook-agent-courier--check-resume '((courier . "reviewer"))) :type 'user-error)
          (overlook-courier-register "claude@p")
          (overlook-agent-courier--check-resume '((courier . "claude@p"))))
      (delete-directory root t))))

(ert-deftest overlook-agent-courier-keeps-persona-agents-off-the-projects ()
  (require 'overlook-agent-courier)
  (let* ((root (make-temp-file "personas" t))
         (overlook-courier-persona-directories (list root))
         (overlook-agent-hide-functions (list #'overlook-agent-courier--persona-item-p))
         (overlook-agent-saved nil)
         (router (overlook-test--agent "router-agent"))
         (worker (overlook-test--agent "worker-agent")))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "router" root))
          (write-region "---\nengine: claude\n---\n" nil (expand-file-name "router/persona.md" root))
          (with-current-buffer router (setq overlook-agent-courier-id "router"))
          (with-current-buffer worker (setq overlook-agent-courier-id "claude@fix"))
          (overlook-test-with-dashboard `(("one" ,router ,worker)) "one"
            (should (string-search "worker-agent" (buffer-string)))
            (should-not (string-search "router-agent" (buffer-string))))
          (should (overlook-agent-courier--persona-item-p '(saved (courier . "router"))))
          (should-not (overlook-agent-courier--persona-item-p '(saved (courier . "claude@fix")))))
      (mapc #'kill-buffer (list router worker))
      (delete-directory root t))))

(ert-deftest overlook-agent-courier-names-a-persona-agent-after-its-instance ()
  (require 'overlook-agent-courier)
  (let* ((root (make-temp-file "personas" t))
         (overlook-courier-persona-directories (list root))
         (chat (overlook-test--agent "codex"))
         (worker (overlook-test--agent "claude")))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "chat" root))
          (write-region "---\nengine: claude, codex\nmultiple: on\n---\n" nil (expand-file-name "chat/persona.md" root))
          (with-current-buffer chat (setq overlook-agent-courier-id "chat-2"))
          (with-current-buffer worker (setq overlook-agent-courier-id "claude@fix"))
          (overlook-agent-courier--name-persona chat)
          (overlook-agent-courier--name-persona worker)
          (should (equal (buffer-name chat) "chat-2 · codex"))
          (should (equal (buffer-name worker) "claude")))
      (mapc #'kill-buffer (list chat worker))
      (delete-directory root t))))

(ert-deftest overlook-fold-once-hides-a-row-and-keeps-it-hidden ()
  (with-temp-buffer
    (magit-section-mode)
    (add-hook 'magit-section-set-visibility-hook #'overlook--fold-once -10 t)
    (let ((overlook-fold-once (list '(closed-project "p"))))
      (dotimes (_ 2)
        (let ((inhibit-read-only t))
          (erase-buffer)
          (magit-insert-section (overlook-section 'root)
            (overlook-insert-rows
             (list (overlook-row :id '(closed-project "p") :content "p"
                                 :children (list (overlook-row :content "todo")))))))
        (should (oref (car (oref magit-root-section children)) hidden)))
      (should-not overlook-fold-once))))

(ert-deftest overlook-repo-parses-git-status ()
  (should (equal (overlook-repo--parse
                  "## main...origin/main [ahead 1]\0 M src/a.el\0?? b\0"
                  "3\t1\tsrc/a.el\0")
                 '("main" ("src/a.el" " M" 3 1) ("b" "??"))))
  (should (equal (overlook-repo--parse "## feature/x\0") '("feature/x")))
  (should (equal (overlook-repo--parse "## No commits yet on main\0?? a\0")
                 '("main" ("a" "??"))))
  (should (equal (overlook-repo--parse "## HEAD (no branch)\0") '("detached"))))

(ert-deftest overlook-repo-counts-untracked-files-as-added ()
  (let ((top (make-temp-file "overlook-repo" t)))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "a" top) (insert "1\n2\n3"))
          (with-temp-file (expand-file-name "bin" top) (insert "x\0y\n"))
          (make-directory (expand-file-name "dir" top))
          (should (equal (overlook-repo--count-new
                          top '(("a" "??") ("bin" "??") ("dir/" "??") ("b" " M" 1 2)))
                         '(("a" "??" 3 0) ("bin" "??") ("dir/" "??") ("b" " M" 1 2)))))
      (delete-directory top t))))

(ert-deftest overlook-repo-folds-a-rename-into-its-new-path ()
  (should (equal (overlook-repo--parse
                  "## HEAD (no branch)\0D  old/a.el\0 A new/a.el\0 M b.el\0"
                  "2\t1\t\0old/a.el\0new/a.el\0003\t0\tb.el\0")
                 '("detached" ("new/a.el" " R" 2 1 "old/a.el") ("b.el" " M" 3 0))))
  (should (string-search " ← old/"
                         (overlook-repo--file-label '("new/a.el" " R" 2 1 "old/a.el"))))
  (should (equal (overlook-repo--old-path "src/x/form/a.el" "src/x/dto/a.el") "form/"))
  (should (equal (overlook-repo--old-path "src/a.el" "src/b.el") "a.el"))
  (should (equal (overlook-repo--old-path "src/f/a.el" "src/g/b.el") "f/a.el"))
  (should (equal (overlook-repo--old-path "a.el" "src/a.el") "a.el"))
  (let (compared)
    (cl-letf (((symbol-function 'vc-diff-internal)
               (lambda (_async fileset rev1 rev2) (setq compared (list (cadr fileset) rev1 rev2))))
              ((symbol-function 'vc-responsible-backend) (lambda (_) 'Git)))
      (overlook-repo-open-file temporary-file-directory '("new/a.el" " R" 2 1 "old/a.el")))
    (should (equal compared
                   (list (list (expand-file-name "old/a.el" temporary-file-directory)
                               (expand-file-name "new/a.el" temporary-file-directory))
                         "HEAD" nil)))))

(ert-deftest overlook-repo-file-rows-nest-by-folder ()
  (cl-labels ((tree (row)
                (cons (substring-no-properties
                       (apply #'concat (funcall (overlook-row-content row) nil)))
                      (mapcar #'tree (overlook-row-children row)))))
    (should (equal (mapcar #'tree
                           (overlook-repo--file-rows
                            temporary-file-directory
                            '(("a/x.el" " M" 1 0) ("a/b/y.el" " M" 1 0) ("a/z.el" " M" 1 0)
                              ("r.el" " M" 1 0) ("c/d/e/w.el" " M" 2 1))
                            "p"))
                   '(("a/ +3" ("b/y.el +1") ("x.el +1") ("z.el +1"))
                     ("c/d/e/w.el +2 −1")
                     ("r.el +1"))))
    (should (equal (mapcar #'tree
                           (overlook-repo--file-rows
                            temporary-file-directory
                            '((".claude/worktrees/a/" "??") (".claude/worktrees/b/" "??"))
                            "p"))
                   '((".claude/worktrees/" ("a/ new") ("b/ new"))))))
  (should (equal (overlook-repo--folder-label "site-lisp/overlook/test/" 10) "s/o/test/"))
  (should (equal (overlook-repo--folder-label "site-lisp/overlook/" 40) "site-lisp/overlook/")))

(ert-deftest overlook-repo-treats-added-files-as-new ()
  (should (string-search " new" (overlook-repo--file-label '("a" " A" 2 0))))
  (should (string-search " new" (overlook-repo--file-label '("a" "A " 2 0))))
  (should (string-search " deleted" (overlook-repo--file-label '("a" "AD"))))
  (let (opened)
    (cl-letf (((symbol-function 'find-file) (lambda (path) (push (list 'visit path) opened)))
              ((symbol-function 'vc-responsible-backend) (lambda (_) 'Git))
              ((symbol-function 'vc-diff-internal)
               (lambda (_async fileset _rev1 _rev2)
                 (push (cons 'diff (mapcar #'file-name-nondirectory (cadr fileset))) opened))))
      (dolist (file '(("n" " A") ("u" "??") ("g" "AD") ("m" " M")))
        (overlook-repo-open-file temporary-file-directory file)))
    (should (equal (reverse opened)
                   '((visit "n") (visit "u") (diff "g") (diff "m"))))))

(ert-deftest overlook-redraw-waits-for-input-to-pause ()
  (let ((rendered 0)
        (idle nil)
        (overlook--timer nil))
    (cl-letf (((symbol-function 'overlook--render) (lambda () (cl-incf rendered)))
              ((symbol-function 'overlook--visible-p) #'always)
              ((symbol-function 'current-idle-time) (lambda () idle)))
      (overlook--render-when-idle (float-time))
      (should (= rendered 0))
      (should (timerp overlook--timer))
      (cancel-timer overlook--timer)
      (setq idle (seconds-to-time 1))
      (overlook--render-when-idle (float-time))
      (should (= rendered 1))
      (should-not overlook--timer)
      (setq idle nil)
      (overlook--render-when-idle (- (float-time) overlook-refresh-max-wait))
      (should (= rendered 2)))))

(ert-deftest overlook-hidden-dashboard-defers-redraw-until-visible ()
  (let ((visible nil)
        (rendered 0)
        (overlook--timer nil)
        (overlook--to-current nil)
        (overlook--render-generation 1)
        (overlook--generation 2)
        (overlook--update-consumers '(dashboard remote)))
    (cl-letf (((symbol-function 'overlook--visible-p) (lambda () visible))
              ((symbol-function 'overlook--render)
               (lambda ()
                 (cl-incf rendered)
                 (setq overlook--render-generation overlook--generation))))
      (unwind-protect
          (progn
            (overlook--schedule-render)
            (should-not overlook--timer)
            (overlook--render-when-idle 0)
            (overlook--render-now)
            (should (= rendered 0))
            (should (equal overlook--update-consumers '(dashboard remote)))
            (setq visible t)
            (overlook--window-changed)
            (should (timerp overlook--timer))
            (cancel-timer overlook--timer)
            (overlook--render-now)
            (should (= rendered 1))
            (overlook--window-changed)
            (should-not overlook--timer)
            ;; A scheduled redraw also stops if the window disappears.
            (cl-incf overlook--generation)
            (overlook--schedule-render)
            (should (timerp overlook--timer))
            (cancel-timer overlook--timer)
            (setq visible nil)
            (overlook--render-when-idle 0)
            (should-not overlook--timer)
            (should (= rendered 1)))
        (when (timerp overlook--timer) (cancel-timer overlook--timer))))))

(ert-deftest overlook-repo-reads-a-few-repos-at-once ()
  (let* ((root (make-temp-file "overlook-repo" t))
         (dirs (mapcar (lambda (n) (file-name-as-directory (expand-file-name n root)))
                       '("a" "b" "c" "d")))
         (overlook-repo--status (make-hash-table :test #'equal))
         (overlook-repo--reading (make-hash-table :test #'equal))
         (overlook-repo--shown dirs)
         (overlook-repo-parallel-reads 2)
         (pending nil))
    (unwind-protect
        (cl-letf (((symbol-function 'overlook-repo--git)
                   (lambda (_dir _args then) (setq pending (append pending (list then)))))
                  ((symbol-function 'overlook-refresh) #'ignore))
          (mapc #'make-directory dirs)
          (overlook-repo--tick)
          (should (= (length pending) 2))
          ;; A finished read starts the next stale repo.
          (funcall (pop pending) nil)
          (should (= (length pending) 2))
          (should (= (hash-table-count overlook-repo--status) 1))
          (overlook-repo--tick)
          (should (= (length pending) 2)))
      (delete-directory root t))))

(ert-deftest overlook-repo-finds-root-and-nested-repos ()
  (let ((root (make-temp-file "overlook-repo" t)))
    (unwind-protect
        (progn
          (dolist (dir '(".git" "api/.git" "web/.git" "notes"))
            (make-directory (expand-file-name dir root) t))
          (should (equal (mapcar (lambda (dir) (file-relative-name dir root))
                                 (overlook-project-repos root))
                         '("./" "api/" "web/"))))
      (delete-directory root t))))

(defmacro overlook-test-with-marked-project (root &rest body)
  "Run BODY with ROOT bound to a marked folder of repos api/ and web/."
  (declare (indent 1))
  `(let ((,root (file-name-as-directory (file-truename (make-temp-file "overlook-repo" t))))
         (project-find-functions (list #'overlook-markers-try #'project-try-vc)))
     (unwind-protect
         (progn
           (dolist (file '(".overlook" "notes/n.md" "api/a.el" "api/ignored" "web/b.el"))
             (make-directory (file-name-directory (expand-file-name file ,root)) t)
             (write-region "" nil (expand-file-name file ,root)))
           (write-region "ignored\n" nil (expand-file-name "api/.gitignore" ,root))
           (dolist (repo '("api" "web"))
             (let ((default-directory (expand-file-name repo ,root)))
               (call-process "git" nil nil nil "init" "-q")))
           ,@body)
       (delete-directory ,root t))))

(ert-deftest overlook-repo-marked-folder-holds-its-repos ()
  (overlook-test-with-marked-project root
    (should (equal (project-root (project-current nil (expand-file-name "api/" root))) root))
    (let ((default-directory (expand-file-name "web/" root)))
      (should (equal (overlook-agent-project-root) root)))
    (should (equal (sort (mapcar (lambda (file) (file-relative-name file root))
                                 (project-files (project-current nil root)))
                         #'string<)
                   '(".overlook" "api/.gitignore" "api/a.el" "notes/n.md" "web/b.el")))))

(ert-deftest overlook-repo-blocks-closing-a-project-with-uncommitted-changes ()
  (overlook-test-with-marked-project root
    (let ((overlook-project-root (lambda (_) root))
          (overlook-worktrees-functions nil))
      (delete-file (expand-file-name "web/b.el" root))
      (should (equal (overlook-repo--close-blocker "p") "uncommitted changes in api"))
      (let ((default-directory (expand-file-name "api/" root)))
        (call-process "git" nil nil nil "add" "-A")
        (call-process "git" nil nil nil "-c" "user.name=t" "-c" "user.email=t@t"
                      "commit" "-q" "-m" "x"))
      (should-not (overlook-repo--close-blocker "p")))))

(ert-deftest overlook-repo-leaves-out-ignored-repos ()
  (overlook-test-with-marked-project root
    (let ((overlook-project-root (lambda (_) root))
          (overlook-repo-folders #'ignore)
          (overlook-worktrees-functions nil)
          (overlook-repo-ignored (list (expand-file-name "api" root))))
      (should (equal (overlook-repo--dirs "p") (list (expand-file-name "web/" root))))
      (should (equal (overlook-repo--close-blocker "p") "uncommitted changes in web")))))

(ert-deftest overlook-repo-link-into-marked-folder-belongs-to-it ()
  (overlook-test-with-marked-project root
    (let ((link (make-temp-name (expand-file-name "overlook-link" temporary-file-directory))))
      (make-symbolic-link (expand-file-name "api" root) link)
      (unwind-protect
          (should (equal (project-root (project-current nil link)) root))
        (delete-file link)))))

(ert-deftest overlook-repo-eglot-keeps-the-repo ()
  (defvar eglot-lsp-context)
  (overlook-test-with-marked-project root
    (let ((eglot-lsp-context t))
      (should (file-equal-p (project-root (project-current nil (expand-file-name "api/" root)))
                     (expand-file-name "api/" root))))))

(ert-deftest overlook-repo-unmarked-repo-stays-its-own ()
  (overlook-test-with-marked-project root
    (delete-file (expand-file-name ".overlook" root))
    (should (file-equal-p (project-root (project-current nil (expand-file-name "api/" root)))
                   (expand-file-name "api/" root)))))

(ert-deftest overlook-markers-mode-registers-the-backend ()
  (let ((project-find-functions (list #'project-try-vc)))
    (overlook-markers-mode 1)
    (should (eq (car project-find-functions) #'overlook-markers-try))
    (overlook-markers-mode -1)
    (should (equal project-find-functions (list #'project-try-vc)))))

;; Changed repos sit dimmed under their project, names aligned, their changed files
;; under them; clean ones stay hidden.
(ert-deftest overlook-repo-rows-line-up-before-agents ()
  (let ((root (make-temp-file "overlook-repo" t))
        (alpha (overlook-test--agent "alpha"))
        (overlook-repo--status (make-hash-table :test #'equal)))
    (unwind-protect
        (progn
          (dolist (dir '("api/.git" "frontend/.git" "docs/.git"))
            (make-directory (expand-file-name dir root) t))
          (dolist (repo '(("api/" "main" ("src/a.el" " M" 3 1) ("b.el" "??"))
                          ("frontend/" "dev" ("c.el" " M" 1 0))
                          ("docs/" "main")))
            (puthash (file-name-as-directory (expand-file-name (car repo) root))
                     (cons (float-time) (cdr repo)) overlook-repo--status))
          (overlook-test-with-dashboard `(("one" ,alpha)) "one"
            (let ((overlook-project-root-function (lambda (_) root))
                  (overlook-worktree-functions
                   (list #'overlook-repo--changed-rows #'overlook-agent--rows)))
              (overlook--render)
              (let ((api (progn (goto-char (point-min)) (search-forward "api")
                                (buffer-substring-no-properties (line-beginning-position)
                                                                (line-end-position))))
                    (frontend (progn (goto-char (point-min)) (search-forward "frontend")
                                     (buffer-substring-no-properties (line-beginning-position)
                                                                     (line-end-position)))))
                (should (string-match-p "▣ +api +main \\+3 −1\\'" api))
                (should (string-match-p "▣ +frontend  dev" frontend))
                (should-not (string-search "docs" (buffer-string)))
                (should (member (expand-file-name "docs/" root) overlook-repo--shown))
                (should (= (string-search "main" api) (string-search "dev" frontend))))
              (goto-char (point-min))
              (search-forward "a.el")
              (should (equal (overlook-item-at-point)
                             (list 'repo-file (expand-file-name "api/" root) "src/a.el")))
              (should (string-match-p "\\`   src/a\\.el \\+3 −1\\'"
                                      (buffer-substring-no-properties (line-beginning-position)
                                                                      (line-end-position))))
              (should (< (overlook-test--line-of "b.el new") (overlook-test--line-of "frontend")))
              (goto-char (point-min))
              (search-forward "api")
              (should (eq (get-text-property (point) 'face) 'overlook-repo-name))
              (should (< (overlook-test--line-of "frontend") (overlook-test--line-of "alpha"))))))
      (kill-buffer alpha)
      (delete-directory root t))))

;; Worktrees of the project show under it while clean; one of several repos has a row of each
;; under its own.  A checkout shows by the branch all its repos are on, else by its folder, and a
;; repo shows its branch only where it differs from its checkout's.
(ert-deftest overlook-repo-lists-worktrees-while-clean ()
  (require 'overlook-courier-worktree)
  (let ((root (file-name-as-directory (make-temp-file "overlook-repo" t)))
        (alpha (overlook-test--agent "alpha"))
        (overlook-repo--status (make-hash-table :test #'equal)))
    (unwind-protect
        (progn
          (dolist (dir '("api/.git" "web/.git" ".worktrees/fix/api/.git" ".worktrees/fix/web/.git"
                         ".worktrees/mix/api/.git" ".worktrees/mix/web/.git"))
            (make-directory (expand-file-name dir root) t))
          (dolist (repo '(("api/" "main") ("web/" "main")
                          (".worktrees/fix/api/" "fix") (".worktrees/fix/web/" "fix")
                          (".worktrees/mix/api/" "mix") (".worktrees/mix/web/" "hotfix")))
            (puthash (expand-file-name (car repo) root)
                     (cons (float-time) (cdr repo)) overlook-repo--status))
          (overlook-test-with-dashboard `(("one" ,alpha)) "one"
            (cl-letf (((symbol-function 'overlook-repo--divergence) #'ignore))
            (let ((overlook-project-root-function (lambda (_) root))
                  (overlook-project-functions (list #'overlook-repo--checkout-rows #'overlook--checkout-rows))
                  (overlook-worktree-functions (list #'overlook-repo--changed-rows))
                  (overlook-worktrees-functions (list #'overlook-repo--worktree-dirs)))
              (overlook--render)
              (let ((text (buffer-substring-no-properties (point-min) (point-max))))
                (should (string-match-p "^⎇ main$" text))
                (should (string-match-p "^⎇ fix$" text))
                (should (string-match-p "^⎇ mix$" text))
                (should (string-match-p "▣ +api$" text))
                (should (string-match-p "▣ +web +hotfix$" text))
                (should-not (string-search "fix  fix" text)))
              (let ((data (overlook-repo-data (cons 'worktree (expand-file-name ".worktrees/fix/" root)))))
                (should (equal (plist-get data :title) "fix"))
                (should (equal (plist-get data :branch) "fix")))
              (let ((data (overlook-repo-data (cons 'worktree (expand-file-name ".worktrees/mix/" root)))))
                (should (equal (plist-get data :title) "mix"))
                (should-not (plist-get data :branch)))
              (goto-char (point-min))
              (search-forward "web")
              (should (equal (oref (oref (magit-current-section) parent) value)
                             (cons 'worktree (expand-file-name ".worktrees/fix/" root))))))))
      (kill-buffer alpha)
      (delete-directory root t))))

;; A main checkout without worktrees shows while its repos are on a branch, holding the agents.
;; Repos on several branches show by the one off the trunk, else by the commonest and a count.
(ert-deftest overlook-repo-main-checkout-shows-its-branch ()
  (let ((root (file-name-as-directory (make-temp-file "overlook-repo" t)))
        (alpha (overlook-test--agent "alpha"))
        (overlook-repo--status (make-hash-table :test #'equal)))
    (unwind-protect
        (progn
          (dolist (dir '("api/.git" "web/.git" "docs/.git"))
            (make-directory (expand-file-name dir root) t))
          (dolist (repo '(("api/" "feature/x") ("web/" "develop") ("docs/" "develop")))
            (puthash (expand-file-name (car repo) root)
                     (cons (float-time) (cdr repo)) overlook-repo--status))
          (should (equal (overlook-repo--branch-title (overlook-worktree-repos root)) "feature/x"))
          (puthash (expand-file-name "docs/" root) (list (float-time) "fix") overlook-repo--status)
          (should (equal (overlook-repo--branch-title (overlook-worktree-repos root)) "feature/x +1"))
          (puthash (expand-file-name "api/" root) (list (float-time) "main") overlook-repo--status)
          (puthash (expand-file-name "docs/" root) (list (float-time) "develop") overlook-repo--status)
          (should (equal (overlook-repo--branch-title (overlook-worktree-repos root)) "develop +1"))
          (puthash (expand-file-name "api/" root) (list (float-time) "feature/x") overlook-repo--status)
          (overlook-test-with-dashboard `(("one" ,alpha)) "one"
            (let ((overlook-project-root-function (lambda (_) root))
                  (overlook-project-functions
                   (list #'overlook-repo--checkout-rows #'overlook--checkout-rows))
                  (overlook-main-checkout-functions (list #'overlook-repo--on-branch-p))
                  (overlook-worktree-functions (list #'overlook-agent--rows))
                  (overlook-worktrees-functions nil))
              (overlook--render)
              (should (string-match-p "^⎇ feature/x$" (buffer-substring-no-properties
                                                       (point-min) (point-max))))
              (goto-char (point-min))
              (search-forward "alpha")
              (should (equal (oref (oref (magit-current-section) parent) value)
                             (cons 'worktree root)))
              (should (= (count-matches "alpha" (point-min) (point-max)) 1)))))
      (kill-buffer alpha)
      (delete-directory root t))))

;; Under a project come its main checkout, holding the agents in no worktree with those of no
;; project and then the changed repos, then its worktrees, each holding the agents working in
;; it and then its changed files.  Each shows by its branch, not its folder.
(ert-deftest overlook-project-groups-by-worktree ()
  (require 'overlook-courier-worktree)
  (let* ((root (file-name-as-directory (make-temp-file "overlook-repo" t)))
         (tree (expand-file-name ".worktrees/fix/" root))
         (alpha (overlook-test--agent "alpha"))
         (beta (overlook-test--agent "beta"))
         (gamma (overlook-test--agent "gamma"))
         (overlook-orphan-project "one")
         (overlook-repo--status (make-hash-table :test #'equal)))
    (unwind-protect
        (progn
          (with-current-buffer alpha
            (setq overlook-agent-identity `((agent . "alpha") (root . ,(concat tree "sub/")))))
          (dolist (dir '(".git" ".worktrees/fix/.git"))
            (make-directory (expand-file-name dir root) t))
          (puthash root (list (float-time) "main" '("a.el" " M" 3 1)) overlook-repo--status)
          (puthash tree (list (float-time) "fix" '("w.el" " M" 1 0)) overlook-repo--status)
          (overlook-test-with-dashboard `(("one" ,alpha ,gamma)) "one"
            (cl-letf (((symbol-function 'overlook-repo--divergence) #'ignore))
            (let ((overlook-project-root-function (lambda (_) root))
                  (overlook-project-functions (list #'overlook--checkout-rows))
                  (overlook-worktrees-functions nil)
                  (overlook-worktree-functions nil))
              (overlook-toggle-hooks
               t '((overlook-worktree-functions overlook-repo--changed-rows 50)
                   (overlook-worktree-functions overlook-agent--rows)
                   (overlook-worktrees-functions overlook-repo--worktree-dirs)
                   (overlook-project-functions overlook-repo--checkout-rows -50)))
              (overlook--render)
              (should (< (overlook-test--line-of "⎇ main")
                         (min (overlook-test--line-of "beta") (overlook-test--line-of "gamma"))
                         (max (overlook-test--line-of "beta") (overlook-test--line-of "gamma"))
                         (overlook-test--line-of "a.el")
                         (overlook-test--line-of "⎇ fix")
                         (overlook-test--line-of "alpha")
                         (overlook-test--line-of "w.el")))
              (should (string-match-p "^⎇ fix$" (buffer-substring-no-properties
                                                       (point-min) (point-max))))
              (goto-char (point-min))
              (search-forward "alpha")
              (should (equal (oref (oref (magit-current-section) parent) value)
                             (cons 'repo tree)))
              (search-backward "gamma")
              (should (equal (oref (oref (magit-current-section) parent) value)
                             (cons 'repo root)))
              (should (= (count-matches "alpha" (point-min) (point-max)) 1))))))
      (kill-buffer alpha)
      (kill-buffer beta)
      (kill-buffer gamma)
      (delete-directory root t))))

;; Rows under a checkout are indented; a worktree shows its commits against the main branch
;; and dims when merged with nothing in it.
(ert-deftest overlook-worktree-rows-hold-their-divergence ()
  (let* ((root (file-name-as-directory (make-temp-file "overlook-repo" t)))
         (fix (expand-file-name ".worktrees/fix/" root))
         (old (expand-file-name ".worktrees/old/" root))
         (alpha (overlook-test--agent "alpha"))
         (overlook-repo--status (make-hash-table :test #'equal))
         (overlook-repo--diverged (make-hash-table :test #'equal)))
    (unwind-protect
        (progn
          (with-current-buffer alpha
            (setq overlook-agent-identity `((agent . "alpha") (root . ,fix))))
          (dolist (dir '(".git" ".worktrees/fix/.git" ".worktrees/old/.git"))
            (make-directory (expand-file-name dir root) t))
          (puthash root (list (float-time) "main") overlook-repo--status)
          (puthash fix (list (float-time) "fix" '("w.el" " M" 1 0)) overlook-repo--status)
          (puthash old (list (float-time) "old") overlook-repo--status)
          (puthash fix (cons (float-time) '("main" 2 . 1)) overlook-repo--diverged)
          (puthash old (cons (float-time) '("main" 0 . 3)) overlook-repo--diverged)
          (overlook-test-with-dashboard `(("one" ,alpha)) "one"
            (let ((overlook-project-root-function (lambda (_) root))
                  (overlook-project-functions (list #'overlook--checkout-rows))
                  (overlook-worktrees-functions nil)
                  (overlook-worktree-functions nil))
              (setq-local overlook-sections (list #'overlook--projects-section))
              (overlook-toggle-hooks
               t '((overlook-worktree-functions overlook-repo--changed-rows 50)
                   (overlook-worktree-functions overlook-agent--rows)
                   (overlook-worktrees-functions overlook-repo--worktree-dirs)
                   (overlook-project-functions overlook-repo--checkout-rows -50)))
              (overlook--render)
              (let ((text (buffer-substring-no-properties (point-min) (point-max))))
                (should (string-match-p "^⎇ fix ↑2 ↓1\n   .*alpha.*\n   w\\.el \\+1" text))
                (should (string-match-p "^⎇ old merged$" text)))
              (goto-char (point-min))
              (search-forward "⎇ old")
              (should (memq 'shadow (ensure-list (get-text-property (point) 'face))))
              (search-backward "⎇ fix")
              (should-not (memq 'shadow (ensure-list (get-text-property (point) 'face)))))))
      (kill-buffer alpha)
      (delete-directory root t))))

;; dd on a worktree removes it, after killing the agents in it; its branch stays.
(ert-deftest overlook-delete-removes-a-worktree-and-its-agents ()
  (let* ((root (file-name-as-directory (file-truename (make-temp-file "overlook-repo" t))))
         (overlook-repo--status (make-hash-table :test #'equal))
         (overlook-repo--diverged (make-hash-table :test #'equal))
         (overlook-folder-contents-functions (list #'overlook-agent--in-folder))
         (overlook-delete-functions (list #'overlook-repo--delete #'overlook-agent--delete))
         (saved nil)
         (asked nil))
    (unwind-protect
        (let ((default-directory root))
          (call-process "git" nil nil nil "init" "-q" "-b" "main")
          (call-process "git" nil nil nil "-c" "user.name=t" "-c" "user.email=t@t"
                        "commit" "-q" "--allow-empty" "-m" "start")
          (let* ((tree (overlook-worktree-add root "fix"))
                 (agent (overlook-test--agent "alpha"))
                 (overlook-agent-saved
                  (list (setq saved `((agent . "codex") (root . ,(concat tree "sub/")) (session . "s1"))))))
            (with-current-buffer agent
              (setq overlook-agent-identity `((agent . "alpha") (root . ,tree))))
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (prompt) (setq asked prompt) t))
                      ((symbol-function 'overlook-agent-p) #'buffer-live-p)
                      ((symbol-function 'overlook-agent-buffers)
                       (lambda (&optional pred)
                         (and (buffer-live-p agent) (or (null pred) (funcall pred agent))
                              (list agent))))
                      ((symbol-function 'overlook-item-at-point) (lambda () (cons 'repo tree))))
              (overlook-delete))
            (should (string-search "agent alpha" asked))
            (should (string-search "saved agent codex" asked))
            (should-not (buffer-live-p agent))
            (should-not (memq saved overlook-agent-saved))
            (should-not (file-exists-p tree))
            (should-not (string-search "fix" (shell-command-to-string "git branch")))))
      (delete-directory root t))))

;; dd forgets a saved agent; its row shows its title and how long ago it last worked.
(ert-deftest overlook-saved-agent-row-shows-title-and-age ()
  (let* ((saved `((agent . "claude") (root . "/project/") (session . "s1") (project . "one")
                  (title . "Fix the login") (active . ,(- (float-time) 7200))))
         (overlook-agent-saved (list saved))
         (overlook-delete-functions (list #'overlook-agent--delete)))
    (overlook-test-with-dashboard '(("one")) "one"
      (goto-char (point-min))
      (search-forward "Fix the login")
      (should (string-match-p "claude saved Fix the login.*2h0m"
                              (buffer-substring-no-properties (line-beginning-position)
                                                              (line-end-position))))
      (overlook-delete)
      (should-not overlook-agent-saved))))

;; The dashboard ticks without ever being shown.
(ert-deftest overlook-start-ticks-without-a-window ()
  (let ((overlook--tick-timer nil)
        (overlook--update-consumers nil)
        (overlook-sections nil))
    (unwind-protect
        (progn
          (overlook-start)
          (should (overlook-live-p))
          (should (timerp overlook--tick-timer))
          (should-not (get-buffer-window overlook-buffer-name t)))
      (when overlook--tick-timer (cancel-timer overlook--tick-timer))
      (when (get-buffer overlook-buffer-name) (kill-buffer overlook-buffer-name)))))

;; Rows deeper than the checkout's come after them, closed rows after every project.
(ert-deftest overlook-project-rows-after-checkout-and-closed-rows ()
  (let ((alpha (overlook-test--agent "alpha")))
    (unwind-protect
        (overlook-test-with-dashboard `(("one" ,alpha)) "one"
          (let ((overlook-project-functions
                 (list #'overlook--checkout-rows
                       (lambda (_name) (list (overlook-row :content "footer")))))
                (overlook-closed-projects-functions
                 (list (lambda () (list (overlook-row :content "closed"))))))
            (overlook--render)
            (should (< (overlook-test--line-of "alpha")
                       (overlook-test--line-of "footer")
                       (overlook-test--line-of "closed")))
            (should (string-search "footer\n\nclosed\n" (buffer-string)))))
      (kill-buffer alpha))))

(ert-deftest overlook-projects-gapped-after-priority-sort ()
  (overlook-test-with-dashboard '(("one") ("two")) "one"
    (let ((overlook-project-priority-function
           (lambda (name) (if (string-prefix-p "later" name) 1 0)))
          (overlook-project-switch-times nil)
          (overlook--project-order-snapshots nil)
          (overlook-closed-projects-functions
           (list (lambda ()
                   (list (overlook-row :id '(closed-project "later") :content "later")
                         (overlook-row :id '(closed-project "later2") :content "later2"))))))
      (overlook--render)
      (should (string-search "two\n\nlater\n\nlater2\n" (buffer-string))))))

(ert-deftest overlook-show-empty-projects-can-be-a-function ()
  (overlook-test-with-dashboard '(("one") ("two") ("three")) "one"
    (let ((overlook-show-empty-projects (lambda (name) (equal name "two"))))
      (overlook--render)
      (should (string-search "two" (buffer-string)))
      (should-not (string-search "three" (buffer-string))))))

(ert-deftest overlook-ensure-project-keeps-the-current-one ()
  (overlook-test-with-dashboard '(("one")) "one"
    (let* ((switched nil)
           (overlook-switch-project-function
            (lambda (name)
              (push name switched)
              (setq overlook-test--current name))))
      (overlook-ensure-project "one")
      (should-not switched)
      (overlook-ensure-project "two")
      (should (equal switched '("one" "two")))
      (should (equal (overlook-current-project) "one")))))

;; A project with nothing under it is left out unless current.
(ert-deftest overlook-empty-project-is-left-out ()
  (let ((alpha (overlook-test--agent "alpha")))
    (unwind-protect
        (overlook-test-with-dashboard `(("one") ("two" ,alpha) ("three")) "one"
          (let ((overlook-show-empty-projects nil))
            (overlook--render)
            (should (string-search "one\n" (buffer-string)))
            (should (string-search "two\n" (buffer-string)))
            (should-not (string-search "three" (buffer-string)))
            (let ((overlook-heading-mark-functions
                   (list (lambda (name) (and (equal name "three") "*")))))
              (overlook--render)
              (should (string-search "three*" (buffer-string))))))
      (kill-buffer alpha))))

;; A save or Magit refresh reads the repos it touched again, but not a separate repo nested in one.
(ert-deftest overlook-repo-touch-marks-touched-repos-stale ()
  (let* ((root (file-name-as-directory (file-truename (make-temp-file "overlook-repo" t))))
         (inner (expand-file-name "inner/" root))
         (folder (expand-file-name "notes/" root))
         (other (expand-file-name "other/" (file-truename temporary-file-directory)))
         (overlook-repo--status (make-hash-table :test #'equal))
         (overlook-repo--reading (make-hash-table :test #'equal))
         (overlook-repo--again (make-hash-table :test #'equal))
         (overlook-repo--shown (list root inner folder other))
         (overlook-repo--touched nil)
         (overlook-repo--touch-timer nil))
    (unwind-protect
        (cl-letf (((symbol-function 'overlook-updating-p) #'always)
                  ((symbol-function 'overlook-repo--tick) #'ignore))
          (make-directory (expand-file-name ".git" inner) t)
          (dolist (dir overlook-repo--shown)
            (puthash dir (list 100 "main") overlook-repo--status))
          (puthash folder t overlook-repo--reading)
          (overlook-repo--touch root)
          (cancel-timer overlook-repo--touch-timer)
          (overlook-repo--read-touched)
          (should (= (car (gethash root overlook-repo--status)) 0))
          (should (= (car (gethash inner overlook-repo--status)) 100))
          (should (= (car (gethash other overlook-repo--status)) 100))
          (should (= (car (gethash folder overlook-repo--status)) 100))
          (should (gethash folder overlook-repo--again))
          (overlook-repo--done folder)
          (should (= (car (gethash folder overlook-repo--status)) 0))
          (should-not (gethash folder overlook-repo--again)))
      (delete-directory root t))))

;; Touches without pause push their read back, but no further than the max wait after the first.
(ert-deftest overlook-repo-touch-debounces-up-to-max-wait ()
  (let ((overlook-repo--touched nil)
        (overlook-repo--touch-first nil)
        (overlook-repo--touch-timer nil)
        (overlook-repo-touch-delay 0.5)
        (overlook-repo-touch-max-wait 5)
        (now 100.0)
        delays)
    (cl-letf (((symbol-function 'overlook-updating-p) #'always)
              ((symbol-function 'float-time) (lambda (&optional _) now))
              ((symbol-function 'run-with-timer)
               (lambda (delay &rest _) (push delay delays) (timer-create))))
      (overlook-repo--touch "/a/")
      (setq now 104.75)
      (overlook-repo--touch "/b/")
      (setq now 106.0)
      (overlook-repo--touch "/c/")
      (should (equal (nreverse delays) '(0.5 0.25 0)))
      (should (equal overlook-repo--touched '("/c/" "/b/" "/a/"))))))

;; An agent's finished tool call that may change files touches its root and the files it changed.
(ert-deftest overlook-repo-agent-event-touches-changed-repos ()
  (let ((buffer (generate-new-buffer " agent"))
        touched)
    (unwind-protect
        (cl-letf (((symbol-function 'overlook-repo--touch) (lambda (dir) (push dir touched)))
                  ((symbol-function 'overlook-agent-get)
                   (lambda (_buffer key) (and (eq key 'root) "/root/"))))
          (overlook-repo--agent-event buffer '(:type text :text "hi"))
          (overlook-repo--agent-event buffer '(:type tool :status "in_progress" :kind "edit"))
          (overlook-repo--agent-event buffer '(:type tool :status "completed" :kind "read"))
          (should-not touched)
          (overlook-repo--agent-event
           buffer '(:type tool :status "completed" :kind "edit"
                    :diffs ((:file "/other/src/a.el" :old "" :new "x"))))
          (should (equal touched '("/root/" "/other/src/")))
          (setq touched nil)
          (overlook-repo--agent-event buffer '(:type end))
          (should (equal touched '("/root/"))))
      (kill-buffer buffer))))

;; A folder inside a larger repo lists only the changes under it, and only while it has some.
(ert-deftest overlook-repo-folder-in-repo-lists-its-changes ()
  (let* ((top (file-name-as-directory (file-truename (make-temp-file "overlook-repo" t))))
         (card (expand-file-name "projects/one/" top))
         (overlook-repo--status (make-hash-table :test #'equal))
         (overlook-repo--reading (make-hash-table :test #'equal)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "notes" card) t)
          (let ((default-directory top))
            (call-process "git" nil nil nil "init" "-q")
            (write-region "" nil "other.md")
            (write-region "a\nb\n" nil "projects/one/notes/n.md"))
          (overlook-repo--read card)
          (with-timeout (5 (ert-fail "git status timed out"))
            (while (gethash card overlook-repo--reading) (accept-process-output nil 0.05)))
          (should (equal (cddr (gethash card overlook-repo--status))
                         '(("projects/one/notes/n.md" "??" 2 0))))
          (puthash card (list (float-time) "main" '("projects/one/notes/n.md" " M" 2 0))
                   overlook-repo--status)
          (overlook-test-with-dashboard '(("one")) "one"
            (let ((overlook-project-root-function (lambda (_) card))
                  (overlook-worktree-functions (list #'overlook-repo--changed-rows)))
              (overlook--render)
              (goto-char (point-min))
              (should (string-match-p "▣ +one +main \\+2\\'"
                                      (progn (search-forward "one  main")
                                             (buffer-substring-no-properties
                                              (line-beginning-position) (line-end-position)))))
              (search-forward "n.md")
              (should (string-match-p "\\`   notes/n\\.md \\+2\\'"
                                      (buffer-substring-no-properties (line-beginning-position)
                                                                      (line-end-position))))
              (puthash card (list (float-time) "main") overlook-repo--status)
              (overlook--render)
              (should-not (string-search "⎇" (buffer-string)))
              (should (member card overlook-repo--shown)))))
      (delete-directory top t))))

;; With `mark', a changed folder inside a larger repo marks its heading instead of a row.
(ert-deftest overlook-repo-folder-in-repo-marks-the-heading ()
  (let* ((top (file-name-as-directory (file-truename (make-temp-file "overlook-repo" t))))
         (card (expand-file-name "projects/one/" top))
         (overlook-repo-folder-display 'mark)
         (overlook-repo--status (make-hash-table :test #'equal))
         (overlook-heading-mark-functions (list #'overlook-repo--heading-mark)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name ".git" top) t)
          (make-directory card t)
          (puthash card (list (float-time) "main" '("projects/one/n.md" " M" 2 0))
                   overlook-repo--status)
          (overlook-test-with-dashboard '(("one")) "one"
            (let ((overlook-project-root-function (lambda (_) card))
                  (overlook-worktree-functions (list #'overlook-repo--changed-rows)))
              (overlook--render)
              (goto-char (point-min))
              (should (search-forward "one*" nil t))
              (should-not (string-search "⎇" (buffer-string)))
              (should (member card overlook-repo--shown))
              (puthash card (list (float-time) "main") overlook-repo--status)
              (overlook--render)
              (should-not (string-search "one*" (buffer-string))))))
      (delete-directory top t))))

;; The Projects title carries what its mark functions return.
(ert-deftest overlook-projects-mark-follows-its-functions ()
  (let* ((dirty t)
         (overlook-projects-mark-functions (list (lambda () (and dirty "*")))))
    (overlook-test-with-dashboard '(("one")) "one"
      (overlook--render)
      (should (string-search "Projects*" (buffer-string)))
      (setq dirty nil)
      (overlook--render)
      (should-not (string-search "Projects*" (buffer-string))))))

(ert-deftest overlook-agent-courier-persona-icon-follows-its-backend ()
  (let ((overlook-agent-icons '(("claude" . "C") ("deepseek" . "D"))))
    (should (equal (overlook-agent-courier--persona-icon-name '(:engine "claude")) "claude"))
    (should (equal (overlook-agent-courier--persona-icon-name '(:engine "gptel" :backend "DeepSeek"))
                   "deepseek"))
    (should (equal (overlook-agent-courier--persona-icon-name '(:engine "gptel" :backend "Gemini"))
                   "gptel"))
    (should (equal (overlook-agent-courier--persona-icon-name '(:engine "claude, codex")) "claude"))))

(ert-deftest overlook-truncate-colors-the-ellipsis-like-the-text ()
  (let ((cut (overlook-truncate (propertize "a long title" 'face 'shadow) 6)))
    (should (equal (substring-no-properties cut) "a lon…"))
    (should (eq (get-text-property (1- (length cut)) 'face cut) 'shadow))))

(ert-deftest overlook-folded-section-ellipsis-takes-the-heading-face ()
  (with-temp-buffer
    (overlook-mode)
    (let ((inhibit-read-only t))
      (insert (propertize "todo (12)" 'face 'shadow) "\n"))
    (let ((overlay (make-overlay 9 10)))
      (overlay-put overlay 'magit-vis-indicator 'eoh)
      (overlay-put overlay 'after-string "…")
      (overlook--color-ellipses)
      (should (equal (get-text-property 0 'face (overlay-get overlay 'after-string))
                     '(shadow)))
      (let ((highlight (make-overlay 1 10)))
        (overlay-put highlight 'font-lock-face 'magit-section-highlight)
        (overlook--color-ellipses)
        (should (equal (get-text-property 0 'face (overlay-get overlay 'after-string))
                       '(magit-section-highlight shadow)))))))

;;; overlook-test.el ends here

(ert-deftest overlook-project-priority-before-recency ()
  (let ((overlook-project-priority-function
         (lambda (name) (if (member name '("active" "alpha" "beta")) 0 1)))
        (overlook-project-switch-times '(("waiting" . 100) ("active" . 1))))
    (should (equal (overlook-sort-projects '("waiting" "beta" "active" "current" "alpha") "current")
                   '("current" "active" "alpha" "beta" "waiting")))))

(ert-deftest overlook-project-order-held-until-leaving-dashboard ()
  (let ((overlook--project-order-snapshots nil)
        (dashboard (get-buffer-create overlook-buffer-name)))
    (save-window-excursion
      (switch-to-buffer dashboard)
      (should (equal (overlook-stable-project-order '("a" "b") 'open) '("a" "b")))
      (should (equal (overlook-stable-project-order '("b" "a" "c") 'open) '("a" "b" "c")))
      (should (equal (overlook-stable-project-order '("c" "b") 'open) '("b" "c")))
      (switch-to-buffer (get-buffer-create " *overlook-order-test*"))
      (overlook--order-selection-changed)
      (switch-to-buffer dashboard)
      (should (equal (overlook-stable-project-order '("c" "b") 'open) '("c" "b")))
      (kill-buffer " *overlook-order-test*"))))

(ert-deftest overlook-project-sort-computes-priority-once-per-project ()
  (let* ((calls (make-hash-table :test #'equal))
         (overlook-project-priority-function
          (lambda (name)
            (puthash name (1+ (gethash name calls 0)) calls)
            0)))
    (should (equal (overlook-sort-projects '("d" "c" "b" "a")) '("a" "b" "c" "d")))
    (dolist (name '("a" "b" "c" "d"))
      (should (= (gethash name calls) 1)))))

;; Agents to start are offered with the preferred ones first, the first by default.
(ert-deftest overlook-agent-names-put-preferred-first ()
  (let ((overlook-agent-preferred-names '("claude" "codex" "pi"))
        (overlook-agent-names-function (lambda () '("gemini" "pi" "claude" "x")))
        offered)
    (should (equal (overlook-agent-names) '("claude" "pi" "gemini" "x")))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt table &rest args)
                 (setq offered (list (funcall table "" nil 'metadata)
                                     (all-completions "" table)))
                 (nth 4 args))))
      (should (equal (overlook-agent-read-name) "claude"))
      (should (equal (alist-get 'display-sort-function (cdar offered)) 'identity))
      (should (equal (cadr offered) '("claude" "pi" "gemini" "x"))))))

(defun overlook-test--git-project ()
  "A temp repo with one commit on main, as a directory name."
  (let ((root (file-name-as-directory (file-truename (make-temp-file "overlook-wt" t)))))
    (let ((default-directory root))
      (call-process "git" nil nil nil "init" "-q" "-b" "main")
      (call-process "git" nil nil nil "-c" "user.name=t" "-c" "user.email=t@t"
                    "commit" "-q" "--allow-empty" "-m" "start"))
    root))

;; `w' on a task row starts the agent in a new worktree, its task left unsent.
(ert-deftest overlook-agent-worktree-starts-a-task-in-a-worktree ()
  (let* ((root (overlook-test--git-project))
         (overlook-worktree-setup-functions nil)
         (inserted nil) (started nil) (noted nil) (agent nil)
         (overlook-agent-start-function
          (lambda (name dir &rest _)
            (setq started (list name dir overlook-agent-starting-project))
            (setq agent (overlook-test--agent name))
            (with-current-buffer agent
              (setf (alist-get 'insert overlook-agent-identity)
                    (lambda (text) (setq inserted text))))
            agent))
         (overlook-agent-worktree-task-functions
          (list (lambda (item)
                  (pcase item
                    (`(todo . ,_)
                     (list :project "two" :branch "fix-it"
                           :prompt (lambda (dir) (concat "do it in " dir))
                           :started (lambda (branch) (setq noted branch)))))))))
    (unwind-protect
        (cl-letf (((symbol-function 'overlook-item-at-point) (lambda () '(todo "x")))
                  ((symbol-function 'overlook-project-root) (lambda (_) root))
                  ((symbol-function 'overlook-ensure-project) #'ignore)
                  ((symbol-function 'overlook-show-elsewhere) #'ignore)
                  ((symbol-function 'overlook-agent-read-name) (lambda () "codex"))
                  ((symbol-function 'completing-read)
                   (lambda (_prompt _table _pred _require initial &rest _) initial)))
          (overlook-agent-worktree-at-point)
          (let ((tree (overlook-worktree-path root "fix-it")))
            (should (equal started (list "codex" tree "two")))
            (should (equal inserted (concat "do it in " tree)))
            (should (equal noted "fix-it"))
            (should (equal (overlook-worktree-branch tree) "fix-it"))))
      (when agent (kill-buffer agent))
      (delete-directory root t))))

;; `a' starts another agent in the worktree of the row, else in the project's root.
(ert-deftest overlook-agent-worktree-adds-an-agent-to-the-row-checkout ()
  (let* ((root (overlook-test--git-project))
         (overlook-worktree-setup-functions nil)
         (tree (overlook-worktree-add root "fix"))
         (roots nil) (agents nil)
         (items nil)
         (overlook-agent-start-function
          (lambda (name dir &rest _)
            (push dir roots)
            (car (push (overlook-test--agent name) agents)))))
    (unwind-protect
        (cl-letf (((symbol-function 'overlook-agent-worktree--items) (lambda () items))
                  ((symbol-function 'overlook-project-root) (lambda (_) root))
                  ((symbol-function 'overlook-ensure-project) #'ignore)
                  ((symbol-function 'overlook-show-elsewhere) #'ignore)
                  ((symbol-function 'overlook-agent-read-name) (lambda () "claude")))
          (setq items (list (cons 'repo (concat tree "sub/")) (cons 'worktree tree)
                            (cons 'project "one")))
          (overlook-agent-worktree-agent-at-point)
          (setq items (list (cons 'repo root) (cons 'project "one")))
          (overlook-agent-worktree-agent-at-point)
          (should (equal roots (list root tree)))
          (setq items nil)
          (should-error (overlook-agent-worktree-agent-at-point) :type 'user-error))
      (mapc #'kill-buffer agents)
      (delete-directory root t))))

;; The Keys section lists the hints in order, keys aligned; none leaves it out.
(ert-deftest overlook-hints-section-lists-keys ()
  (let ((overlook-hints nil))
    (should-not (overlook--hints-section))
    (overlook-add-hint "w" "one")
    (overlook-add-hint "SPC a w" "two")
    (overlook-add-hint "w" "three")
    (should (equal overlook-hints '(("w" . "three") ("SPC a w" . "two"))))
    (let ((section (overlook--hints-section)))
      (should (equal (mapcar #'overlook-row-id (overlook-row-children section))
                     '((hint . "w") (hint . "SPC a w"))))
      (should (equal (plist-get (car (overlook-row-content (car (overlook-row-children section))))
                                :like)
                     '("w" "SPC a w"))))))

;; Picking the branch of the main checkout starts the agent there, making no worktree.
(ert-deftest overlook-agent-worktree-starts-in-main-for-its-branch ()
  (let* ((root (overlook-test--git-project))
         (started nil) (agent nil)
         (overlook-agent-start-function
          (lambda (_name dir &rest _) (setq started dir) (setq agent (overlook-test--agent "c")))))
    (unwind-protect
        (cl-letf (((symbol-function 'overlook-ensure-project) #'ignore)
                  ((symbol-function 'overlook-show-elsewhere) #'ignore)
                  ((symbol-function 'completing-read)
                   (lambda (_prompt table &rest _) (should (member "main" table)) "main")))
          (overlook-agent-worktree-start
           "one" root (overlook-agent-worktree-read-branch root) "claude")
          (should (equal started root))
          (should-not (overlook-worktree-list root)))
      (when agent (kill-buffer agent))
      (delete-directory root t))))

(ert-deftest overlook-agent-worktree-command-starts-its-agent ()
  (let* ((root (overlook-test--git-project))
         (default-directory root)
         (started nil) (agent nil)
         (overlook-agent-start-function
          (lambda (name dir &rest _)
            (setq started (list name dir) agent (overlook-test--agent "c")))))
    (unwind-protect
        (cl-letf (((symbol-function 'overlook-current-project) #'ignore)
                  ((symbol-function 'overlook-show-elsewhere) #'ignore)
                  ((symbol-function 'completing-read) (lambda (&rest _) "main")))
          (call-interactively (overlook-agent-worktree-command "codex"))
          (should (equal started (list "codex" root))))
      (when agent (kill-buffer agent))
      (delete-directory root t))))

(ert-deftest overlook-agent-worktree-command-starts-in-a-folder-without-git ()
  (let* ((root (file-name-as-directory (make-temp-file "overlook-empty" t)))
         (default-directory root)
         (started nil) (agent nil)
         (overlook-agent-start-function
          (lambda (name dir &rest _)
            (setq started (list name dir) agent (overlook-test--agent "c")))))
    (unwind-protect
        (cl-letf (((symbol-function 'overlook-current-project) #'ignore)
                  ((symbol-function 'overlook-show-elsewhere) #'ignore)
                  ((symbol-function 'completing-read)
                   (lambda (&rest _) (error "Asked for a branch"))))
          (call-interactively (overlook-agent-worktree-command "claude"))
          (should (equal started (list "claude" root))))
      (when agent (kill-buffer agent))
      (delete-directory root t))))

(ert-deftest overlook-agent-reference-quotes-lines ()
  (with-temp-buffer
    (insert "one\ntwo\nthree\n")
    (should (equal (overlook-agent-reference "f.md" 5 9) "f.md:2\n```\ntwo\n```\n"))
    (should (equal (overlook-agent-reference "f.md" 1 9) "f.md:1-2\n```\none\ntwo\n```\n"))))

(ert-deftest overlook-dashboard-keeps-its-width-when-a-main-window-is-quit ()
  ;; A main window reused by `display-buffer' gets its old width back on
  ;; quit; with a right side window closed in between, it shrinks.
  (let ((dashboard (generate-new-buffer "overlook-width-dashboard"))
        (main-buffer (generate-new-buffer "overlook-width-main"))
        (other (generate-new-buffer "overlook-width-other"))
        (right (generate-new-buffer "overlook-width-right"))
        (config (current-window-configuration)))
    (unwind-protect
        (progn
          (with-current-buffer dashboard (overlook-mode))
          (delete-other-windows)
          (switch-to-buffer main-buffer)
          (let* ((main (selected-window))
                 (left (display-buffer-in-side-window
                        dashboard '((side . left) (window-width . 15))))
                 (width (window-total-width left)))
            (should (= width 15))
            (display-buffer-in-side-window right '((side . right) (window-width . 15)))
            (window--display-buffer other main 'reuse nil)
            (delete-window (get-buffer-window right))
            (quit-window nil main)
            (should (eq (window-buffer main) main-buffer))
            (should (= (window-total-width left) width))))
      (set-window-configuration config)
      (mapc #'kill-buffer (list dashboard main-buffer other right)))))
