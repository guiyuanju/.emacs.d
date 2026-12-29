;;; iuiw-agent-ui-test.el --- Tests for iuiw-agent-ui -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'iuiw-agent-ui)

(defun iuiw-agent-ui-test--svg (w h)
  "Return an SVG image of W by H pixels."
  `(image :type svg :data ,(format "<svg width=\"%d\" height=\"%d\"></svg>" w h) :scale 1))

(defun iuiw-agent-ui-test--slice (text)
  "Return the lines of TEXT sliced for 20 by 10 pixel cells."
  (split-string (iuiw-agent-ui--slice text '(:graphic t :line-height 20 :char-width 10)) "\n"))

(ert-deftest iuiw-agent-ui-test-slices-tall-image ()
  (let* ((image (iuiw-agent-ui-test--svg 100 200))
         (lines (iuiw-agent-ui-test--slice
                 (concat "title\n" (propertize " " 'display image 'keymap 'k) "\nalt"))))
    (should (= (length lines) 12))
    (should (equal (car lines) "title"))
    (should (equal (car (last lines)) "alt"))
    (cl-loop for line in (seq-subseq lines 1 11)
             for row from 0
             do (should (equal (get-text-property 0 'display line)
                               `((slice 0 ,(* row 20) 100 20) ,image)))
             (should (eq (get-text-property 0 'keymap line) 'k)))))

(ert-deftest iuiw-agent-ui-test-leaves-short-image ()
  (let ((text (propertize " " 'display (iuiw-agent-ui-test--svg 100 120))))
    (should (equal-including-properties (iuiw-agent-ui-test--slice text) (list text)))))

(ert-deftest iuiw-agent-ui-test-pads-svg-to-whole-lines ()
  (let* ((lines (iuiw-agent-ui-test--slice
                 (propertize " " 'display (iuiw-agent-ui-test--svg 100 205))))
         (image (cadr (get-text-property 0 'display (car lines)))))
    (should (= (length lines) 11))
    (should (equal (agent-ui-panel--image-size image) '(100 . 220)))))

(ert-deftest iuiw-agent-ui-test-shrinks-bitmap-to-whole-lines ()
  (cl-letf (((symbol-function 'agent-ui-panel--image-size) (lambda (_) '(410 . 205))))
    (let* ((lines (iuiw-agent-ui-test--slice
                   (propertize " " 'display '(image :type png :file "a.png" :max-height 205))))
           (image (cadr (get-text-property 0 'display (car lines)))))
      (should (= (length lines) 10))
      (should (equal image '(image :type png :file "a.png" :scale 1 :width 400 :height 200))))))

(ert-deftest iuiw-agent-ui-test-slices-images-side-by-side ()
  (let ((lines (iuiw-agent-ui-test--slice
                (concat (propertize " " 'display (iuiw-agent-ui-test--svg 100 140))
                        " ab "
                        (propertize " " 'display (iuiw-agent-ui-test--svg 60 200))))))
    (should (= (length lines) 10))
    (dolist (line lines)
      (should (= (agent-ui-panel--pixels line 10) 200)))))

(ert-deftest iuiw-agent-ui-test-refuses-to-ask ()
  (dolist (payload '((:type "choice" :options ["a"])
                     (:type "steps" :steps ["a"] :approve t)
                     (:type "table" :columns ["a"] :select "one")
                     (:type "panel" :children ((:type "text" :text "a") (:type "confirm")))
                     (:type "panel" :children [(:type "form")])))
    (should-error (iuiw-agent-ui--refuse-asking "show" nil payload nil) :type 'agent-ui-error))
  (should-error (iuiw-agent-ui--refuse-asking "update" "plan" '(:approve t) nil) :type 'agent-ui-error)
  (dolist (payload '(nil (:type "steps" :steps ["a"] :approve :false)
                         (:type "panel" :children ((:type "text" :text "a")))))
    (should-not (iuiw-agent-ui--refuse-asking "show" nil payload nil)))
  (should-not (iuiw-agent-ui--refuse-asking "get" "x" nil nil)))

;;; iuiw-agent-ui-test.el ends here
