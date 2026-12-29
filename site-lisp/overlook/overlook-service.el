;;; overlook-service.el --- Agents that a service starts and connects -*- lexical-binding: t; -*-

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

;; With `overlook-service-mode' on, overlook-sessiond decides how agents
;; run and passes their messages, and Emacs shows them.
;;
;; - A shell asks the service for an agent by name.  Its command,
;;   environment, model and id come from the service's configuration.
;; - An agent started elsewhere, by another agent or from a phone, opens
;;   in its project.  One handed off gets its task at its prompt, unsent.
;; - Killing an agent's buffer only leaves it: it goes on, and its row
;;   stays to join it again.  `overlook-agent-kill', which the dashboard
;;   uses, ends it.
;; - The service keeps the conversations to resume and knows which turns
;;   you have seen, so every frontend shows the same.
;; - What an agent shows beside its conversation comes from the service
;;   too; see overlook-canvas.el.
;; - The dashboard marks who spawned an agent and the messages waiting
;;   for it, and has a Personas section.
;;
;; Agents the service does not run, such as those over TRAMP, get no
;; messages.

;;; Code:

(require 'overlook-agent)
(require 'overlook-agent-shell)
(require 'overlook-canvas)
(require 'overlook-session-host)

(declare-function overlook-usage-scan "overlook-usage" ())
(declare-function acp--make-system-prompt-param "acp" (&rest args))
(declare-function agent-shell-make-agent-config "agent-shell" (&rest args))
(declare-function agent-shell--make-acp-client "agent-shell" (&rest args))
(declare-function agent-shell--current-shell "agent-shell" ())
(declare-function agent-shell-session-id "agent-shell" ())
(declare-function agent-shell--update-header-and-mode-line "agent-shell" ())
(declare-function agent-shell--mcp-servers "agent-shell" ())
(declare-function agent-shell--system-prompt "agent-shell" ())

(defvar agent-shell--state)
(defvar agent-ui-session)
(defvar overlook-service-mode)
(defvar overlook-usage-mode)
(defvar overlook-usage-source-function)
(defvar overlook-agent-shell--claude-account)
(defvar overlook-agent-shell-claude-accounts-function)

(defvar overlook-service--process nil "The connection to the service, or nil.")
(defvar overlook-service--timer nil "Timer connecting again, or nil.")
(defvar overlook-service--view nil "What the service last said, an alist.")
(defvar overlook-service--known (make-hash-table :test #'equal)
  "Sessions that were opened here, or need not be.")
(defvar overlook-service--opening nil
  "Non-nil once agents without a buffer are to be opened.
That is after `overlook-session-host-rejoin', when the projects are there.")
(defvar overlook-service--syncing nil)
(defvar overlook-service--draft-timer nil "Timer looking again for a prompt to put a draft at.")
(defvar overlook-service--asked nil "The persona to show once it has a buffer.")
(defvar overlook-service--to-show nil
  "What the service asked to show before it could be, a list (CALL PROCESS TIME).")
(defvar overlook-service--frontend nil "What the service was last told of this Emacs.")

(defvar-local overlook-service--as nil
  "The id this agent had before, as a list, once looked for.")
(defvar-local overlook-service--project nil
  "The project the service and Emacs last agreed this agent is in.")
(defvar-local overlook-service--draft nil "The draft last put at the prompt.")
(defvar-local overlook-service--opened nil
  "The session this buffer was opened for, which takes a while to load.")
(defvar-local overlook-service--ending nil "Non-nil when this agent ends with its buffer.")
(defvar-local overlook-service--unseen nil
  "What the service last knew of this agent's last turn: nil for seen.
It is `told' when the service has just been told it was.")
(defvar overlook-service--closing nil "Non-nil while closing an agent to resume it later.")
(defvar overlook-service--importing nil "Non-nil while the service takes over saved agents.")
(dolist (variable '(overlook-service--as overlook-service--project overlook-service--draft))
  (put variable 'permanent-local t))

;;; Talking to the service

(defun overlook-service-installed-p ()
  "Non-nil when overlook-sessiond is installed."
  (and (executable-find overlook-session-host-program) t))

(defun overlook-service--read (text)
  "The JSON object TEXT, as an alist."
  (json-parse-string text :object-type 'alist :array-type 'list :null-object nil :false-object nil))

(defun overlook-service-call (op args &optional callback)
  "Have the service do OP with ARGS, an alist, then call CALLBACK with the value.
An error is shown as a message."
  (let ((process (or (overlook-session-host--connect)
                     (user-error "The service overlook-sessiond is not running")))
        (text ""))
    (set-process-filter
     process
     (lambda (process piece)
       (setq text (concat text piece))
       (when (string-suffix-p "\n" text)
         (let ((reply (overlook-service--read text)))
           (delete-process process)
           ;; Out of the filter, where quitting is off.
           (run-at-time 0 nil
                        (lambda ()
                          (if-let* ((err (alist-get 'error reply)))
                              (message "overlook-sessiond: %s" err)
                            (when callback (funcall callback (alist-get 'value reply))))))))))
    (process-send-string process
                         (concat (encode-coding-string
                                  (json-serialize `((op . ,op) ,@args) :null-object nil)
                                  'utf-8)
                                 "\n"))))

(defun overlook-service--disconnect ()
  "Close the connection for good."
  (when (timerp overlook-service--timer) (cancel-timer overlook-service--timer))
  (when (process-live-p overlook-service--process)
    (overlook-service--bye)
    (set-process-sentinel overlook-service--process #'ignore)
    (delete-process overlook-service--process))
  (setq overlook-service--timer nil overlook-service--process nil overlook-service--view nil))

(defun overlook-service--write (process object)
  "Write OBJECT to PROCESS, a line of the connection to the service."
  (when (process-live-p process)
    (process-send-string
     process (concat (encode-coding-string (json-serialize object :null-object nil) 'utf-8) "\n"))))

(defun overlook-service--bye ()
  "Tell the service that Emacs leaves on purpose.
It starts one again that disappears without saying so."
  (ignore-errors (overlook-service--write overlook-service--process '((bye . t)))))

(defun overlook-service--read-lines (process lines)
  "Take LINES that the service wrote on PROCESS."
  (let (view canvases)
    (dolist (line lines)
      (let ((message (if (overlook-canvas-line-p line)
                         (progn (cl-pushnew (overlook-canvas-take line) canvases :test #'equal) nil)
                       (overlook-service--read line))))
        (when-let* ((value (alist-get 'value message)))
          (setq view value))
        (when-let* ((call (alist-get 'call message)))
          ;; Out of the filter, where quitting is off.
          (run-at-time 0 nil #'overlook-service--called process call))))
    ;; Out of the filter, and once for all that came together.
    (when canvases
      (run-at-time 0 nil #'overlook-service--draw canvases))
    ;; Only the last matters: each says everything.
    (when view
      (setq overlook-service--view view)
      (run-at-time 0 nil #'overlook-service--sync))))

(defun overlook-service--draw (sessions)
  "Draw what the agents of SESSIONS show, those that have a buffer."
  (dolist (buffer (overlook-agent-buffers))
    (when-let* ((session (car (member (overlook-service--session buffer) sessions))))
      (overlook-canvas-draw buffer session))))

(defun overlook-service--connect ()
  "Follow the service, trying again while it is away."
  (setq overlook-service--timer nil)
  (when (and overlook-service-mode (not (process-live-p overlook-service--process)))
    (if-let* ((process (overlook-session-host--connect)))
        (let ((rest ""))
          (setq overlook-service--process process
                overlook-service--importing nil
                overlook-service--frontend nil)
          (set-process-sentinel process
                                (lambda (process _event)
                                  (unless (process-live-p process) (overlook-service--retry))))
          (set-process-filter
           process
           (lambda (_process text)
             (let ((lines (split-string (concat rest text) "\n")))
               (setq rest (car (last lines)))
               (overlook-service--read-lines process (butlast lines)))))
          (overlook-service--write
           process `((op . "team") (args . ((name . "Emacs") (pid . ,(emacs-pid)) (shows . t)
                                           ,@(and (overlook-canvas-available-p) '((canvas . t)))))))
          (overlook-service--tell-frontend))
      (overlook-service--retry))))

(defun overlook-service--retry ()
  "Connect again soon."
  (unless (timerp overlook-service--timer)
    (setq overlook-service--timer (run-at-time 2 nil #'overlook-service--connect))))

(defun overlook-service--tell-frontend ()
  "Tell the service what this Emacs wants in the sessions it opens by itself.
Those are agent-shell's MCP servers and system prompt.  {id} and {dir}
stand for the agent's."
  (let* ((session
          (with-temp-buffer
            (setq-local agent-shell--state (list (cons :supports-system-prompt t)
                                                 (cons :agent-config nil))
                        agent-shell-cwd-function (lambda () "{dir}")
                        agent-ui-session "{id}")
            (list (append (ignore-errors (agent-shell--mcp-servers)) nil)
                  (ignore-errors (agent-shell--system-prompt)))))
         (frontend
          `((env . ((AGENT_UI_SESSION . "{id}")))
            (mcpServers . ,(vconcat (car session)))
            ,@(acp--make-system-prompt-param :system-prompt (cadr session)))))
    (unless (equal frontend overlook-service--frontend)
      (setq overlook-service--frontend frontend)
      (overlook-service-call "frontend" `((args . ,frontend))))))

;;; Agents and their buffers

(defun overlook-service--agents ()
  "The agents the service runs, alists."
  (alist-get 'agents overlook-service--view))

(defun overlook-service--session (buffer)
  "The session of agent BUFFER, also while it loads."
  (or (overlook-agent-session buffer)
      (buffer-local-value 'overlook-service--opened buffer)))

(defun overlook-service--agent (buffer)
  "The service's entry for agent BUFFER, or nil."
  (when-let* ((session (overlook-service--session buffer)))
    (seq-find (lambda (agent) (equal (alist-get 'session agent) session))
              (overlook-service--agents))))

(defun overlook-service--buffer (agent)
  "The buffer of AGENT, an entry of the service's, or nil."
  (seq-find (lambda (buffer)
              (equal (overlook-service--session buffer) (alist-get 'session agent)))
            (overlook-agent-buffers)))

(defun overlook-service-buffer (id)
  "The buffer of the agent other agents call ID, or nil."
  (when-let* ((agent (seq-find (lambda (agent) (equal (alist-get 'id agent) id))
                               (overlook-service--agents))))
    (overlook-service--buffer agent)))

(defun overlook-service--saved (buffer)
  "The entries keeping agent BUFFER's id and that the service has it."
  (let ((agent (overlook-service--agent buffer)))
    (append
     (when-let* ((id (or (alist-get 'id agent)
                         (car (buffer-local-value 'overlook-service--as buffer)))))
       `((courier . ,id)))
     (and agent '((service . t))))))

(defun overlook-service--as-saved (conversation)
  "CONVERSATION, which the service saved, as in `overlook-agent-saved'."
  (let-alist conversation
    `((agent . ,.kind)
      (root . ,(file-name-as-directory .dir))
      (session . ,.session)
      (project . ,(and (not (equal .project "")) .project))
      (title . ,.title)
      (active . ,(and .active (float-time (date-to-time .active))))
      (courier . ,.id)
      (service . t))))

(defun overlook-service--import (entries)
  "Have the service take over ENTRIES, agents that only Emacs had saved."
  (when (and entries (not overlook-service--importing))
    (setq overlook-service--importing t)
    (overlook-service-call
     "keep"
     `((args . ,(vconcat
                 (mapcar (lambda (saved)
                           (let-alist saved
                             `((session . ,.session) (kind . ,.agent) (id . ,.courier)
                               (dir . ,(directory-file-name (expand-file-name .root)))
                               (project . ,.project) (title . ,.title)
                               ,@(and .active
                                      `((active . ,(format-time-string "%FT%TZ" .active t)))))))
                         entries))))
     (lambda (_)
       (setq overlook-service--importing nil)
       (dolist (saved entries)
         (setcdr (last saved) (list (cons 'service t))))))))

(defun overlook-service--sync-saved ()
  "Have `overlook-agent-saved' list what the service saved.
Also kept are the agents left, which go on, and those the service cannot
run, such as over TRAMP."
  (when (and overlook-agent--saved-loaded (assq 'saved overlook-service--view))
    (let* ((session (lambda (entry) (alist-get 'session entry)))
           (open (delq nil (mapcar #'overlook-service--session (overlook-agent-buffers))))
           (running (mapcar session (overlook-service--agents)))
           (theirs (mapcar (lambda (conversation)
                             (let ((saved (overlook-service--as-saved conversation)))
                               ;; Rows hold on to the entry itself.
                               (or (car (member saved overlook-agent-saved)) saved)))
                           (alist-get 'saved overlook-service--view)))
           (known (mapcar session theirs))
           (ours (seq-remove (lambda (saved)
                               (or (member (funcall session saved) known)
                                   (and (alist-get 'service saved)
                                        (not (member (funcall session saved) running)))))
                             overlook-agent-saved))
           (entries (seq-remove (lambda (saved) (member (funcall session saved) open))
                                (append ours theirs))))
      (overlook-service--import
       (seq-filter (lambda (saved)
                     (and (not (alist-get 'service saved))
                          (stringp (funcall session saved))
                          (not (member (funcall session saved) running))
                          (not (file-remote-p (alist-get 'root saved)))
                          (member (alist-get 'agent saved)
                                  (alist-get 'kinds overlook-service--view))))
                   entries))
      (setq overlook-agent-saved entries))))

(defun overlook-service--forget (saved)
  "Have the service forget SAVED, unless only Emacs has it."
  (when (and overlook-service--view (alist-get 'service saved))
    (overlook-service--forgotten 'session (alist-get 'session saved))))

(defun overlook-service--forget-project (name)
  "Have the service forget the saved agents of project NAME."
  (when overlook-service--view
    (overlook-service--forgotten 'project name)))

(defun overlook-service--forgotten (key value)
  "Have the service forget the saved conversations whose KEY is VALUE."
  ;; They would show again until its answer.
  (setf (alist-get 'saved overlook-service--view)
        (seq-remove (lambda (conversation) (equal (alist-get key conversation) value))
                    (alist-get 'saved overlook-service--view)))
  (overlook-service-call "forget" `((args . ((,key . ,value))))))

(defun overlook-service--open (agent)
  "Open AGENT, which has no buffer, in its project; return the buffer."
  (let* ((session (alist-get 'session agent))
         (persona (alist-get 'persona agent))
         (project (alist-get 'project agent))
         (saved (or (seq-find (lambda (saved) (equal (alist-get 'session saved) session))
                              overlook-agent-saved)
                    `((agent . ,(alist-get 'kind agent))
                      (root . ,(file-name-as-directory (alist-get 'dir agent)))
                      (session . ,session)
                      (title . ,(alist-get 'title agent))
                      (project . ,(and (not persona) project))
                      (courier . ,(alist-get 'id agent))))))
    (when (and project (not persona))
      (overlook-ensure-project project))
    (let ((buffer (overlook-agent-resume saved)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (setq overlook-service--project project
                overlook-service--opened session)
          (when persona (overlook-detach buffer))))
      buffer)))

(defun overlook-service--project (buffer)
  "The project agent BUFFER is in; the one for agents without any is only Emacs's."
  (let ((name (overlook-agent-project buffer)))
    (and (not (equal name (overlook-orphan-project))) name)))

(defun overlook-service--sync-project (buffer agent)
  "Settle which project BUFFER of AGENT is in; the side that changed wins."
  (let ((theirs (alist-get 'project agent))
        (ours (overlook-service--project buffer))
        (agreed (buffer-local-value 'overlook-service--project buffer)))
    (cond
     ((or (equal theirs ours) (alist-get 'persona agent))
      (with-current-buffer buffer (setq overlook-service--project theirs)))
     ((and theirs (or (not ours) (and agreed (not (equal theirs agreed)))))
      (with-current-buffer buffer (setq overlook-service--project theirs))
      (overlook-ensure-project theirs)
      (overlook-agent-set-project buffer theirs))
     (ours
      (with-current-buffer buffer (setq overlook-service--project ours))
      (overlook-service-call "move" `((args . ((id . ,(alist-get 'id agent))
                                               (project . ,ours)))))))))

(defun overlook-service--sync-draft (buffer agent)
  "Put AGENT's draft at BUFFER's prompt, once, when that is ready and empty."
  (when-let* ((draft (alist-get 'draft agent))
              ((not (equal draft (buffer-local-value 'overlook-service--draft buffer))))
              ((overlook-agent-get buffer 'insert)))
    (if (not (overlook-agent-ready-p buffer))
        (unless (timerp overlook-service--draft-timer)
          (setq overlook-service--draft-timer
                (run-at-time 1 nil (lambda ()
                                     (setq overlook-service--draft-timer nil)
                                     (overlook-service--sync)))))
      (with-current-buffer buffer (setq overlook-service--draft draft))
      (overlook-agent-call buffer 'insert draft))))

(defun overlook-service--sync-seen (buffer agent)
  "Settle whether the user has seen how the last turn of AGENT in BUFFER ended."
  (let ((status (buffer-local-value 'overlook-agent-status buffer))
        (turn (buffer-local-value 'overlook-agent-turn buffer))
        (unseen (buffer-local-value 'overlook-service--unseen buffer)))
    (with-current-buffer buffer
      (cond
       ((not (alist-get 'unseen agent))
        (setq overlook-service--unseen nil)
        ;; Another frontend showed it.
        (when (eq unseen t) (overlook-agent-seen buffer)))
       ((or (eq unseen 'told) (not (eq status 'idle)))
        (unless unseen (setq overlook-service--unseen t)))
       ((or unseen turn)
        (setq overlook-service--unseen 'told)
        (overlook-service-call "seen" `((args . ((session . ,(alist-get 'session agent)))))))
       ;; One just opened: the turn ended before.
       ((overlook-agent-session buffer)
        (setq overlook-service--unseen t)
        (let ((overlook-agent-notify-function #'ignore))
          (overlook-agent--set-status 'done)))))))

(defun overlook-service--restored ()
  "Look anew at whether this agent's last turn was seen: its replay looks like one."
  (setq overlook-service--unseen nil))

(defun overlook-service--sync-persona (buffer agent)
  "Keep BUFFER, of an AGENT running a persona, out of the projects, and name it."
  (when (alist-get 'persona agent)
    (unless (buffer-local-value 'overlook-detached buffer) (overlook-detach buffer))
    (let ((name (format "%s · %s" (alist-get 'id agent) (alist-get 'kind agent))))
      (unless (equal (buffer-name buffer) name)
        (overlook-agent-call buffer 'rename name)))))

(defun overlook-service--accounts (&optional name)
  "The (CURRENT . NAMES) of the Claude accounts the service knows, or nil.
With NAME, have it start Claude agents as that one, whoever asks for them.
For `overlook-agent-shell-claude-accounts-function'."
  (if name
      (overlook-service-call "account" `((args . ((kind . "claude") (name . ,name))))
                             (lambda (_) (message "New Claude agents run as %s" name)))
    (when-let* ((accounts (alist-get 'claude (alist-get 'accounts overlook-service--view))))
      (cons (alist-get 'current accounts) (alist-get 'names accounts)))))

(defun overlook-service--sync-account (buffer agent)
  "Note in BUFFER the Claude account AGENT runs as."
  (when-let* ((account (alist-get 'account agent))
              ((equal (alist-get 'kind agent) "claude")))
    (with-current-buffer buffer
      (unless (equal overlook-agent-shell--claude-account account)
        (setq overlook-agent-shell--claude-account account)
        (when (derived-mode-p 'agent-shell-mode)
          (agent-shell--update-header-and-mode-line))))))

(defun overlook-service--adopt (buffer)
  "Tell the service of BUFFER's agent, which it runs without knowing it by name."
  (when-let* ((session (overlook-agent-session buffer))
              (command (with-current-buffer buffer
                         (map-nested-elt agent-shell--state '(:client :command-params))))
              ((equal (car command) "attach"))
              ((not (gethash session overlook-service--known))))
    (puthash session t overlook-service--known)
    (overlook-service-call
     "adopt"
     `((args . ((session . ,session)
                (kind . ,(overlook-agent-get buffer 'agent))
                (project . ,(or (overlook-service--project buffer) ""))
                (id . ,(or (seq-some (lambda (entry)
                                       (and (string-match "\\`\\(?:OVERLOOK_AGENT\\|COURIER_ID\\)=" entry)
                                            (substring entry (match-end 0))))
                                     (overlook-agent-get buffer 'environment))
                           ""))))))))

(defun overlook-service--sync ()
  "Bring the buffers and the service's agents together."
  (when (and overlook-service--view (not overlook-service--syncing))
    (let ((overlook-service--syncing t))
      (dolist (agent (overlook-service--agents))
        (let ((session (alist-get 'session agent))
              (buffer (overlook-service--buffer agent)))
          (cond
           (buffer
            (puthash session t overlook-service--known)
            (overlook-service--sync-project buffer agent)
            (overlook-service--sync-account buffer agent)
            (overlook-service--sync-persona buffer agent)
            (overlook-service--sync-seen buffer agent)
            (overlook-service--sync-draft buffer agent)
            (overlook-canvas-draw buffer session))
           ((or (not overlook-service--opening) (gethash session overlook-service--known)))
           (t
            (puthash session t overlook-service--known)
            ;; One with a client is another Emacs's, or a shell's still starting.
            (when (eql (alist-get 'clients agent) 0)
              (condition-case err
                  (when-let* ((buffer (overlook-service--open agent)))
                    (overlook-service--sync-account buffer agent)
                    (overlook-service--sync-draft buffer agent))
                (error (message "Cannot open %s: %s" (alist-get 'id agent)
                                (error-message-string err)))))))))
      (dolist (buffer (overlook-agent-buffers))
        (unless (or (overlook-service--agent buffer)
                    (not (with-current-buffer buffer (derived-mode-p 'agent-shell-mode))))
          (overlook-service--adopt buffer)))
      (overlook-service--sync-saved)
      (overlook-service--show-asked)
      (overlook-service--show-pending)
      (when (process-live-p overlook-service--process)
        (overlook-service--tell-frontend)))
    (when (bound-and-true-p overlook-usage-mode) (overlook-usage-scan))
    (overlook-refresh)))

(defun overlook-service--rejoin (sessions)
  "Open the agents left running, those of SESSIONS too that have no name yet."
  (overlook-agent-load-saved)
  (setq overlook-service--opening t)
  (let ((named (mapcar (lambda (agent) (alist-get 'session agent)) (overlook-service--agents))))
    (overlook-session-host--resume-left
     (seq-remove (lambda (session)
                   (and (not (equal (alist-get 'status session) "waiting"))
                        (member (alist-get 'id session) named)))
                 sessions)))
  (overlook-service--sync))

;;; What the service asks of Emacs

(defun overlook-service--show (session)
  "Bring up Emacs with the agent of SESSION; nil when it is not known."
  (let ((buffer (seq-find (lambda (buffer) (equal (overlook-service--session buffer) session))
                          (overlook-agent-buffers)))
        (agent (seq-find (lambda (agent) (equal (alist-get 'session agent) session))
                         (overlook-service--agents)))
        (saved (seq-find (lambda (saved) (equal (alist-get 'session saved) session))
                         overlook-agent-saved)))
    (when (or buffer agent saved)
      (select-frame-set-input-focus (selected-frame))
      (cond (buffer (overlook-agent-visit buffer))
            (agent (overlook-agent-visit (overlook-service--open agent)))
            (t (overlook-agent-resume-visit saved)))
      t)))

(defun overlook-service--called (process call)
  "Do CALL, which the service wrote on PROCESS, and answer it."
  (let ((answer (lambda (&optional error)
                  (overlook-service--write process `((answer . ,(alist-get 'id call))
                                                     (error . ,(or error "")))))))
    (condition-case err
        (pcase (alist-get 'method call)
          ("ping" (funcall answer))
          ("quit" (funcall answer)
           (run-at-time 0.2 nil #'overlook-service--quit))
          ("show"
           (cond ((overlook-service--show (alist-get 'session call)) (funcall answer))
                 ((and overlook-service--opening overlook-service--view)
                  (funcall answer "Emacs does not know that agent"))
                 (t (setq overlook-service--to-show (list call process (float-time))))))
          (method (funcall answer (format "Emacs cannot %s" method))))
      (error (funcall answer (error-message-string err))))))

(defun overlook-service--show-pending ()
  "Show what the service asked for while Emacs was starting, unless it gave up."
  (when overlook-service--opening
    (pcase overlook-service--to-show
      (`(,call ,process ,time)
       (setq overlook-service--to-show nil)
       (when (< (- (float-time) time) 25)
         (overlook-service--called process call))))))

(defun overlook-service--quit ()
  "Save every file buffer without asking, then quit.
The service starts Emacs again."
  (message "overlook-sessiond: restarting Emacs")
  (save-some-buffers t)
  (kill-emacs))

;;; Starting and leaving

(defun overlook-service--kind ()
  "This shell's agent, when the service can start it."
  (let ((name (car (overlook-agent-shell--origin))))
    (and (member name (alist-get 'kinds overlook-service--view)) name)))

(defun overlook-service--config (kind)
  "An `agent-shell' config for KIND, which only the service knows how to run."
  (unless (member kind (alist-get 'kinds overlook-service--view))
    (user-error "No agent %s" kind))
  (let ((name (capitalize kind)))
    (agent-shell-make-agent-config
     :identifier (intern kind) :mode-line-name name :buffer-name name
     :shell-prompt (concat name "> ") :shell-prompt-regexp (concat (regexp-quote name) "> ")
     ;; `overlook-service--command' has the service run it instead.
     :client-maker (lambda (buffer)
                     (agent-shell--make-acp-client :command kind :context-buffer buffer)))))

(defun overlook-service--effort (kind)
  "The reasoning effort this shell is to start KIND at, or nil.
The service makes the settings, so `agent-shell' must not."
  (let* ((config (map-elt agent-shell--state :agent-config))
         (options (map-elt config :default-config-options))
         (effort (alist-get (alist-get kind overlook-agent-shell-effort-options nil nil #'equal)
                            (and options (funcall options)) nil nil #'equal)))
    (map-put! agent-shell--state :agent-config
              (append '((:default-model-id) (:default-session-mode-id) (:default-config-options))
                      (seq-remove (lambda (entry)
                                    (memq (car entry) '(:default-model-id :default-session-mode-id
                                                        :default-config-options)))
                                  config)))
    effort))

(defun overlook-service--command (args)
  "Command and parameters running the agent of `acp-make-client' ARGS, or nil.
Called in the shell's buffer, by `overlook-session-host--wrap'."
  (when-let* ((kind (overlook-service--kind)))
    (unless overlook-service--as
      (setq overlook-service--as (list (alist-get 'courier overlook-agent-resuming))))
    (let ((effort (overlook-service--effort kind))
          (project (or (overlook-agent-get (current-buffer) 'project)
                       (and (stringp overlook-agent-starting-project)
                            overlook-agent-starting-project)))
          (orphans (overlook-orphan-project))
          (session (or (ignore-errors (agent-shell-session-id))
                       (alist-get 'session overlook-agent-resuming)))
          (id (car overlook-service--as)))
      (append (list "attach" "-socket" (expand-file-name overlook-session-host-socket)
                    "-agent" kind)
              (and id (list "-as" id))
              (and project (not (equal project orphans)) (list "-project" project))
              (and effort (list "-effort" effort))
              (and session (list "-session" session))
              (list "-pass"
                    (string-join
                     (cons "CLAUDE_CODE_OAUTH_TOKEN"
                           (delete-dups
                            (seq-difference
                             (mapcar (lambda (entry) (car (split-string entry "=")))
                                     (plist-get args :environment-variables))
                             '("PATH" "OVERLOOK_AGENT" "COURIER_ID" "ANTHROPIC_API_KEY"
                               "CLAUDE_CODE_EXECUTABLE" "CLAUDE_CODE_OAUTH_TOKEN"))))
                     ","))))))

(defun overlook-service--name-canvas ()
  "Have Agent UI know this shell by the name its agent was given.
Emacs names the sessions it starts, the service the others."
  (when-let* ((session (alist-get 'session overlook-agent-resuming))
              (agent (seq-find (lambda (agent) (equal (alist-get 'session agent) session))
                               (overlook-service--agents)))
              ((alist-get 'hosted agent)))
    (setq-local agent-ui-session (alist-get 'id agent))))

(defun overlook-service--end (buffer)
  "Have the service end agent BUFFER, which is about to be killed."
  (when-let* ((session (and (buffer-live-p buffer)
                            (overlook-service--agent buffer)
                            (overlook-service--session buffer))))
    (with-current-buffer buffer (setq overlook-service--ending t))
    (if overlook-service--closing
        (overlook-service-call "close" `((session . ,session)))
      (overlook-service-call "kill" `((args . ((session . ,session))))))))

(defun overlook-service--close (close &rest args)
  "Call CLOSE with ARGS, the service saving the conversations that end."
  (let ((overlook-service--closing t))
    (apply close args)))

(defun overlook-service--restart (restart &rest args)
  "Call RESTART with ARGS once this shell's agent is told to end.
A shell only leaves its agent otherwise."
  (overlook-service--end (agent-shell--current-shell))
  (apply restart args))

(defun overlook-service--left ()
  "List this agent, whose buffer is being killed, as one to join again."
  (when-let* (((overlook-agent-p (current-buffer)))
              ((not overlook-service--ending))
              ((overlook-service--agent (current-buffer)))
              (saved (overlook-agent--saved-entry (current-buffer))))
    (setq overlook-agent-saved
          (cons saved (seq-remove (lambda (other)
                                    (equal (alist-get 'session other) (alist-get 'session saved)))
                                  overlook-agent-saved)))))

(defun overlook-service--watch-kill ()
  "Notice when this agent's buffer is killed, and which session it resumes."
  (when-let* ((session (alist-get 'session overlook-agent-resuming)))
    (setq overlook-service--opened session))
  (add-hook 'kill-buffer-hook #'overlook-service--left -50 t))

(defun overlook-service-hand-off (kind directory prompt &optional callback)
  "Start agent KIND in DIRECTORY for the user, PROMPT waiting unsent at its prompt.
CALLBACK, if any, is called with its id."
  (overlook-service-call
   "spawn"
   `((args . ((agent . ,kind) (dir . ,(expand-file-name directory))
              (prompt . ,prompt) (handoff . t))))
   (lambda (value) (when callback (funcall callback (alist-get 'id value))))))

;;; Dashboard

(defun overlook-service--mark (buffer)
  "Who spawned agent BUFFER and how many messages wait for it."
  (when-let* ((agent (overlook-service--agent buffer)))
    (let ((parent (alist-get 'parent agent))
          (mail (or (alist-get 'mail agent) 0))
          (continue (alist-get 'continue agent)))
      (concat (pcase (alist-get 'phase continue)
                ('nil "")
                ("quota" (propertize " awaiting quota" 'face 'warning))
                ("waiting" (propertize (format-time-string
                                        " continues %m-%d %H:%M"
                                        (date-to-time (alist-get 'at continue)))
                                       'face 'warning))
                (_ (propertize " auto-continued" 'face 'warning)))
              (if parent (propertize (concat " ← " parent) 'face 'shadow) "")
              (if (> mail 0) (propertize (format " ✉%d" mail) 'face 'warning) "")))))

;; An agent goes on by itself once the quota of its account is back.

(defun overlook-service--continue (buffer what)
  "Have agent BUFFER go on by itself or not, as WHAT says.
That is \"later\", when its quota resets, \"now\" or \"never\"."
  (overlook-service-call
   "continue" `((args . ((id . ,(alist-get 'id (overlook-service--agent buffer))) (do . ,what))))))

(defun overlook-service-continue (&optional buffer)
  "Have agent BUFFER go on by itself after its next quota reset, or no longer.
Interactively it is the agent at point, or the current one."
  (interactive)
  (let ((buffer (or buffer (overlook-agent-at-point) (current-buffer))))
    (unless (overlook-service--agent buffer)
      (user-error "Not an agent that the service runs"))
    (overlook-service--continue
     buffer (if (alist-get 'continue (overlook-service--agent buffer)) "never" "later"))))

(defun overlook-service--continue-commands (buffer)
  "Commands about agent BUFFER going on by itself."
  (when-let* ((agent (overlook-service--agent buffer)))
    (let ((phase (alist-get 'phase (alist-get 'continue agent)))
          (command (lambda (name label what)
                     (list :name name :label label
                           :run (lambda () (overlook-service--continue buffer what))))))
      (cond ((member phase '("quota" "waiting"))
             (list (funcall command "resume-now" "Continue now" "now")
                   (funcall command "resume" "Cancel continuation" "never")))
            ((and (not phase)
                  (seq-some (lambda (row) (equal (alist-get 'kind row) (alist-get 'kind agent)))
                            (alist-get 'quotas overlook-service--view)))
             (list (funcall command "resume" "Continue after quota reset" "later")))))))

(defun overlook-service--usage ()
  "The quotas the service knows, for `overlook-usage-source-function'."
  (mapcar
   (lambda (row)
     (let ((kind (alist-get 'kind row))
           (account (alist-get 'account row))
           (url (alist-get 'url row)))
       (cons (propertize (if account (concat kind " @" account) kind)
                         'overlook-account (or account (alist-get 'login row))
                         'overlook-action (and url (lambda () (interactive) (browse-url-default-browser url)))
                         'help-echo "RET opens the provider's usage page")
             (mapcar (lambda (window)
                       (list (alist-get 'label window) (alist-get 'used window)
                             (if-let* ((text (alist-get 'text window)))
                                 (propertize (concat text (if (alist-get 'stale row) " stale" ""))
                                             'face (if (alist-get 'stale row) 'warning 'shadow))
                               (alist-get 'resets window))))
                     (alist-get 'windows row)))))
   (alist-get 'quotas overlook-service--view)))

(defun overlook-service--persona-p (item)
  "Non-nil when dashboard ITEM, a live or saved agent, runs a persona."
  (pcase item
    (`(agent . ,buffer)
     (or (overlook-agent-get buffer 'persona)
         (alist-get 'persona (overlook-service--agent buffer))))
    (`(saved . ,saved)
     (when-let* ((id (alist-get 'courier saved)))
       (seq-some (lambda (persona)
                   (string-match-p (format "\\`%s\\(-[0-9]+\\)?\\'"
                                           (regexp-quote (alist-get 'name persona)))
                                   id))
                 (alist-get 'personas overlook-service--view))))))

(defun overlook-service--start-persona (name &optional engine)
  "Start persona NAME, on ENGINE if non-nil; it opens when the service says so."
  (overlook-service-call "spawn" `((args . ((persona . ,name) (agent . ,(or engine "")))))
                         (lambda (value) (message "Started %s" (alist-get 'id value)))))

(defun overlook-service--show-asked ()
  "Show the persona asked last, once it has a buffer."
  (when-let* ((name overlook-service--asked)
              (buffer (overlook-service-buffer name)))
    (setq overlook-service--asked nil)
    (display-buffer buffer)))

(defun overlook-service-ask (name text)
  "Send persona NAME the message TEXT, starting it if need be, and show it.
TEXT defaults to the region.  NAME is read when there are several."
  (interactive
   (let* ((names (or (overlook-service--persona-names) (user-error "No personas")))
          (name (if (cdr names)
                    (completing-read "Ask persona: " names nil t)
                  (car names))))
     (list name (read-string (format "Ask %s: " name)
                             (when (use-region-p)
                               (buffer-substring-no-properties (region-beginning) (region-end)))))))
  (when (string-blank-p text) (user-error "Nothing to ask"))
  (overlook-service-call "command" `((args . ((args . ["send" ,name ,text]))))
                         (lambda (_)
                           (setq overlook-service--asked name)
                           (overlook-service--show-asked))))

(defun overlook-service--agent-commands (buffer)
  "Row commands of a persona's agent in BUFFER."
  (list (list :name "open" :label "Open" :run (lambda () buffer))
        (list :name "kill" :label "Kill"
              :confirm (lambda () (overlook-agent-kill-question buffer))
              :run (lambda () (overlook-agent-kill buffer)))))

(defun overlook-service--persona-icon (engine buffer)
  "ENGINE's icon, coloured by the status of BUFFER, the agent, if live."
  (overlook-icon
   (propertize (or engine "?")
               'face (if (buffer-live-p buffer)
                         (overlook-agent-status-face (buffer-local-value 'overlook-agent-status buffer))
                       'shadow))))

(defun overlook-service--agent-row (agent)
  "The row of AGENT, one of several running a persona, by its title."
  (let ((buffer (overlook-service--buffer agent)))
    (overlook-row
     :id (if buffer (cons 'agent buffer) (cons 'service (alist-get 'id agent)))
     :content (list "  " (overlook-service--persona-icon (alist-get 'kind agent) buffer) " "
                    (or (and buffer (overlook-agent-title buffer))
                        (alist-get 'title agent)
                        (propertize "New conversation" 'face 'shadow)))
     :action (lambda () (overlook-agent-visit (or buffer (overlook-service--open agent))))
     :help (alist-get 'id agent)
     :commands (and buffer (overlook-service--agent-commands buffer)))))

(defun overlook-service--persona-row (persona)
  "The row of PERSONA, an alist from the service."
  (let* ((name (alist-get 'name persona))
         (engines (alist-get 'engines persona))
         (several (alist-get 'multiple persona))
         (agents (seq-filter (lambda (agent) (equal (alist-get 'persona agent) name))
                             (overlook-service--agents)))
         (agent (and (not several) (car agents)))
         (buffer (and agent (overlook-service--buffer agent))))
    (overlook-row
     :id (if buffer (cons 'agent buffer) (cons 'persona name))
     :content (list (overlook-service--persona-icon (or (alist-get 'kind agent) (car engines)) buffer)
                    " " name
                    (overlook-align-right
                     (propertize (cond ((null agents) "offline")
                                       (several (format "%d running" (length agents)))
                                       (t ""))
                                 'face 'shadow)
                     1))
     :action (cond (agent (lambda () (overlook-agent-visit (or buffer (overlook-service--open agent)))))
                   (t (lambda () (overlook-service--start-persona name))))
     :help (concat (alist-get 'description persona) "\nRET: "
                   (cond (agent "show it") (several "start a conversation") (t "start it"))
                   "; e: edit it")
     :commands (if buffer
                   (overlook-service--agent-commands buffer)
                 (append
                  (list (list :name "start" :label "Start"
                              :run (lambda () (overlook-service--start-persona name))))
                  (and (cdr engines)
                       (list (list :name "engine" :label "Start on…" :options engines
                                   :run (lambda (engine)
                                          (overlook-service--start-persona name engine)))))))
     :children (and several (mapcar #'overlook-service--agent-row agents)))))

(defun overlook-service--personas-section ()
  "The Personas section."
  (when-let* ((rows (mapcar #'overlook-service--persona-row
                            (alist-get 'personas overlook-service--view))))
    (overlook-section-row "Personas" rows)))

(defun overlook-service--persona-names ()
  "Names of the personas."
  (mapcar (lambda (persona) (alist-get 'name persona))
          (alist-get 'personas overlook-service--view)))

(defun overlook-service-edit-persona (name)
  "Open persona NAME's persona.md; on the dashboard, the persona at point."
  (interactive
   (let ((names (overlook-service--persona-names))
         (here (pcase (and (derived-mode-p 'overlook-mode) (overlook-item-at-point))
                 (`(persona . ,name) name)
                 (`(agent . ,buffer)
                  (or (overlook-agent-get buffer 'persona)
                      (alist-get 'persona (overlook-service--agent buffer)))))))
     (list (or here (completing-read "Edit persona: " names nil t)))))
  (let ((persona (seq-find (lambda (persona) (equal (alist-get 'name persona) name))
                           (alist-get 'personas overlook-service--view))))
    (find-file (expand-file-name "persona.md" (alist-get 'folder persona)))))

(defun overlook-service-data (key)
  "Semantic data of persona KEY, for `overlook-data-functions'."
  (pcase key
    ((and `(persona . ,name) (guard overlook-service-mode))
     (when-let* ((persona (seq-find (lambda (persona) (equal (alist-get 'name persona) name))
                                    (alist-get 'personas overlook-service--view))))
       (list :kind "persona" :title name :persona name
             :subtitle (or (alist-get 'description persona) "")
             :description (or (alist-get 'description persona) "")
             :provider (or (car (alist-get 'engines persona)) "?")
             :status "offline")))))

;;; Mode

(defun overlook-service--changed ()
  "Compare notes with the service after some agent here changed."
  (unless overlook-service--syncing
    (overlook-service--sync)))

;;;###autoload
(define-minor-mode overlook-service-mode
  "Have overlook-sessiond start agents, by name, and pass their messages."
  :global t
  :group 'overlook
  (overlook-toggle-hooks
   overlook-service-mode
   '((overlook-agent-changed-hook overlook-service--changed)
     (overlook-agent-restored-hook overlook-service--restored)
     (overlook-agent-row-marks overlook-service--mark)
     (overlook-agent-command-functions overlook-service--continue-commands)
     (overlook-agent-hide-functions overlook-service--persona-p)
     (overlook-sections overlook-service--personas-section -9)
     (overlook-agent-save-functions overlook-service--saved)
     (overlook-data-functions overlook-service-data)
     (kill-emacs-hook overlook-service--bye)
     (agent-shell-mode-hook overlook-service--watch-kill)
     (agent-shell-mode-hook overlook-service--name-canvas -50)))
  (if overlook-service-mode
      (progn
        (overlook-session-host-mode 1)
        (setq overlook-usage-source-function #'overlook-service--usage)
        (overlook-canvas-setup t)
        (advice-add 'overlook-agent-kill :before #'overlook-service--end)
        (advice-add 'overlook-agent-close :around #'overlook-service--close)
        (advice-add 'overlook-agent-forget :before #'overlook-service--forget)
        (advice-add 'overlook-agent-forget-project :before #'overlook-service--forget-project)
        (advice-add 'agent-shell-restart :around #'overlook-service--restart)
        (setq overlook-session-host-command-function #'overlook-service--command
              overlook-session-host-rejoin-function #'overlook-service--rejoin
              overlook-agent-shell-config-function #'overlook-service--config
              overlook-agent-shell-claude-accounts-function #'overlook-service--accounts)
        (dolist (buffer (overlook-agent-buffers))
          (with-current-buffer buffer (overlook-service--watch-kill)))
        (overlook-service--connect))
    (setq overlook-usage-source-function nil)
    (overlook-canvas-setup nil)
    (advice-remove 'overlook-agent-kill #'overlook-service--end)
    (advice-remove 'overlook-agent-close #'overlook-service--close)
    (advice-remove 'overlook-agent-forget #'overlook-service--forget)
    (advice-remove 'overlook-agent-forget-project #'overlook-service--forget-project)
    (advice-remove 'agent-shell-restart #'overlook-service--restart)
    (setq overlook-session-host-command-function nil
          overlook-session-host-rejoin-function #'overlook-session-host--resume-left
          overlook-agent-shell-config-function nil
          overlook-agent-shell-claude-accounts-function nil)
    (overlook-service--disconnect))
  (overlook-refresh))

(overlook-define-key "e" #'overlook-service-edit-persona)

(provide 'overlook-service)
;;; overlook-service.el ends here
