;;; iuiw-elfeed-ai.el --- Summarize elfeed entries with an LLM -*- lexical-binding: t; -*-

;;; Commentary:
;; elfeed-show 里按 a 总结当前文章：先抓原文（缓存在 :link-content，与 elfeed 的
;; f 共用），抓不到就用 RSS 内容；总结存进条目 metadata，之后打开文章直接显示。
;; elfeed-search 里按 a 给当前行（或 visual 选中的行）写一句话总结，显示在行尾；
;; 按 A 在右侧窗口把当前过滤出的条目汇总，有关注重点时按重点排；C-u A 先改重点。
;; 摘要里按 m 标记感兴趣的条目（u 取消，U 全部取消），按 a 逐条抓原文写总结和解释，
;; 没有标记时只处理当前行；q 回到摘要。
;; 后端：claude 和 codex 走 CLI（订阅额度），deepseek 走 gptel（API key），汇总时流式输出。
;; C-u a 临时换后端；gA 改默认。

;;; Code:

(require 'cl-lib)
(require 'dom)
(require 'elfeed)
(require 'elfeed-show)
(require 'elfeed-search)
(require 'elfeed-link)
(require 'iuiw-auth)
(require 'iuiw-layout)

(declare-function eww-readable-dom "eww")
(declare-function gptel-make-deepseek "gptel-openai-extras")
(declare-function gptel-request "gptel-request")
(declare-function evil-define-key* "evil-core")
(declare-function org-open-at-point "org")
(declare-function make-xwidget "xwidget.c")
(declare-function set-xwidget-query-on-exit-flag "xwidget.c")
(declare-function xwidget-put "xwidget")
(declare-function xwidget-webkit-execute-script "xwidget.c")
(declare-function xwidget-webkit-goto-uri "xwidget.c")
(declare-function org-link-make-string "ol")
(defvar gptel-backend)
(defvar gptel-model)
(defvar gptel-use-tools)
(defvar gptel-include-reasoning)
(defvar org-return-follows-link)

(defgroup iuiw-elfeed-ai nil
  "Summarize elfeed entries with an LLM."
  :group 'elfeed)

(defcustom iuiw-elfeed-ai-backend 'deepseek
  "Backend used to summarize."
  :type '(choice (const claude) (const codex) (const deepseek)))

(defcustom iuiw-elfeed-ai-models
  '((claude "haiku" "sonnet")
    (codex nil nil)
    (deepseek "deepseek-flash" "deepseek-flash"))
  "Models per backend, as (BACKEND ENTRY-MODEL DIGEST-MODEL).
nil uses the CLI's own default."
  :type '(alist :key-type symbol :value-type (list (choice string (const nil))
                                                   (choice string (const nil)))))

(defcustom iuiw-elfeed-ai-max-chars 20000
  "Longest article text sent for one summary."
  :type 'natural)

(defcustom iuiw-elfeed-ai-timeout 180
  "Seconds before a DeepSeek request gives up."
  :type 'natural)

(defcustom iuiw-elfeed-ai-digest-limit 80
  "Most entries sent in one digest."
  :type 'natural)

(defcustom iuiw-elfeed-ai-digest-focus ""
  "What the digest should put first, in plain words; empty for none."
  :type 'string)

(defcustom iuiw-elfeed-ai-oneline-batch 20
  "Most entries sent in one one-line summary request."
  :type 'natural)

(defcustom iuiw-elfeed-ai-oneline-chars 1500
  "Longest text sent per entry for a one-line summary."
  :type 'natural)

(defconst iuiw-elfeed-ai--entry-prompt
  "用中文总结下面这篇文章，给 3 到 6 条要点，每条一行，以「- 」开头，只输出要点。
不要编造原文没有的信息。")

(defcustom iuiw-elfeed-ai-explain-max-chars 60000
  "Widest article text sent for one explanation; a Chinese character counts as 2."
  :type 'natural)

(defcustom iuiw-elfeed-ai-explain-jobs 4
  "Most entries explained at the same time."
  :type 'natural)

(defconst iuiw-elfeed-ai--explain-prompt
  "用中文总结并解释下面这篇文章，读者对它感兴趣，但不熟悉背景。输出 Org 格式：
先写一行「*总结*」，下面 3 到 6 条要点，每条以「- 」开头，写清关键事实、数字和结论；
再空一行写「*解释*」，用几小段话讲明白来龙去脉、文中的术语和概念、为什么重要或有什么争议。
总结只写原文有的内容；解释可以补充你确知的背景，凡是原文没有的都注明「（背景）」，不确定的不写。
原文只有标题或很短时，直说信息不足，不要猜测内容。
不要写标题行，不要用 Markdown，只输出正文。")

(defconst iuiw-elfeed-ai--oneline-prompt
  "下面是若干篇文章，每篇以「## 编号」开头。为每篇写一句中文总结，不超过 40 字，
说清讲了什么，不要复述标题。每篇输出一行「编号: 总结」，按编号顺序，只输出这些行。
不要编造原文没有的信息。")

(defconst iuiw-elfeed-ai--focus-prompt
  "下面是 RSS 阅读器里的一批条目。我的关注重点：%s
用中文写一份摘要，输出 Org 格式：
先写「* 与关注重点相关」，按相关程度排序，每条「- [[链接][标题]]：两三句，讲了什么、为什么值得看」，
没有相关的就写「- 无」；然后写「* 其他值得看的」，最多 8 条，每条「- [[链接][标题]]：一句话说明」；
最后写「* 其余」，每条一行「- [[链接][标题]]」。
标题不是中文的翻译成中文。只用给出的链接，不要编造内容，只输出 Org 正文。")

(defconst iuiw-elfeed-ai--digest-prompt
  "下面是 RSS 阅读器里的一批条目。用中文写一份摘要，输出 Org 格式：
先写「* 要点」，用 3 到 5 条列出最值得看的内容；
然后每个订阅源一个「* 订阅源名」标题，下面每条一行：「- [[链接][标题]]：一句话说明」。
标题不是中文的翻译成中文。只用给出的链接，不要编造内容，只输出 Org 正文。")

;; 同步模块靠它把总结记进仓库。
(defvar iuiw-elfeed-ai-summary-functions nil
  "Functions called with (ENTRY KIND VALUE) after a summary is stored.
KIND is `summary' with VALUE (BACKEND . TEXT), or `oneline' with VALUE a string.")

;;; Backends

(defun iuiw-elfeed-ai--model (backend digest)
  "Return BACKEND's model, for a digest when DIGEST is non-nil."
  (let ((models (alist-get backend iuiw-elfeed-ai-models)))
    (if digest (nth 1 models) (nth 0 models))))

(defun iuiw-elfeed-ai--run (command input callback &optional output-file)
  "Run COMMAND with INPUT on stdin, then call CALLBACK with (TEXT ERROR).
TEXT is read from OUTPUT-FILE when given, else from stdout."
  (let* ((default-directory temporary-file-directory)
         (out (generate-new-buffer " *iuiw-elfeed-ai*"))
         (err (generate-new-buffer " *iuiw-elfeed-ai-err*"))
         (proc (make-process
                :name "iuiw-elfeed-ai" :buffer out :stderr err
                :command command :connection-type 'pipe :noquery t
                :sentinel
                (lambda (proc _event)
                  (unless (process-live-p proc)
                    (let ((text (string-trim
                                 (if output-file
                                     (with-temp-buffer
                                       (ignore-errors (insert-file-contents output-file))
                                       (buffer-string))
                                   (with-current-buffer out (buffer-string)))))
                          (msg (string-trim (with-current-buffer err (buffer-string)))))
                      (when output-file (ignore-errors (delete-file output-file)))
                      (kill-buffer out)
                      (kill-buffer err)
                      (if (and (zerop (process-exit-status proc))
                               (not (string-empty-p text)))
                          (funcall callback text nil)
                        (funcall callback nil
                                 (car (last (split-string
                                             (if (string-empty-p msg) text msg)
                                             "\n" t)))))))))))
    (process-send-string proc input)
    (process-send-eof proc)))

(defvar iuiw-elfeed-ai--deepseek nil
  "The gptel DeepSeek backend, created on first use.")

(defun iuiw-elfeed-ai--gptel (model input callback &optional on-chunk)
  "Send INPUT to DeepSeek MODEL through gptel, then call CALLBACK.
With ON-CHUNK, stream and call it with each piece of text as it arrives."
  (require 'gptel)
  (iuiw-auth-deepseek-key)
  (let* ((gptel-backend
          (or iuiw-elfeed-ai--deepseek
              (setq iuiw-elfeed-ai--deepseek
                    (gptel-make-deepseek
                     "DeepSeek" :key #'iuiw-auth-deepseek-key
                     :curl-args (lambda ()
                                  (list "--max-time"
                                        (number-to-string iuiw-elfeed-ai-timeout)))))))
         (gptel-model (intern model))
         (gptel-use-tools nil)
         (gptel-include-reasoning nil))
    (if on-chunk
        (let ((parts nil))
          (gptel-request input
            :system nil :stream t
            :callback (lambda (response info)
                        (cond ((stringp response)
                               (push response parts)
                               (funcall on-chunk response))
                              ((eq response t)
                               (funcall callback (apply #'concat (nreverse parts)) nil))
                              ((null response)
                               (funcall callback nil (plist-get info :status)))))))
      (gptel-request input
        :system nil
        :callback (lambda (response info)
                    (cond ((stringp response) (funcall callback (string-trim response) nil))
                          ((null response) (funcall callback nil (plist-get info :status)))))))))

(defun iuiw-elfeed-ai--request (backend digest input callback &optional on-chunk)
  "Send INPUT to BACKEND, then call CALLBACK with (TEXT ERROR).
DIGEST picks the digest model.  ON-CHUNK gets streamed text where the
backend can stream; CALLBACK still gets the whole text."
  (let ((model (iuiw-elfeed-ai--model backend digest)))
    ;; 这里常在进程回调里运行，报错会被吞掉，所以转给 CALLBACK。
    (condition-case err
        (pcase backend
          ('claude
           (iuiw-elfeed-ai--run
            `("claude" "-p" ,@(and model (list "--model" model))
              "--no-session-persistence" "--tools" "" "--strict-mcp-config"
              "--setting-sources" "")
            input callback))
          ('codex
           (let ((file (make-temp-file "iuiw-elfeed-ai-")))
             (iuiw-elfeed-ai--run
              `("codex" "exec" ,@(and model (list "--model" model))
                "--skip-git-repo-check" "--ephemeral" "--sandbox" "read-only"
                "--color" "never" "--output-last-message" ,file "-")
              input callback file)))
          ('deepseek (iuiw-elfeed-ai--gptel model input callback on-chunk))
          (_ (user-error "Unknown backend: %s" backend)))
      (error (funcall callback nil (error-message-string err))))))

(defun iuiw-elfeed-ai--read-backend ()
  "Ask for a backend."
  (intern (completing-read "Backend: " '("claude" "codex" "deepseek") nil t nil nil
                           (symbol-name iuiw-elfeed-ai-backend))))

;;;###autoload
(defun iuiw-elfeed-ai-set-backend (backend)
  "Use BACKEND to summarize from now on."
  (interactive (list (iuiw-elfeed-ai--read-backend)))
  (setq iuiw-elfeed-ai-backend backend)
  (message "elfeed AI: %s" backend))

;;; Text

(defconst iuiw-elfeed-ai--min-article 500
  "Pages with less text than this are taken to load their article with scripts.")

(defun iuiw-elfeed-ai--dom-text (dom)
  "Return the plain text of DOM."
  (let (parts)
    (named-let walk ((node dom))
      (cond ((stringp node) (push node parts))
            ((memq (dom-tag node) '(script style noscript)))
            (t (mapc #'walk (dom-children node)))))
    (string-trim (replace-regexp-in-string
                  "[ \t\n\r]+" " " (mapconcat #'identity (nreverse parts) " ")))))

(defun iuiw-elfeed-ai--dom (html)
  "Return HTML parsed."
  (with-temp-buffer
    (insert html)
    (libxml-parse-html-region (point-min) (point-max))))

(defun iuiw-elfeed-ai--readable-text (html)
  "Return the text of what eww takes for the main article of HTML."
  (require 'eww)
  (let ((dom (iuiw-elfeed-ai--dom html)))
    (iuiw-elfeed-ai--dom-text (or (ignore-errors (eww-readable-dom dom)) dom))))

(defun iuiw-elfeed-ai--html-text (html &optional readable)
  "Return plain text of HTML, the main article only when READABLE."
  (if (not readable)
      (iuiw-elfeed-ai--dom-text (iuiw-elfeed-ai--dom html))
    ;; eww 有时只挑中标题（如 NHK），这时改用 <main>。
    (let* ((text (iuiw-elfeed-ai--readable-text html))
           (main (and (< (length text) iuiw-elfeed-ai--min-article)
                      (car (dom-by-tag (iuiw-elfeed-ai--dom html) 'main))))
           (whole (if main (iuiw-elfeed-ai--dom-text main) "")))
      (if (> (length whole) (length text)) whole text))))

(defun iuiw-elfeed-ai--rss-text (entry)
  "Return ENTRY's feed content as plain text."
  (let ((content (elfeed-deref (elfeed-entry-content entry))))
    (cond ((null content) "")
          ((eq (elfeed-entry-content-type entry) 'html) (iuiw-elfeed-ai--html-text content))
          (t (string-trim content)))))

(defun iuiw-elfeed-ai--pdf-p (content)
  "Return non-nil if CONTENT is a PDF."
  (string-prefix-p "%PDF" content))

;; elfeed 取回的内容已按文本解码，PDF 会损坏，所以重新下载。
(defun iuiw-elfeed-ai--pdf-text (url callback)
  "Call CALLBACK with the text of the PDF at URL, or nil without one."
  (if (not (executable-find "pdftotext"))
      (funcall callback nil)
    (iuiw-elfeed-ai--run
     (list "sh" "-c" "curl -sfL --max-time 180 -- \"$1\" | pdftotext -q - -" "sh" url)
     "" (lambda (text _error) (funcall callback text)))))

(defconst iuiw-elfeed-ai--render-jobs 3
  "Most pages rendered in WebKit at the same time.")

(defvar iuiw-elfeed-ai--rendering 0
  "How many pages are being rendered.")

(defvar iuiw-elfeed-ai--render-queue nil
  "Pages waiting to be rendered, as (URL CALLBACK).")

(defconst iuiw-elfeed-ai--render-js
  "(function(){document.querySelectorAll('video,audio').forEach(function(e){e.pause();});
if(location.href==='about:blank'||document.readyState!=='complete'||!document.body)return '0';
return String(document.body.innerText.length);})()"
  "Return the length of the page's text, 0 while it loads.")

(defun iuiw-elfeed-ai--render-event (_xwidget type)
  "Pass a script's result to its callback when TYPE says there is one."
  (when (eq type 'javascript-callback)
    (funcall (nth 3 last-input-event) (nth 4 last-input-event))))

(defun iuiw-elfeed-ai--render (url callback)
  "Load URL in a hidden WebKit, then call CALLBACK with its HTML, or nil.
It shares the user's cookies with the other xwidget pages."
  (if (not (and (featurep 'xwidget-internal) (display-graphic-p)))
      (funcall callback nil)
    (setq iuiw-elfeed-ai--render-queue
          (append iuiw-elfeed-ai--render-queue (list (list url callback))))
    (iuiw-elfeed-ai--render-next)))

(defun iuiw-elfeed-ai--render-next ()
  "Render the next queued page if a slot is free."
  (when (and iuiw-elfeed-ai--render-queue
             (< iuiw-elfeed-ai--rendering iuiw-elfeed-ai--render-jobs))
    (pcase-let ((`(,url ,callback) (pop iuiw-elfeed-ai--render-queue))
                (buf (generate-new-buffer " *iuiw-elfeed-ai-render*"))
                (xw nil) (timer nil) (polls 0) (size 0) (same 0) (done nil))
      (cl-incf iuiw-elfeed-ai--rendering)
      (cl-labels
          ((finish (html)
             (unless done
               (setq done t)
               (when timer (cancel-timer timer))
               (cl-decf iuiw-elfeed-ai--rendering)
               ;; 不能在 xwidget 自己的回调里销毁它。
               (run-at-time 0 nil (lambda () (when (buffer-live-p buf) (kill-buffer buf))))
               (iuiw-elfeed-ai--render-next)
               (funcall callback html)))
           (check (result)
             (let ((new (string-to-number (or result "0"))))
               (setq same (if (and (> new 0) (= new size)) (1+ same) 0)
                     size new)
               ;; 字数连续 3 秒不变才算加载完：页面框架会先于正文出现。
               (when (= same 3)
                 (xwidget-webkit-execute-script
                  xw "document.documentElement.outerHTML" #'finish))))
           (poll ()
             (if (or (> (cl-incf polls) 20) (not (buffer-live-p buf)))
                 (finish nil)
               (xwidget-webkit-execute-script xw iuiw-elfeed-ai--render-js #'check))))
        (condition-case nil
            (progn
              (require 'xwidget)
              (setq xw (make-xwidget 'webkit "elfeed-ai" 1000 1400 nil buf))
              (set-xwidget-query-on-exit-flag xw nil)
              (xwidget-put xw 'callback #'iuiw-elfeed-ai--render-event)
              (xwidget-webkit-goto-uri xw url)
              (setq timer (run-at-time 1 1 #'poll)))
          (error (finish nil)))))))

(defun iuiw-elfeed-ai--article (entry callback)
  "Call CALLBACK with ENTRY's article text, or nil when it can't be fetched."
  (let* ((cached (elfeed-deref (elfeed-meta entry :link-content)))
         (link (elfeed-entry-link entry))
         (pdf (or (and cached (iuiw-elfeed-ai--pdf-p cached))
                  (and link (string-match-p "\\.pdf\\(?:[?#]\\|\\'\\)" link)))))
    (cl-labels
        ((keep (html)
           (setf (elfeed-meta entry :link-content) (elfeed-ref html)))
         (use (html)
           (if (or (not link) (elfeed-meta entry :iuiw-rendered)
                   (>= (length (iuiw-elfeed-ai--readable-text html))
                       iuiw-elfeed-ai--min-article))
               (funcall callback (iuiw-elfeed-ai--html-text html t))
             (iuiw-elfeed-ai--render
              link (lambda (rendered)
                     (when rendered
                       (keep rendered)
                       (setf (elfeed-meta entry :iuiw-rendered) t))
                     (funcall callback
                              (iuiw-elfeed-ai--html-text (or rendered html) t)))))))
      (cond
       ((and pdf link) (iuiw-elfeed-ai--pdf-text link callback))
       (cached (use cached))
       ((not link) (funcall callback nil))
       (t (elfeed-curl-retrieve
           link
           (lambda (success)
             (let ((html (and success (buffer-string))))
               (cond
                ;; 网站拒绝抓取（如 403）时到此为止，不换浏览器去绕。
                ((not html) (funcall callback nil))
                ((iuiw-elfeed-ai--pdf-p html) (iuiw-elfeed-ai--pdf-text link callback))
                (t (keep html) (use html)))))))))))

(defun iuiw-elfeed-ai--best-text (entry callback)
  "Call CALLBACK with (TEXT FULL) for ENTRY.
FULL is non-nil when TEXT is the article, nil when it is the feed content."
  (iuiw-elfeed-ai--article
   entry
   (lambda (article)
     (let* ((rss (iuiw-elfeed-ai--rss-text entry))
            (full (and article (> (length article) (max iuiw-elfeed-ai--min-article (length rss))))))
       (funcall callback (if full article rss) full)))))

;;; Entry summary

(defface iuiw-elfeed-ai-summary-face '((t :inherit font-lock-doc-face))
  "Face of the summary in elfeed-show.")

(defun iuiw-elfeed-ai--show-buffers (entry)
  "Return live elfeed-show buffers showing ENTRY."
  (cl-remove-if-not (lambda (buf)
                      (with-current-buffer buf
                        (and (derived-mode-p 'elfeed-show-mode)
                             (eq elfeed-show-entry entry))))
                    (buffer-list)))

(defvar iuiw-elfeed-ai--pending (make-hash-table :test #'eq :weakness 'key)
  "Entries being summarized, mapped to (BACKEND . STATUS).")

(defun iuiw-elfeed-ai--set-status (entry status &optional summary)
  "Show STATUS for ENTRY, or store SUMMARY when STATUS is nil, then redraw."
  (if status
      (puthash entry status iuiw-elfeed-ai--pending)
    (remhash entry iuiw-elfeed-ai--pending)
    (when summary
      (setf (elfeed-meta entry :iuiw-ai-summary) summary)
      (run-hook-with-args 'iuiw-elfeed-ai-summary-functions entry 'summary summary)))
  (dolist (buf (iuiw-elfeed-ai--show-buffers entry))
    (with-current-buffer buf
      (let ((pos (point)))
        (elfeed-show-refresh)
        (goto-char (min pos (point-max)))))))

(defun iuiw-elfeed-ai-insert-summary ()
  "Insert the summary, or its progress, above the entry content."
  (when-let* ((summary (or (gethash elfeed-show-entry iuiw-elfeed-ai--pending)
                           (elfeed-meta elfeed-show-entry :iuiw-ai-summary)))
              (pos (text-property-any (point-min) (point-max) 'elfeed-entry-content t)))
    (let ((inhibit-read-only t))
      (save-excursion
        (goto-char pos)
        (insert (propertize (format "\nAI 总结（%s）\n" (car summary))
                            'face 'elfeed-show-header-face)
                (propertize (cdr summary) 'face 'iuiw-elfeed-ai-summary-face)
                "\n")))))

;;;###autoload
(defun iuiw-elfeed-ai-summarize (&optional pick)
  "Summarize the shown entry; with PICK, ask which backend to use."
  (interactive "P" elfeed-show-mode)
  (let ((entry elfeed-show-entry)
        (backend (if pick (iuiw-elfeed-ai--read-backend) iuiw-elfeed-ai-backend)))
    (when (gethash entry iuiw-elfeed-ai--pending)
      (user-error "Already summarizing this entry"))
    (iuiw-elfeed-ai--set-status entry (cons backend "抓取原文…"))
    (iuiw-elfeed-ai--best-text
     entry
     (lambda (text full)
       (let ((note (if full "" "（仅基于 RSS 摘要）\n")))
         (if (string-empty-p text)
             (progn (iuiw-elfeed-ai--set-status entry nil)
                    (message "elfeed AI: no text to summarize"))
           (iuiw-elfeed-ai--set-status entry (cons backend "生成中…"))
           (iuiw-elfeed-ai--request
            backend nil
            (format "%s\n\n标题：%s\n\n%s" iuiw-elfeed-ai--entry-prompt
                    (elfeed-entry-title entry)
                    (truncate-string-to-width text iuiw-elfeed-ai-max-chars))
            (lambda (summary error)
              (iuiw-elfeed-ai--set-status
               entry nil (and summary (cons backend (concat note summary))))
              (unless summary
                (message "elfeed AI (%s) failed: %s" backend error))))))))))

;;; One-line summary

(defface iuiw-elfeed-ai-oneline-face '((t :inherit shadow))
  "Face of the one-line summary in elfeed-search.")

(defvar iuiw-elfeed-ai--oneline-pending (make-hash-table :test #'eq :weakness 'key)
  "Entries waiting for a one-line summary.")

(defun iuiw-elfeed-ai-print-entry (entry)
  "Print ENTRY like elfeed does, then its one-line summary."
  (elfeed-search-print-entry--default entry)
  (when-let* ((text (if (gethash entry iuiw-elfeed-ai--oneline-pending) "…"
                      (elfeed-meta entry :iuiw-ai-oneline))))
    (insert "  " (propertize text 'face 'iuiw-elfeed-ai-oneline-face))))

(defun iuiw-elfeed-ai-oneline-eldoc (&rest _)
  "Return the one-line summary of the entry at point, for eldoc."
  (when-let* ((entry (elfeed-search-selected t)))
    (elfeed-meta entry :iuiw-ai-oneline)))

(defun iuiw-elfeed-ai--redraw (entries)
  "Redraw ENTRIES in the search buffer."
  (when-let* ((buf (get-buffer "*elfeed-search*")))
    (with-current-buffer buf
      (apply #'elfeed-search-update-entry entries))))

(defun iuiw-elfeed-ai--oneline-text (entry callback)
  "Call CALLBACK with the text to summarize ENTRY from."
  (let ((summary (cdr (elfeed-meta entry :iuiw-ai-summary)))
        (rss (iuiw-elfeed-ai--rss-text entry)))
    (cond (summary (funcall callback summary))
          ((>= (length rss) 300) (funcall callback rss))
          (t (iuiw-elfeed-ai--article
              entry (lambda (article) (funcall callback (or article rss))))))))

(defun iuiw-elfeed-ai--parse-oneline (text)
  "Return TEXT's「编号: 总结」lines as an alist of (NUMBER . SUMMARY)."
  (let (lines)
    (dolist (line (split-string text "\n" t) lines)
      (when (string-match "\\`[ \t#]*\\([0-9]+\\)[.:：、．)）]+[ \t]*\\(.+\\)" line)
        (push (cons (string-to-number (match-string 1 line))
                    (string-trim (match-string 2 line)))
              lines)))))

(defun iuiw-elfeed-ai--oneline-request (backend entries texts)
  "Ask BACKEND for one-line summaries of ENTRIES from TEXTS, then store them."
  (iuiw-elfeed-ai--request
   backend nil
   (with-output-to-string
     (princ iuiw-elfeed-ai--oneline-prompt)
     (cl-loop for entry in entries for text in texts for i from 1
              do (princ (format "\n\n## %d\n标题：%s\n%s" i (elfeed-entry-title entry)
                                (truncate-string-to-width
                                 (or text "") iuiw-elfeed-ai-oneline-chars)))))
   (lambda (reply error)
     (let ((lines (and reply (iuiw-elfeed-ai--parse-oneline reply))))
       (cl-loop for entry in entries for i from 1
                do (remhash entry iuiw-elfeed-ai--oneline-pending)
                (when-let* ((line (alist-get i lines)))
                  (setf (elfeed-meta entry :iuiw-ai-oneline) line)
                  (run-hook-with-args 'iuiw-elfeed-ai-summary-functions
                                      entry 'oneline line)))
       (iuiw-elfeed-ai--redraw entries)
       (unless lines
         (message "elfeed AI (%s) failed: %s" backend (or error "no summary")))))))

(defun iuiw-elfeed-ai--oneline-batch (backend entries)
  "Collect the texts of ENTRIES, then summarize them with BACKEND."
  (let ((texts (make-list (length entries) nil))
        (left (length entries)))
    (cl-loop for entry in entries for cell on texts
             do (let ((cell cell))
                  (iuiw-elfeed-ai--oneline-text
                   entry
                   (lambda (text)
                     (setcar cell text)
                     (when (zerop (cl-decf left))
                       (iuiw-elfeed-ai--oneline-request backend entries texts))))))))

;;;###autoload
(defun iuiw-elfeed-ai-oneline (&optional pick)
  "Summarize the selected entries in one line each; with PICK, ask for a backend."
  (interactive "P" elfeed-search-mode)
  (let ((backend (if pick (iuiw-elfeed-ai--read-backend) iuiw-elfeed-ai-backend))
        (entries (cl-remove-if (lambda (entry) (gethash entry iuiw-elfeed-ai--oneline-pending))
                               (elfeed-search-selected))))
    (unless entries (user-error "No entry to summarize"))
    (when (use-region-p) (deactivate-mark))
    (dolist (entry entries) (puthash entry t iuiw-elfeed-ai--oneline-pending))
    (iuiw-elfeed-ai--redraw entries)
    (dolist (batch (seq-partition entries iuiw-elfeed-ai-oneline-batch))
      (iuiw-elfeed-ai--oneline-batch backend batch))))

;;; Digest

(defvar-local iuiw-elfeed-ai--digest-args nil
  "The (BACKEND ENTRIES FILTER) of the digest in this buffer.")

(defvar-local iuiw-elfeed-ai--explain-args nil
  "The (BACKEND ENTRIES) of the explanations in this buffer.")

(defun iuiw-elfeed-ai--link-id ()
  "Return the entry id of the elfeed link at point, or nil."
  (let ((link (org-element-lineage (org-element-context) '(link) t)))
    (when (and link (equal (org-element-property :type link) "elfeed"))
      (pcase (split-string (org-element-property :path link) "#")
        (`(,feed . ,rest) (and rest (cons feed (string-join rest "#"))))))))

(defun iuiw-elfeed-ai-digest-browse ()
  "Open the article of the link at point in the system's default browser.
Not `browse-url', which opens it in eww."
  (interactive)
  (let* ((id (iuiw-elfeed-ai--link-id))
         (entry (and id (elfeed-db-get-entry id)))
         (url (cond (entry (elfeed-entry-link entry))
                    ((and id (string-match-p "\\`https?://" (cdr id))) (cdr id)))))
    (cond (url (browse-url-default-browser url))
          (id (user-error "No article URL for this entry"))
          (t (org-open-at-point)))))

(defun iuiw-elfeed-ai-digest-open ()
  "Show the entry of the link at point in elfeed in another window.
The digest stays on the side."
  (interactive)
  (let ((id (iuiw-elfeed-ai--link-id))
        (buf (current-buffer))
        (pos (point)))
    (when (and id (not (elfeed-db-get-entry id)))
      (user-error "本机 elfeed 里没有这条（别的机器抓的），按 RET 用浏览器打开"))
    (select-window (or (get-mru-window nil nil t) (selected-window)))
    (with-current-buffer buf
      (save-excursion (goto-char pos) (org-open-at-point)))))

(defun iuiw-elfeed-ai-digest-regenerate ()
  "Write this digest, or these explanations, again."
  (interactive)
  (cond (iuiw-elfeed-ai--explain-args
         (apply #'iuiw-elfeed-ai--explain iuiw-elfeed-ai--explain-args))
        (iuiw-elfeed-ai--digest-args
         (apply #'iuiw-elfeed-ai--digest iuiw-elfeed-ai--digest-args))
        (t (user-error "This digest was loaded from a file; press A in elfeed for a new one"))))

(defun iuiw-elfeed-ai-digest-edit-focus ()
  "Change the focus, then write this digest again."
  (interactive)
  (unless iuiw-elfeed-ai--digest-args
    (user-error "Only a digest made with A in elfeed has a focus to change"))
  (iuiw-elfeed-ai--read-focus)
  (iuiw-elfeed-ai-digest-regenerate))

(define-derived-mode iuiw-elfeed-ai-digest-mode org-mode "Elfeed Digest"
  "Read an Elfeed digest and follow its entry links."
  (setq-local org-return-follows-link t)
  (read-only-mode 1))

(define-key iuiw-elfeed-ai-digest-mode-map (kbd "RET") #'iuiw-elfeed-ai-digest-browse)
(define-key iuiw-elfeed-ai-digest-mode-map (kbd "<return>") #'iuiw-elfeed-ai-digest-browse)
(define-key iuiw-elfeed-ai-digest-mode-map (kbd "M-RET") #'iuiw-elfeed-ai-digest-open)
(define-key iuiw-elfeed-ai-digest-mode-map (kbd "M-<return>") #'iuiw-elfeed-ai-digest-open)

(with-eval-after-load 'evil
  (evil-define-key* '(normal motion) iuiw-elfeed-ai-digest-mode-map
    (kbd "RET") #'iuiw-elfeed-ai-digest-browse
    (kbd "<return>") #'iuiw-elfeed-ai-digest-browse
    (kbd "M-RET") #'iuiw-elfeed-ai-digest-open
    (kbd "M-<return>") #'iuiw-elfeed-ai-digest-open
    "q" #'quit-window
    "a" #'iuiw-elfeed-ai-digest-explain
    "U" #'iuiw-elfeed-ai-digest-unmark-all
    "gr" #'iuiw-elfeed-ai-digest-regenerate
    "e" #'iuiw-elfeed-ai-digest-edit-focus)
  (evil-define-key* '(normal motion visual) iuiw-elfeed-ai-digest-mode-map
    "m" #'iuiw-elfeed-ai-digest-mark
    "u" #'iuiw-elfeed-ai-digest-unmark))

(defun iuiw-elfeed-ai--read-focus ()
  "Ask for the digest focus and keep it."
  (setq iuiw-elfeed-ai-digest-focus
        (string-trim (read-string "关注重点（留空不设）: " iuiw-elfeed-ai-digest-focus))))

(defun iuiw-elfeed-ai--digest-input (entries)
  "Return the digest prompt for ENTRIES."
  (with-output-to-string
    (princ (if (string-empty-p iuiw-elfeed-ai-digest-focus)
               iuiw-elfeed-ai--digest-prompt
             (format iuiw-elfeed-ai--focus-prompt iuiw-elfeed-ai-digest-focus)))
    (dolist (entry entries)
      (let* ((feed (elfeed-entry-feed entry))
             (text (or (cdr (elfeed-meta entry :iuiw-ai-summary))
                       (elfeed-meta entry :iuiw-ai-oneline)
                       (iuiw-elfeed-ai--rss-text entry))))
        (princ (format "\n\n订阅源：%s\n标题：%s\n链接：%s\n内容：%s"
                       (or (and feed (elfeed-feed-title feed)) "?")
                       (elfeed-entry-title entry)
                       (format "elfeed:%s#%s"
                               (car (elfeed-entry-id entry))
                               (cdr (elfeed-entry-id entry)))
                       (truncate-string-to-width text 400 nil nil "…")))))))

(defun iuiw-elfeed-ai--digest (backend entries filter)
  "Digest ENTRIES with BACKEND into the main area, titled by FILTER."
  (let ((buf (get-buffer-create "*elfeed-digest*"))
        (focus iuiw-elfeed-ai-digest-focus)
        body)
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (iuiw-elfeed-ai-digest-mode)
        (setq iuiw-elfeed-ai--digest-args (list backend entries filter))
        (insert (format "#+title: %s · %d 条 · %s\n" filter (length entries) backend)
                (if (string-empty-p focus) "" (format "#+subtitle: 关注：%s\n" focus))
                "\n")
        (setq body (point-marker))
        (insert "生成中…\n")))
    (iuiw-layout-display buf 'main)
    (let ((started nil))
      (cl-flet ((write (text &optional replace)
                  (when (buffer-live-p buf)
                    (with-current-buffer buf
                      (let ((inhibit-read-only t))
                        (save-excursion
                          (when (or replace (not started))
                            (delete-region body (point-max))
                            (setq started t))
                          (goto-char (point-max))
                          (insert text)))))))
        (iuiw-elfeed-ai--request
         backend t (iuiw-elfeed-ai--digest-input entries)
         (lambda (text error)
           (write (if text (concat (string-trim text) "\n") (format "失败：%s\n" error)) t))
         #'write)))))

(defun iuiw-elfeed-ai-digest-request (entries callback)
  "Digest ENTRIES with the default backend, then call CALLBACK with (TEXT ERROR)."
  (iuiw-elfeed-ai--request iuiw-elfeed-ai-backend t
                          (iuiw-elfeed-ai--digest-input entries) callback))

;;;###autoload
(defun iuiw-elfeed-ai-digest (&optional edit-focus)
  "Digest the entries the search buffer shows in the main area.
With EDIT-FOCUS, change the focus first."
  (interactive "P" elfeed-search-mode)
  (let ((entries (seq-take elfeed-search-entries iuiw-elfeed-ai-digest-limit)))
    (unless entries (user-error "No entries under this filter"))
    (when edit-focus (iuiw-elfeed-ai--read-focus))
    (iuiw-elfeed-ai--digest iuiw-elfeed-ai-backend entries elfeed-search-filter)))

;;; Explaining marked digest items

(defface iuiw-elfeed-ai-mark-face '((t :inherit warning))
  "Face of the marked items in a digest.")

(defun iuiw-elfeed-ai--line-item ()
  "Return (ID TITLE NOTE) of the entry link on this line, or nil.
NOTE is what the digest says about it after the link."
  (save-excursion
    (beginning-of-line)
    (when (search-forward "[[elfeed:" (line-end-position) t)
      (goto-char (match-beginning 0))
      (when-let* ((id (iuiw-elfeed-ai--link-id)))
        (let ((link (org-element-context)))
          (list id
                (if-let* ((beg (org-element-property :contents-begin link)))
                    (buffer-substring-no-properties
                     beg (org-element-property :contents-end link))
                  (cdr id))
                (string-trim (buffer-substring-no-properties
                              (org-element-property :end link) (line-end-position))
                             "[：: \t]+")))))))

(defun iuiw-elfeed-ai--marks (&optional beg end)
  "Return the mark overlays between BEG and END, in buffer order."
  (sort (seq-filter (lambda (ov) (overlay-get ov 'iuiw-elfeed-ai-item))
                    (overlays-in (or beg (point-min)) (or end (point-max))))
        (lambda (a b) (< (overlay-start a) (overlay-start b)))))

(defun iuiw-elfeed-ai--set-marks (marking)
  "Mark the items on the selected lines, or unmark them unless MARKING.
Without a region, do this line and move to the next."
  (let* ((region (use-region-p))
         (beg (if region (region-beginning) (point)))
         (end (if region (region-end) (1+ (point))))
         (found nil))
    (save-excursion
      (goto-char beg)
      (beginning-of-line)
      (while (and (< (point) end) (not (eobp)))
        (when-let* ((item (iuiw-elfeed-ai--line-item)))
          (setq found t)
          (mapc #'delete-overlay
                (iuiw-elfeed-ai--marks (line-beginning-position) (line-end-position)))
          (when marking
            (let ((ov (make-overlay (line-beginning-position) (line-end-position))))
              (overlay-put ov 'iuiw-elfeed-ai-item item)
              (overlay-put ov 'evaporate t)
              (overlay-put ov 'face 'iuiw-elfeed-ai-mark-face)
              (overlay-put ov 'before-string
                           (propertize "● " 'face 'iuiw-elfeed-ai-mark-face)))))
        (forward-line)))
    (unless found (user-error "这里没有条目链接"))
    (if region (deactivate-mark) (forward-line))
    (message "已标记 %d 条，按 a 总结和解释" (length (iuiw-elfeed-ai--marks)))))

(defun iuiw-elfeed-ai-digest-mark ()
  "Mark the item on this line, or those in the region, to be explained."
  (interactive nil iuiw-elfeed-ai-digest-mode)
  (iuiw-elfeed-ai--set-marks t))

(defun iuiw-elfeed-ai-digest-unmark ()
  "Unmark the item on this line, or those in the region."
  (interactive nil iuiw-elfeed-ai-digest-mode)
  (iuiw-elfeed-ai--set-marks nil))

(defun iuiw-elfeed-ai-digest-unmark-all ()
  "Unmark every item."
  (interactive nil iuiw-elfeed-ai-digest-mode)
  (mapc #'delete-overlay (iuiw-elfeed-ai--marks)))

(defun iuiw-elfeed-ai--item-entry (item)
  "Return the elfeed entry of ITEM, an (ID TITLE NOTE).
Another machine may have fetched it; then make one up from the id, which
usually ends in the article's URL."
  (pcase-let ((`(,id ,title ,_) item))
    (or (elfeed-db-get-entry id)
        (elfeed-entry--create
         :id id :title title
         :link (and (string-match-p "\\`https?://" (cdr id)) (cdr id))))))

(defun iuiw-elfeed-ai--org-body (text)
  "Return TEXT without headings and Markdown bold, to go under a heading."
  (replace-regexp-in-string
   "\\*\\*\\([^*\n]+\\)\\*\\*" "*\\1*"
   (replace-regexp-in-string "^\\(?:\\*+\\|#+\\) +" "" (string-trim text))))

(defun iuiw-elfeed-ai--explain-entry (backend entry note callback)
  "Have BACKEND explain ENTRY, then call CALLBACK with the text to show.
NOTE is the digest's line about it, sent when the article can't be fetched."
  (iuiw-elfeed-ai--best-text
   entry
   (lambda (text full)
     (let* ((text (if full text (concat note "\n" text)))
            (sent (truncate-string-to-width text iuiw-elfeed-ai-explain-max-chars))
            (cut (< (length sent) (length text))))
       (iuiw-elfeed-ai--request
        backend t
        (format "%s\n\n标题：%s\n%s\n\n%s" iuiw-elfeed-ai--explain-prompt
                (elfeed-entry-title entry)
                (cond ((not full) "没抓到原文，下面是已有的简介，当作原文：")
                      (cut "原文（太长，只有开头部分）：")
                      (t "原文："))
                sent)
        (lambda (reply error)
          (funcall callback
                   (if reply
                       (concat (if full "" "（没抓到原文，仅基于简介）\n")
                               (if cut
                                   (format "（原文太长，只读了前 %d%%）\n"
                                           (/ (* 100 (length sent)) (length text)))
                                 "")
                               (iuiw-elfeed-ai--org-body reply))
                     (format "失败：%s" error)))))))))

(defun iuiw-elfeed-ai--explain (backend entries)
  "Explain each of ENTRIES with BACKEND, under its own heading in the main area.
ENTRIES are (ENTRY . NOTE), see `iuiw-elfeed-ai--explain-entry'."
  (let ((buf (get-buffer-create "*elfeed-explain*"))
        (args (list backend entries))
        queue)
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (iuiw-elfeed-ai-digest-mode)
        (setq iuiw-elfeed-ai--explain-args args)
        (insert (format "#+title: 总结和解释 · %d 条 · %s\n" (length entries) backend))
        (pcase-dolist (`(,entry . ,note) entries)
          (insert (format "\n* %s\n"
                          (org-link-make-string
                           (format "elfeed:%s#%s" (car (elfeed-entry-id entry))
                                   (cdr (elfeed-entry-id entry)))
                           (elfeed-entry-title entry))))
          (let ((beg (point-marker)))
            (insert "生成中…")
            (push (list entry note beg (point-marker)) queue)
            (insert "\n")))
        (setq queue (nreverse queue))
        (goto-char (point-min))))
    (select-window (iuiw-layout-display buf 'main))
    ;; 重新生成会换掉 args，旧的一轮据此停下，不写进新内容。
    (cl-labels ((current-p ()
                  (and (buffer-live-p buf)
                       (eq args (buffer-local-value 'iuiw-elfeed-ai--explain-args buf))))
                (next ()
                  (when-let* (((current-p))
                              (job (pop queue)))
                    (pcase-let ((`(,entry ,note ,beg ,end) job))
                      (iuiw-elfeed-ai--explain-entry
                       backend entry note
                       (lambda (text)
                         (when (current-p)
                           (with-current-buffer buf
                             (let ((inhibit-read-only t))
                               (save-excursion
                                 (goto-char beg)
                                 (delete-region beg end)
                                 (insert text))))
                           (next))))))))
      (dotimes (_ iuiw-elfeed-ai-explain-jobs) (next)))))

(defun iuiw-elfeed-ai-digest-explain (&optional pick)
  "Summarize and explain each marked item, or this line's when none is marked.
With PICK, ask which backend to use."
  (interactive "P" iuiw-elfeed-ai-digest-mode)
  (let* ((marks (iuiw-elfeed-ai--marks))
         (items (if marks
                    (mapcar (lambda (ov) (overlay-get ov 'iuiw-elfeed-ai-item)) marks)
                  (when-let* ((item (iuiw-elfeed-ai--line-item)))
                    (list item))))
         (backend (if pick (iuiw-elfeed-ai--read-backend) iuiw-elfeed-ai-backend)))
    (unless items (user-error "先用 m 标记条目，或把光标放在有链接的行上"))
    (mapc #'delete-overlay marks)
    (iuiw-elfeed-ai--explain
     backend
     (mapcar (lambda (item) (cons (iuiw-elfeed-ai--item-entry item) (nth 2 item)))
             (seq-uniq items (lambda (a b) (equal (car a) (car b))))))))

(add-hook 'elfeed-show-update-hook #'iuiw-elfeed-ai-insert-summary)
(setq elfeed-search-print-entry-function #'iuiw-elfeed-ai-print-entry)
(defun iuiw-elfeed-ai--search-eldoc ()
  "Show the one-line summary of the entry at point with eldoc."
  (add-hook 'eldoc-documentation-functions #'iuiw-elfeed-ai-oneline-eldoc nil t)
  (eldoc-mode 1))

(add-hook 'elfeed-search-mode-hook #'iuiw-elfeed-ai--search-eldoc)

(provide 'iuiw-elfeed-ai)
;;; iuiw-elfeed-ai.el ends here
