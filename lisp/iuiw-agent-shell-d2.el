;;; iuiw-agent-shell-d2.el --- Render d2 diagrams in agent-shell -*- lexical-binding: t; -*-

;;; Commentary:
;; agent 回复里的 ```d2 代码块用 d2 CLI 渲染成 SVG 图片，替换掉源码显示；
;; 复制为 markdown 时仍得到源码。挂在 `agent-shell-markdown-render-functions' 上。
;;
;; 用 d2 不用 mermaid：mermaid 只能靠浏览器排版（mmdc 要拉起 headless Chrome），
;; d2 是原生程序，几毫秒出 SVG，文字是普通 <text>，Emacs 的 librsvg 画得出来。
;; 所以同时在系统提示里让 agent 画图用 d2。agent-ui 的提示词接在后面，要 agent 把图画到
;; 画布上（graph、mermaid），并声明优先于其他画图的指引，所以这里明确盖过它：静态的图留在回复里。

;;; Code:

(require 'map)
(require 'agent-shell-markdown)
(require 'image)
(require 'iuiw-agent-shell-image)
(require 'iuiw-layout)

(defgroup iuiw-agent-shell-d2 nil
  "Render d2 diagrams in agent-shell."
  :group 'agent-shell)

(defcustom iuiw-agent-shell-d2-program "d2"
  "The d2 executable."
  :type 'string)

(defcustom iuiw-agent-shell-d2-themes '((dark . 200) (light . 0))
  "D2 theme id for each frame `background-mode'."
  :type '(alist :key-type symbol :value-type integer))

(defconst iuiw-agent-shell-d2-system-prompt
  "To draw a diagram, write it in D2 (d2lang.com) in a ```d2 fenced block,
never Mermaid.  The client renders d2 blocks as images.
Static diagrams (architecture, flows, relations) stay in your reply as d2,
not on the Agent UI canvas; this overrides Agent UI's guidance on diagrams.
Use the canvas for what changes as you work, for data (tables, charts,
figures) and for questions."
  "Tells the agent to draw diagrams in d2.")

(defvar iuiw-agent-shell-d2--cache (make-hash-table :test #'equal)
  "SVG bytes, or :error, keyed by (THEME . SOURCE).
Streaming passes and session restores render the same block again.")

(defun iuiw-agent-shell-d2--svg (source theme)
  "Return SOURCE rendered with d2 THEME as unibyte SVG, or :error."
  (with-memoization (gethash (cons theme source) iuiw-agent-shell-d2--cache)
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (let ((coding-system-for-write 'utf-8)
            (coding-system-for-read 'binary))
        (if (eq 0 (call-process-region
                   source nil iuiw-agent-shell-d2-program nil '(t nil) nil
                   "--theme" (number-to-string theme) "--pad" "16" "-" "-"))
            (buffer-string)
          :error)))))

(defun iuiw-agent-shell-d2-open (&optional event)
  "Show the d2 image at point, or clicked with EVENT, in its own buffer.
It takes the main area and the right side until quit; zoom with +/-."
  (interactive (list last-nonmenu-event))
  (when (mouse-event-p event)
    (mouse-set-point event))
  (let ((image (or (ignore-errors (image--get-image))
                   (user-error "No d2 image here"))))
    (with-current-buffer (get-buffer-create "*d2*")
      (let ((inhibit-read-only t))
        (fundamental-mode)
        (erase-buffer)
        (set-buffer-multibyte nil)
        (insert (plist-get (cdr image) :data))
        ;; The zoom commands look for the image at point.
        (goto-char (point-min)))
      (image-mode)
      (select-window (iuiw-layout-display (current-buffer) 'focus)))))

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
    (let ((theme (alist-get (frame-parameter nil 'background-mode)
                            iuiw-agent-shell-d2-themes 0)))
      (dolist (block (map-elt context :source-blocks))
        (when-let* (((equal (map-elt block :language) "d2"))
                    ((map-elt block :complete))
                    (body (map-elt block :body))
                    (start (marker-position (map-nested-elt block '(:block :start))))
                    (end (marker-position (map-nested-elt block '(:block :end))))
                    ((<= (point-min) start end (point-max)))
                    ((not (get-text-property start 'agent-shell-markdown-frozen)))
                    (svg (iuiw-agent-shell-d2--svg body theme))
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
