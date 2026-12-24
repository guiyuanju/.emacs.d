;;; overlook-session-host.el --- Agents that outlive Emacs -*- lexical-binding: t; -*-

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

;; With `overlook-session-host-mode' on, agent-shell starts agents through
;; overlook-sessiond, a separate program, which runs them and
;; keeps their conversations.  Killing an agent's buffer ends the agent;
;; quitting Emacs, or a crash, leaves it working, and resuming its session
;; joins it where it is.  Other clients can prompt the same session, and
;; the shell shows their turns.
;;
;; The mode affects agents started from then on.  While the daemon is not
;; running, agents start under Emacs as they do without the mode.
;; Its install.sh runs it as a LaunchAgent.

;;; Code:

(require 'cl-lib)
(require 'map)
(require 'seq)

(declare-function agent-shell--emit-event "agent-shell")
(declare-function agent-shell--prompt-queue-process-next "agent-shell-prompt-queue")

(defgroup overlook-session-host nil
  "Agents that outlive Emacs."
  :group 'overlook)

(defcustom overlook-session-host-program "overlook-sessiond"
  "The overlook-sessiond program."
  :type 'string)

(defcustom overlook-session-host-socket "~/.local/state/overlook-session/host.sock"
  "Socket the daemon serves."
  :type 'file)

(defun overlook-session-host--serving-p ()
  "Non-nil when the daemon accepts connections."
  (when-let* ((process (ignore-errors
                         (make-network-process
                          :name "overlook-session-host" :noquery t :family 'local
                          :service (expand-file-name overlook-session-host-socket)))))
    (delete-process process)
    t))

(defun overlook-session-host--wrap (args)
  "ARGS of `acp-make-client', with a local shell's agent run by the daemon."
  (let ((buffer (plist-get args :context-buffer)))
    (cond
     ((not (and (buffer-live-p buffer)
                (with-current-buffer buffer
                  (and (derived-mode-p 'agent-shell-mode)
                       (not (file-remote-p default-directory))))))
      args)
     ((not (and (executable-find overlook-session-host-program)
                (overlook-session-host--serving-p)))
      (message "overlook-sessiond is not running; this agent will end with Emacs")
      args)
     (t
      (let ((args (copy-sequence args)))
        (setq args (plist-put args :command-params
                              (append (list "attach"
                                            "-socket" (expand-file-name overlook-session-host-socket)
                                            "--" (plist-get args :command))
                                      (plist-get args :command-params))))
        (plist-put args :command overlook-session-host-program))))))

;; agent-shell renders a turn another client started (session/push) but
;; announces neither its prompt nor its end, which the dashboard and
;; courier follow turns by.

(defun overlook-session-host--push (state)
  "The session/push in progress in STATE, or nil."
  (seq-find (lambda (request) (equal (map-elt request :method) "session/push"))
            (map-elt state :active-requests)))

(defun overlook-session-host--push-started (&rest args)
  "Announce the prompt of the session/push in ARGS, unless it was refused."
  (let* ((state (plist-get args :state))
         (request (plist-get args :acp-request)))
    (when (equal (map-elt (overlook-session-host--push state) :id) (map-elt request 'id))
      (with-current-buffer (map-elt state :buffer)
        (agent-shell--emit-event
         :event 'input-submitted
         :data (list (cons :prompt
                           (mapconcat (lambda (block) (or (map-elt block 'text) ""))
                                      (map-nested-elt request '(params prompt)) ""))))))))

(defun overlook-session-host--push-ended (end &rest args)
  "Call END with ARGS, announcing the end of the turn before any queued prompt."
  (let ((state (plist-get args :state)))
    (if (not (overlook-session-host--push state))
        (apply end args)
      (cl-letf (((symbol-function 'agent-shell--prompt-queue-process-next) #'ignore))
        (apply end args))
      (with-current-buffer (map-elt state :buffer)
        (agent-shell--emit-event :event 'turn-complete
                                 :data (list (cons :usage (map-elt state :usage))))
        (agent-shell--prompt-queue-process-next)))))

(defconst overlook-session-host--advice
  '((acp-make-client :filter-args overlook-session-host--wrap)
    (agent-shell-experimental--on-session-push-request
     :after overlook-session-host--push-started)
    (agent-shell-experimental--on-session-push-end
     :around overlook-session-host--push-ended))
  "Advice of `overlook-session-host-mode', each (FUNCTION HOW ADVICE).")

;;;###autoload
(define-minor-mode overlook-session-host-mode
  "Run agent-shell's agents in overlook-sessiond, so they outlive Emacs."
  :global t
  (pcase-dolist (`(,function ,how ,advice) overlook-session-host--advice)
    (if overlook-session-host-mode
        (advice-add function how advice)
      (advice-remove function advice))))

(provide 'overlook-session-host)

;;; overlook-session-host.el ends here
