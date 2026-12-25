;;; overlook-session-host.el --- Agents that outlive Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 guiyuanju

;; Author: guiyuanju <guiyuanjune@outlook.com>
;; URL: https://github.com/guiyuanju/.emacs.d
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
;; `overlook-session-host-rejoin', for a startup hook run once the projects
;; are open, resumes the agents an earlier Emacs left.
;;
;; The mode affects agents started from then on.  While the daemon is not
;; running, agents start under Emacs as they do without the mode.
;; Its install.sh runs it as a LaunchAgent.

;;; Code:

(require 'cl-lib)
(require 'map)
(require 'seq)

(defvar agent-shell--state)
(declare-function agent-shell--emit-event "agent-shell")
(declare-function agent-shell--prompt-queue-process-next "agent-shell-prompt-queue")
(declare-function agent-shell--send-permission-response "agent-shell")
(declare-function agent-shell-elicitation--respond "agent-shell-elicitation")
(declare-function agent-shell-elicitation--set-values "agent-shell-elicitation" (state id values))
(declare-function overlook-agent--notify "overlook-agent-core" (buffer))
(declare-function overlook-agent-load-saved "overlook-agent-session")
(declare-function overlook-agent-resume "overlook-agent-session" (saved))
(declare-function overlook-ensure-project "overlook-model" (name))

(defvar overlook-agent-attention-hook)
(defvar overlook-agent-mode)
(defvar overlook-agent-notify)
(defvar overlook-agent-saved)
(defvar overlook-agent-status)
(defvar overlook-agent--focused-function)

(defgroup overlook-session-host nil
  "Agents that outlive Emacs."
  :group 'overlook)

(defcustom overlook-session-host-program "overlook-sessiond"
  "The overlook-sessiond program."
  :type 'string)

(defcustom overlook-session-host-socket "~/.local/state/overlook-session/host.sock"
  "Socket the daemon serves."
  :type 'file)

(defvar overlook-session-host-command-function nil
  "Function of `acp-make-client' ARGS naming the agent for the daemon to run.
Called in the shell's buffer, it returns the daemon program's arguments,
or nil to have it run the shell's own command.")

(defvar overlook-session-host-rejoin-function #'overlook-session-host--resume-left
  "Function of the daemon's sessions resuming those left running.")

(defun overlook-session-host--connect ()
  "Connection to the daemon, or nil when it is not serving."
  (ignore-errors
    (make-network-process
     :name "overlook-session-host" :noquery t :family 'local :coding 'utf-8
     :service (expand-file-name overlook-session-host-socket))))

(defun overlook-session-host--serving-p ()
  "Non-nil when the daemon accepts connections."
  (when-let* ((process (overlook-session-host--connect)))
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
                              (or (and overlook-session-host-command-function
                                       (with-current-buffer buffer
                                         (funcall overlook-session-host-command-function args)))
                                  (append (list "attach"
                                                "-socket" (expand-file-name overlook-session-host-socket)
                                                "--" (plist-get args :command))
                                          (plist-get args :command-params)))))
        (plist-put args :command overlook-session-host-program))))))

;; agent-shell renders a turn another client started (session/push) but
;; announces neither its prompt nor its end, which the dashboard
;; follows turns by.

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

;; The title is asked for when a turn ends, also when it ends because the
;; agent was killed elsewhere; acp.el would start its program again to ask.

