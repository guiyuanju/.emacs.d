;;; overlook-canvas-test.el --- Tests for overlook-canvas -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'overlook)
(require 'overlook-service)

(defmacro overlook-canvas-test (&rest body)
  "Run BODY in an agent's buffer, agent-ui played by `there' and `calls', latest first."
  `(with-temp-buffer
     (let ((overlook-canvas--held (make-hash-table :test #'equal)) calls there)
       (cl-letf (((symbol-function 'overlook-canvas--load) #'always)
                 ((symbol-function 'agent-ui-session-name) (lambda (_) "me"))
                 ((symbol-function 'agent-ui-get)
                  (lambda (id &rest _) (or (member id there) (error "No component"))))
                 ((symbol-function 'agent-ui-show)
                  (lambda (component &rest _)
                    (when (equal (plist-get component :type) "bad") (error "Bad"))
                    (cl-pushnew (plist-get component :id) there :test #'equal)
                    (push (list 'show component) calls)))
                 ((symbol-function 'agent-ui-update) (lambda (id patch &rest _) (push (list 'update id patch) calls)))
                 ((symbol-function 'agent-ui-remove)
                  (lambda (id &rest _) (setq there (delete id there)) (push (list 'remove id) calls)))
                 ((symbol-function 'agent-ui-set-title) (lambda (title &rest _) (push (list 'title title) calls)))
                 ((symbol-function 'agent-ui-error-message) #'error-message-string))
         ,@body))))

(defun overlook-canvas-test--tell (json)
  "Draw the canvas JSON for the current buffer."
  (should (equal (overlook-canvas-take (format "{\"canvas\":{\"session\":\"s\",\"canvas\":%s}}" json)) "s"))
  (overlook-canvas-draw (current-buffer) "s"))

(ert-deftest overlook-canvas-draws-only-what-changed ()
  (overlook-canvas-test
   (overlook-canvas-test--tell
    "{\"components\":[{\"id\":\"p\",\"type\":\"progress\",\"value\":1,\"label\":\"x\"},{\"id\":\"t\",\"type\":\"text\",\"text\":\"a\"}]}")
   (should (equal (reverse calls)
                  '((show (:id "p" :type "progress" :value 1 :label "x" :close :false))
                    (show (:id "t" :type "text" :text "a")))))
   (setq calls nil)
   (overlook-canvas-draw (current-buffer) "s")
   (should-not calls)
   (overlook-canvas-test--tell
    "{\"title\":\"T\",\"components\":[{\"id\":\"p\",\"type\":\"progress\",\"value\":2},{\"id\":\"n\",\"type\":\"text\",\"text\":\"b\"}]}")
   (should (equal (reverse calls)
                  '((update "p" (:value 2 :label nil)) (show (:id "n" :type "text" :text "b"))
                    (remove "t") (title "T"))))))

(ert-deftest overlook-canvas-comes-back-after-it-was-closed ()
  (overlook-canvas-test
   (overlook-canvas-test--tell "{\"components\":[{\"id\":\"p\",\"type\":\"progress\",\"value\":1},{\"id\":\"t\",\"type\":\"text\",\"text\":\"a\"}]}")
   (setq calls nil there nil)
   (overlook-canvas-test--tell "{\"components\":[{\"id\":\"p\",\"type\":\"progress\",\"value\":2},{\"id\":\"t\",\"type\":\"text\",\"text\":\"a\"}]}")
   (should (equal (mapcar #'car calls) '(show show)))
   (overlook-canvas-test--tell "{\"components\":[]}")
   (should-not there)))

(ert-deftest overlook-canvas-says-what-cannot-be-drawn ()
  (overlook-canvas-test
   (overlook-canvas-test--tell "{\"components\":[{\"id\":\"p\",\"type\":\"bad\"}]}")
   (should (string-match-p "This bad cannot be drawn here: Bad" (plist-get (cadar calls) :text)))))

(ert-deftest overlook-canvas-is-kept-once ()
  (overlook-canvas-test
   (puthash "s" '(:components nil) overlook-canvas--held)
   (should-not (overlook-canvas--filter-file "/x/s.json"))
   (should-not (overlook-canvas--filter-file "/x/s@ask.json"))
   (should-not (overlook-canvas--filter-file nil))
   (should (overlook-canvas--filter-file "/x/other.json"))))

(ert-deftest overlook-canvas-lines-come-between-the-views ()
  (overlook-canvas-test
   (let (timers overlook-service--view (buffer (current-buffer)))
     (cl-letf (((symbol-function 'run-at-time) (lambda (_ _ f &rest args) (push (cons f args) timers)))
               ((symbol-function 'overlook-agent-buffers) (lambda (&rest _) (list buffer)))
               ((symbol-function 'overlook-agent-session) (lambda (_) "s")))
       (overlook-service--read-lines
        nil '("{\"value\":{\"agents\":[]}}"
              "{\"canvas\":{\"session\":\"s\",\"canvas\":{\"components\":[{\"id\":\"p\",\"type\":\"text\",\"text\":\"1\"}]}}}"
              "{\"canvas\":{\"session\":\"s\",\"canvas\":{\"components\":[{\"id\":\"p\",\"type\":\"text\",\"text\":\"2\"}]}}}"))
       (should (equal overlook-service--view '((agents))))
       (apply (car (assq 'overlook-service--draw timers)) (cdr (assq 'overlook-service--draw timers)))
       (should (equal calls '((show (:id "p" :type "text" :text "2")))))))))

;;; overlook-canvas-test.el ends here
