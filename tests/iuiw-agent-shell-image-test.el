;;; iuiw-agent-shell-image-test.el --- Tests for iuiw-agent-shell-image -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'agent-shell)
(require 'iuiw-agent-shell-image)

(defmacro iuiw-agent-shell-image-test--with (height &rest body)
  "Run BODY in a temp buffer where images are 100 pixels by HEIGHT lines."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'display-images-p) #'always)
             ((symbol-function 'image-size)
              (lambda (&rest _) (cons 100 (* ,height (frame-char-height))))))
     (with-temp-buffer ,@body)))

(defun iuiw-agent-shell-image-test--insert (source)
  "Insert SOURCE shown as an image, the way the renderers leave it."
  (insert (propertize source
                      'display (list 'image :type 'svg :data "x")
                      'agent-shell-markdown-source source
                      'agent-shell-markdown-preview t
                      'body t)))

(defun iuiw-agent-shell-image-test--slices ()
  "Return the (Y HEIGHT) of each slice in the buffer."
  (cl-loop for pos from (point-min) below (point-max)
           for display = (get-text-property pos 'display)
           when (eq (car-safe (car-safe display)) 'slice)
           collect (list (nth 2 (car display)) (nth 4 (car display)))))

(ert-deftest iuiw-agent-shell-image-test-slices-cover-image ()
  (iuiw-agent-shell-image-test--with 25
    (insert "before\n")
    (iuiw-agent-shell-image-test--insert "SRC\nSRC")
    (insert "\nafter")
    (let ((line (frame-char-height)))
      (iuiw-agent-shell-image-slice-all)
      (let ((slices (iuiw-agent-shell-image-test--slices)))
        (should (= (length slices) 13))
        (should (= (apply #'+ (mapcar #'cadr slices)) (* 25 line)))
        (cl-loop for (y height) in slices
                 for next = 0 then (+ next previous)
                 for previous = height
                 do (should (= y next)))))
    (should (= (count-lines (point-min) (point-max)) 15))
    ;; One run of properties, so the body stays whole and copying works.
    (should-not (text-property-not-all 8 (- (point-max) 6) 'body t))
    (should (equal (agent-shell-markdown-reconstruct (point-min) (point-max))
                   "before\nSRC\nSRC\nafter"))
    ;; Slicing again changes nothing.
    (let ((text (buffer-string)))
      (iuiw-agent-shell-image-slice-all)
      (should (equal-including-properties text (buffer-string))))))

(ert-deftest iuiw-agent-shell-image-test-unslice-restores ()
  (iuiw-agent-shell-image-test--with 25
    (iuiw-agent-shell-image-test--insert "SRC")
    (let ((image (get-text-property 1 'display)))
      (iuiw-agent-shell-image-slice-all)
      (iuiw-agent-shell-image-unslice-all #'always)
      (should (equal (substring-no-properties (buffer-string)) "SRC"))
      (should (eq (get-text-property 1 'display) image))
      (should (get-text-property 1 'agent-shell-markdown-preview))
      (should-not (iuiw-agent-shell-image-test--slices)))))

(ert-deftest iuiw-agent-shell-image-test-leaves-short-and-inline ()
  (iuiw-agent-shell-image-test--with 5
    (iuiw-agent-shell-image-test--insert "SRC")
    (iuiw-agent-shell-image-slice-all)
    (should-not (iuiw-agent-shell-image-test--slices)))
  (iuiw-agent-shell-image-test--with 25
    (insert "see ")
    (iuiw-agent-shell-image-test--insert "SRC")
    (iuiw-agent-shell-image-slice-all)
    (should-not (iuiw-agent-shell-image-test--slices))))

(ert-deftest iuiw-agent-shell-image-test-moves-streaming-frontier ()
  (iuiw-agent-shell-image-test--with 25
    (iuiw-agent-shell-image-test--insert "SRC")
    (insert "\nmore")
    (put-text-property 1 2 'agent-shell-markdown-watermark 4)
    (iuiw-agent-shell-image-slice-all)
    (goto-char (agent-shell-markdown--watermark-start))
    (should (looking-at-p "more\\'"))))

(ert-deftest iuiw-agent-shell-image-test-refit-keeps-point ()
  (iuiw-agent-shell-image-test--with 25
    (insert "before\n")
    (iuiw-agent-shell-image-test--insert "SRC")
    (insert "\nafter")
    (iuiw-agent-shell-image-slice-all)
    (goto-char 14)
    (cl-letf (((symbol-function 'image-size)
               (lambda (&rest _) (cons 100 (* 40 (frame-char-height))))))
      (iuiw-agent-shell-image-refit (point)))
    (should (= (length (iuiw-agent-shell-image-test--slices)) 20))
    (should (= (point) 14))
    ;; Shrunk below the limit, the image is whole and point still on it.
    (cl-letf (((symbol-function 'image-size)
               (lambda (&rest _) (cons 100 (frame-char-height)))))
      (iuiw-agent-shell-image-refit (point)))
    (should-not (iuiw-agent-shell-image-test--slices))
    (should (eq (car (get-text-property (point) 'display)) 'image))))

(ert-deftest iuiw-agent-shell-image-test-caps-until-scaled ()
  (iuiw-agent-shell-image-test--with 25
    (iuiw-agent-shell-image-test--insert "SRC")
    (put-text-property (point-min) (point-max)
                       'agent-shell-markdown-image-width-ratio 'default)
    (let ((image (get-text-property 1 'display)))
      (iuiw-agent-shell-image-slice-all)
      (should (= (image-property image :max-height)
                 (* 30 (frame-char-height))))
      (iuiw-agent-shell-image-unslice-all #'always)
      (should-not (image-property image :max-height))
      (setq-local agent-shell-markdown-image-max-width 0.5)
      (iuiw-agent-shell-image-slice-all)
      (should-not (image-property image :max-height)))))

;;; iuiw-agent-shell-image-test.el ends here