(defun overlook-session-host--running-p (&rest _)
  "Whether the program of the current shell's agent still runs."
  (process-live-p (map-nested-elt agent-shell--state '(:client :process))))

;;; Questions answered elsewhere

(defun overlook-session-host--ask-settled (args)
  "Take down the question the notification in ARGS says is answered elsewhere.
Claim that notification, for `agent-shell-incoming-notification-functions'.
Taking it down answers it once more, which the daemon ignores."
  (when (equal (map-nested-elt args '(:acp-notification method)) "_overlook/ask_settled")
    (let* ((state (map-elt args :state))
           (id (map-nested-elt args '(:acp-notification params requestId)))
           (result (map-nested-elt args '(:acp-notification params result)))
           (call (seq-find (lambda (call) (equal (map-elt (cdr call) :permission-request-id) id))
                           (map-elt state :tool-calls))))
      (if call
          (let ((option (map-nested-elt result '(outcome optionId))))
            (agent-shell--send-permission-response
             :client (map-elt state :client) :request-id id :state state :tool-call-id (car call)
             :option-id option :cancelled (not option)))
        (let ((action (map-elt result 'action)))
          (when (equal action "accept")
            (agent-shell-elicitation--set-values
             state id (map-apply (lambda (key value)
                                   (cons (format "%s" key)
                                         (if (vectorp value) (append value nil) value)))
                                 (map-elt result 'content))))
          (agent-shell-elicitation--respond
           :state state :id id
           :action (pcase action ("accept" 'accept) ("decline" 'decline) (_ 'cancel))))))
    t))

;;; Rejoining after a restart of Emacs

(defun overlook-session-host--list (callback)
  "Call CALLBACK with the daemon's live sessions, a list of alists.
Without a daemon it is not called."
  (when-let* ((process (overlook-session-host--connect))
              (buffer (generate-new-buffer " *overlook-session-host*" t)))
    (set-process-buffer process buffer)
    (set-process-sentinel
     process
     (lambda (process _event)
       (unless (process-live-p process)
         (let ((reply (with-current-buffer buffer
                        (goto-char (point-min))
                        (ignore-errors
                          (json-parse-buffer :object-type 'alist :array-type 'list)))))
           (kill-buffer buffer)
           ;; Out of the sentinel, where quitting is off.
           (run-at-time 0 nil callback (alist-get 'sessions reply))))))
    (process-send-string process "{\"op\":\"list\"}\n")))

(defun overlook-session-host--notify-once ()
  "Notify that this agent waits, even in a focused Emacs, the first time it does.
Unfocused, `overlook-agent-report' notifies already."
  (remove-hook 'overlook-agent-attention-hook #'overlook-session-host--notify-once t)
  (when (and (eq overlook-agent-notify 'unfocused)
             (funcall overlook-agent--focused-function))
    (let ((buffer (current-buffer)))
      ;; After the status is set, which the notification tells.
      (run-at-time 0 nil (lambda ()
                           (when (and (buffer-live-p buffer)
                                      (eq (buffer-local-value 'overlook-agent-status buffer)
                                          'waiting))
                             (let ((overlook-agent-notify t))
                               (overlook-agent--notify buffer))))))))

(defun overlook-session-host--resume (saved session)
  "Resume SAVED agent, which runs in SESSION of the daemon; return its buffer."
  (when-let* ((project (alist-get 'project saved)))
    ;; Lost when Emacs crashed before its projects were saved.
    (overlook-ensure-project project))
  (let ((buffer (overlook-agent-resume saved)))
    (when (and (buffer-live-p buffer) (equal (alist-get 'status session) "waiting"))
      (with-current-buffer buffer
        (add-hook 'overlook-agent-attention-hook
                  #'overlook-session-host--notify-once nil t)))
    buffer))

(defun overlook-session-host--resume-left (sessions)
  "Resume the saved agents running in SESSIONS that no client follows."
  ;; Another Emacs may have the others.
  (when-let* ((left (seq-filter (lambda (session) (eql (alist-get 'clients session) 0))
                                sessions)))
    (require 'overlook)
    (when (bound-and-true-p overlook-agent-mode)
      (overlook-agent-load-saved)
      (let ((count 0))
        (dolist (session left)
          (when-let* ((saved (seq-find (lambda (saved)
                                         (equal (alist-get 'session saved)
                                                (alist-get 'id session)))
                                       overlook-agent-saved)))
            (condition-case err
                (progn (overlook-session-host--resume saved session)
                       (setq count (1+ count)))
              (error (message "Cannot rejoin %s: %s" (alist-get 'title saved)
                              (error-message-string err))))))
        (when (> count 0)
          (message "Rejoined %d agent%s" count (if (= count 1) "" "s")))))))

;;;###autoload
(defun overlook-session-host-rejoin ()
  "Resume the agents an earlier Emacs left running, each in its project.
They are not shown, and one waiting for you notifies."
  (interactive)
  (overlook-session-host--list
   (lambda (sessions)
     ;; Its configuration may turn on `overlook-service-mode', which has its own way.
     (require 'overlook)
     (funcall overlook-session-host-rejoin-function sessions))))

(defconst overlook-session-host--advice
  '((acp-make-client :filter-args overlook-session-host--wrap)
    (agent-shell-experimental--on-session-push-request
     :after overlook-session-host--push-started)
    (agent-shell-experimental--on-session-push-end
     :around overlook-session-host--push-ended)
    (agent-shell--refresh-session-title
     :before-while overlook-session-host--running-p))
  "Advice of `overlook-session-host-mode', each (FUNCTION HOW ADVICE).")

;;;###autoload
(define-minor-mode overlook-session-host-mode
  "Run agent-shell's agents in overlook-sessiond, so they outlive Emacs."
  :global t
  (pcase-dolist (`(,function ,how ,advice) overlook-session-host--advice)
    (if overlook-session-host-mode
        (advice-add function how advice)
      (advice-remove function advice)))
  (funcall (if overlook-session-host-mode #'add-hook #'remove-hook)
           'agent-shell-incoming-notification-functions #'overlook-session-host--ask-settled))

(provide 'overlook-session-host)

;;; overlook-session-host.el ends here
