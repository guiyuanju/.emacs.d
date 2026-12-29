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

;;; Height

(defmacro iuiw-agent-ui-test--with-canvas (&rest body)
  "Run BODY with a session shown, its canvas of 5 lines below it.
SESSION is its buffer, NAME its canvas.  A batch Emacs runs no window
change functions, so the canvas is synced where Emacs would."
  (declare (indent 0))
  `(let ((agent-ui-persist-directory nil)
         (agent-ui-pane-min-lines 3)
         (iuiw-agent-ui-share nil)
         (session (generate-new-buffer "session")))
     (iuiw-agent-ui-setup)
     (cl-letf (((symbol-function 'agent-ui--sessions) (lambda () (list session))))
       (unwind-protect
           (let ((name (agent-ui-session-name session)))
             (delete-other-windows)
             (switch-to-buffer session)
             (cl-flet* ((area () (window-next-sibling (get-buffer-window session)))
                        (height () (window-total-height (area)))
                        (drag (lines) (window-resize (area) lines) (agent-ui--pane-sync))
                        (grow (id)
                          (agent-ui-show (list :id id :type "text" :text "1\n2\n3\n4\n5")
                                         :canvas name)
                          (agent-ui--pane-sync)
                          (agent-ui--pane-fit-soon session)
                          (agent-ui--pane-fit-now)))
               (ignore #'drag)
               (grow "a")
               (should (agent-ui--pane-cells (selected-frame) session))
               ,@body))
         (mapc #'kill-buffer (agent-ui-session-canvases session))
         (kill-buffer session)
         (delete-other-windows)))))

(ert-deftest iuiw-agent-ui-test-height-follows-content-until-set ()
  (iuiw-agent-ui-test--with-canvas
    (let ((before (height)))
      (grow "b")
      (should (> (height) before))
      (should-not iuiw-agent-ui-share))))

(ert-deftest iuiw-agent-ui-test-keeps-height-set-by-hand ()
  (iuiw-agent-ui-test--with-canvas
    (dolist (lines '(4 -5))
      (let ((wanted (+ (height) lines)))
        (drag lines)
        (should (= (height) wanted))
        (grow (format "c%d" lines))
        (should (= (height) wanted))
        ;; Laid out anew.
        (agent-ui--pane-detach (selected-frame) session)
        (agent-ui--pane-sync)
        (agent-ui--pane-fit-now)
        (should (= (height) wanted))))))

(ert-deftest iuiw-agent-ui-test-other-window-changes-are-not-by-hand ()
  (iuiw-agent-ui-test--with-canvas
    (drag 4)
    (let ((share iuiw-agent-ui-share)
          (wanted (height))
          (popup (split-window (frame-root-window) -6 'below)))
      (should share)
      (agent-ui--pane-sync)
      (should (= iuiw-agent-ui-share share))
      (delete-window popup)
      (agent-ui--pane-sync)
      (should (= iuiw-agent-ui-share share))
      (should (= (height) wanted)))))

(ert-deftest iuiw-agent-ui-test-auto-height-again ()
  (iuiw-agent-ui-test--with-canvas
    (let ((before (height)))
      (drag 5)
      (iuiw-agent-ui-auto-height)
      (agent-ui--pane-fit-now)
      (should (= (height) before))
      (should-not iuiw-agent-ui-share))))

;;; iuiw-agent-ui-test.el ends here
