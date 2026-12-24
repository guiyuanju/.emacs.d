;;; overlook-process-cli.el --- The programs of a project, from a shell -*- lexical-binding: t; -*-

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

;; What bin/overlook runs in Emacs, so that an agent, or any script,
;; starts its long-running programs where the user sees them: in a
;; buffer of the project, listed on the dashboard, outliving the
;; agent's turn, readable and stoppable by the user and other agents.
;;
;; Waiting happens in bin/overlook, which asks `state' again and again:
;; Emacs never blocks on a program.

;;; Code:

(require 'json)
(require 'overlook-process)

(declare-function overlook-service-buffer "overlook-service")
(declare-function overlook-courier-agent "overlook-courier")
(declare-function overlook-courier-agent-buffer "overlook-courier")
(declare-function overlook-agent-project "overlook-agent-core")

(define-error 'overlook-process-cli-error "overlook")

(defvar overlook-process-cli--environment nil
  "The caller's environment, for the commands `overlook run' starts.")

(defconst overlook-process-cli--private-variables
  '("COURIER_ID" "TERM" "TERMCAP" "COLUMNS" "LINES" "INSIDE_EMACS")
  "Variables of the caller's environment a program it starts does not get.
COURIER_ID would let the program speak as the agent; the rest describe
the caller's terminal.")

(defun overlook-process-cli--fail (code format-string &rest args)
  "Stop with exit CODE and the message FORMAT-STRING makes of ARGS."
  (signal 'overlook-process-cli-error (list code (apply #'format format-string args))))

(defconst overlook-process-cli--usage
  "Usage: overlook run [--label L] [--cwd DIR] [--wait] [--for DUR] -- CMD... \
| ps [--all] [--json] | capture NAME [--tail N] | send [--raw] NAME TEXT \
| key NAME KEY... | wait NAME [--for DUR] | stop NAME | kill NAME")

(defun overlook-process-cli--parse (args valued flags)
  "ARGS split into (OPTIONS . POSITIONAL), OPTIONS keyed by interned names.
VALUED are the options taking a value, FLAGS those taking none.  An
argument after \"--\" is positional, however it starts."
  (let ((options nil) (positional nil))
    (while args
      (let ((arg (pop args)))
        (cond ((equal arg "--") (setq positional (append (reverse args) positional) args nil))
              ((member arg valued)
               (unless args (overlook-process-cli--fail 2 "%s needs a value" arg))
               (push (cons (intern arg) (pop args)) options))
              ((member arg flags) (push (cons (intern arg) t) options))
              ((and (string-prefix-p "-" arg) (> (length arg) 1))
               (overlook-process-cli--fail 2 "Unknown option %s\n%s" arg overlook-process-cli--usage))
              (t (push arg positional)))))
    (cons options (nreverse positional))))

