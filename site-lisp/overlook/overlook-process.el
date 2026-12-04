;;; overlook-process.el --- Long-running programs on the dashboard -*- lexical-binding: t; -*-

;; Copyright (C) 2026 guiyuanju

;; Author: guiyuanju <guiyuanjune@outlook.com>
;; URL: https://github.com/guiyuanju/overlook
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Lists the programs running in a project's buffers, such as a dev
;; server, a test watcher, a build or a shell, under the project with
;; the agents, and tells which need you: a command that finished or
;; failed unseen, or a terminal that rang its bell.
;;
;; A frontend registers each buffer with `overlook-process-register'
;; and reports what its program does with `overlook-process-report'.
;; Compilation buffers, `M-x compile' and those like it, are tracked
;; here; overlook-process-ghostel.el tracks ghostel terminals.

;;; Code:

(require 'cl-lib)
(require 'overlook)
(require 'overlook-agent-core)

;;; State

;; Permanent: a compilation buffer switches major mode once it finishes.
(defvar-local overlook-process-identity nil
  "Alist describing the program in this buffer, set by its frontend.
Keys: `label' its name on the dashboard; `brief' a string, or a
function returning one, on what it runs; `root' its directory;
`project' the project it belongs to; `interrupt' a function
interrupting it; `send' a function of a string typing it into it;
`restart' a function running it again.  Functions run in the buffer.")
(put 'overlook-process-identity 'permanent-local t)

