;;; iuiw-x.el --- X (Twitter) in an xwidget in the right side window -*- lexical-binding: t; -*-

;;; Commentary:
;; 一个常驻的 xwidget-webkit 会话浏览 x.com，放在右边的 side window。
;; NS 版 xwidget 是 WKWebView，cookie 存在 ~/Library/WebKit/org.gnu.Emacs/，
;; 登录一次后重启 Emacs 也保持登录。xwidget 的按键和焦点见 iuiw-webapp.el。
;;
;; - X 自己的快捷键只在页面有系统焦点时响应，从 Emacs 选中窗口时没有，派发
;;   合成按键不可靠，所以按键直接操作页面，见「Keys」一节。
;; - 页面上几乎没有 data-testid，靠结构、`data-engagement-action' 和 id 后缀认元素：
;;   帖子是 main 里的 article（引用的帖子是嵌在里面的 article），时间线上外面
;;   包着带 data-href 的 [role=article]；时间链接的 id 以 -time 结尾，正文以 -text
;;   结尾，单条帖子页的主帖两者都没有。
;; - 发推框是 React 管的 textarea；在 Emacs 里写的帖子用原生 value setter 写入再派发
;;   input 事件，直接赋值 React 不认，发帖按钮不会启用。
;; - X 的主题存在 night_mode cookie 里，加载时读；改它再刷新就跟上 Emacs。

;;; Code:

(require 'iuiw-webapp)
(declare-function evil-define-key* "evil-core")
(declare-function evil-insert-state "evil-states")
(declare-function evil-get-auxiliary-keymap "evil-core")

(defgroup iuiw-x nil
  "X in an xwidget."
  :group 'xwidget)

(defcustom iuiw-x-url "https://x.com/home"
  "Page the X session opens on."
  :type 'string)

(defcustom iuiw-x-hosts
  (rx (or bos ".") (or "x.com" "twitter.com" "twimg.com" "periscope.tv") eos)
  "Regexp matching hosts that stay in the X session; others go to `browse-url'."
  :type 'regexp)

(defvar iuiw-x--buffer nil
  "Buffer of the X session.")

(defvar iuiw-x-hide-nav t
  "Non-nil hides X's left navigation column, leaving the timeline the width.")

;;; Page

