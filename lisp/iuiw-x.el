;;; iuiw-x.el --- X (Twitter) in an xwidget in the right side window -*- lexical-binding: t; -*-

;;; Commentary:
;; 一个常驻的 xwidget-webkit 会话浏览 x.com，放在右边的 side window。
;; NS 版 xwidget 是 WKWebView，cookie 存在 ~/Library/WebKit/org.gnu.Emacs/，
;; 登录一次后重启 Emacs 也保持登录。
;;
;; NS 版 xwidget 的按键（nsxwidget.m）：页面里的 INPUT/TEXTAREA 有焦点时按键
;; 给 WebKit，否则给 Emacs，网页收不到；C-g 把焦点交还 Emacs。所以：
;; - 按键由 Emacs 收下，用 JS 直接操作页面，见「Keys」一节。X 自己的快捷键
;;   只在页面有系统焦点时响应，从 Emacs 选中窗口时没有，派发合成按键不可靠。
;; - 发推框是 contenteditable，按原规则按键会给 Emacs、点进去也打不了字；
;;   页面加载后重定义 `xwHasFocus'，把 contenteditable 也算作输入框。
;; - 在 Emacs 里写的帖子用合成的 paste 事件填进去：页面没有焦点时
;;   `execCommand' 不生效，X 的编辑器却接受 paste。
;; - Emacs 收键时中文输入法会把字母吃进拼音，所以选中 X 窗口时切到英文。
;; - NS 版不能从 Lisp 取消导航，外链只能等页面跳走后退回来，再交给 `browse-url'。
;; - X 的主题存在 night_mode cookie 里，加载时读；改它再刷新就跟上 Emacs。

;;; Code:

(require 'xwidget)
(require 'iuiw-layout)
(require 'seq)
(require 'url-parse)

(declare-function sis-set-english "sis")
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
  "[data-testid=DMDrawer]{display:none!important}
article.iuiw-current{box-shadow:inset 3px 0 0 #1d9bf0}"
  "CSS always applied.
The messages drawer covers posts, and g m opens messages; the selected
post gets a bar on its left.")

(defconst iuiw-x--css-hide-nav
  "header[role=banner]{display:none!important}
main[role=main]{align-items:center!important}"
  "CSS hiding the left column and centering the timeline in a wide window.")

(defun iuiw-x--session ()
  "The xwidget of the X session."
  (unless (buffer-live-p iuiw-x--buffer)
    (user-error "X is not open"))
  (with-current-buffer iuiw-x--buffer
    (xwidget-webkit-current-session)))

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
   (format "(() => {
  window.xwHasFocus = () => { const e = document.activeElement;
    return !!e && (e.nodeName == 'INPUT' || e.nodeName == 'TEXTAREA' || e.isContentEditable); };
  if (!window.iuiwFocusBack) {
    window.iuiwFocusBack = true;
    const back = () => setTimeout(() => {
      if (!xwHasFocus()) window.webkit.messageHandlers.keyDown.postMessage('C-g'); }, 0);
    document.addEventListener('mouseup', back, true);
    document.addEventListener('keyup', back, true);
  }
  let s = document.getElementById('iuiw-x-style');
  if (!s) { s = document.createElement('style'); s.id = 'iuiw-x-style';
            document.head.appendChild(s); }
  s.textContent = %s;
  if (!/(^|; )night_mode=%d(;|$)/.test(document.cookie)
      && sessionStorage.getItem('iuiw-x-theme') != '%d') {
    sessionStorage.setItem('iuiw-x-theme', '%d');
    document.cookie = 'night_mode=%d; domain=.x.com; path=/; max-age=31536000; secure';
    location.reload();
  }
})()"
           (json-encode (concat iuiw-x--css-always "\n"
                                (if iuiw-x-hide-nav iuiw-x--css-hide-nav "")))
           (iuiw-x--theme) (iuiw-x--theme) (iuiw-x--theme) (iuiw-x--theme))))

(defun iuiw-x--x-url-p (url)
  "Non-nil when URL belongs in the X session."
  (let ((host (url-host (url-generic-parse-url url))))
    (or (null host) (string-empty-p host) (string-match-p iuiw-x-hosts host))))

(defun iuiw-x--open-elsewhere (url)
  "Show URL through `browse-url' in the main area."
  (with-selected-window (or (iuiw-layout-main-window) (selected-window))
    (browse-url url)))

