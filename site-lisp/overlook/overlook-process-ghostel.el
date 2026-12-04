;;; overlook-process-ghostel.el --- Ghostel terminals on the dashboard -*- lexical-binding: t; -*-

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

;; Lists ghostel terminals as programs of `overlook-process-mode'.  A
;; shell's commands are seen through its OSC 133 shell integration;
;; a program run with `ghostel-exec' counts as one command lasting
;; until it exits.  Ghostel is not a dependency: these hooks only run
;; once it is loaded.

;;; Code:

(require 'overlook-process)

(defvar ghostel-identity)
(defvar ghostel-title)
(defvar ghostel--process)
(defvar ghostel--term)
(defvar ghostel--event-buf)
(defvar ghostel-compile--command)
(defvar ghostel-pre-spawn-hook)
(defvar ghostel-command-start-functions)
(defvar ghostel-command-finish-functions)
(defvar ghostel-exit-functions)
(declare-function ghostel-exec "ghostel")
(declare-function ghostel-send-C-c "ghostel")
(declare-function ghostel--events-filter "ghostel")
(declare-function ghostel--send-string "ghostel")
(declare-function ghostel--copy-all-text "ghostel-module")
(declare-function ghostel-compile--start "ghostel-compile")
(defvar compilation-ask-about-save)
(defvar compilation-save-buffers-predicate)

(defun overlook-process-ghostel--identity ()
  "The `overlook-process-identity' of the current ghostel buffer."
  (let ((command (and (eq (alist-get 'kind ghostel-identity) 'exec)
                      (alist-get 'command ghostel-identity))))
    `((label . ,(if command
                    (file-name-nondirectory (car command))
                  (string-trim (buffer-name) "\\*" "\\*")))
      (brief . ,(if command
                    (mapconcat #'shell-quote-argument command " ")
                  (lambda () ghostel-title)))
      (interrupt . ghostel-send-C-c)
      (send . ,(lambda (string)
                 (unless (process-live-p ghostel--process)
                   (user-error "%s is not running" (buffer-name)))
                 (ghostel--send-string string)))
      ,@(when command
          `((restart . ,(lambda ()
                          (when (process-live-p ghostel--process)
                            (user-error "%s is still running" (buffer-name)))
                          (ghostel-exec (current-buffer) (car command) (cdr command)
                                        ghostel-identity))))))))

(defun overlook-process-ghostel--spawning ()
  "Track the ghostel buffer about to start its program.
A program not a shell starts its one command now."
  (unless overlook-process-identity
    (overlook-process-register (current-buffer) (overlook-process-ghostel--identity)))
  (when (eq (alist-get 'kind ghostel-identity) 'exec)
    (overlook-process-report (current-buffer) 'started)))

(defun overlook-process-ghostel--command-started (buffer)
  "Report that the shell in BUFFER started a command."
  (overlook-process-report buffer 'started))

(defun overlook-process-ghostel--command-finished (buffer exit)
  "Report that the shell in BUFFER finished a command with EXIT status."
  (overlook-process-report buffer 'finished exit))

(defun overlook-process-ghostel--exit-status (event)
  "The exit status a process sentinel's EVENT string tells, or nil."
  (cond ((string-match "code \\([0-9]+\\)" event) (string-to-number (match-string 1 event)))
        ((string-prefix-p "finished" event) 0)))

;; With a native PTY, ghostel's event pipe stands in for the program: its
;; sentinel always says "finished", and the program's exit status comes
;; only as a bare number among the Lisp forms the pipe carries, which
;; ghostel reads and drops.  So read them as ghostel does.  FIXME: have
;; ghostel keep the status itself, in the `numberp' branch of
;; `ghostel--events-filter', and drop this advice.
(defun overlook-process-ghostel--note-exit (pipe output)
  "Keep on PIPE the exit status among the events of a native ghostel PTY.
OUTPUT is what PIPE carries next, after what is pending."
  (when (and (process-get pipe 'ghostel--native-pid)
             ;; The status is the last thing the pipe carries; forms end in ")".
             (let ((end (length (string-trim-right output))))
               (and (> end 0) (<= ?0 (aref output (1- end)) ?9))))
    (let* ((text (concat (and (boundp 'ghostel--event-buf) ghostel--event-buf) output))
           (offset 0))
      (while (< offset (length text))
        (pcase (condition-case nil (read-from-string text offset) (error nil))
          ('nil (setq offset (length text)))
          (`(,event . ,next)
           (when (numberp event) (process-put pipe 'overlook-process-exit event))
           (setq offset next)))))))

(defun overlook-process-ghostel--exited (buffer event)
  "Report that the program of BUFFER exited, as sentinel EVENT tells."
  (let ((process (buffer-local-value 'ghostel--process buffer)))
    (overlook-process-report
     buffer 'exited
     (or (and process (process-get process 'overlook-process-exit))
         (overlook-process-ghostel--exit-status event)))))

;; FIXME: ghostel has no bell hook; its native module calls `ding'.
(defun overlook-process-ghostel--bell (&rest _)
  "Report the bell of the ghostel buffer that rang it, if any."
  (when (and (derived-mode-p 'ghostel-mode) overlook-process-identity)
    (overlook-process-report (current-buffer) 'bell)))

(defun overlook-process-ghostel--register-running ()
  "Track the ghostel terminals started before this mode."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (and (derived-mode-p 'ghostel-mode)
                 (not overlook-process-identity)
                 (process-live-p ghostel--process))
        (overlook-process-register buffer (overlook-process-ghostel--identity))))))

;; A ghostel buffer not shown is not redrawn, so its text lags the terminal.
(defun overlook-process-ghostel--text ()
  "All the current ghostel terminal holds, read from the terminal, or nil."
  (and (derived-mode-p 'ghostel-mode)
       ghostel--term
       (ghostel--copy-all-text ghostel--term)))

(declare-function ghostel-recompile "ghostel-compile")

(defun overlook-process-ghostel--compilation-started (process)
  "Make the ghostel-compile buffer of PROCESS restart in a terminal.
Plain `recompile' would rerun it in a comint buffer."
  (with-current-buffer (process-buffer process)
    (when (and overlook-process-identity (local-variable-p 'ghostel-compile--command))
      (setf (alist-get 'restart overlook-process-identity) #'ghostel-recompile))))

(defun overlook-process-ghostel-run (command name directory)
  "Run COMMAND in an interactive ghostel-compile buffer NAME in DIRECTORY.
Without ghostel-compile, in a comint compilation buffer."
  (if (require 'ghostel-compile nil t)
      (let ((display-buffer-overriding-action '(display-buffer-no-window (allow-no-window . t)))
            (compilation-ask-about-save nil)
            (compilation-save-buffers-predicate #'ignore))
        (ghostel-compile--start command name directory nil t))
    (overlook-process-run-compilation command name directory)))

;;;###autoload
(define-minor-mode overlook-process-ghostel-mode
  "List ghostel terminals on the dashboard, with `overlook-process-mode'."
  :global t
  :group 'overlook
  (overlook-toggle-hooks
   overlook-process-ghostel-mode
   '((ghostel-pre-spawn-hook overlook-process-ghostel--spawning)
     (overlook-process-text-functions overlook-process-ghostel--text)
     ;; After `overlook-process-mode' registers the buffer.
     (compilation-start-hook overlook-process-ghostel--compilation-started 90)
     (ghostel-command-start-functions overlook-process-ghostel--command-started)
     (ghostel-command-finish-functions overlook-process-ghostel--command-finished)
     (ghostel-exit-functions overlook-process-ghostel--exited)))
  ;; Ghostel's native module rings the bell by calling `ding'.
  (if overlook-process-ghostel-mode
      (progn (setq overlook-process-run-function #'overlook-process-ghostel-run)
             (advice-add 'ding :before #'overlook-process-ghostel--bell)
             (advice-add 'ghostel--events-filter :before #'overlook-process-ghostel--note-exit)
             (overlook-process-ghostel--register-running))
    (when (eq overlook-process-run-function #'overlook-process-ghostel-run)
      (setq overlook-process-run-function #'overlook-process-run-compilation))
    (advice-remove 'ding #'overlook-process-ghostel--bell)
    (advice-remove 'ghostel--events-filter #'overlook-process-ghostel--note-exit)))

(provide 'overlook-process-ghostel)
;;; overlook-process-ghostel.el ends here
