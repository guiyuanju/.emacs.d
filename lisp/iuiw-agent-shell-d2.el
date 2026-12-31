;;; iuiw-agent-shell-d2.el --- Render d2 diagrams in agent-shell -*- lexical-binding: t; -*-

;;; Commentary:
;; agent 回复里的 ```d2 代码块显示成 SVG 图片，替换掉源码显示；
;; 复制为 markdown 时仍得到源码。挂在 `agent-shell-markdown-render-functions' 上。
;;
;; 图由 `overlook diagram' 画（里面是 d2 CLI），和手机页同一份代码；不经过服务，约 0.1 秒，
;; 所以可以同步等。让 agent 用 d2 画图的提示也在 overlookd 里，不启动自 Emacs 的 agent 也有。

;;; Code:

(require 'map)
(require 'agent-shell-markdown)
(require 'image)
(require 'iuiw-agent-shell-image)

(declare-function iuiw-image-view "iuiw-image-view")

(defgroup iuiw-agent-shell-d2 nil
  "Render d2 diagrams in agent-shell."
  :group 'agent-shell)

(defcustom iuiw-agent-shell-d2-program "overlook"
  "The overlook executable, whose `diagram' draws D2."
  :type 'string)

(defvar iuiw-agent-shell-d2--cache (make-hash-table :test #'equal)
  "SVG bytes, or :error, keyed by (DARK . SOURCE).
Streaming passes and session restores render the same block again.")

(defun iuiw-agent-shell-d2--svg (source dark)
  "Return SOURCE rendered as unibyte SVG, for a DARK background or a light one, or :error."
  (with-memoization (gethash (cons dark source) iuiw-agent-shell-d2--cache)
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (let ((coding-system-for-write 'utf-8)
            (coding-system-for-read 'binary))
        (if (eq 0 (apply #'call-process-region
                         source nil iuiw-agent-shell-d2-program nil '(t nil) nil
                         "diagram" (and dark '("--dark"))))
            (buffer-string)
          :error)))))

(defun iuiw-agent-shell-d2-open (&optional event)
  "Show the d2 image at point, or clicked with EVENT, in the image viewer."
  (interactive (list last-nonmenu-event))
  (when (mouse-event-p event)
    (mouse-set-point event))
  (let ((image (or (ignore-errors (image--get-image))
                   (user-error "No d2 image here"))))
    (iuiw-image-view (image-property image :data) "image/svg+xml")))

(defvar-keymap iuiw-agent-shell-d2-image-map
  :doc "Keys on a d2 image: RET or click opens it large; `image-map' zooms in place."
  :parent image-map
  "RET" #'iuiw-agent-shell-d2-open
  "<mouse-1>" #'iuiw-agent-shell-d2-open)

(defun iuiw-agent-shell-d2--image (svg)
  "Return an image of SVG sized as a preview; see `iuiw-agent-shell-d2-open'."
  ;; d2 writes its labels at 16px, larger than the text around the image.
  (apply #'create-image svg 'svg t :scale 0.85
         (iuiw-agent-shell-image-size-limits)))

(defun iuiw-agent-shell-d2-render (context)
  "Show finished ```d2 blocks in CONTEXT as images.
For `agent-shell-markdown-render-functions'.  A block d2 rejects is
left to the built-in passes, which show it as code."
  (when (and (display-images-p)
             (executable-find iuiw-agent-shell-d2-program))
    (let ((dark (eq (frame-parameter nil 'background-mode) 'dark)))
      (dolist (block (map-elt context :source-blocks))
        (when-let* (((equal (map-elt block :language) "d2"))
                    ((map-elt block :complete))
                    (body (map-elt block :body))
                    (start (marker-position (map-nested-elt block '(:block :start))))
                    (end (marker-position (map-nested-elt block '(:block :end))))
                    ((<= (point-min) start end (point-max)))
                    ((not (get-text-property start 'agent-shell-markdown-frozen)))
                    (svg (iuiw-agent-shell-d2--svg body dark))
                    ((stringp svg)))
          ;; The block ends after the closing fence's newline; leave that
          ;; newline undisplayed so the next line starts below the image.
          (when (and (< start end) (eq (char-before end) ?\n))
            (setq end (1- end)))
          (add-text-properties
           start end
           `(display ,(iuiw-agent-shell-d2--image svg)
                     keymap ,iuiw-agent-shell-d2-image-map
                     agent-shell-markdown-frozen t
                     agent-shell-markdown-source
                     ,(buffer-substring-no-properties start end)
                     rear-nonsticky (display keymap agent-shell-markdown-frozen
                                             agent-shell-markdown-source)))))))
  nil)

(provide 'iuiw-agent-shell-d2)
;;; iuiw-agent-shell-d2.el ends here