(defun iuiw-x--callback (xwidget event)
  "`xwidget-webkit-callback', then keep the session on X.
Set up each loaded page; send pages off X to `browse-url' and go back."
  (xwidget-webkit-callback xwidget event)
  (when (eq event 'load-changed)
    (pcase (nth 3 last-input-event)
      ("load-committed"
       (let ((url (xwidget-webkit-uri xwidget)))
         (unless (or (null url) (string-prefix-p "about:" url) (iuiw-x--x-url-p url))
           (xwidget-webkit-goto-history xwidget -1)
           (iuiw-x--open-elsewhere url))))
      ("load-finished"
       (when (iuiw-x--x-url-p (or (xwidget-webkit-uri xwidget) ""))
         (iuiw-x--setup-page))))))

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

;; 选中的帖子放得下就居中，前后的帖子都露出一些，X 也会自动播放它的视频
;; （X 播放视口中部的视频）；放不下就从顶栏下开始，正文显示得最多。
(defconst iuiw-x--page-lib
  "const xPosts = () => [...document.querySelectorAll('[data-testid=primaryColumn] article')];
const xHeader = () => { const h = document.querySelector('[data-testid=primaryColumn] > div > div');
  return h && getComputedStyle(h).position == 'sticky' ? h.getBoundingClientRect().bottom : 0; };
const xPending = () => window.iuiwTarget != null ? window.iuiwTarget - scrollY : 0;
const xRect = (e) => { const r = e.getBoundingClientRect(), o = xPending();
  return {top: r.top - o, bottom: r.bottom - o, height: r.height}; };
const xVisible = (p) => { const r = xRect(p);
  return r.bottom > xHeader() + 40 && r.top < window.innerHeight; };
const xFocused = () => { const a = document.querySelector('[data-testid=primaryColumn] article.iuiw-current');
  return a && xVisible(a) ? a : null; };
const xCurrent = () => xFocused() || xPosts().find(xVisible);
const xMark = (p) => { document.querySelectorAll('article.iuiw-current')
    .forEach(a => a.classList.remove('iuiw-current'));
  p.classList.add('iuiw-current'); p.focus({preventScroll: true}); };
const xLine = (pageY) => { const col = document.querySelector('[data-testid=primaryColumn]').getBoundingClientRect();
  document.querySelectorAll('.iuiw-line').forEach(e => e.remove());
  const d = document.createElement('div'); d.className = 'iuiw-line';
  d.style.cssText = 'position:absolute;height:2px;background:#1d9bf0;z-index:9999;pointer-events:none;'
    + 'transition:opacity .8s ease .8s;left:' + (col.left + scrollX) + 'px;width:' + col.width
    + 'px;top:' + pageY + 'px';
  document.body.appendChild(d);
  requestAnimationFrame(() => requestAnimationFrame(() => { d.style.opacity = '0'; }));
  setTimeout(() => d.remove(), 2000); };
const xScroll = (d, markY) => { const base = window.iuiwTarget ?? scrollY;
  if (markY != null) xLine(base + markY);
  window.iuiwTarget = Math.max(0, base + d);
  clearTimeout(window.iuiwTargetTimer);
  window.iuiwTargetTimer = setTimeout(() => { window.iuiwTarget = null; }, 700);
  window.scrollTo({top: window.iuiwTarget, behavior: 'smooth'}); };
const xSelect = (p) => { if (!p) return; xMark(p);
  const r = xRect(p), top = xHeader(), room = innerHeight - top;
  xScroll(r.top - top - (r.height < room ? Math.round((room - r.height) / 2) : 0)); };
const xClick = (sel, root) => { const e = (root || document).querySelector(sel);
  if (e) e.click(); return !!e; };
const xBox = () => { const bs = [...document.querySelectorAll(
    '[data-testid^=tweetTextarea_][contenteditable=true]')];
  return bs.filter(b => b.closest('#layers')).pop() || bs.pop(); };"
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
  "const ps = xPosts(), c = xCurrent(); if (!c) return;
   const r = xRect(c);
   if (r.bottom > innerHeight + 2) {
     xMark(c);
     xScroll(Math.min(Math.round(innerHeight / 4), r.bottom - innerHeight + 12), innerHeight);
   } else xSelect(ps[ps.indexOf(c) + 1]);")

(iuiw-x--defkey previous "Scroll back through the current post, then select the previous one.
A previous post taller than the window shows its end, to read on upward."
  "const ps = xPosts(), c = xCurrent(), top = xHeader(); if (!c) return;
   const r = xRect(c);
   if (r.top < top - 2) {
     xMark(c);
     xScroll(-Math.min(Math.round(innerHeight / 4), top - r.top), top);
     return;
   }
   const p = ps[ps.indexOf(c) - 1]; if (!p) return;
   const pr = xRect(p);
   if (pr.height > innerHeight - top) { xMark(p); xScroll(pr.bottom - innerHeight + 12); }
   else xSelect(p);")

(defun iuiw-x--js-sync (script)
  "Run SCRIPT in the X page and return its result, waiting up to 2 s."
  (let ((result 'pending)
        (start (float-time)))
    (iuiw-x--js script (lambda (value) (setq result value)))
    (while (and (eq result 'pending) (< (- (float-time) start) 2))
      (sit-for 0.02))
    (unless (eq result 'pending) result)))

;;; Link hints

(defconst iuiw-x--hint-chars "asdfghjklqwertyuiopzxcvbnm"
  "Characters hint labels are made of, easiest first.")

(defun iuiw-x--hint-js (body)
  "JS running BODY with `h', the hint state, in scope."
  (format "(() => { const h = window.iuiwHints || {}; %s })()" body))

