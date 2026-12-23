;;; iuiw-agent-shell-image.el --- Slice tall images in agent-shell -*- lexical-binding: t; -*-

;;; Commentary:
;; 高图占一整行时，光标和滚动一步跨过整张图，比窗口高的图看不全。这里把独占一行的高图
;; 换成多行占位字符，每行显示图的一条，像 shr 的切片一样逐行滚动。
;;
;; 必须换成真的多行文本：display 或 overlay 字符串里的换行，光标进不去。
;; agent-shell 只认得没切的图（`display' 的 car 是 `image'），所以它改图片尺寸前先还原，
;; 改完再切。
;;
;; 图在对话里只作预览，宽高都有上限（按字数和行数算，不随窗口变）；细看用 RET 放大。

;;; Code:

(require 'cl-lib)
(require 'image)
(require 'text-property-search)
(require 'agent-shell-markdown)

(defcustom iuiw-agent-shell-image-max-lines 10
  "Slice images taller than this many text lines."
  :type 'natnum
  :group 'agent-shell)

(defcustom iuiw-agent-shell-image-max-size '(90 . 30)
  "Largest size an image is first shown at, as (COLUMNS . LINES).
agent-shell limits the width of the images it renders itself with
`agent-shell-markdown-image-max-width', so only LINES applies to those."
  :type '(cons natnum natnum)
  :group 'agent-shell)

(defconst iuiw-agent-shell-image--placeholder "\N{OBJECT REPLACEMENT CHARACTER}"
  "Text under each slice.
Not a blank: agent-shell's passes collapse blank lines.")

(defvar iuiw-agent-shell-image--point nil
  "Marker at the point to restore, moved along when its image is replaced.")

(defmacro iuiw-agent-shell-image--without-edit (&rest body)
  "Run BODY, which changes how images are laid out, as no edit of the buffer.
Point stays where it was, on the same image if it was on one."
  (declare (indent 0) (debug t))
  `(let ((inhibit-read-only t)
         (inhibit-field-text-motion t)
         (buffer-undo-list t)
         (modified (buffer-modified-p))
         (iuiw-agent-shell-image--point (point-marker)))
     (unwind-protect (progn ,@body)
       (goto-char iuiw-agent-shell-image--point)
       (set-marker iuiw-agent-shell-image--point nil)
       (restore-buffer-modified-p modified))))

(defun iuiw-agent-shell-image--replace (start end text)
  "Replace START to END with TEXT, keeping markers at END after it."
  (let ((length (- end start))          ; END may be a marker, moved by the insert
        (offset (- iuiw-agent-shell-image--point start)))
    (goto-char start)
    (insert text)
    (delete-region (point) (+ (point) length))
    (when (< -1 offset length)
      (set-marker iuiw-agent-shell-image--point
                  (+ start (min offset (1- (length text))))))))

(defun iuiw-agent-shell-image-size-limits ()
  "Return `iuiw-agent-shell-image-max-size' as image properties in pixels."
  (list :max-width (* (car iuiw-agent-shell-image-max-size) (frame-char-width))
        :max-height (* (cdr iuiw-agent-shell-image-max-size) (frame-char-height))))

(defun iuiw-agent-shell-image--cap (pos image)
  "Limit the height of IMAGE at POS, unless it was given a size of its own.
That is one from its markdown, or from scaling it or the whole buffer."
  (when (and (eq (get-text-property pos 'agent-shell-markdown-image-width-ratio)
                 'default)
             (not (local-variable-p 'agent-shell-markdown-image-max-width))
             (not (image-property image :max-height)))
    (setf (image-property image :max-height)
          (plist-get (iuiw-agent-shell-image-size-limits) :max-height))
    (setf (image-property image :iuiw-capped) t)))

(defun iuiw-agent-shell-image--uncap (image)
  "Undo `iuiw-agent-shell-image--cap' on IMAGE.
agent-shell carries an image's height limit over when it resizes it,
which would keep a tall image from growing."
  (when (image-property image :iuiw-capped)
    (setf (image-property image :max-height) nil)
    (setf (image-property image :iuiw-capped) nil)))

(defun iuiw-agent-shell-image--slice (start end)
  "Slice the image displayed over START to END if it is tall.
Return non-nil if it was."
  (let* ((image (get-text-property start 'display))
         (line (frame-char-height))
         (indent (buffer-substring (progn (goto-char start) (pos-bol)) start)))
    (when-let* (((string-blank-p indent))
                ((progn (goto-char end) (looking-at-p "[ \t]*$")))
                ;; An image attached to the prompt deletes itself on any edit.
                ((not (get-text-property start 'agent-shell-context-image)))
                (size (ignore-errors (image-size image t)))
                (width (ceiling (car size)))
                (height (ceiling (cdr size)))
                ((> height (* line iuiw-agent-shell-image-max-lines))))
      (let* ((props (text-properties-at start))
             (saved (list :text (buffer-substring-no-properties start end)
                          :preview (plist-get props 'agent-shell-markdown-preview)))
             ;; Two lines each: images sit half above the baseline, so a slice
             ;; one line tall next to an indent would leave gaps.
             (step (* 2 line))
             (rows (cl-loop
                    for y from 0 below height by step
                    collect (propertize
                             iuiw-agent-shell-image--placeholder
                             'display `((slice 0 ,y ,width ,(min step (- height y)))
                                        ,image))))
             (text (string-join rows (concat (propertize "\n" 'line-height t)
                                             (substring-no-properties indent)))))
        ;; Every character carries the image's own properties: a gap would
        ;; split the message body and the source that copying restores.
        (setq props (cl-loop for (key value) on props by #'cddr
                             unless (memq key '(display agent-shell-markdown-preview))
                             nconc (list key value)))
        (add-text-properties 0 (length text) props text)
        (add-text-properties 0 (length text)
                             (list 'iuiw-agent-shell-image saved
                                   'agent-shell-markdown-frozen t)
                             text)
        (unless (plist-get props 'agent-shell-markdown-source)
          (put-text-property 0 (length text) 'agent-shell-markdown-source
                             (plist-get saved :text) text))
        (iuiw-agent-shell-image--replace start end text)
        t))))

(defun iuiw-agent-shell-image--unslice (start end)
  "Put the whole image back over the slices at START to END."
  (let* ((props (copy-sequence (text-properties-at start)))
         (saved (plist-get props 'iuiw-agent-shell-image))
         (text (copy-sequence (plist-get saved :text))))
    (setq props (plist-put props 'display (cadr (plist-get props 'display))))
    (setq props (plist-put props 'agent-shell-markdown-preview
                           (plist-get saved :preview)))
    (setq props (plist-put props 'iuiw-agent-shell-image nil))
    (set-text-properties 0 (length text) props text)
    (iuiw-agent-shell-image--replace start end text)))

(defun iuiw-agent-shell-image-slice-all ()
  "Slice the tall images in the accessible part of the buffer."
  (when (display-images-p)
    ;; The frontier of streaming renders is an offset from `point-min'.
    (let ((frontier (and (< (point-min) (point-max))
                         (get-text-property (point-min)
                                            'agent-shell-markdown-watermark))))
      (when frontier
        (setq frontier (copy-marker (+ (point-min) frontier) t)))
      (iuiw-agent-shell-image--without-edit
        (let ((pos (point-min)) sliced)
          (while (< pos (point-max))
            (let ((end (copy-marker
                        (next-single-property-change pos 'display nil (point-max)))))
              (when-let* ((image (get-text-property pos 'display))
                          ((eq (car-safe image) 'image)))
                (iuiw-agent-shell-image--cap pos image)
                (when (iuiw-agent-shell-image--slice pos end)
                  (setq sliced t)))
              (setq pos (marker-position end))
              (set-marker end nil)))
          (when (and frontier sliced)
            (put-text-property (point-min) (1+ (point-min))
                               'agent-shell-markdown-watermark
                               (- frontier (point-min))))))
      (when frontier (set-marker frontier nil)))))

(defun iuiw-agent-shell-image-unslice-all (predicate)
  "Put back the sliced images for which PREDICATE holds.
It is called with the position of each and its image.  Images left
whole lose the height limit that slicing puts on them."
  (iuiw-agent-shell-image--without-edit
    (goto-char (point-min))
    (let (match)
      (while (setq match (text-property-search-forward 'iuiw-agent-shell-image))
        (let ((start (prop-match-beginning match)))
          (when (funcall predicate start (image--get-image start))
            (iuiw-agent-shell-image--unslice start (prop-match-end match))))))
    (goto-char (point-min))
    (let (match)
      (while (setq match (text-property-search-forward
                          'display nil
                          (lambda (_ display) (eq (car-safe display) 'image))))
        (iuiw-agent-shell-image--uncap (prop-match-value match))))))

(defun iuiw-agent-shell-image-refit (position)
  "Slice the image at POSITION again if it is sliced, after its size changed."
  (when-let* ((saved (get-text-property position 'iuiw-agent-shell-image)))
    (let* ((start (previous-single-property-change
                   (1+ position) 'iuiw-agent-shell-image nil (point-min)))
           (offset (- (point) start)))
      (iuiw-agent-shell-image-unslice-all
       (lambda (pos _image)
         (eq saved (get-text-property pos 'iuiw-agent-shell-image))))
      (iuiw-agent-shell-image-slice-all)
      ;; Back to the slice point was on, for the next step of zooming.
      (when-let* (((<= 0 offset))
                  ((get-text-property start 'iuiw-agent-shell-image))
                  (end (next-single-property-change
                        start 'iuiw-agent-shell-image nil (point-max)))
                  ((< (point) end)))
        (goto-char (min (+ start offset) (1- end)))))))

;;; Advice

(defun iuiw-agent-shell-image-cap-attached (image)
  "Limit the height of IMAGE, attached to a prompt.
:filter-return advice for `agent-shell--load-image', which only limits
the width."
  (when image
    (setf (image-property image :max-height)
          (plist-get (iuiw-agent-shell-image-size-limits) :max-height)))
  image)

(defun iuiw-agent-shell-image-slice-after (&rest _)
  "Slice tall images; :after advice for `agent-shell-markdown-replace-markup'."
  (iuiw-agent-shell-image-slice-all))

(defun iuiw-agent-shell-image-around-rerender (fn &rest args)
  "Around advice for `agent-shell-markdown-rerender-images', FN with ARGS.
Only images it will resize are put back, so the others stay still."
  (when-let* ((window (get-buffer-window nil t))
              (width (window-body-width window t)))
    (iuiw-agent-shell-image-unslice-all
     (lambda (start image)
       (and (image-property image :file)
            (get-text-property start 'agent-shell-markdown-image-width-ratio)
            (or (plist-get args :force)
                (not (eql width (get-text-property
                                 start 'agent-shell-markdown-image-window-width))))))))
  (prog1 (apply fn args)
    (iuiw-agent-shell-image-slice-all)))

(defun iuiw-agent-shell-image-around-scale (fn &rest args)
  "Around advice for agent-shell's image scaling commands, FN with ARGS."
  (iuiw-agent-shell-image-unslice-all
   (lambda (_start image) (image-property image :file)))
  (unwind-protect (apply fn args)
    (iuiw-agent-shell-image-slice-all)))

(defun iuiw-agent-shell-image-refit-resized (_factor &optional position)
  "After advice for `image--change-size', which gets _FACTOR and POSITION.
`image-increase-size' and the like call it from an idle timer."
  (with-current-buffer (if (markerp position)
                           (marker-buffer position)
                         (current-buffer))
    (iuiw-agent-shell-image-refit (or position (point)))))

(defun iuiw-agent-shell-image-refit-at-point (&rest _)
  "After advice for `image-rotate' and the flipping commands."
  (iuiw-agent-shell-image-refit (point)))

(provide 'iuiw-agent-shell-image)
;;; iuiw-agent-shell-image.el ends here