(defconst iuiw-x--css-always
  ".iuiw-current{box-shadow:inset 3px 0 0 #1d9bf0}
main li:has(> [role=article]):not(:has(a[id$=\"-time\"])){height:1px!important;overflow:hidden!important;visibility:hidden!important}"
  "CSS always applied.
The selected post gets a bar on its left.  Ads go: they are the
timeline posts with no timestamp link.  A post's own page shows the
post without [role=article], so it stays.  The timeline is a virtual
list that places items by measured height and takes a 0 height as
unmeasured, leaving the estimated 250px blank, so an ad keeps 1px.")

(defconst iuiw-x--css-hide-nav
  "[data-app-frame-nav]{display:none!important}"
  "CSS hiding the left column; the page centers the timeline itself.")

(defun iuiw-x--session ()
  "The xwidget of the X session."
  (iuiw-webapp-session iuiw-x--buffer))

(defun iuiw-x--js (script &optional callback)
  "Run SCRIPT in the X page; CALLBACK gets its result."
  (xwidget-webkit-execute-script (iuiw-x--session) script callback))

(defun iuiw-x--theme ()
  "X's night_mode for the Emacs background: 2 lights out, 0 light."
  (if (eq (frame-parameter nil 'background-mode) 'dark) 2 0))

(defun iuiw-x--setup-page ()
  "Style the page, let typing reach text boxes, and match the Emacs theme.
X keeps the theme in the night_mode cookie and reads it on load, so a
change reloads the page, once per tab session in case the cookie does
not stick."
  (iuiw-x--js
   (format "(() => { %s
  %s
  if (!/(^|; )night_mode=%d(;|$)/.test(document.cookie)
      && sessionStorage.getItem('iuiw-x-theme') != '%d') {
    sessionStorage.setItem('iuiw-x-theme', '%d');
    document.cookie = 'night_mode=%d; domain=.x.com; path=/; max-age=31536000; secure';
    location.reload();
  }
})()"
           iuiw-webapp-focus-js
           (iuiw-webapp-style-js "iuiw-x-style"
                                 (concat iuiw-x--css-always "\n"
                                         (if iuiw-x-hide-nav iuiw-x--css-hide-nav "")))
           (iuiw-x--theme) (iuiw-x--theme) (iuiw-x--theme) (iuiw-x--theme))))

;; 链接打开的 x.com 页面也在会话里。
(defun iuiw-x--callback (xwidget event)
  "Keep the X session on X and set up each page.  An xwidget callback."
  (iuiw-webapp-callback xwidget event iuiw-x-hosts #'iuiw-x--setup-page))

(defun iuiw-x-sync-theme (&rest _)
  "Match X's theme to the Emacs background.  For `enable-theme-functions'."
  (when (buffer-live-p iuiw-x--buffer)
    (iuiw-x--setup-page)))

(defun iuiw-x-toggle-nav ()
  "Show or hide X's left navigation column."
  (interactive)
  (setq iuiw-x-hide-nav (not iuiw-x-hide-nav))
  (iuiw-x--setup-page))

;;; Keys

;; X 自己的快捷键只在页面有系统焦点时响应，从 Emacs 选中窗口时页面没有焦点，
;; 所以这里直接操作页面：自己移动选中的帖子，点帖子里的按钮和导航链接。
;; 左栏隐藏时链接仍在 DOM 里，click() 照样触发 X 的路由。
;; 帖子的按钮按 data-engagement-action 找，aria-label 带着计数且随语言变。
;; 时间线上的多图是横向 scroll-snap 轮播，翻页按钮的 aria-label 随语言变（上一个／下一步），
;; 所以 xSlide 直接滚容器。图片是 snap-center、容器有 scroll-padding，滚到别的位置会被
;; mandatory snap 拉回最近的吸附点（半张、往回滚），所以按 snap-align 算出吸附点再滚；
;; 平滑滚动没停时连按，从上次的目标算起。

(defconst iuiw-x--page-lib
  (concat
   "const xTime = (p) => [...p.querySelectorAll('a[href*=\"/status/\"]:not([aria-hidden])')]
  .find(a => a.closest('article') == p && (a.id.endsWith('-time')
    || /^\\/\\w+\\/status\\/\\d+$/.test(a.getAttribute('href')) && a.innerText.trim()));
const W = {
  posts: () => [...document.querySelectorAll('main article')]
    .filter(p => !p.parentElement.closest('article') && getComputedStyle(p).visibility != 'hidden'),
  header: () => Math.max(0, ...[...document.querySelectorAll('main [data-top-chrome]')]
    .map(h => h.getBoundingClientRect().bottom)),
  key: (p) => p.closest('[data-href]')?.dataset.href || xTime(p)?.getAttribute('href'),
  column: () => document.querySelector('main'),
  color: '#1d9bf0'};
const xMedia = '[data-engagement-action=media], button[aria-label=查看媒体], button[aria-label=\"View media\"], video';
const xAct = (name) => wClick('[data-engagement-action=' + name + '] button, button[data-engagement-action=' + name + ']', wCurrent());
const xBox = () => { const bs = [...document.querySelectorAll('textarea')].filter(b => b.getClientRects().length);
  return bs.filter(b => b.closest('[role=dialog]')).pop() || bs.pop(); };
const xSlide = (dir) => {
  let s = wCurrent()?.querySelector(xMedia);
  while (s && !getComputedStyle(s).scrollSnapType.startsWith('x')) s = s.parentElement;
  if (!s) return false;
  const cs = getComputedStyle(s), l = s.getBoundingClientRect().left + s.clientLeft - s.scrollLeft,
        pl = parseFloat(cs.scrollPaddingLeft) || 0, pr = parseFloat(cs.scrollPaddingRight) || 0,
        port = s.clientWidth - pl - pr, max = s.scrollWidth - s.clientWidth;
  const xs = [...s.children].map(c => { const r = c.getBoundingClientRect(),
          a = getComputedStyle(c).scrollSnapAlign.split(' ').pop(), x = r.left - l;
        return Math.round(Math.min(max, Math.max(0,
          a == 'center' ? x + r.width / 2 - pl - port / 2 : a == 'end' ? x + r.width - pl - port : x - pl))); })
    .filter((x, i, a) => a.indexOf(x) == i).sort((a, b) => a - b);
  const at = Math.abs(s.scrollLeft - (s.iuiwTo ?? -99)) > 2 && s.iuiwAt > Date.now() - 600 ? s.iuiwTo : s.scrollLeft,
        x = dir > 0 ? xs.find(x => x > at + 2) : xs.filter(x => x < at - 2).pop();
  if (x !== undefined) { s.iuiwTo = x; s.iuiwAt = Date.now(); s.scrollTo({left: x, behavior: 'smooth'}); }
  return true; };
"
   iuiw-webapp-nav-js)
  "JS helpers prepended to each key's script.")

(defun iuiw-x--run (body)
  "Run BODY in the X page with `iuiw-x--page-lib' defined."
  (iuiw-x--js (format "(() => { %s\n%s })()" iuiw-x--page-lib body)))

(defmacro iuiw-x--defkey (name doc body)
  "Define command iuiw-x-NAME with DOC running JS BODY in the page."
  (declare (indent 1) (doc-string 2))
  `(defun ,(intern (format "iuiw-x-%s" name)) ()
     ,doc
     (interactive)
     (iuiw-x--run ,body)))

(iuiw-x--defkey next "Scroll through the current post, then select the next one.
While the post runs past the bottom of the window, scroll a quarter of
the window, marking where the bottom edge was; once its end shows, jump
to the next post, as a reply."
  iuiw-webapp-next-js)

(iuiw-x--defkey previous "Scroll back through the current post, then select the previous one.
A previous post taller than the window shows its end, to read on upward."
  iuiw-webapp-previous-js)

(defun iuiw-x-hint ()
  "Label everything clickable on screen with letters; type one to click it.
Text boxes get focus instead.  ESC or C-g cancels."
  (interactive)
  (iuiw-webapp-hint (iuiw-x--session)))

(iuiw-x--defkey like "Like or unlike the selected post."
  "xAct('like');")
(iuiw-x--defkey reply "Reply to the selected post; c writes the reply in Emacs."
  "xAct('reply');")
(iuiw-x--defkey repost "Repost or quote the selected post; X asks which."
  "xAct('retweet');")
(iuiw-x--defkey bookmark "Bookmark the selected post, or remove the bookmark."
  "xAct('bookmark');")
(iuiw-x--defkey open "Open the selected post, else the topmost one on screen.
Click its timestamp link; ads have none, so click the post itself.
On the post's own page, open its first photo or video instead."
  "const p = wCurrent(); if (!p) return;
   const m = p.querySelector(xMedia);
   if (m && wKey(p) == location.pathname) return (m.closest('a') || m).click();
   (xTime(p) || p).click();")
(iuiw-x--defkey photo "Open the selected post's first photo or video."
  "const m = wCurrent()?.querySelector(xMedia); if (m) (m.closest('a') || m).click();")
(iuiw-x--defkey photo-next "Show the next photo.
In the photo viewer, or among the selected post's photos."
  "if (/\\/photo\\//.test(location.pathname))
     wClick('[aria-label=下一张幻灯片], [aria-label=\"Next slide\"]');
   else xSlide(1);")
(iuiw-x--defkey photo-previous "Show the previous photo.
In the photo viewer, or among the selected post's photos."
  "if (/\\/photo\\//.test(location.pathname))
     wClick('[aria-label=上一张幻灯片], [aria-label=\"Previous slide\"]');
   else xSlide(-1);")
(iuiw-x--defkey more "Show more: the selected post's full text, else the first on screen.
That is a post's \"Show more\" or a page's \"Show more replies\"."
  "const shown = (e) => { const r = e.getBoundingClientRect();
     return r.height > 0 && r.bottom > wHeader() && r.top < window.innerHeight; };
   const more = (e) => /^(显示更多|Show more|Show additional)/.test(e.innerText.trim());
   const own = [...(wCurrent()?.querySelectorAll('button') || [])].find(more);
   const any = [...document.querySelectorAll('main button, main [role=button]')].filter(shown).find(more);
   (own || any)?.click();")
(iuiw-x--defkey new-post "Write a new post in X's own box."
  "wClick('a[href=\"/compose/post\"]');")
(iuiw-x--defkey load-new "Go to the top and load new posts."
  "window.scrollTo(0, 0); wClick('nav a[href=\"/home\"]');")

(defmacro iuiw-x--defplace (name desc selector path)
  "Define iuiw-x-goto-NAME going to DESC.
Click the link matching SELECTOR when present, else load PATH."
  `(iuiw-x--defkey ,(intern (format "goto-%s" name)) ,(format "Go to X: %s." desc)
     ,(format "if (!%s) location.assign(%s);"
              (if selector (format "wClick(%s)" (json-encode selector)) "false")
              (json-encode (or path "/home")))))

(iuiw-x--defplace home "home timeline" "nav a[href=\"/home\"]" "/home")
(iuiw-x--defplace explore "Explore" "nav a[href=\"/explore\"]" "/explore")
(iuiw-x--defplace notifications "notifications" "nav a[href=\"/notifications\"]" "/notifications")
(iuiw-x--defplace mentions "mentions" nil "/notifications/mentions")
(iuiw-x--defplace messages "messages" "nav a[href=\"/i/chat\"]" "/i/chat")
(iuiw-x--defplace profile "your profile" "nav a[aria-label=个人资料], nav a[aria-label=Profile]" nil)
(iuiw-x--defplace bookmarks "bookmarks" nil "/i/bookmarks")
(iuiw-x--defplace lists "your lists" nil "/i/lists")
(iuiw-x--defplace settings "settings" nil "/settings")

(defun iuiw-x-search (query)
  "Search X for QUERY."
  (interactive "sSearch X: ")
  (xwidget-webkit-goto-uri (iuiw-x--session)
                           (concat "https://x.com/search?q=" (url-hexify-string query))))

(defun iuiw-x-open-externally ()
  "Open the current X page in the system browser."
  (interactive)
  (browse-url-default-browser (xwidget-webkit-uri (iuiw-x--session))))

(defun iuiw-x-copy-post-url ()
  "Copy the selected post's link, or the page's when none is selected."
  (interactive)
  (iuiw-x--js
   (format "(() => { %s
  const p = wCurrent(), k = p && wKey(p);
  return k ? location.origin + k : location.href; })()" iuiw-x--page-lib)
   (lambda (url)
     (kill-new url)
     (message "%s" url))))

(defun iuiw-x-copy-post-text ()
  "Copy the selected post's text.
Emoji are images with the emoji as alt text, which innerText skips.  A
quoted post's text comes after the post's own, so the first is taken."
  (interactive)
  (iuiw-x--js
   (format "(() => { %s
  const t = wCurrent()?.querySelector('div[dir=auto][lang]:has([id$=\"-text\"]), [id$=\"-text\"], div[dir=auto][lang]');
  if (!t) return null;
  const c = t.cloneNode(true);
  c.querySelectorAll('img[alt]').forEach(i => i.replaceWith(i.alt));
  document.body.appendChild(c);
  const s = c.innerText;
  c.remove();
  return s; })()" iuiw-x--page-lib)
   (lambda (text)
     (if (not (stringp text))
         (message "No text in this post")
       (kill-new text)
       (message "Copied: %s" (truncate-string-to-width
                              (string-replace "\n" " " text) 60 nil nil t))))))

(defvar-keymap iuiw-x-mode-map
  :doc "Keys in the X session.")

(defvar iuiw-x-normal-map nil
  "Normal-state keys of the X session, for `iuiw-x-help'.")

(defun iuiw-x-help ()
  "Show the X session's keys."
  (interactive)
  (which-key-show-keymap 'iuiw-x-normal-map))

(define-minor-mode iuiw-x-mode
  "Keys for the X session buffer."
  :keymap iuiw-x-mode-map)

(defun iuiw-x-evil-keys ()
  "Bind the X keys in normal state, close to X's own shortcuts."
  (evil-define-key* 'normal iuiw-x-mode-map
    "j" #'iuiw-x-next
    "k" #'iuiw-x-previous
    ;; h/l 翻图片，和 Instagram 一致；H/L 是网页的后退前进。
    "h" #'iuiw-x-photo-previous
    "l" #'iuiw-x-photo-next
    "H" #'xwidget-webkit-back
    "L" #'xwidget-webkit-forward
    "F" #'iuiw-x-like
    "f" #'iuiw-x-hint
    "r" #'iuiw-x-reply
    "t" #'iuiw-x-repost
    "b" #'iuiw-x-bookmark
    ;; evil-collection 给 xwidget 绑了 <return>，GUI 的回车先匹配它，两个都绑。
    (kbd "RET") #'iuiw-x-open
    [return] #'iuiw-x-open
    "o" #'iuiw-x-photo
    "m" #'iuiw-x-more
    "n" #'iuiw-x-new-post
    "c" #'iuiw-x-compose
    "." #'iuiw-x-load-new
    "/" #'iuiw-x-search
    "gh" #'iuiw-x-goto-home
    "ge" #'iuiw-x-goto-explore
    "gn" #'iuiw-x-goto-notifications
    "gr" #'iuiw-x-goto-mentions
    "gm" #'iuiw-x-goto-messages
    "gp" #'iuiw-x-goto-profile
    "gb" #'iuiw-x-goto-bookmarks
    "gi" #'iuiw-x-goto-lists
    "gs" #'iuiw-x-goto-settings
    "y" #'iuiw-x-copy-post-text
    "Y" #'iuiw-x-copy-post-url
    "zn" #'iuiw-x-toggle-nav
    "O" #'iuiw-x-open-externally
    "R" #'xwidget-webkit-reload
    "?" #'iuiw-x-help
    "q" #'iuiw-x)
  (setq iuiw-x-normal-map (evil-get-auxiliary-keymap iuiw-x-mode-map 'normal)))

;;; Composing in Emacs

(defun iuiw-x-compose--weight ()
  "Length of the buffer as X counts it: wide characters as 2, links as 23."
  (let ((text (replace-regexp-in-string "https?://[^[:space:]]+" (make-string 23 ?a)
                                        (buffer-string))))
    (seq-reduce (lambda (n c) (+ n (if (> (char-width c) 1) 2 1))) text 0)))

(defun iuiw-x-compose--header ()
  "Header line of the compose buffer."
  (format " %d/280 · C-c C-c 填入 X · C-c C-s 填入并发送 · C-c C-k 放弃"
          (iuiw-x-compose--weight)))

(defvar-keymap iuiw-x-compose-mode-map
  "C-c C-c" #'iuiw-x-compose-fill
  "C-c C-s" #'iuiw-x-compose-post
  "C-c C-k" #'iuiw-x-compose-cancel)

(define-derived-mode iuiw-x-compose-mode text-mode "X compose"
  "Write a post in Emacs, then put it into X's box."
  (setq header-line-format '(:eval (iuiw-x-compose--header))))

(defun iuiw-x-compose ()
  "Write in Emacs into X's post box: a reply box r opened, the box on the
page, or else a new post."
  (interactive)
  (iuiw-x--js (format "(() => { %s return xBox() ? 'open' : 'none'; })()" iuiw-x--page-lib)
              (lambda (state)
                (unless (equal state "open") (iuiw-x-new-post))))
  (let ((buffer (get-buffer-create "*X compose*")))
    (with-current-buffer buffer
      (unless (derived-mode-p 'iuiw-x-compose-mode) (iuiw-x-compose-mode)))
    (select-window (display-buffer buffer '((display-buffer-in-side-window)
                                            (side . bottom) (window-height . 8))))
    (when (fboundp 'evil-insert-state) (evil-insert-state))))

(defun iuiw-x-compose--put (post)
  "Put the compose buffer's text into X's post box; with POST, post it.
The box is a React textarea: the native value setter and an input
event make React take the text and enable the post button."
  (let ((text (string-trim (buffer-string)))
        (buffer (current-buffer)))
    (when (string-empty-p text) (user-error "Nothing to post"))
    (iuiw-x--js
     (format "(() => { %s
  const box = xBox();
  if (!box) return 'none';
  Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set
    .call(box, box.value + %s);
  box.dispatchEvent(new Event('input', {bubbles: true}));
  if (%s) setTimeout(() => {
    let c = box;
    while (c && !c.querySelector('button.bg-btn-primary')) c = c.parentElement;
    [...(c || document).querySelectorAll('button.bg-btn-primary')].pop()?.click();
  }, 500);
  return 'ok'; })()"
             iuiw-x--page-lib (json-encode text) (if post "true" "false"))
     (lambda (result)
       (if (not (equal result "ok"))
           (message "X 里没有打开的发帖框，内容还在 *X compose*")
         (with-current-buffer buffer (erase-buffer))
         (message (if post "已发送" "已填入 X，检查后点「发帖」")))))
    (quit-window)
    (when-let* ((window (get-buffer-window iuiw-x--buffer)))
      (select-window window))))

(defun iuiw-x-compose-fill ()
  "Put the text into X's post box to check there before posting."
  (interactive)
  (iuiw-x-compose--put nil))

(defun iuiw-x-compose-post ()
  "Put the text into X's post box and post it."
  (interactive)
  (iuiw-x-compose--put t))

(defun iuiw-x-compose-cancel ()
  "Drop the compose buffer."
  (interactive)
  (quit-window t))

;;; Session and window

(defun iuiw-x--show ()
  "Show the X session in the right side window and select it."
  (unless (buffer-live-p iuiw-x--buffer)
    (setq iuiw-x--buffer (iuiw-webapp-create iuiw-x-url #'iuiw-x--callback #'iuiw-x-mode)))
  (iuiw-webapp-show iuiw-x--buffer))

(defun iuiw-x ()
  "Show X in the right side window and select it.
In that window, hide it."
  (interactive)
  (iuiw-webapp-toggle iuiw-x--buffer #'iuiw-x--show))

(defun iuiw-x-browse-url (url &rest _)
  "Open URL in the X session.  For `browse-url-handlers'."
  (iuiw-x--show)
  (xwidget-webkit-goto-uri (iuiw-x--session) url))

(provide 'iuiw-x)
;;; iuiw-x.el ends here
