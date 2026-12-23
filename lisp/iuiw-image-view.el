;;; iuiw-image-view.el --- View images in WebKit, zooming smoothly -*- lexical-binding: t; -*-

;;; Commentary:
;; 放大看图用 xwidget 里的 WebKit，不用 `image-mode'：Emacs 每缩放一次都在主线程把整张
;; SVG 重画一遍，实测 1687x1154 的 d2 图 1 倍 1.3 秒、2 倍 6 秒、3 倍 12 秒。
;;
;; 只有一个常驻会话，每次打开载入新页面：图片以 data URI 写进 iuiw-image-view.html，存到
;; var/ 再载入，页面因此不用另外读文件。常驻也因为删 xwidget buffer 会弹确认。
;; 按键由 Emacs 收下再用 JS 操作页面，触控板捏合、滚动、拖动由页面自己处理。

;;; Code:

(require 'iuiw-webapp)
(require 'iuiw-layout)

(declare-function evil-define-key* "evil-core")

(defconst iuiw-image-view--template
  (expand-file-name "iuiw-image-view.html"
                    (file-name-directory (or load-file-name buffer-file-name)))
  "The viewer page, with @NAME@ placeholders.")

(defconst iuiw-image-view-types
  '(("svg" . "image/svg+xml") ("png" . "image/png") ("jpg" . "image/jpeg")
    ("jpeg" . "image/jpeg") ("gif" . "image/gif") ("webp" . "image/webp"))
  "MIME types of the files the viewer shows, by extension.")

(defvar iuiw-image-view--buffer nil
  "The viewer's session buffer.")

(defun iuiw-image-view--svg-size (data)
  "The (WIDTH . HEIGHT) in the viewBox of SVG DATA's root element, or nil.
Nil too when the root has a width and height of its own, which WebKit
then knows; d2 writes none, so WebKit has no natural size for it."
  (let ((case-fold-search nil)
        (number '(seq (? (any "-+")) (or (seq (+ digit) (? "." (* digit))) (seq "." (+ digit)))
                      (? (any "eE") (? (any "-+")) (+ digit)))))
    (when (string-match (rx "<svg" (* (or (not (any "\"'>"))
                                          (seq "\"" (* (not "\"")) "\"")
                                          (seq "'" (* (not "'")) "'")))
                            ">")
                        data)
      (let* ((root (match-string 0 data))
             (length-p (lambda (name)
                         (string-match-p
                          (rx-to-string `(seq space ,name (* space) "=" (* space) (any "\"'")
                                              (* space) ,number (* space) (* alpha) (* space)
                                              (any "\"'")))
                          root)))
             (separator '(or (seq (+ space) (? "," (* space))) (seq "," (* space)))))
        (when (and (not (and (funcall length-p "width") (funcall length-p "height")))
                   (string-match
                    (rx-to-string `(seq space "viewBox" (* space) "=" (* space) (any "\"'") (* space)
                                        ,number ,separator ,number ,separator
                                        (group ,number) ,separator (group ,number)
                                        (* space) (any "\"'")))
                    root))
          (cons (string-to-number (match-string 1 root))
                (string-to-number (match-string 2 root))))))))

(defun iuiw-image-view--page (data type)
  "The viewer page for image DATA, unibyte, of MIME TYPE."
  (let ((size (and (equal type "image/svg+xml") (iuiw-image-view--svg-size data)))
        (background (color-values (face-background 'default nil t))))
    (with-temp-buffer
      (insert-file-contents iuiw-image-view--template)
      (pcase-dolist (`(,name . ,value)
                     `(("BACKGROUND" . ,(if background
                                            (apply #'format "#%02x%02x%02x"
                                                   (mapcar (lambda (c) (ash c -8)) background))
                                          "#fff"))
                       ("WIDTH" . ,(number-to-string (or (car size) 0)))
                       ("HEIGHT" . ,(number-to-string (or (cdr size) 0)))
                       ("FOCUS" . ,iuiw-webapp-focus-js)
                       ("SOURCE" . ,(format "data:%s;base64,%s" type
                                            (base64-encode-string data t)))))
        (goto-char (point-min))
        (search-forward (concat "@" name "@"))
        (replace-match value t t))
      (buffer-string))))

(defun iuiw-image-view (data type)
  "Show image DATA, a unibyte string of MIME TYPE, and return its window.
It takes the main area and the right side until quit."
  (let* ((file (expand-file-name (locate-user-emacs-file "var/image-view.html")))
         ;; The query makes WebKit load the page again.
         (url (format "file://%s?%s" file (float-time))))
    (with-file-modes #o600
      (let ((coding-system-for-write 'utf-8))
        (write-region (iuiw-image-view--page data type) nil file nil 'silent)))
    (if (and (buffer-live-p iuiw-image-view--buffer)
             (with-current-buffer iuiw-image-view--buffer (xwidget-at (point-min))))
        (xwidget-webkit-goto-uri (iuiw-webapp-session iuiw-image-view--buffer) url)
      (setq iuiw-image-view--buffer
            (iuiw-webapp-create url #'xwidget-webkit-callback #'iuiw-image-view-mode)))
    (select-window (iuiw-layout-display iuiw-image-view--buffer 'focus))))

(defun iuiw-image-view-file (file)
  "Show image FILE in the viewer and return its window."
  (interactive "fImage: ")
  (iuiw-image-view (with-temp-buffer
                     (set-buffer-multibyte nil)
                     (insert-file-contents-literally file)
                     (buffer-string))
                   (or (iuiw-image-view-file-type file)
                       (user-error "Not an image: %s" file))))

(defun iuiw-image-view-file-type (file)
  "The MIME type of FILE if the viewer can show it."
  (alist-get (downcase (or (file-name-extension file) "")) iuiw-image-view-types
             nil nil #'equal))

(defun iuiw-image-view-open-file (fn file)
  "Show image FILE in the viewer, and any other with FN.
Goes around `agent-shell-markdown-open-file-function'."
  (if (and (iuiw-image-view-file-type file) (file-readable-p file))
      (iuiw-image-view-file file)
    (funcall fn file)))

;;; Keys

(defvar-keymap iuiw-image-view-mode-map
  :doc "Keys in the image viewer.")

(define-minor-mode iuiw-image-view-mode
  "Keys for the image viewer."
  :keymap iuiw-image-view-mode-map)

(defmacro iuiw-image-view--define (name js doc)
  "Define command iuiw-image-view-NAME, running JS in the page, with DOC.
A %d in JS is the prefix argument."
  (declare (indent 2))
  `(defun ,(intern (format "iuiw-image-view-%s" name)) (&optional n)
     ,doc
     (interactive "p")
     (xwidget-webkit-execute-script (iuiw-webapp-session (current-buffer))
                                    (string-replace "%d" (format "(%d)" (or n 1)) ,js))))

(iuiw-image-view--define zoom-in "View.zoom(1.25 ** %d)" "Zoom in, N times.")
(iuiw-image-view--define zoom-out "View.zoom(0.8 ** %d)" "Zoom out, N times.")
(iuiw-image-view--define fit "View.fit('both')" "Fit the image to the window.")
(iuiw-image-view--define fit-width "View.fit('width')" "Fit the image's width.")
(iuiw-image-view--define fit-height "View.fit('height')" "Fit the image's height.")
(iuiw-image-view--define actual-size "View.actual()" "Show the image at its own size.")
(iuiw-image-view--define down "View.lines(0, %d)" "Scroll down N steps.")
(iuiw-image-view--define up "View.lines(0, -%d)" "Scroll up N steps.")
(iuiw-image-view--define left "View.lines(-%d, 0)" "Scroll left N steps.")
(iuiw-image-view--define right "View.lines(%d, 0)" "Scroll right N steps.")
(iuiw-image-view--define page-down "View.pages(%d / 2)" "Scroll down N half windows.")
(iuiw-image-view--define page-up "View.pages(-%d / 2)" "Scroll up N half windows.")
(iuiw-image-view--define top "View.edge(-1)" "Scroll to the top.")
(iuiw-image-view--define bottom "View.edge(1)" "Scroll to the bottom.")

(defun iuiw-image-view-evil-keys ()
  "Bind the viewer's keys in evil normal and visual state."
  ;; 鼠标拖动会进 visual，那里 evil 的 motion 键（- + 0 j k）优先于只绑在 normal 的键。
  (evil-define-key* '(normal visual) iuiw-image-view-mode-map
    "+" #'iuiw-image-view-zoom-in
    "=" #'iuiw-image-view-zoom-in
    "-" #'iuiw-image-view-zoom-out
    "0" #'iuiw-image-view-fit
    "1" #'iuiw-image-view-actual-size
    "W" #'iuiw-image-view-fit-width
    "H" #'iuiw-image-view-fit-height
    "j" #'iuiw-image-view-down
    "k" #'iuiw-image-view-up
    "h" #'iuiw-image-view-left
    "l" #'iuiw-image-view-right
    (kbd "C-d") #'iuiw-image-view-page-down
    (kbd "C-u") #'iuiw-image-view-page-up
    "gg" #'iuiw-image-view-top
    "G" #'iuiw-image-view-bottom
    "q" #'quit-window))

(provide 'iuiw-image-view)
;;; iuiw-image-view.el ends here