(defvar-local overlook-process-status 'idle
  "One of `working', `done' or `idle'.
`done' means a command finished unseen.")
(put 'overlook-process-status 'permanent-local t)

;; Apart from the status: a program ringing while it runs still runs.
(defvar-local overlook-process-bell nil
  "Non-nil when the terminal rang its bell unseen.")
(put 'overlook-process-bell 'permanent-local t)

(defvar-local overlook-process-exit nil
  "Exit status of the latest command, or nil while it runs or before one ran.")
(put 'overlook-process-exit 'permanent-local t)

(defvar-local overlook-process-run nil
  "Times the latest command started and finished, as (START . END).")
(put 'overlook-process-run 'permanent-local t)

(defvar-local overlook-process-exited nil
  "Non-nil once the buffer's program itself has exited.")
(put 'overlook-process-exited 'permanent-local t)

(defun overlook-process-p (buffer)
  "Non-nil when BUFFER is a live buffer registered as a program."
  (and (buffer-live-p buffer)
       (buffer-local-value 'overlook-process-identity buffer)
       t))

(defun overlook-process-get (buffer key)
  "Entry KEY of program BUFFER's identity."
  (alist-get key (buffer-local-value 'overlook-process-identity buffer)))

(defun overlook-process-buffers (&optional pred)
  "Live program buffers, restricted to those satisfying PRED when given."
  (let* ((collect (lambda () (seq-filter #'overlook-process-p (buffer-list))))
         (buffers (if overlook-model-cache
                      (car (with-memoization
                               (gethash 'overlook-process-buffers overlook-model-cache)
                             (list (funcall collect))))
                    (funcall collect))))
    (seq-filter (lambda (buffer)
                  (and (buffer-live-p buffer)
                       (or (null pred) (funcall pred buffer))))
                buffers)))

(defun overlook-process-project (buffer)
  "The project program BUFFER belongs to, while it is open."
  (car (member (overlook-process-get buffer 'project) (overlook-projects))))

(defun overlook-process--changed ()
  "Tell the views a program changed."
  (overlook-refresh))

(defvar overlook-process-starting-project nil
  "Project the program being started belongs to.
Nil works it out from its folder; `none' puts it in no project.")

(defun overlook-process--project-for (project root)
  "The project of a program in ROOT, given PROJECT as `overlook-process-run' takes.
With PROJECT nil, that is the one an agent there would belong to, else
the current one."
  (pcase project
    ('none nil)
    ('nil (or (overlook-agent-project-at root) (overlook-current-project)))
    (_ project)))

(defun overlook-process-register (buffer identity)
  "Track BUFFER as a program described by IDENTITY.
See `overlook-process-identity'.  Without a `project', it belongs to
`overlook-process-starting-project', else to the project of its `root'
as `overlook-process--project-for' finds it."
  (with-current-buffer buffer
    (let ((root (file-name-as-directory
                 (expand-file-name (or (alist-get 'root identity) default-directory)))))
      (setf (alist-get 'root identity) root)
      (unless (assq 'project identity)
        (setf (alist-get 'project identity)
              (overlook-process--project-for overlook-process-starting-project root)))
      (setq overlook-process-identity identity)
      (when-let* ((project (alist-get 'project identity)))
        (overlook-add-to-project project buffer))
      (add-hook 'kill-buffer-hook #'overlook-process--killed nil t)))
  (overlook-process--changed))

(defun overlook-process--killed ()
  "Redraw once the program buffer being killed is gone."
  (run-at-time 0 nil #'overlook-process--changed))
;; Kept when the buffer changes major mode, as compilations do on each run.
(put 'overlook-process--killed 'permanent-local-hook t)

;;; Status

(defun overlook-process-report (buffer event &optional exit)
  "Update program BUFFER for EVENT, with EXIT status for the last two.
EVENT is `started' when a command starts, `bell' when the terminal rings,
`finished' when a command finishes and `exited' when the program
itself exits."
  (when (overlook-process-p buffer)
    (with-current-buffer buffer
      (pcase event
        ('started
         (setq overlook-process-run (list (float-time))
               overlook-process-exit nil
               overlook-process-exited nil
               overlook-process-status 'working))
        ('bell
         (unless (or overlook-process-bell (overlook-agent--seen-p))
           (setq overlook-process-bell t)))
        ((or 'finished 'exited)
         (when (and overlook-process-run (null (cdr overlook-process-run)))
           (setcdr overlook-process-run (float-time)))
         (setq overlook-process-exit exit
               overlook-process-exited (or overlook-process-exited (eq event 'exited))
               overlook-process-status (if (overlook-agent--seen-p) 'idle 'done))))
      (overlook-process--changed))))

(defun overlook-process--acknowledge (&rest _)
  "Clear a bell, and reset `done', once the program shows in the selected window."
  (let ((buffer (window-buffer (selected-window))))
    (when (and (overlook-process-p buffer)
               (or (buffer-local-value 'overlook-process-bell buffer)
                   (eq (buffer-local-value 'overlook-process-status buffer) 'done))
               (funcall overlook-agent--focused-function))
      (with-current-buffer buffer
        (setq overlook-process-bell nil)
        (when (eq overlook-process-status 'done)
          (setq overlook-process-status 'idle))
        (overlook-process--changed)))))

(defun overlook-process-failed-p (buffer)
  "Non-nil when program BUFFER's latest command exited with a non-zero status."
  (let ((exit (buffer-local-value 'overlook-process-exit buffer)))
    (and exit (/= exit 0))))

(defun overlook-process-seconds (buffer)
  "How many seconds program BUFFER's latest command has run, or ran; or nil."
  (pcase (buffer-local-value 'overlook-process-run buffer)
    (`(,start . ,end) (- (or end (float-time)) start))))

(defun overlook-process-duration (buffer)
  "How long program BUFFER's latest command has run, or ran, once past a minute."
  (when-let* ((seconds (overlook-process-seconds buffer))
              ((>= seconds 60)))
    (overlook-format-duration seconds)))

(defun overlook-process-running-p (buffer)
  "Non-nil while the program in BUFFER is running a command."
  (eq (buffer-local-value 'overlook-process-status buffer) 'working))

(defun overlook-process-live-p (buffer)
  "Non-nil while BUFFER runs a command or holds a live process.
A shell between commands is live but not running."
  (or (overlook-process-running-p buffer)
      (process-live-p (get-buffer-process buffer))))

;;; Actions

(defun overlook-process-visit (buffer)
  "Switch to program BUFFER's project and show it there."
  (unless (buffer-live-p buffer) (user-error "Buffer is gone"))
  (overlook-show-elsewhere (or (overlook-process-project buffer) (overlook-orphan-project))
                           (lambda () (pop-to-buffer buffer '((display-buffer-reuse-window
                                                               display-buffer-same-window))))))

(defun overlook-process--call (buffer key what &rest args)
  "Call the function KEY of program BUFFER's identity with ARGS, in BUFFER.
Without one, signal that BUFFER cannot do WHAT."
  (with-current-buffer buffer
    (apply (or (overlook-process-get buffer key)
               (user-error "%s cannot %s" (buffer-name buffer) what))
           args)))

(defun overlook-process-interrupt (buffer)
  "Interrupt the program in BUFFER."
  (overlook-process--call buffer 'interrupt "be interrupted"))

(defun overlook-process-restart (buffer)
  "Run the program in BUFFER again."
  (overlook-process--call buffer 'restart "be restarted"))

(defun overlook-process-send (buffer string)
  "Send STRING to the program in BUFFER, as typed."
  (overlook-process--call buffer 'send "take input" string))

(defun overlook-process-kill (buffer)
  "Kill program BUFFER without asking again."
  (let ((kill-buffer-query-functions nil))
    (kill-buffer buffer)))

;;; Rows

(defun overlook-process--shown-status (buffer)
  "The status program BUFFER shows as, a key of `overlook-agent-status-glyphs'.
A bell shows as waiting, and a command that failed unseen as failed."
  (let ((status (buffer-local-value 'overlook-process-status buffer)))
    (cond ((buffer-local-value 'overlook-process-bell buffer) 'waiting)
          ((and (eq status 'done) (overlook-process-failed-p buffer)) 'failed)
          (t status))))

(defun overlook-process--brief (buffer)
  "What program BUFFER runs, on one line, or nil."
  (let ((brief (overlook-process-get buffer 'brief)))
    (when-let* ((text (if (functionp brief)
                          (with-current-buffer buffer (ignore-errors (funcall brief)))
                        brief))
                ((not (string-empty-p text))))
      (car (split-string text "\n")))))

(defun overlook-process--meta (buffer)
  "The exit status or run time of program BUFFER, at the right edge, or nil."
  (let ((duration (overlook-process-duration buffer)))
    (cond ((overlook-process-failed-p buffer)
           (overlook-align-right (propertize (format "exit %d" (buffer-local-value
                                                                'overlook-process-exit buffer))
                                             'face 'error)
                                 1))
          (duration (overlook-align-right (propertize duration 'face 'shadow) 1)))))

(defun overlook-process--row (buffer)
  "The dashboard row of program BUFFER."
  (let* ((status (overlook-process--shown-status buffer))
         (glyph (alist-get status overlook-agent-status-glyphs))
         (brief (overlook-process--brief buffer))
         (exited (buffer-local-value 'overlook-process-exited buffer))
         (attention (memq status '(waiting failed done))))
    (overlook-row
     :id (cons 'process buffer)
     :content (list (overlook-glyph-cell
                     (propertize (car glyph) 'face (overlook-agent-status-face status)))
                    (or (overlook-process-get buffer 'label) (buffer-name buffer))
                    (if exited (propertize " exited" 'face 'shadow) "")
                    (and brief (list :fit brief :face 'shadow :before "  " :reserve 8))
                    (overlook-process--meta buffer))
     :attention (and attention t)
     :face (pcase status
             ((or 'waiting 'failed) 'overlook-agent-waiting)
             ('done 'overlook-agent-done))
     :dim (and exited (not attention))
     :action (lambda () (overlook-process-visit buffer))
     :help (concat (buffer-name buffer) (if brief (concat "\n" brief) ""))
     :commands (append
                (and (overlook-process-get buffer 'interrupt)
                     (not exited)
                     (list (list :name "interrupt" :label "Interrupt"
                                 :run (lambda () (overlook-process-interrupt buffer)))))
                (and (overlook-process-get buffer 'restart)
                     (list (list :name "restart" :label "Restart"
                                 :run (lambda () (overlook-process-restart buffer)))))
                (list (list :name "kill" :label "Kill"
                            :confirm (format "Kill %s? " (buffer-name buffer))
                            :run (lambda () (overlook-process-kill buffer))))))))

(defun overlook-process--rows (project &optional dir)
  "Rows of the programs under PROJECT working in worktree DIR.
Without DIR, those in none of PROJECT's worktrees.  Under
`overlook-orphans-project', those of no project follow."
  (let* ((open (overlook-projects))
         (orphans (equal project (overlook-orphans-project)))
         (worktrees (if dir (list dir) (overlook-worktrees project))))
    (mapcar #'overlook-process--row
            (overlook-process-buffers
             (lambda (buffer)
               (let ((own (car (member (overlook-process-get buffer 'project) open))))
                 (and (or (equal own project) (and orphans (null own)))
                      (equal (overlook-worktree-of (overlook-process-get buffer 'root) worktrees)
                             dir))))))))

(defun overlook-process--delete (item)
  "Kill the program ITEM stands for, once confirmed."
  (pcase item
    (`(process . ,buffer)
     (when (yes-or-no-p (format "Kill %s? " (buffer-name buffer)))
       (overlook-process-kill buffer))
     t)))

(defun overlook-process--kill-entries (pred)
  "The programs satisfying PRED, each with a function killing it."
  (mapcar (lambda (buffer)
            (cons (format "program %s" (buffer-name buffer))
                  (lambda () (overlook-process-kill buffer))))
          (overlook-process-buffers pred)))

(defun overlook-process--in-folder (dir)
  "The programs working in folder DIR, with functions killing them."
  (overlook-process--kill-entries
   (lambda (buffer) (file-in-directory-p (overlook-process-get buffer 'root) dir))))

(defun overlook-process--in-project (name)
  "The programs running in project NAME, with functions killing them."
  (overlook-process--kill-entries
   (lambda (buffer) (and (overlook-process-running-p buffer)
                         (equal (overlook-process-project buffer) name)))))

(defvar overlook-process--durations nil
  "Run times as last drawn, to redraw when one ticks over.")

(defun overlook-process--tick ()
  "Redraw when a running command's run time ticks over."
  (let ((durations (mapcar #'overlook-process-duration
                           (overlook-process-buffers #'overlook-process-running-p))))
    (unless (equal durations overlook-process--durations)
      (setq overlook-process--durations durations)
      (overlook-refresh))))

;;; Compilation buffers

(defvar-local overlook-process--compilation nil
  "The process of the latest compilation in this buffer.")
(put 'overlook-process--compilation 'permanent-local t)

(defun overlook-process--compilation-started (process)
  "Track the compilation PROCESS just started, unless it is a search.
Every buffer `compilation-start' makes keeps its `compilation-arguments',
those of terminals like ghostel-compile too."
  (let ((buffer (process-buffer process)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (when (and (local-variable-p 'compilation-arguments)
                   (not (derived-mode-p 'grep-mode)))
          (setq overlook-process--compilation process)
          (unless overlook-process-identity
            (overlook-process-register
             buffer
             `((label . ,(string-trim (buffer-name) "\\*" "\\*"))
               (brief . ,(lambda () (car compilation-arguments)))
               (interrupt . ,(lambda ()
                               (when (process-live-p overlook-process--compilation)
                                 (interrupt-process overlook-process--compilation))))
               (send . ,(lambda (string)
                          (unless (process-live-p overlook-process--compilation)
                            (user-error "%s is not running" (buffer-name)))
                          (process-send-string overlook-process--compilation string)))
               (restart . recompile))))
          (overlook-process-report buffer 'started))))))

(defun overlook-process--compilation-finished (buffer _message)
  "Report the compilation in BUFFER as finished, with its exit status."
  (when (overlook-process-p buffer)
    (let ((process (buffer-local-value 'overlook-process--compilation buffer)))
      (overlook-process-report buffer 'finished (overlook-process-exit-status process)))))

(defun overlook-process-exit-status (process)
  "The exit status of dead PROCESS as a shell gives it, or nil.
Killed by a signal, that is 128 plus the signal's number."
  (pcase (and process (process-status process))
    ('exit (process-exit-status process))
    ('signal (+ 128 (process-exit-status process)))))

;;; Running commands

(defvar overlook-process-run-function #'overlook-process-run-compilation
  "Function of COMMAND, a buffer NAME and a DIRECTORY running COMMAND there.
It returns the buffer, which takes input while COMMAND runs, and must
neither show it nor ask anything.  The buffer may hold an earlier
command that finished; it is reused.")

(defun overlook-process-run-compilation (command name directory)
  "Run COMMAND in a comint compilation buffer NAME in DIRECTORY."
  (let ((default-directory directory)
        (display-buffer-overriding-action '(display-buffer-no-window (allow-no-window . t))))
    (compilation-start command t (lambda (_) name))))

(defun overlook-process-label-of (command)
  "The default label of shell COMMAND: the name of the program it starts."
  (let ((words (split-string-shell-command command)))
    (while (and words (string-match-p "\\`[A-Za-z_][A-Za-z0-9_]*=" (car words)))
      (pop words))
    (if words (file-name-nondirectory (car words)) "command")))

(defun overlook-process-find (label project)
  "The program labeled LABEL in PROJECT, or nil."
  (car (overlook-process-buffers
        (lambda (buffer)
          (and (equal (overlook-process-get buffer 'label) label)
               (equal (overlook-process-get buffer 'project) project))))))

(define-error 'overlook-process-busy "Another command runs under that label")

(defun overlook-process-run (command &optional label directory project)
  "Run shell COMMAND as the program LABEL of PROJECT, in DIRECTORY.
LABEL defaults to the program COMMAND starts, DIRECTORY to
`default-directory' and PROJECT to the one `overlook-process--project-for'
finds; `none' is no project.  When that program runs COMMAND already
it is left alone; when it runs another command, or holds a live
process such as a shell, signal `overlook-process-busy' with its buffer.
Returns (BUFFER . STARTED), STARTED nil when it was running."
  (let* ((directory (file-name-as-directory (expand-file-name (or directory default-directory))))
         (project (overlook-process--project-for project directory))
         (label (or label (overlook-process-label-of command)))
         (existing (overlook-process-find label project))
         (running (and existing (overlook-process-live-p existing)
                       (overlook-process--brief existing))))
    (cond
     ((and running (overlook-process-running-p existing) (equal running command))
      (cons existing nil))
     ((and existing (overlook-process-live-p existing))
      (signal 'overlook-process-busy
              (list existing (format "%s runs %s already, as %s"
                                     label (or running "a program") (buffer-name existing)))))
     (t
      (let* ((name (or (and existing (buffer-name existing))
                       (generate-new-buffer-name
                        (format "*%s%s*" (if project (concat project ": ") "") label))))
             (buffer (let ((overlook-process-starting-project (or project 'none)))
                       (funcall overlook-process-run-function command name directory))))
        (with-current-buffer buffer
          (if overlook-process-identity
              (setf (alist-get 'root overlook-process-identity) directory)
            (overlook-process-register buffer `((root . ,directory) (project . ,project))))
          (setf (alist-get 'label overlook-process-identity) label))
        (overlook-process--changed)
        (cons buffer t))))))

(defvar overlook-process-text-functions nil
  "Functions returning all a program shows, or nil to leave it to others.
Called in its buffer, for a terminal whose buffer holds only what was
last drawn, as one not shown is not redrawn.  Without one, the buffer's
text.")

(defun overlook-process--tail (text lines)
  "The last LINES lines of TEXT, trailing blank ones left out; all with LINES nil.
Only the lines kept are copied."
  (let* ((text (string-trim-right text))
         (start (length text)))
    (when lines
      (while (and start (> lines 0))
        (setq start (cl-position ?\n text :end start :from-end t)
              lines (1- lines))))
    (if (and lines start) (substring text (1+ start)) text)))

(defun overlook-process-text (buffer &optional lines)
  "What program BUFFER shows, its last LINES lines when given."
  (with-current-buffer buffer
    (overlook-process--tail
     (or (run-hook-with-args-until-success 'overlook-process-text-functions)
         (buffer-substring-no-properties
          (if lines
              (save-excursion
                (goto-char (point-max))
                (skip-chars-backward " \t\n")
                (forward-line (- 1 lines))
                (line-beginning-position))
            (point-min))
          (point-max)))
     lines)))

;;;###autoload
(define-minor-mode overlook-process-mode
  "List the programs running in each project on the dashboard."
  :global t
  :group 'overlook
  (overlook-toggle-hooks
   overlook-process-mode
   '((overlook-worktree-functions overlook-process--rows 25)
     (overlook-delete-functions overlook-process--delete)
     (overlook-folder-contents-functions overlook-process--in-folder)
     (overlook-project-contents-functions overlook-process--in-project)
     (overlook-tick-hook overlook-process--tick)
     (window-selection-change-functions overlook-process--acknowledge)
     (window-buffer-change-functions overlook-process--acknowledge)
     (compilation-start-hook overlook-process--compilation-started)
     (compilation-finish-functions overlook-process--compilation-finished)))
  (if overlook-process-mode
      (add-function :after after-focus-change-function #'overlook-process--acknowledge)
    (remove-function after-focus-change-function #'overlook-process--acknowledge))
  (overlook-refresh))

(provide 'overlook-process)
;;; overlook-process.el ends here
