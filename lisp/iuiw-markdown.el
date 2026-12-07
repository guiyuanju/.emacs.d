;;; iuiw-markdown.el --- GitHub-styled markdown preview -*- lexical-binding: t; -*-

;;; Commentary:
;; markdown-preview 页面的 head：GitHub 样式、深浅色、highlight.js 与任务列表。
;; `iuiw-markdown-live-preview'：系统浏览器里随编辑实时更新的预览。

;;; Code:

(require 'url-util)

(defconst iuiw-markdown--style-head
  (let ((gh "https://cdn.jsdelivr.net/npm/github-markdown-css@5/github-markdown.css")
        (hl "https://cdn.jsdelivr.net/npm/@highlightjs/cdn-assets@11"))
    (concat
     "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\"/>\n"
     (format "<link rel=\"stylesheet\" href=\"%s\"/>\n" gh)
     (format "<link rel=\"stylesheet\" href=\"%s/styles/github.min.css\" media=\"(prefers-color-scheme: light)\"/>\n" hl)
     (format "<link rel=\"stylesheet\" href=\"%s/styles/github-dark.min.css\" media=\"(prefers-color-scheme: dark)\"/>\n" hl)
     ;; github-markdown-css scopes its palette to .markdown-body, so the page
     ;; canvas and the reading column need setting separately.
     "<style>\n"
     "html { color-scheme: light dark; }\n"
     "body { margin: 0; background: #ffffff; }\n"
     "@media (prefers-color-scheme: dark) { body { background: #0d1117; } }\n"
     ".markdown-body { box-sizing: border-box; max-width: 980px; margin: 0 auto; padding: 2.5rem 1.5rem 6rem; }\n"
     "@media (max-width: 767px) { .markdown-body { padding: 1.25rem; } }\n"
     "</style>\n"))
  "Head markup shared by both previews: GitHub styling, light and dark.")

(defconst iuiw-markdown-preview-head
  (concat
   iuiw-markdown--style-head
   "<script src=\"https://cdn.jsdelivr.net/npm/@highlightjs/cdn-assets@11/highlight.min.js\"></script>\n"
   ;; Pandoc names task-list elements differently than GitHub's stylesheet
   ;; expects, so relabel them instead of restyling them.
   "<script>addEventListener(\"DOMContentLoaded\", function () {\n"
   "  hljs.highlightAll();\n"
   "  document.querySelectorAll(\"ul.task-list > li\").forEach(function (li) {\n"
   "    li.classList.add(\"task-list-item\");\n"
   "    li.querySelectorAll(\"input[type=checkbox]\").forEach(function (box) {\n"
   "      box.classList.add(\"task-list-item-checkbox\");\n"
   "    });\n"
   "  });\n"
   "});</script>\n")
  "Head markup giving `markdown-preview' GitHub styling and highlight.js.")

;;;; Live preview

(defconst iuiw-markdown--live-script
  (expand-file-name "iuiw-markdown-live.js"
                    (file-name-directory (or load-file-name buffer-file-name)))
  "The page script; markdown, highlighting and diagrams render in the browser.")

(defvar httpd-port)
(declare-function httpd-start "simple-httpd")
(declare-function httpd-send-header "simple-httpd")
(declare-function httpd-error "simple-httpd")
(declare-function imp-set-user-filter "impatient-mode")
(declare-function imp-buffer-enabled-p "impatient-mode")
(declare-function impatient-mode "impatient-mode")
(declare-function browse-url-default-browser "browse-url")

(defun iuiw-markdown--live-page (name)
  "Return the live preview page for buffer NAME."
  (concat
   "<!DOCTYPE html>\n<html><head>\n<meta charset=\"utf-8\"/>\n"
   (format "<title>%s</title>\n" (url-insert-entities-in-string name))
   ;; impatient-mode serves the buffer's directory under /imp/live/, so
   ;; relative images and links resolve there.
   (format "<base href=\"/imp/live/%s/\"/>\n" (url-hexify-string name))
   iuiw-markdown--style-head
   "<style>\n"
   ".diagram svg { max-width: 100%; height: auto; }\n"
   ".diagram-error { color: #cf222e; white-space: pre-wrap; }\n"
   "#banner { position: fixed; top: 0; left: 0; right: 0; padding: .5rem 1rem;"
   " background: #fff8c5; color: #3b2300; font: 14px sans-serif; }\n"
   "</style>\n"
   (format "<script id=\"config\" type=\"application/json\">%s</script>\n"
           ;; "</" would end the script element early.
           (replace-regexp-in-string
            "</" "<\\\\/" (json-serialize `((buffer . ,name))) t))
   "</head><body>\n"
   "<div id=\"banner\" hidden></div>\n"
   "<article class=\"markdown-body\"></article>\n"
   "<script type=\"module\">\n"
   (with-temp-buffer
     (insert-file-contents iuiw-markdown--live-script)
     (buffer-string))
   "</script>\n</body></html>\n"))

(defun httpd/md-live (proc path &rest _)
  "Serve the live preview page for the buffer named in PATH."
  ;; simple-httpd has already URL-decoded PATH.
  (let ((name (string-remove-prefix "/md-live/" path)))
    (if (not (and (get-buffer name) (imp-buffer-enabled-p name)))
        (httpd-error proc 403 (format "%s has no live preview." name))
      (with-temp-buffer
        (insert (iuiw-markdown--live-page name))
        (httpd-send-header proc "text/html" 200 :Cache-Control "no-cache")))))

;;;###autoload
(defun iuiw-markdown-live-preview ()
  "Preview this buffer in the system browser, updating on every edit.
Turn off with \\[impatient-mode]."
  (interactive)
  (require 'impatient-mode)
  (unless (process-status "httpd")
    (httpd-start))
  (impatient-mode 1)
  ;; No filter: the page receives the raw markdown.
  (imp-set-user-filter nil)
  (browse-url-default-browser
   (format "http://127.0.0.1:%d/md-live/%s"
           httpd-port (url-hexify-string (buffer-name)))))

(provide 'iuiw-markdown)
;;; iuiw-markdown.el ends here
