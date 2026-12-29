;;; iuiw-agent-ui.el --- Tall images sliced, questions refused on the Agent UI canvas -*- lexical-binding: t; -*-

;;; Commentary:
;; Emacs 把一张图当成一行，比窗口高的图滚动时会整行跳过，看不全。这里把画布上的
;; 高图切成一行高的条，每条占一行，就能像文字一样逐行滚动。agent-ui 自己只在
;; 带边框的 panel 里这样做（`agent-ui-panel--sliced'）。
;;
;; 切在组件画成文本之后、写进画布之前：画布按行比较来增量重画，两次画的行一致
;; 才能对上。快照、PDF 直接调用 `agent-ui-render'，不切。
;;
;; 画布只显示，不提问：agent 自己的提问工具在 agent-shell 里有界面，手机上也能答。
;; 命令和 MCP 工具都经过 `agent-ui-do'，在那里拒绝，已经在跑的 session 也管得到。

;;; Code:

(require 'cl-lib)
(require 'agent-ui)
(require 'agent-ui-canvas)
(require 'agent-ui-panel)
(require 'agent-ui-request)

(defcustom iuiw-agent-ui-slice-rows 6
  "Slice images on the canvas taller than this many text lines."
  :type 'integer
  :group 'agent-ui)

(defvar iuiw-agent-ui--drawing nil
  "Non-nil while the canvas draws a component, until its outermost render.")

(defun iuiw-agent-ui--fit (image size lh)
  "Return (IMAGE WIDTH ROWS): IMAGE of SIZE made whole lines of LH pixels high.
A last slice shorter than its line would leave a gap above it.  An SVG
is padded, keeping its size; other images shrink by less than a line."
  (pcase-let* ((`(,w . ,h) size)
               (props (cdr image))
               (data (plist-get props :data)))
    (cond
     ((zerop (mod h lh)) (list image w (/ h lh)))
     ((and (eq (plist-get props :type) 'svg) data
           (memql (or (plist-get props :scale) 1) '(1 1.0))
           (string-prefix-p "<svg" data))
      (let ((rows (ceiling h lh)))
        (list (agent-ui-image
               (create-image
                (format "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"%d\" height=\"%d\">%s</svg>"
                        w (* rows lh) data)
                'svg t :scale 1 :ascent 'center))
              w rows)))
     (t
      (let* ((rows (/ h lh))
             (width (max 1 (round (* w (* rows lh)) h)))
             (props (cl-loop for (key value) on props by #'cddr
                             unless (memq key '(:width :height :max-width :max-height :scale))
                             nconc (list key value))))
        (list `(image ,@props :scale 1 :width ,width :height ,(* rows lh))
              width rows))))))

(defun iuiw-agent-ui--runs (line)
  "Return LINE's (START END DISPLAY) runs of one `display' value each."
  (let ((pos 0) runs)
    (while (< pos (length line))
      (let ((next (or (next-single-property-change pos 'display line)
                      (length line))))
        (push (list pos next (get-text-property pos 'display line)) runs)
        (setq pos next)))
    (nreverse runs)))

(defun iuiw-agent-ui--slice-line (line lh cw)
  "Return LINE as text lines LH pixels high if it has a tall image, else itself.
Images side by side are cut together.  What is beside them stays on the
first line, with blanks (CW pixels a column) below it."
  (let* ((runs (iuiw-agent-ui--runs line))
         (cuts (mapcar
                (lambda (run)
                  (when-let* ((image (nth 2 run))
                              ((eq (car-safe image) 'image))
                              (size (agent-ui-panel--image-size image))
                              ((> (cdr size) (* iuiw-agent-ui-slice-rows lh))))
                    (iuiw-agent-ui--fit image size lh)))
                runs))
         (rows (apply #'max 0 (mapcar (lambda (cut) (or (nth 2 cut) 0)) cuts))))
    (if (zerop rows)
        line
      (mapconcat
       (lambda (row)
         (cl-loop
          for (start end display) in runs
          for cut in cuts
          concat
          (pcase cut
            ;; The first slice keeps the text under the image; all of them
            ;; keep its button.
            (`(,image ,width ,height)
             (let ((text (if (zerop row)
                             (substring line start end)
                           (apply #'propertize " " (text-properties-at start line)))))
               (propertize text 'display
                           (if (< row height)
                               `((slice 0 ,(* row lh) ,width ,lh) ,image)
                             `(space :width (,width))))))
            (_
             (if (zerop row)
                 (substring line start end)
               (let ((pixels (or (agent-ui-panel--pixels (substring line start end) cw) 0)))
                 (if (and (null display) (string-blank-p (substring line start end)))
                     (substring line start end)
                   (propertize " " 'display `(space :width (,pixels))))))))))
       (number-sequence 0 (1- rows)) "\n"))))

(defun iuiw-agent-ui--slice (text ctx)
  "Return TEXT, drawn for CTX, with its tall images cut into lines."
  (let ((lh (plist-get ctx :line-height))
        (cw (plist-get ctx :char-width)))
    (if (and (plist-get ctx :graphic) lh cw
             (text-property-not-all 0 (length text) 'display nil text))
        (mapconcat (lambda (line) (iuiw-agent-ui--slice-line line lh cw))
                   (split-string text "\n") "\n")
      text)))

(defun iuiw-agent-ui--draw-a (draw &rest args)
  "Call DRAW with ARGS, its component's tall images sliced."
  (let ((iuiw-agent-ui--drawing t))
    (apply draw args)))

(defun iuiw-agent-ui--render-a (render component ctx)
  "RENDER COMPONENT for CTX; slice its images if the canvas is drawing it.
Not its children's: a panel measures theirs whole."
  (if iuiw-agent-ui--drawing
      (iuiw-agent-ui--slice
       (let ((iuiw-agent-ui--drawing nil))
         (funcall render component ctx))
       ctx)
    (funcall render component ctx)))

(defconst iuiw-agent-ui--asking-types '("choice" "compare" "confirm" "form" "rank" "slider")
  "The types of components that ask the user something.")

(defconst iuiw-agent-ui--asking-properties '(:approve :accept :select)
  "The properties that make other components ask the user something.")

(defun iuiw-agent-ui--asks (component)
  "What in COMPONENT, or a change to one, asks the user something, or nil."
  (when (plistp component)
    (or (car (member (plist-get component :type) iuiw-agent-ui--asking-types))
        (cl-loop for property in iuiw-agent-ui--asking-properties
                 unless (memq (plist-get component property) '(nil :false))
                 return (substring (symbol-name property) 1))
        (seq-some #'iuiw-agent-ui--asks (plist-get component :children)))))

(defun iuiw-agent-ui--refuse-asking (op _id payload _canvas)
  "Signal an error if OP with PAYLOAD would ask the user something."
  (when-let* (((member op '("show" "update" "append")))
              (what (iuiw-agent-ui--asks payload)))
    (agent-ui--fail "%s: the canvas only shows here, it asks nothing (%s).  \
Ask with your own tool for asking the user (AskUserQuestion or the like), or in your reply" op what)))

(defun iuiw-agent-ui-setup ()
  "Slice tall images on every canvas, and let none ask the user."
  (advice-add 'agent-ui-do :before #'iuiw-agent-ui--refuse-asking)
  (advice-add 'agent-ui--draw-here-1 :around #'iuiw-agent-ui--draw-a)
  (advice-add 'agent-ui-render :around #'iuiw-agent-ui--render-a))

(provide 'iuiw-agent-ui)
;;; iuiw-agent-ui.el ends here
