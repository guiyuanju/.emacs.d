;;; overlook-canvas.el --- What agents show beside their sessions -*- lexical-binding: t; -*-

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

;; An agent run by the service shows plans, progress, tables and charts
;; with "overlook ui".  The service keeps them and tells every frontend;
;; here the package agent-ui draws them, if it is there.  The service
;; tells of a session's canvas whole, and only what changed is drawn.
;;
;; agent-ui's own command goes on working beside this.  Its canvases are
;; not kept for sessions whose canvas the service has.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(declare-function agent-ui-show "agent-ui-canvas" (component &rest args))
(declare-function agent-ui-update "agent-ui-canvas" (id patch &rest args))
(declare-function agent-ui-remove "agent-ui-canvas" (id &rest args))
(declare-function agent-ui-get "agent-ui-canvas" (id &rest args))
(declare-function agent-ui-set-title "agent-ui-canvas" (title &rest args))
(declare-function agent-ui-session-name "agent-ui-agent" (buffer))
(declare-function agent-ui-error-message "agent-ui-core" (err))

(defvar overlook-canvas--held (make-hash-table :test #'equal)
  "The canvases the service told of, plists, by session.")

(defvar-local overlook-canvas--drawn nil "The canvas last drawn for this agent.")
(defvar-local overlook-canvas--shown nil
  "The components drawn for this agent, as the service had them, by id.")
(dolist (variable '(overlook-canvas--drawn overlook-canvas--shown))
  (put variable 'permanent-local t))

(defun overlook-canvas-available-p ()
  "Non-nil when there is something to draw canvases with."
  (and (locate-library "agent-ui") t))

(defun overlook-canvas--load ()
  "Load what draws canvases; nil without it."
  (and (require 'agent-ui nil t) (require 'agent-ui-parts nil t)))

(defun overlook-canvas-line-p (line)
  "Non-nil when LINE, which the service wrote, tells of a canvas."
  (string-prefix-p "{\"canvas\":" line))

(defun overlook-canvas-take (line)
  "Keep the canvas LINE tells of and return its session."
  (let* ((told (plist-get (json-parse-string line :object-type 'plist :array-type 'list
                                             :null-object nil :false-object :false)
                          :canvas))
         (session (plist-get told :session)))
    (puthash session (plist-get told :canvas) overlook-canvas--held)
    session))

(defun overlook-canvas--component (component)
  "COMPONENT as agent-ui is to have it.
What is finished stays until the service drops it."
  (if (member (plist-get component :type) '("steps" "progress"))
      (append component '(:close :false))
    component))

(defun overlook-canvas--patch (old new)
  "What makes component OLD into NEW, nil taking a property away."
  (append (cl-loop for (key value) on new by #'cddr
                   unless (equal value (plist-get old key)) append (list key value))
          (cl-loop for (key _) on old by #'cddr
                   unless (plist-member new key) append (list key nil))))

(defun overlook-canvas--there-p (id canvas)
  "Non-nil when CANVAS shows a component ID."
  (condition-case nil (and (agent-ui-get id :canvas canvas) t)
    (error nil)))

(defun overlook-canvas--put (component old canvas)
  "Show COMPONENT on CANVAS, in place of OLD if that is there."
  (let ((id (plist-get component :id)))
    (condition-case err
        (if (and old (equal (plist-get old :type) (plist-get component :type))
                 (overlook-canvas--there-p id canvas))
            (when-let* ((patch (overlook-canvas--patch old component)))
              (agent-ui-update id patch :canvas canvas))
          (agent-ui-show (overlook-canvas--component component) :canvas canvas))
      (error
       (agent-ui-show (list :id id :type "text" :face "muted"
                            :title (plist-get component :title)
                            :text (format "This %s cannot be drawn here: %s"
                                          (plist-get component :type) (agent-ui-error-message err)))
                      :canvas canvas)))))

(defun overlook-canvas-draw (buffer session)
  "Draw what the agent of SESSION, in BUFFER, shows."
  (when-let* ((canvas (gethash session overlook-canvas--held))
              ((not (eq canvas (buffer-local-value 'overlook-canvas--drawn buffer))))
              ((overlook-canvas--load)))
    (with-current-buffer buffer
      (let* ((name (agent-ui-session-name buffer))
             (components (plist-get canvas :components))
             (before overlook-canvas--shown)
             (title (plist-get canvas :title)))
        (setq overlook-canvas--drawn canvas
              overlook-canvas--shown (mapcar (lambda (component)
                                               (cons (plist-get component :id) component))
                                             components))
        (dolist (component components)
          (let ((old (alist-get (plist-get component :id) before nil nil #'equal)))
            (unless (and old (equal old component)
                         (overlook-canvas--there-p (plist-get component :id) name))
              (overlook-canvas--put component old name))))
        ;; After the new ones, as a canvas that is empty for a moment closes.
        (dolist (old before)
          (when (and (not (assoc (car old) overlook-canvas--shown))
                     (overlook-canvas--there-p (car old) name))
            (agent-ui-remove (car old) :canvas name)))
        (when (and components title)
          (ignore-errors (agent-ui-set-title title :canvas name)))))))

(defun overlook-canvas-setup (on)
  "Keep canvases here only for agents of which the service has none, if ON."
  (if on
      (advice-add 'agent-ui-persist-file :filter-return #'overlook-canvas--filter-file)
    (advice-remove 'agent-ui-persist-file #'overlook-canvas--filter-file)))

(defun overlook-canvas--filter-file (file)
  "FILE where agent-ui keeps a canvas, unless the service keeps that."
  (and file
       (not (gethash (car (split-string (file-name-base file) "@")) overlook-canvas--held))
       file))

(provide 'overlook-canvas)
;;; overlook-canvas.el ends here
