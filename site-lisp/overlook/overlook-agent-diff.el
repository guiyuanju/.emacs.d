;;; overlook-agent-diff.el --- Follow an agent's edits as diffs -*- lexical-binding: t; -*-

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

;; `overlook-agent-diff-mode' shows each file edit an agent finishes as a
;; diff, in a buffer of the agent's own beside it, whether the edit
;; needed approval or not.  The buffer holds the edits of the current
;; turn, newest last; the next prompt starts it afresh.  It pops up only
;; while the agent is shown on the selected frame; otherwise it fills
;; quietly, and `overlook-agent-diff-show' shows it.
;;
;; The diff goes with its agent: it sits in a side window on the right,
;; which other buffers do not take, so showing an agent in a main window
;; brings its diff back, and showing anything else there, such as a file
;; opened from the diff, closes it.  A diff closed by hand beside its
;; agent stays closed, through new edits and visits elsewhere, until
;; `overlook-agent-diff-show'.

;;; Code:

(require 'diff-mode)
(require 'overlook-agent-core)

(defgroup overlook-agent-diff nil
  "Agents' edits shown as diffs as they happen."
  :group 'overlook)

(defcustom overlook-agent-diff-display-action
  '((display-buffer-reuse-window display-buffer-in-side-window)
    (side . right) (slot . 0)
    (window-width . 0.3)
    ;; Else, with `window-combination-resize', it takes a share of the
    ;; width each time the dashboard beside it closes and opens.
    (preserve-size . (t . nil)))
  "How to show an agent's diff buffer beside the agent.
A `display-buffer' action.  Use a side window, which the agent and the
files opened from the diff do not take; in a main window it would be
replaced by them.  Its `window-width' or `window-height', a fraction of
the frame or a number of columns or lines, sizes the window."
  :type 'sexp)