(defun overlook-process-cli--project (from directory)
  "The project of agent FROM, else that of an agent in DIRECTORY, or nil."
  (or (when-let* ((from)
                  ((fboundp 'overlook-service-buffer))
                  (buffer (overlook-service-buffer from)))
        (overlook-agent-project buffer))
      (when-let* ((from)
                  ((fboundp 'overlook-courier-agent))
                  (agent (overlook-courier-agent from))
                  (buffer (overlook-courier-agent-buffer agent))
                  ((buffer-live-p buffer)))
        (overlook-agent-project buffer))
      (overlook-agent-project-at directory)))

(defun overlook-process-cli--describe (buffer)
  "A line naming program BUFFER, for lists of candidates."
  (format "%s  %s  %s" (overlook-process-get buffer 'label)
          (or (overlook-process-get buffer 'project) "-") (buffer-name buffer)))

(defun overlook-process-cli--target (name project)
  "The program NAME means: its buffer's name, else its label.
A label is looked up in the project PROJECT returns first, then everywhere;
PROJECT is called only for a label."
  (let ((labeled nil))
    (or (seq-find (lambda (buffer)
                    (when (equal (overlook-process-get buffer 'label) name)
                      (push buffer labeled))
                    (equal (buffer-name buffer) name))
                  (overlook-process-buffers))
        (let* ((own (funcall project))
               (found (or (seq-filter (lambda (buffer)
                                        (equal (overlook-process-get buffer 'project) own))
                                      labeled)
                          labeled)))
          (pcase found
            ('nil (overlook-process-cli--fail 3 "No program %s; `overlook ps --all' lists them" name))
            (`(,buffer) buffer)
            (_ (overlook-process-cli--fail
                3 "Program %s is ambiguous; name one by its id:\n%s" name
                (mapconcat #'overlook-process-cli--describe found "\n"))))))))

(defun overlook-process-cli--status (buffer)
  "Program BUFFER's status as one word."
  (cond ((overlook-process-running-p buffer) "running")
        ((buffer-local-value 'overlook-process-exited buffer) "exited")
        ((buffer-local-value 'overlook-process-exit buffer) "finished")
        (t "idle")))

(defun overlook-process-cli--fields (buffer)
  "Program BUFFER as an alist, for `ps --json'."
  `((id . ,(buffer-name buffer))
    (label . ,(overlook-process-get buffer 'label))
    (project . ,(overlook-process-get buffer 'project))
    (directory . ,(overlook-process-get buffer 'root))
    (status . ,(overlook-process-cli--status buffer))
    (exit . ,(buffer-local-value 'overlook-process-exit buffer))
    (seconds . ,(when-let* ((seconds (overlook-process-seconds buffer))) (round seconds)))
    (command . ,(overlook-process--brief buffer))))

(defun overlook-process-cli--line (buffer)
  "Program BUFFER on one line, for `ps'."
  (let-alist (overlook-process-cli--fields buffer)
    (string-join (delq nil (list .label
                                 (concat .status (if .exit (format " %d" .exit) ""))
                                 (overlook-process-duration buffer)
                                 (or .project "-")
                                 .id
                                 .command))
                 "  ")))

(defconst overlook-process-cli--keys
  '(("enter" . "\r") ("return" . "\r") ("tab" . "\t") ("esc" . "\e") ("escape" . "\e")
    ("backspace" . "\177") ("space" . " ")
    ("up" . "\e[A") ("down" . "\e[B") ("right" . "\e[C") ("left" . "\e[D"))
  "What each named key sends to a terminal.")

(defun overlook-process-cli--key (key)
  "The bytes KEY, like enter or ctrl+c, sends to a terminal."
  (let ((key (downcase key)))
    (cond ((cdr (assoc key overlook-process-cli--keys)))
          ((string-match "\\`ctrl\\+\\([a-z@\\[\\\\]\\)\\'" key)
           (string (logand (aref (upcase (match-string 1 key)) 0) 31)))
          (t (overlook-process-cli--fail
              2 "Unknown key %s: use enter, tab, esc, backspace, space, up, down, left, right or ctrl+LETTER"
              key)))))

(defun overlook-process-cli--command (args)
  "ARGS as one shell command: a single one as written, several quoted."
  (pcase args
    ('nil (overlook-process-cli--fail 2 "No command to run\n%s" overlook-process-cli--usage))
    (`(,command) command)
    (_ (mapconcat #'shell-quote-argument args " "))))

(defun overlook-process-cli--run (from directory args)
  "Do `overlook run' with ARGS for agent FROM in DIRECTORY.
Returns (TEXT . ID)."
  (pcase-let* ((`(,options . ,positional) (overlook-process-cli--parse args '("--label" "--cwd") nil))
               (command (overlook-process-cli--command positional))
               (directory (expand-file-name (or (alist-get '--cwd options) directory)))
               (_ (unless (file-directory-p directory)
                    (overlook-process-cli--fail 1 "No folder %s" directory)))
               (`(,buffer . ,started)
                (condition-case err
                    (let ((process-environment (or overlook-process-cli--environment
                                                   process-environment)))
                      (overlook-process-run command (alist-get '--label options) directory
                                            (or (overlook-process-cli--project from directory) 'none)))
                  (overlook-process-busy
                   (overlook-process-cli--fail
                    3 "%s; give another --label, or stop it first with `overlook stop %s'"
                    (nth 2 err) (overlook-process-get (nth 1 err) 'label)))))
               (label (overlook-process-get buffer 'label)))
    (cons (if started
              (format "Started %s as %s in %s.  `overlook capture %s' reads its output."
                      label (buffer-name buffer) (abbreviate-file-name directory) label)
            (format "%s is running already as %s, so it was left alone: %s"
                    label (buffer-name buffer) (overlook-process--brief buffer)))
          (buffer-name buffer))))

(defun overlook-process-cli--ps (project args)
  "Do `overlook ps' with ARGS for the caller in PROJECT, or in none."
  (pcase-let* ((`(,options . ,positional) (overlook-process-cli--parse args nil '("--all" "--json")))
               (every (or (alist-get '--all options) (null project)))
               (buffers (overlook-process-buffers
                         (lambda (buffer)
                           (or every (equal (overlook-process-get buffer 'project) project))))))
    (when positional (overlook-process-cli--fail 2 "%s" overlook-process-cli--usage))
    (cond ((alist-get '--json options)
           (json-encode (vconcat (mapcar #'overlook-process-cli--fields buffers))))
          (buffers (mapconcat #'overlook-process-cli--line buffers "\n"))
          (every "No programs.")
          (t (format "No programs in project %s; `overlook ps --all' lists every project's." project)))))

(defun overlook-process-cli-dispatch (from directory command args)
  "Do COMMAND with ARGS for agent FROM, or nil, in DIRECTORY.
Returns TEXT, or (TEXT . ID) naming the program it is about."
  (let* ((project (let ((known nil) (value nil))
                    (lambda ()
                      (unless known
                        (setq value (overlook-process-cli--project from directory) known t))
                      value)))
         (target (lambda (name) (overlook-process-cli--target name project))))
    (pcase (cons command args)
      (`("run" . ,rest) (overlook-process-cli--run from directory rest))
      (`("ps" . ,rest) (overlook-process-cli--ps (funcall project) rest))
      (`("capture" . ,rest)
       (pcase-let* ((`(,options . ,positional) (overlook-process-cli--parse rest '("--tail") nil))
                    (tail (alist-get '--tail options "100")))
         (unless (and (= (length positional) 1) (string-match-p "\\`[0-9]+\\'" tail))
           (overlook-process-cli--fail 2 "Usage: overlook capture NAME [--tail N]"))
         (overlook-process-text (funcall target (car positional))
                                (let ((n (string-to-number tail))) (and (> n 0) n)))))
      (`("send" . ,rest)
       (pcase-let ((`(,options . ,positional) (overlook-process-cli--parse rest nil '("--raw"))))
         (unless (= (length positional) 2)
           (overlook-process-cli--fail 2 "Usage: overlook send [--raw] NAME TEXT"))
         (let ((buffer (funcall target (car positional))))
           (overlook-process-send buffer (concat (cadr positional)
                                                 (if (alist-get '--raw options) "" "\r")))
           (format "Sent to %s." (buffer-name buffer)))))
      (`("key" ,name . ,keys)
       (unless keys (overlook-process-cli--fail 2 "Usage: overlook key NAME KEY..."))
       (let ((bytes (mapconcat #'overlook-process-cli--key keys ""))
             (buffer (funcall target name)))
         (overlook-process-send buffer bytes)
         (format "Sent %s to %s." (string-join keys " ") (buffer-name buffer))))
      (`(,(and verb (or "stop" "kill" "state")) ,name)
       (let ((buffer (funcall target name)))
         (pcase verb
           ("stop" (overlook-process-interrupt buffer)
            (format "Interrupted %s." (buffer-name buffer)))
           ("kill" (prog1 (format "Killed %s." (buffer-name buffer))
                     (overlook-process-kill buffer)))
           ("state" (cons (if (overlook-process-running-p buffer)
                              "running"
                            (format "exit %d" (or (buffer-local-value 'overlook-process-exit buffer) 0)))
                          (buffer-name buffer))))))
      (_ (overlook-process-cli--fail 2 "%s" overlook-process-cli--usage)))))

(defun overlook-process-cli--environment (variables)
  "The caller's VARIABLES, NUL separated, less the private ones; nil if none."
  (seq-remove (lambda (entry)
                (member (car (split-string entry "=")) overlook-process-cli--private-variables))
              (split-string variables "\0" t)))

(defun overlook-process-cli (output from directory environment command &rest args)
  "Do COMMAND with ARGS for agent FROM in DIRECTORY, writing to file OUTPUT.
ENVIRONMENT is the caller's, for what `overlook run' starts.  Called
by bin/overlook, which encodes every argument but OUTPUT with base64.
OUTPUT's first line is the exit code, then a tab and the id of the
program it is about, if any; the rest is what to print."
  (let ((result
         (condition-case err
             (let* ((decode (lambda (arg) (decode-coding-string (base64-decode-string arg) 'utf-8)))
                    (from (let ((id (funcall decode from))) (and (not (string-empty-p id)) id)))
                    (directory (file-name-as-directory (funcall decode directory)))
                    (overlook-process-cli--environment
                     (overlook-process-cli--environment (funcall decode environment)))
                    (value (let ((default-directory directory))
                             (overlook-process-cli-dispatch
                              from directory (funcall decode command) (mapcar decode args)))))
               (list 0 (if (consp value) (car value) value) (and (consp value) (cdr value))))
           (overlook-process-cli-error (list (nth 1 err) (concat "error: " (nth 2 err)) nil))
           (error (list 1 (concat "error: " (error-message-string err)) nil)))))
    (with-temp-file output
      (set-buffer-file-coding-system 'utf-8)
      (insert (format "%d\t%s\n%s\n" (nth 0 result) (or (nth 2 result) "") (nth 1 result))))
    (zerop (nth 0 result))))

(provide 'overlook-process-cli)
;;; overlook-process-cli.el ends here
