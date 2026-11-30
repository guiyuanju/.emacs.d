;;; iuiw-hl-line.el --- Current-line highlight over inlay hints -*- lexical-binding: t; -*-

;;; Commentary:
;; Emacs 画 overlay 的 before-string / after-string 时只用字符串自己的 face，
;; 不叠加别的 overlay 的 face（调高 hl-line overlay 的优先级也没用，实测
;; Emacs 31），所以当前行里 Eglot 的参数和类型提示没有 hl-line 背景。
;; 这里在 hl-line 每次重画后，给它所在行的提示字符串追加 hl-line 的 face，
;; 离开时换回原字符串。

;;; Code:

(require 'cl-lib)
(require 'seq)

(defvar iuiw-hl-line--hints nil
  "Inlay-hint overlays whose strings carry a line-highlight face.")

(defconst iuiw-hl-line--string-props '(before-string after-string))

(defun iuiw-hl-line--restore (ov)
  "Put back OV's original hint strings."
  (when (overlay-buffer ov)
    (dolist (prop iuiw-hl-line--string-props)
      (when-let* ((orig (overlay-get ov (intern (format "iuiw-hl-line-%s" prop)))))
        (overlay-put ov prop orig)))
    (overlay-put ov 'iuiw-hl-line-face nil)
    (overlay-put ov 'iuiw-hl-line-window nil)))

(defun iuiw-hl-line--highlight (ov face window)
  "Give OV's hint strings FACE behind their own, for WINDOW's line."
  (unless (eq (overlay-get ov 'iuiw-hl-line-face) face)
    (dolist (prop iuiw-hl-line--string-props)
      (let* ((key (intern (format "iuiw-hl-line-%s" prop)))
             (orig (or (overlay-get ov key) (overlay-get ov prop))))
        (when (stringp orig)
          (let ((str (copy-sequence orig)))
            ;; Appended, so the hint keeps its own foreground and height.
            (add-face-text-property 0 (length str) face t str)
            (overlay-put ov key orig)
            (overlay-put ov prop str)))))
    (overlay-put ov 'iuiw-hl-line-face face))
  (unless (eq (overlay-get ov 'iuiw-hl-line-window) window)
    (overlay-put ov 'iuiw-hl-line-window window))
  (cl-pushnew ov iuiw-hl-line--hints))

(defun iuiw-hl-line-hints (window)
  "Extend WINDOW's line highlight over the inlay hints on that line.
Meant as :after advice on `global-hl-line-window-redisplay'."
  (let* ((rol (window-parameter window 'hl-line-overlay))
         (live (and (overlayp rol) (overlay-buffer rol)))
         (wanted (and live
                      (seq-filter (lambda (ov) (overlay-get ov 'eglot--inlay-hint))
                                  (overlays-in (overlay-start rol)
                                               (overlay-end rol))))))
    (setq iuiw-hl-line--hints
          (seq-filter
           (lambda (ov)
             (let ((owner (overlay-get ov 'iuiw-hl-line-window)))
               (cond ((not (overlay-buffer ov)) nil)
                     ((and (eq owner window) (not (memq ov wanted)))
                      (iuiw-hl-line--restore ov) nil)
                     ((not (window-live-p owner))
                      (iuiw-hl-line--restore ov) nil)
                     (t t))))
           iuiw-hl-line--hints))
    (dolist (ov wanted)
      (iuiw-hl-line--highlight ov (overlay-get rol 'face) window))))

(provide 'iuiw-hl-line)
;;; iuiw-hl-line.el ends here