(defcustom overlook-agent-diff-context 3
  "Lines of context around each change."
  :type 'natnum)

(defvar-local overlook-agent-diff--shown nil
  "Tool call IDs whose diffs this diff buffer holds.")

(defvar-local overlook-agent-diff--stale nil
  "Non-nil when this diff buffer holds a past turn's edits.")

(defvar-local overlook-agent-diff--agent nil
  "The agent buffer this diff buffer follows.")

(defvar-local overlook-agent-diff--hidden nil
  "Non-nil when this diff buffer was closed by hand beside its agent.
It is then not shown again until `overlook-agent-diff-show'.")

(defun overlook-agent-diff--buffer-name (agent)
  "Name of AGENT buffer's diff buffer."
  (format "*overlook-diff: %s*" (buffer-name agent)))

(defvar-local overlook-agent-diff--diff nil
  "In an agent buffer, its diff buffer.")

(defun overlook-agent-diff--get (agent)
  "AGENT buffer's diff buffer, or nil.
Looked up from the agent rather than by name: a restarted agent takes
the old one's name, and its diffs are not the new session's."
  (when-let* (((buffer-live-p agent))
              (buffer (buffer-local-value 'overlook-agent-diff--diff agent))
              ((buffer-live-p buffer)))
    buffer))

(defun overlook-agent-diff--agent-killed ()
  "Kill the diff buffer of the agent being killed."
  (when (buffer-live-p overlook-agent-diff--diff)
    (kill-buffer overlook-agent-diff--diff)))

(defun overlook-agent-diff--buffer (agent)
  "AGENT buffer's diff buffer, made when missing."
  (or (overlook-agent-diff--get agent)
      (let ((buffer (generate-new-buffer (overlook-agent-diff--buffer-name agent))))
        (with-current-buffer agent
          (setq overlook-agent-diff--diff buffer)
          (add-hook 'kill-buffer-hook #'overlook-agent-diff--agent-killed nil t))
        (with-current-buffer buffer
          (diff-mode)
          ;; The file holds neither the removed lines nor, after later
          ;; edits, the added ones, so highlight the hunk text alone.
          (setq-local diff-font-lock-syntax 'hunk-only)
          (setq buffer-read-only t
                overlook-agent-diff--agent agent
                default-directory (buffer-local-value 'default-directory agent))
          buffer))))

(defun overlook-agent-diff--run-diff (old new file)
  "Unified diff of strings OLD and NEW of FILE; nil when equal.
It is in Git's format, with FILE relative to `default-directory', so
`diff-font-lock-prettify' turns its header into one line."
  (let ((old-file (make-temp-file "overlook-diff-old"))
        (new-file (make-temp-file "overlook-diff-new"))
        (name (file-relative-name file))
        (coding-system-for-write 'utf-8-unix)
        (coding-system-for-read 'utf-8-unix))
    (unwind-protect
        (progn
          (write-region old nil old-file nil 'silent)
          (write-region new nil new-file nil 'silent)
          (with-temp-buffer
            (call-process diff-command nil t nil
                          (format "-U%d" overlook-agent-diff-context)
                          "--label" (concat "a/" name) "--label" (concat "b/" name)
                          old-file new-file)
            (unless (zerop (buffer-size))
              (goto-char (point-min))
              (insert (format "diff --git a/%s b/%s\n" name name))
              (buffer-string))))
      (delete-file old-file)
      (delete-file new-file))))

(defun overlook-agent-diff--whole (file old new)
  "FILE's text before and after replacing OLD with NEW, as (BEFORE . AFTER).
Agents send an edit as the replaced snippet alone; it is found in FILE,
which already holds NEW, so the diff gets real line numbers and context.
Nil when FILE is unreadable or NEW is not found in it."
  (when (and (> (length new) 0) (file-readable-p file))
    (with-temp-buffer
      (insert-file-contents file)
      (let ((after (buffer-string)))
        (goto-char (point-min))
        (when (search-forward new nil t)
          (replace-match old t t)
          (cons (buffer-string) after))))))

(defun overlook-agent-diff--text (diff)
  "Unified diff of DIFF, an edit (:file F :old OLD :new NEW); nil when empty."
  (let* ((file (plist-get diff :file))
         (old (or (plist-get diff :old) ""))
         (new (or (plist-get diff :new) ""))
         (whole (overlook-agent-diff--whole file old new)))
    (if whole
        (overlook-agent-diff--run-diff (car whole) (cdr whole) file)
      ;; Snippets rarely end in a newline; without one diff marks both sides.
      (let ((line (lambda (text) (if (string-suffix-p "\n" text) text (concat text "\n")))))
        (overlook-agent-diff--run-diff (funcall line old) (funcall line new) file)))))

(defun overlook-agent-diff--add (agent id diffs)
  "Append the edits DIFFS of tool call ID to AGENT's diff buffer.
Return the buffer's position where they start, or nil when nothing was added."
  (let ((buffer (overlook-agent-diff--buffer agent)))
    (with-current-buffer buffer
      (when overlook-agent-diff--stale
        (let ((inhibit-read-only t)) (erase-buffer))
        (setq overlook-agent-diff--stale nil
              overlook-agent-diff--shown nil))
      (unless (member id overlook-agent-diff--shown)
        (push id overlook-agent-diff--shown)
        (let ((texts (delq nil (mapcar #'overlook-agent-diff--text diffs))))
          (when texts
            (let ((inhibit-read-only t)
                  (start (point-max)))
              (save-excursion
                (goto-char start)
                (dolist (text texts) (insert text)))
              start)))))))

(defun overlook-agent-diff--reveal (agent buffer start)
  "Show BUFFER beside AGENT with START at its top, without selecting it."
  (let ((window (or (get-buffer-window buffer)
                    (when (and (get-buffer-window agent)
                               (not (buffer-local-value 'overlook-agent-diff--hidden buffer)))
                      (display-buffer buffer overlook-agent-diff-display-action)))))
    (when (window-live-p window)
      (set-window-point window start)
      (set-window-start window start))))

(defun overlook-agent-diff--event (agent event)
  "Follow EVENT of AGENT buffer: show a finished edit, or start a turn."
  (pcase (plist-get event :type)
    ('prompt
     (when-let* ((buffer (overlook-agent-diff--get agent)))
       (with-current-buffer buffer (setq overlook-agent-diff--stale t))))
    ('tool
     (when-let* (((equal (plist-get event :status) "completed"))
                 (diffs (seq-filter (lambda (diff) (plist-get diff :file))
                                    (plist-get event :diffs)))
                 ((buffer-live-p agent))
                 (start (with-current-buffer agent
                          (overlook-agent-diff--add agent (plist-get event :id) diffs))))
       (overlook-agent-diff--reveal agent (overlook-agent-diff--buffer agent) start)))))

;;;###autoload
(defun overlook-agent-diff-show (agent)
  "Show the diffs of AGENT buffer's edits in this turn, or the last.
Interactively, the agent shown here, else the agent of the diff buffer
at point."
  (interactive
   (list (or (and (overlook-agent-p (current-buffer)) (current-buffer))
             overlook-agent-diff--agent
             (seq-find #'overlook-agent-p
                       (mapcar #'window-buffer (window-list)))
             (user-error "No agent here"))))
  (let ((buffer (overlook-agent-diff--get agent)))
    (unless buffer (user-error "No edits from %s yet" (buffer-name agent)))
    (with-current-buffer buffer (setq overlook-agent-diff--hidden nil))
    (display-buffer buffer overlook-agent-diff-display-action)))

(defun overlook-agent-diff--side-windows (frame)
  "FRAME's side windows showing a diff buffer."
  (seq-filter (lambda (window)
                (and (window-parameter window 'window-side)
                     (buffer-local-value 'overlook-agent-diff--agent (window-buffer window))))
              (window-list frame 'nomini)))

(defun overlook-agent-diff--main-windows (frame)
  "FRAME's windows other than side windows."
  (seq-remove (lambda (window) (window-parameter window 'window-side))
              (window-list frame 'nomini)))

(defun overlook-agent-diff--track (frame)
  "Remember which diff buffers FRAME's side windows show now."
  (set-frame-parameter
   frame 'overlook-agent-diff--windows
   (mapcar (lambda (window) (cons window (window-buffer window)))
           (overlook-agent-diff--side-windows frame))))

(defun overlook-agent-diff--note-closed (frame)
  "Mark the diffs closed by hand on FRAME as hidden.
For `window-state-change-functions', which run after
`overlook-agent-diff--follow' has tracked what it closed itself.  A
diff counts as closed by hand when it is gone from FRAME while its
agent stays shown, so switching to a tab without the agent does not."
  (let ((shown (mapcar #'window-buffer (overlook-agent-diff--main-windows frame))))
    (pcase-dolist (`(,window . ,buffer)
                   (frame-parameter frame 'overlook-agent-diff--windows))
      (when (and (buffer-live-p buffer)
                 (not (and (window-live-p window) (eq (window-buffer window) buffer)))
                 (not (get-buffer-window buffer frame))
                 (memq (buffer-local-value 'overlook-agent-diff--agent buffer) shown))
        (with-current-buffer buffer (setq overlook-agent-diff--hidden t))))
    (overlook-agent-diff--track frame)))

(defun overlook-agent-diff--follow (frame)
  "Pair FRAME's diff side window with the agent its main windows show.
For `window-buffer-change-functions'.  Acts only when a main window
changed buffer, and does not bring back a diff closed by hand."
  (let* ((main (overlook-agent-diff--main-windows frame))
         (changed (seq-remove (lambda (window) (eq (window-old-buffer window) (window-buffer window)))
                              main))
         (agent (seq-find #'overlook-agent-p (mapcar #'window-buffer changed)))
         (diff (and agent (overlook-agent-diff--get agent)))
         (shown (mapcar #'window-buffer main)))
    (when changed
      (dolist (window (overlook-agent-diff--side-windows frame))
        (let ((buffer (window-buffer window)))
          (unless (if agent
                      (eq buffer diff)
                    (memq (buffer-local-value 'overlook-agent-diff--agent buffer) shown))
            (ignore-errors (delete-window window)))))
      (when (and diff
                 (not (buffer-local-value 'overlook-agent-diff--hidden diff))
                 (not (get-buffer-window diff frame)))
        (with-selected-frame frame
          (display-buffer diff overlook-agent-diff-display-action)))
      (overlook-agent-diff--track frame))))

;;;###autoload
(define-minor-mode overlook-agent-diff-mode
  "Show each file edit an agent finishes as a diff beside the agent."
  :global t
  :group 'overlook-agent-diff
  (overlook-toggle-hooks
   overlook-agent-diff-mode
   '((overlook-agent-event-functions overlook-agent-diff--event)
     (window-buffer-change-functions overlook-agent-diff--follow)
     (window-state-change-functions overlook-agent-diff--note-closed))))

(provide 'overlook-agent-diff)
;;; overlook-agent-diff.el ends here
