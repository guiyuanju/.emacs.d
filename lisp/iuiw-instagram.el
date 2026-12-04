;;; iuiw-instagram.el --- Instagram in an xwidget in the right side window -*- lexical-binding: t; -*-

;;; Commentary:
;; 一个常驻的 xwidget-webkit 会话浏览 instagram.com，放在右边的 side window，
;; 和 iuiw-x 一样由 Emacs 收键、用 JS 操作页面；共用部分见 iuiw-webapp.el。
;;
;; - 按钮只能靠 svg 的 aria-label 找，文字随界面语言，中文和英文都认。
;; - 窗口窄于 768px 时是手机版：顶栏、底栏都是 fixed，没有评论框；评论要先
;;   SPC w m 最大化成桌面版。帖子的评论框是 React 的 textarea，用原生 setter
;;   赋值再派发 input 事件填进去，「发布」才会亮。
;; - Reels 页的视频不是 article，而是一个 scroll-snap 容器的子元素，j/k 滚这个
;;   容器。
;; - 深色：Instagram 的外观开关在设置菜单的子菜单里，合成点击打不开；html 上换
;;   成 __fb-dark-mode 也不行（:root 的浅色变量在后面）。所以把它自己的
;;   .__fb-dark-mode 变量规则抄进一个选择器更强的 style。

;;; Code:

(require 'iuiw-webapp)

(declare-function evil-define-key* "evil-core")
(declare-function evil-insert-state "evil-states")
(declare-function evil-get-auxiliary-keymap "evil-core")

(defgroup iuiw-instagram nil
  "Instagram in an xwidget."
  :group 'xwidget)

(defcustom iuiw-instagram-url "https://www.instagram.com/"
  "Page the Instagram session opens on."
  :type 'string)

(defcustom iuiw-instagram-hosts
  (rx (or bos ".") (or "instagram.com" "cdninstagram.com") eos)
  "Regexp matching hosts that stay in the Instagram session."
  :type 'regexp)

(defvar iuiw-instagram--buffer nil
  "Buffer of the Instagram session.")

;;; Page

(defconst iuiw-instagram--css
  "article.iuiw-current{box-shadow:0 0 0 2px #d62976}
main article:not(:has(time)){display:none!important}"
  "CSS always applied: a ring around the selected post, and no ads.
Ads, labeled 赞助内容 or Sponsored, are the posts with no timestamp.")

(defun iuiw-instagram--session ()
  "The xwidget of the Instagram session."
  (iuiw-webapp-session iuiw-instagram--buffer))

(defun iuiw-instagram--js (script &optional callback)
  "Run SCRIPT in the Instagram page; CALLBACK gets its result."
  (xwidget-webkit-execute-script (iuiw-instagram--session) script callback))

(defun iuiw-instagram--setup-page ()
  "Style the page, let typing reach text boxes, and match the Emacs theme."
  (iuiw-instagram--js
   (format "(() => { %s
  %s
  const dark = () => { let s = document.getElementById('iuiw-ig-dark');
    if (!%s) { s && s.remove(); return true; }
    let rule = null;
    for (const sh of document.styleSheets) {
      try { for (const r of sh.cssRules) if (r.selectorText == '.__fb-dark-mode') rule = r.style.cssText; }
      catch (e) {} }
    if (!rule) return false;
    if (!s) { s = document.createElement('style'); s.id = 'iuiw-ig-dark'; document.head.appendChild(s); }
    s.textContent = ':root:root, :root .__fb-light-mode {' + rule + ' color-scheme: dark; }';
    return true; };
  if (!dark()) setTimeout(dark, 1500);
})()"
           iuiw-webapp-focus-js
           (iuiw-webapp-style-js "iuiw-ig-style" iuiw-instagram--css)
           (if (eq (frame-parameter nil 'background-mode) 'dark) "true" "false"))))

(defun iuiw-instagram--callback (xwidget event)
  "Keep the Instagram session on Instagram and set up each page."
  (iuiw-webapp-callback xwidget event iuiw-instagram-hosts #'iuiw-instagram--setup-page))

(defun iuiw-instagram-sync-theme (&rest _)
  "Match Instagram's colors to the Emacs background.  For `enable-theme-functions'."
  (when (buffer-live-p iuiw-instagram--buffer)
    (iuiw-instagram--setup-page)))

;;; Keys

;; 顶栏、底栏（手机版）用视口上下边缘处的 fixed 元素量；桌面版没有。
(defconst iuiw-instagram--page-lib
  (concat
   "const igEdge = (y, side) => { let e = document.elementFromPoint(innerWidth / 2, y);
  for (; e && e != document.body; e = e.parentElement) {
    const p = getComputedStyle(e).position;
    if (p == 'fixed' || p == 'sticky') { const r = e.getBoundingClientRect();
      return r.height < innerHeight / 3 ? r[side] : null; } }
  return null; };
const igReels = () => { if (!location.pathname.startsWith('/reels/')) return null;
  let e = document.querySelector('main video');
  while (e && getComputedStyle(e).scrollSnapType == 'none') e = e.parentElement;
  return e; };
const igRoot = () => document.querySelector('[role=dialog] article')
  ? document.querySelector('[role=dialog]') : document;
const W = {
  posts: () => { const r = igReels();
    return r ? [...r.children] : [...igRoot().querySelectorAll('article')]; },
  header: () => igEdge(1, 'bottom') ?? 0,
  bottom: () => igEdge(innerHeight - 2, 'top') ?? innerHeight,
  key: (p) => p.querySelector('a[href*=\"/p/\"], a[href*=\"/reel/\"]')?.getAttribute('href'),
  column: () => W.posts()[0] || document.body,
  color: '#d62976'};
const igButton = (labels, root) => { const re = new RegExp('^(' + labels + ')$');
  const s = [...(root || document).querySelectorAll('svg[aria-label]')]
    .find(s => re.test(s.getAttribute('aria-label')));
  const b = s && s.closest('[role=button], button, a');
  if (b) b.click(); return !!b; };
const igReelStep = (dir) => { const r = igReels(); if (!r) return false;
  r.scrollBy({top: dir * (r.children[0]?.offsetHeight || r.clientHeight), behavior: 'smooth'});
  return true; };
const igProfile = () => [...document.querySelectorAll('a[href]')].find(a =>
  !a.closest('article, main') && a.querySelector('img') && /^\\/[^/]+\\/$/.test(a.getAttribute('href')));
const igBox = () => [...document.querySelectorAll('textarea')]
  .find(t => /评论|comment/i.test(t.getAttribute('aria-label') || t.placeholder));
"
   iuiw-webapp-nav-js)
  "JS helpers prepended to each key's script.")

(defun iuiw-instagram--run (body)
  "Run BODY in the Instagram page with `iuiw-instagram--page-lib' defined."
  (iuiw-instagram--js (format "(() => { %s\n%s })()" iuiw-instagram--page-lib body)))

(defmacro iuiw-instagram--defkey (name doc body)
  "Define command iuiw-instagram-NAME with DOC running JS BODY in the page."
  (declare (indent 1) (doc-string 2))
  `(defun ,(intern (format "iuiw-instagram-%s" name)) ()
     ,doc
     (interactive)
     (iuiw-instagram--run ,body)))

(iuiw-instagram--defkey next "Scroll through the current post, then select the next one.
In Reels, go to the next reel."
  (concat "if (igReelStep(1)) return;\n" iuiw-webapp-next-js))

(iuiw-instagram--defkey previous "Scroll back through the current post, then select the previous one.
In Reels, go to the previous reel."
  (concat "if (igReelStep(-1)) return;\n" iuiw-webapp-previous-js))

(iuiw-instagram--defkey like "Like or unlike the selected post."
  "igButton('赞|取消赞|Like|Unlike', wCurrent());")
(iuiw-instagram--defkey save "Save the selected post, or remove it from saved."
  "igButton('收藏|移除|Save|Remove', wCurrent());")
(iuiw-instagram--defkey repost "Repost the selected post, or undo the repost."
  "igButton('转发|取消转发|Repost|Undo repost|Remove repost', wCurrent());")
(iuiw-instagram--defkey share "Share the selected post; Instagram asks with whom."
  "igButton('分享|Share', wCurrent());")
(iuiw-instagram--defkey comments "Open the selected post's comments.
A narrow window has no comment box; maximize it with SPC w m to write."
  "igButton('评论|Comment', wCurrent());")
(iuiw-instagram--defkey open "Open the selected post, else the topmost one on screen."
  "const p = wCurrent(); if (!p) return;
   const t = p.querySelector('a[href*=\"/p/\"] time, a[href*=\"/reel/\"] time');
   if (t) t.closest('a').click(); else igButton('评论|Comment', p);")
(iuiw-instagram--defkey slide-next "Show the selected post's next photo."
  "igButton('下一步|Next', wCurrent()) || wClick('button[aria-label=下一步], button[aria-label=Next]', wCurrent());")
(iuiw-instagram--defkey slide-previous "Show the selected post's previous photo."
  "igButton('返回|Go back|Previous', wCurrent()) || wClick('button[aria-label=返回], button[aria-label=\"Go back\"]', wCurrent());")
(iuiw-instagram--defkey more "Show the selected post's whole caption."
  "const p = wCurrent(); if (!p) return;
   [...p.querySelectorAll('[role=button], span')]
     .find(e => /^(更多|more)$/.test(e.innerText?.trim()))?.click();")
(iuiw-instagram--defkey mute "Turn video sound on or off, for all videos as Instagram does."
  "igButton('已静音|正在播放音频|Audio is muted|Audio is playing', wCurrent()) || igButton('已静音|正在播放音频|Audio is muted|Audio is playing');")
(iuiw-instagram--defkey play "Play or pause the selected post's video."
  "const v = wCurrent()?.querySelector('video'); if (v) v.paused ? v.play() : v.pause();")
(iuiw-instagram--defkey load-new "Go to the top of the feed and load new posts."
  "window.scrollTo(0, 0); if (!wClick('a[href=\"/\"]')) location.assign('/');")

(defmacro iuiw-instagram--defplace (name desc path)
  "Define iuiw-instagram-goto-NAME going to DESC at PATH, by its link if shown."
  `(iuiw-instagram--defkey ,(intern (format "goto-%s" name)) ,(format "Go to Instagram: %s." desc)
     ,(format "if (!wClick(%s)) location.assign(%s);"
              (json-encode (format "a[href=\"%s\"]" path)) (json-encode path))))

(iuiw-instagram--defplace home "home feed" "/")
(iuiw-instagram--defplace explore "Explore" "/explore/")
(iuiw-instagram--defplace reels "Reels" "/reels/")
(iuiw-instagram--defplace messages "messages" "/direct/inbox/")
(iuiw-instagram--defplace notifications "notifications" "/notifications/")
(iuiw-instagram--defkey goto-profile "Go to Instagram: your profile."
  "igProfile()?.click();")
(iuiw-instagram--defkey goto-saved "Go to Instagram: your saved posts."
  "const p = igProfile(); if (p) location.assign(p.getAttribute('href') + 'saved/');")

(defun iuiw-instagram-hint ()
  "Label everything clickable on screen with letters; type one to click it."
  (interactive)
  (iuiw-webapp-hint (iuiw-instagram--session)))

(defun iuiw-instagram-search (query)
  "Search Instagram for QUERY."
  (interactive "sSearch Instagram: ")
  (xwidget-webkit-goto-uri (iuiw-instagram--session)
                           (concat "https://www.instagram.com/explore/search/keyword/?q="
                                   (url-hexify-string query))))

(defun iuiw-instagram-open-externally ()
  "Open the current Instagram page in the system browser."
  (interactive)
  (browse-url-default-browser (xwidget-webkit-uri (iuiw-instagram--session))))

(defun iuiw-instagram-copy-post-url ()
  "Copy the selected post's link, or the page's when none is selected."
  (interactive)
  (iuiw-instagram--js
   (format "(() => { %s
  const t = wCurrent()?.querySelector('a[href*=\"/p/\"] time, a[href*=\"/reel/\"] time');
  return t ? t.closest('a').href : location.href; })()" iuiw-instagram--page-lib)
   (lambda (url)
     (kill-new url)
     (message "%s" url))))

(defvar-keymap iuiw-instagram-mode-map
  :doc "Keys in the Instagram session.")

(defvar iuiw-instagram-normal-map nil
  "Normal-state keys of the Instagram session, for `iuiw-instagram-help'.")

(defun iuiw-instagram-help ()
  "Show the Instagram session's keys."
  (interactive)
  (which-key-show-keymap 'iuiw-instagram-normal-map))

(define-minor-mode iuiw-instagram-mode
  "Keys for the Instagram session buffer."
  :keymap iuiw-instagram-mode-map)

(defun iuiw-instagram-evil-keys ()
  "Bind the Instagram keys in normal state, as in the X session."
  (evil-define-key* 'normal iuiw-instagram-mode-map
    "j" #'iuiw-instagram-next
    "k" #'iuiw-instagram-previous
    "h" #'iuiw-instagram-slide-previous
    "l" #'iuiw-instagram-slide-next
    "H" #'xwidget-webkit-back
    "L" #'xwidget-webkit-forward
    "F" #'iuiw-instagram-like
    "f" #'iuiw-instagram-hint
    "b" #'iuiw-instagram-save
    "r" #'iuiw-instagram-comments
    "t" #'iuiw-instagram-repost
    "s" #'iuiw-instagram-share
    (kbd "RET") #'iuiw-instagram-open
    [return] #'iuiw-instagram-open
    "m" #'iuiw-instagram-more
    "M" #'iuiw-instagram-mute
    "p" #'iuiw-instagram-play
    "c" #'iuiw-instagram-compose
    "." #'iuiw-instagram-load-new
    "/" #'iuiw-instagram-search
    "gh" #'iuiw-instagram-goto-home
    "ge" #'iuiw-instagram-goto-explore
    "gr" #'iuiw-instagram-goto-reels
    "gn" #'iuiw-instagram-goto-notifications
    "gm" #'iuiw-instagram-goto-messages
    "gp" #'iuiw-instagram-goto-profile
    "gb" #'iuiw-instagram-goto-saved
    "yy" #'iuiw-instagram-copy-post-url
    "O" #'iuiw-instagram-open-externally
    "R" #'xwidget-webkit-reload
    "?" #'iuiw-instagram-help
    "q" #'iuiw-instagram)
  (setq iuiw-instagram-normal-map
        (evil-get-auxiliary-keymap iuiw-instagram-mode-map 'normal)))

;;; Commenting in Emacs

(defvar-keymap iuiw-instagram-compose-mode-map
  "C-c C-c" #'iuiw-instagram-compose-fill
  "C-c C-s" #'iuiw-instagram-compose-post
  "C-c C-k" #'iuiw-instagram-compose-cancel)

(define-derived-mode iuiw-instagram-compose-mode text-mode "IG comment"
  "Write an Instagram comment in Emacs, then put it into the comment box."
  (setq header-line-format
        '(:eval (format " %d/2200 · C-c C-c 填入 · C-c C-s 填入并发布 · C-c C-k 放弃"
                        (buffer-size)))))

(defun iuiw-instagram-compose ()
  "Write in Emacs a comment for the open post.
Opens the selected post's comments when no comment box shows."
  (interactive)
  (unless (equal (iuiw-webapp-js-sync
                  (iuiw-instagram--session)
                  (format "(() => { %s return igBox() ? 'open' : 'none'; })()"
                          iuiw-instagram--page-lib))
                 "open")
    (iuiw-instagram-comments))
  (let ((buffer (get-buffer-create "*Instagram comment*")))
    (with-current-buffer buffer
      (unless (derived-mode-p 'iuiw-instagram-compose-mode) (iuiw-instagram-compose-mode)))
    (select-window (display-buffer buffer '((display-buffer-in-side-window)
                                            (side . bottom) (window-height . 6))))
    (when (fboundp 'evil-insert-state) (evil-insert-state))))

(defun iuiw-instagram-compose--put (post)
  "Put the comment buffer's text into the comment box; with POST, post it."
  (let ((text (string-trim (buffer-string)))
        (buffer (current-buffer)))
    (when (string-empty-p text) (user-error "Nothing to post"))
    (iuiw-instagram--js
     (format "(() => { %s
  const box = igBox(); if (!box) return 'none';
  Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set.call(box, %s);
  box.dispatchEvent(new Event('input', {bubbles: true}));
  if (%s) setTimeout(() => {
    for (let e = box; e; e = e.parentElement) {
      const b = [...e.querySelectorAll('[role=button], button')]
        .find(b => /^(发布|Post)$/.test(b.innerText.trim()));
      if (b) { b.click(); break; } } }, 300);
  return 'ok'; })()"
             iuiw-instagram--page-lib (json-encode text) (if post "true" "false"))
     (lambda (result)
       (if (not (equal result "ok"))
           (message "没有评论框（窄窗口里 Instagram 不给，SPC w m 最大化后再试），内容还在 *Instagram comment*")
         (with-current-buffer buffer (erase-buffer))
         (message (if post "已发布" "已填入，检查后点「发布」")))))
    (quit-window)
    (when-let* ((window (get-buffer-window iuiw-instagram--buffer)))
      (select-window window))))

(defun iuiw-instagram-compose-fill ()
  "Put the text into the comment box to check there before posting."
  (interactive)
  (iuiw-instagram-compose--put nil))

(defun iuiw-instagram-compose-post ()
  "Put the text into the comment box and post it."
  (interactive)
  (iuiw-instagram-compose--put t))

(defun iuiw-instagram-compose-cancel ()
  "Drop the comment buffer."
  (interactive)
  (quit-window t))

;;; Session and window

(defun iuiw-instagram--show ()
  "Show the Instagram session in the right side window and select it."
  (unless (buffer-live-p iuiw-instagram--buffer)
    (setq iuiw-instagram--buffer
          (iuiw-webapp-create iuiw-instagram-url #'iuiw-instagram--callback
                              #'iuiw-instagram-mode)))
  (iuiw-webapp-show iuiw-instagram--buffer))

(defun iuiw-instagram ()
  "Show Instagram in the right side window and select it.
In that window, hide it."
  (interactive)
  (iuiw-webapp-toggle iuiw-instagram--buffer #'iuiw-instagram--show))

(defun iuiw-instagram-browse-url (url &rest _)
  "Open URL in the Instagram session.  For `browse-url-handlers'."
  (iuiw-instagram--show)
  (xwidget-webkit-goto-uri (iuiw-instagram--session) url))

(provide 'iuiw-instagram)
;;; iuiw-instagram.el ends here