(defun iuiw-x-hint ()
  "Label everything clickable on screen with letters; type one to click it.
Text boxes get focus instead.  ESC or C-g cancels."
  (interactive)
  (let ((labels (iuiw-x--js-sync
                 (format "(() => {
  document.querySelectorAll('.iuiw-hint').forEach(e => e.remove());
  const chars = %s, seen = new Set(), els = [];
  for (const e of document.querySelectorAll(
      'a[href], button, [role=button], [role=link], [role=tab], [role=menuitem], input, textarea, [contenteditable=true]')) {
    const r = e.getBoundingClientRect();
    if (r.width < 4 || r.height < 4 || r.bottom < 0 || r.top > innerHeight || r.right < 0 || r.left > innerWidth) continue;
    const top = document.elementFromPoint(Math.min(innerWidth - 1, Math.max(0, r.left + r.width / 2)),
                                          Math.min(innerHeight - 1, Math.max(0, r.top + r.height / 2)));
    if (!top || !(e.contains(top) || top.contains(e))) continue;
    if (seen.has(e)) continue;
    seen.add(e); els.push(e);
  }
  const n = els.length, len = n <= chars.length ? 1 : 2;
  const label = (i) => len == 1 ? chars[i]
    : chars[Math.floor(i / chars.length)] + chars[i %% chars.length];
  const map = {};
  els.forEach((e, i) => {
    const l = label(i), r = e.getBoundingClientRect(), d = document.createElement('div');
    d.className = 'iuiw-hint'; d.textContent = l;
    d.style.cssText = 'position:fixed;z-index:2147483647;pointer-events:none;'
      + 'font:bold 12px/1.2 monospace;padding:1px 3px;border-radius:3px;'
      + 'background:#ffd400;color:#000;box-shadow:0 1px 3px rgba(0,0,0,.5);'
      + 'left:' + Math.max(0, r.left) + 'px;top:' + Math.max(0, r.top) + 'px';
    document.body.appendChild(d); map[l] = e;
  });
  window.iuiwHints = map;
  return JSON.stringify(Object.keys(map));
})()" (json-encode iuiw-x--hint-chars))))
        (typed ""))
    (setq labels (and labels (json-read-from-string labels)))
    (unwind-protect
        (progn
          (when (seq-empty-p labels) (user-error "Nothing to click"))
          (while (let ((matches (seq-filter (lambda (l) (string-prefix-p typed l)) labels)))
                   (cond
                    ((member typed (append labels nil))
                     (iuiw-x--js (iuiw-x--hint-js (format "const e = h[%s];
  if (e) { if (e.matches('input, textarea, [contenteditable=true]')) e.focus(); else e.click(); }"
                                                          (json-encode typed))))
                     nil)
                    ((null matches) (user-error "No hint %s" typed))
                    (t
                     (iuiw-x--js (iuiw-x--hint-js (format "
  document.querySelectorAll('.iuiw-hint').forEach(d =>
    d.style.opacity = d.textContent.startsWith(%s) ? '1' : '0.2');" (json-encode typed))))
                     (let ((key (read-key (format "Hint: %s" typed))))
                       (unless (and (characterp key) (/= key ?\e)) (keyboard-quit))
                       (setq typed (concat typed (string key))))
                     t)))))
      (iuiw-x--js "document.querySelectorAll('.iuiw-hint').forEach(e => e.remove()); window.iuiwHints = null;"))))

(iuiw-x--defkey like "Like or unlike the selected post."
  "xClick('[data-testid=like],[data-testid=unlike]', xCurrent());")
(iuiw-x--defkey reply "Reply to the selected post; c writes the reply in Emacs."
  "xClick('[data-testid=reply]', xCurrent());")
(iuiw-x--defkey repost "Repost or quote the selected post; X asks which."
  "xClick('[data-testid=retweet],[data-testid=unretweet]', xCurrent());")
(iuiw-x--defkey bookmark "Bookmark the selected post, or remove the bookmark."
  "xClick('[data-testid=bookmark],[data-testid=removeBookmark]', xCurrent());")
(iuiw-x--defkey open "Open the selected post, else the topmost one on screen.
Click its timestamp link; ads have none, so click the post itself."
  "const p = xCurrent(); if (!p) return;
   const t = p.querySelector('a[href*=\"/status/\"] time');
   (t ? t.closest('a') : p).click();")
(iuiw-x--defkey photo "Open the selected post's first photo or video."
  "xClick('[data-testid=tweetPhoto], [data-testid=videoComponent]', xCurrent());")
(iuiw-x--defkey more "Show more: the selected post's full text, else the first on screen.
That is a post's \"Show more\" or a page's \"Show more replies\"."
  "const shown = (e) => { const r = e.getBoundingClientRect();
     return r.height > 0 && r.bottom > xHeader() && r.top < window.innerHeight; };
   const own = xCurrent()?.querySelector('[data-testid=tweet-text-show-more-link]');
   const any = [...document.querySelectorAll('[data-testid=tweet-text-show-more-link], [role=button]')]
     .filter(shown).find(e => e.matches('[data-testid=tweet-text-show-more-link]')
                              || /^(显示更多|Show more|Show additional)/.test(e.innerText.trim()));
   (own || any)?.click();")
(iuiw-x--defkey new-post "Write a new post in X's own box."
  "xClick('[data-testid=SideNav_NewTweet_Button]');")
(iuiw-x--defkey load-new "Go to the top and load new posts."
  "window.scrollTo(0, 0); xClick('[data-testid=AppTabBar_Home_Link]');")

(defmacro iuiw-x--defplace (name desc selector path)
  "Define iuiw-x-goto-NAME going to DESC.
Click the link matching SELECTOR when present, else load PATH."
  `(iuiw-x--defkey ,(intern (format "goto-%s" name)) ,(format "Go to X: %s." desc)
     ,(format "if (!%s) location.assign(%s);"
              (if selector (format "xClick(%s)" (json-encode selector)) "false")
              (json-encode (or path "/home")))))

(iuiw-x--defplace home "home timeline" "[data-testid=AppTabBar_Home_Link]" "/home")
(iuiw-x--defplace explore "Explore" "[data-testid=AppTabBar_Explore_Link]" "/explore")
(iuiw-x--defplace notifications "notifications"
  "[data-testid=AppTabBar_Notifications_Link]" "/notifications")
(iuiw-x--defplace mentions "mentions" nil "/notifications/mentions")
(iuiw-x--defplace messages "messages" "[data-testid=AppTabBar_DirectMessage_Link]" "/i/chat")
(iuiw-x--defplace profile "your profile" "[data-testid=AppTabBar_Profile_Link]" nil)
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
  const t = xCurrent()?.querySelector('a[href*=\"/status/\"] time');
  return t ? t.closest('a').href : location.href; })()" iuiw-x--page-lib)
   (lambda (url)
     (kill-new url)
     (message "%s" url))))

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
    "h" #'xwidget-webkit-back
    "l" #'xwidget-webkit-forward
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
    "yy" #'iuiw-x-copy-post-url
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
A synthetic paste: X's editor takes it without the page having focus,
which `execCommand' needs."
  (let ((text (string-trim (buffer-string)))
        (buffer (current-buffer)))
    (when (string-empty-p text) (user-error "Nothing to post"))
    (iuiw-x--js
     (format "(() => { %s
  const box = xBox();
  if (!box) return 'none';
  const data = new DataTransfer();
  data.setData('text/plain', %s);
  box.dispatchEvent(new ClipboardEvent('paste', {clipboardData: data, bubbles: true, cancelable: true}));
  if (%s) setTimeout(() => {
    const root = box.closest('#layers') || document;
    xClick('[data-testid=tweetButton],[data-testid=tweetButtonInline]', root);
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

(defun iuiw-x--create ()
  "Create the X session buffer and return it.
Leave `xwidget-webkit-last-session-buffer' as it was, so links other
code opens in xwidget do not navigate the X session away."
  (let* ((last xwidget-webkit-last-session-buffer)
         (buffer (xwidget-webkit--create-new-session-buffer
                  iuiw-x-url #'iuiw-x--callback)))
    (with-current-buffer buffer
      (iuiw-x-mode 1)
      (xwidget-webkit-goto-uri (xwidget-webkit-current-session) iuiw-x-url))
    (setq xwidget-webkit-last-session-buffer last)
    buffer))

(defun iuiw-x--show ()
  "Show the X session in the right side window and select it."
  (unless (buffer-live-p iuiw-x--buffer)
    (setq iuiw-x--buffer (iuiw-x--create)))
  (select-window (or (get-buffer-window iuiw-x--buffer)
                     (display-buffer iuiw-x--buffer iuiw-layout-right-action))))

(defun iuiw-x ()
  "Show X in the right side window and select it.
In that window, hide it."
  (interactive)
  (let ((window (and (buffer-live-p iuiw-x--buffer)
                     (get-buffer-window iuiw-x--buffer))))
    (if (eq window (selected-window))
        (delete-window window)
      (iuiw-x--show))))

(defun iuiw-x-browse-url (url &rest _)
  "Open URL in the X session.  For `browse-url-handlers'."
  (iuiw-x--show)
  (xwidget-webkit-goto-uri (iuiw-x--session) url))

(defun iuiw-x-english-input (frame)
  "Switch to the English input source when X's window gets selected.
For `window-selection-change-functions': Emacs reads X's keys itself,
and a Chinese input method would turn them into pinyin."
  (when (and (fboundp 'sis-set-english)
             (buffer-live-p iuiw-x--buffer)
             (eq (window-buffer (frame-selected-window frame)) iuiw-x--buffer))
    (sis-set-english)))

(provide 'iuiw-x)
;;; iuiw-x.el ends here
