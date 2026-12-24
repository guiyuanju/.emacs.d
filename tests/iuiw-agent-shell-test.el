;;; iuiw-agent-shell-test.el --- Question form tests for iuiw-agent-shell -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'agent-shell)
(require 'agent-shell-elicitation)

;; Loading iuiw-agent-shell flattens faces with the active modus theme.
(unless (fboundp 'modus-themes-get-color-value)
  (defun modus-themes-get-color-value (&rest _) "#000000"))
(require 'iuiw-agent-shell)

(defconst iuiw-agent-shell-test--schema
  '((type . "object")
    (properties
     . ((question_0 . ((type . "string") (title . "Local")
                       (oneOf . [((const . "Yes") (title . "Yes"))
                                 ((const . "No") (title . "No"))])))
        (question_0_custom . ((type . "string") (title . "Other")))
        (question_1 . ((type . "string") (title . "Folders")
                       (oneOf . [((const . "Repo") (title . "Repo"))])))
        (question_1_custom . ((type . "string") (title . "Other")))
        (note . ((type . "string") (title . "Note")))
        (lonely_custom . ((type . "string") (title . "Lonely"))))))
  "What claude-agent-acp sends for AskUserQuestion to a client that is not AIR.")

(ert-deftest iuiw-agent-shell-other-answer-is-sent ()
  "An Other answer is sent alone once the preselected option is cleared.
agent-shell starts each single choice on its first option, and an option
sent along with Other makes the text a note on that option."
  (with-temp-buffer
    (let* ((state (list (cons :buffer (current-buffer)) (cons :client 'test)
                        (cons :tool-calls
                              '(("t1" . ((:title . "Pick")
                                         (:raw-input . ((questions . [((question . "Local"))])))))))
                        (cons :elicitations nil)
                        (cons :active-requests nil) (cons :event-subscriptions nil)
                        (cons :idle-timer nil) (cons :last-entry-type nil)))
           (sent nil))
      (cl-letf (((symbol-function 'agent-shell--state) (lambda () state))
                ((symbol-function 'agent-shell--update-fragment)
                 (lambda (&rest args)
                   (let ((inhibit-read-only t))
                     (erase-buffer)
                     (insert (plist-get args :body)))))
                ((symbol-function 'agent-shell--delete-fragment) #'ignore)
                ((symbol-function 'agent-shell-viewport--buffer) #'ignore)
                ((symbol-function 'agent-shell--append-transcript) #'ignore)
                ((symbol-function 'agent-shell-elicitation--read-string)
                 (lambda (&rest _) "my own"))
                ((symbol-function 'acp-send-response)
                 (lambda (&rest args) (push (plist-get args :response) sent))))
        (agent-shell--on-request
         :state state
         :acp-request `((id . 2) (method . "elicitation/create")
                        (params . ((mode . "form") (sessionId . "s") (toolCallId . "t1") (message . "Pick")
                                   (requestedSchema . ,iuiw-agent-shell-test--schema)))))
        (cl-flet ((act-on (key action)
                    (goto-char (point-min))
                    (goto-char (prop-match-beginning
                                (text-property-search-forward
                                 'agent-shell-elicitation-control nil
                                 (lambda (_ control)
                                   (and control
                                        (equal (map-elt control :key) key)
                                        (eq (map-elt control :action) action))))))
                    (agent-shell-elicitation-act)))
          ;; Other is an option of its question, not a field of its own.
          (should (string-match-p (regexp-quote "[ ] Other") (buffer-string)))
          (should-not (string-match-p "Other: (empty)" (buffer-string)))
          (act-on "question_0_custom" 'custom)
          (act-on "question_0" 'select)
          (act-on nil 'submit))
        (should (equal (map-nested-elt (car sent) '(:result content))
                       '((question_0_custom . "my own") (question_1 . "Repo"))))))))

(ert-deftest iuiw-agent-shell-ret-reaches-control-binding ()
  (with-temp-buffer
    (insert "plain " (propertize "control" 'keymap agent-shell-elicitation-map))
    (goto-char 2)
    (should-not (iuiw-agent-shell--ret-command-at-point))
    (goto-char (- (point-max) 2))
    (should (eq (iuiw-agent-shell--ret-command-at-point) #'agent-shell-elicitation-act))))

(ert-deftest iuiw-agent-shell-test-multi-line-image-alt ()
  "An image whose alt spans lines renders once, and copies back unchanged.
Without the advice this hangs rather than fails."
  (should (advice-member-p #'iuiw-agent-shell--join-preview-lines
                           'agent-shell-markdown--replace-images))
  (let ((file (make-temp-file "iuiw-agent-shell-test" nil ".png")))
    (unwind-protect
        (cl-letf (((symbol-function 'display-graphic-p) #'always)
                  ((symbol-function 'image-supported-file-p) #'always)
                  ((symbol-function 'create-image)
                   (lambda (&rest _) (list 'image :type 'png)))
                  ((symbol-function 'image-flush) #'ignore))
          (pcase-dolist (`(,markup . ,rendered)
                         '(("![a\nb](%s)" . "a b")
                           ("![a\n\n](%s)" . "a  ")))
            (with-temp-buffer
              (let ((markdown (format markup file)))
                (insert "text\n" markdown "\nafter\n")
                (dotimes (_ 2)
                  (agent-shell-markdown-replace-markup)
                  (should (equal (buffer-substring-no-properties
                                  (point-min) (point-max))
                                 (format "text\n\n%s\n\nafter\n" rendered))))
                (should (string-search markdown
                                       (agent-shell-markdown-reconstruct
                                        (point-min) (point-max))))))))
      (delete-file file))))

;;; iuiw-agent-shell-test.el ends here
