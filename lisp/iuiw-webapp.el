;;; iuiw-webapp.el --- Web apps kept in xwidget sessions, driven from Emacs -*- lexical-binding: t; -*-

;;; Commentary:
;; X（iuiw-x）、Instagram（iuiw-instagram）这类网页 app 共用的部分：常驻的
;; xwidget-webkit 会话、右侧 side window、外链交给 `browse-url'、页面里打字、
;; 字母提示点链接，以及按帖子移动的 j/k。
;;
;; NS 版 xwidget（nsxwidget.m）的按键：页面里的 INPUT/TEXTAREA 有焦点时按键给
;; WebKit，否则给 Emacs，网页收不到；JS 消息 C-g 把焦点交还 Emacs。所以按键由
;; Emacs 收下，用 JS 直接操作页面。点过网页后 WebView 成了 first responder，
;; ⌘ 键到不了 Emacs，所以鼠标点完就交还焦点。Emacs 收键时中文输入法会把字母
;; 吃进拼音，所以选中这些窗口时切到英文。NS 版不能从 Lisp 取消导航，外链只能
;; 等页面跳走后退回来。UA 写死成 Safari 11，见「User agent」一节。

;;; Code:

(require 'xwidget)
(require 'iuiw-layout)
(require 'seq)
(require 'url-parse)

(declare-function sis-set-english "sis")
(declare-function evil-normalize-keymaps "evil-core")

(defvar-local iuiw-webapp--app nil
  "Non-nil in the buffer of a web app session.")

;;; Page

(defconst iuiw-webapp-focus-js
  "window.xwHasFocus = () => { const e = document.activeElement;
    return !!e && (e.nodeName == 'INPUT' || e.nodeName == 'TEXTAREA' || e.isContentEditable); };
  if (!window.iuiwFocusBack) {
    window.iuiwFocusBack = true;
    const back = () => setTimeout(() => {
      if (!xwHasFocus()) window.webkit.messageHandlers.keyDown.postMessage('C-g'); }, 0);
    document.addEventListener('mouseup', back, true);
    document.addEventListener('keyup', back, true);
  }"
  "JS letting keys reach contenteditable boxes, and Emacs take keys after clicks.
nsxwidget.m only counts INPUT and TEXTAREA as text boxes.")

(defun iuiw-webapp-style-js (id css)
  "JS putting CSS into the page's style element ID."
  (format "{ let s = document.getElementById(%s);
  if (!s) { s = document.createElement('style'); s.id = %s; document.head.appendChild(s); }
  s.textContent = %s; }"
          (json-encode id) (json-encode id) (json-encode css)))

(defun iuiw-webapp-js-sync (xwidget script)
  "Run SCRIPT in XWIDGET's page and return its result, waiting up to 2 s."
  (let ((result 'pending)
        (start (float-time)))
    (xwidget-webkit-execute-script xwidget script (lambda (value) (setq result value)))
    (while (and (eq result 'pending) (< (- (float-time) start) 2))
      (sit-for 0.02))
    (unless (eq result 'pending) result)))

;;; Moving by posts

;; 页面先定义 W：posts() 帖子元素（隐藏的会跳过）、header() 顶栏底边的 y、
;; bottom() 底栏顶边的 y（可省，默认窗口底）、key(p) 帖子的固定标识如链接
;; （可省）、column() 帖子所在的列、color 标记色。网站会重新渲染帖子元素，标在
;; 上面的 class 随之丢失，这时把屏幕最上面的帖子当作当前帖子，j 就会往回跳，
;; 所以同时记下 key。
;;
;; 选中的帖子放得下就居中，前后的帖子都露出一些，网站也会自动播放它的视频
;; （X、Instagram 都播放视口中部的）；放不下就从顶栏下开始，显示得最多。放不下
;; 一屏的长帖子 j/k 先滚 1/4 屏，并画一条线标出刚才读到的位置；放得下的露出
;; 一半时整条对齐。
(defconst iuiw-webapp-nav-js
  "const wPosts = () => W.posts().filter(p => p.getClientRects().length);
const wPending = () => window.iuiwTarget != null ? window.iuiwTarget - scrollY : 0;
const wRect = (e) => { const r = e.getBoundingClientRect(), o = wPending();
  return {top: r.top - o, bottom: r.bottom - o, height: r.height}; };
const wHeader = () => W.header();
const wBottom = () => W.bottom ? W.bottom() : innerHeight;
const wVisible = (p) => { const r = wRect(p);
  return r.bottom > wHeader() + 40 && r.top < wBottom(); };
const wKey = (p) => W.key ? W.key(p) : null;
const wFocused = () => { const k = window.iuiwKey;
  const p = wPosts().find(p => (p.classList.contains('iuiw-current') || (k && wKey(p) == k))
                               && wVisible(p));
  if (p) p.classList.add('iuiw-current');
  return p; };
const wCurrent = () => wFocused() || wPosts().find(wVisible);
const wMark = (p) => { document.querySelectorAll('.iuiw-current')
    .forEach(a => a.classList.remove('iuiw-current'));
  p.classList.add('iuiw-current'); window.iuiwKey = wKey(p); p.focus({preventScroll: true}); };
const wLine = (pageY) => { const col = W.column().getBoundingClientRect();
  document.querySelectorAll('.iuiw-line').forEach(e => e.remove());
  const d = document.createElement('div'); d.className = 'iuiw-line';
  d.style.cssText = 'position:absolute;height:2px;z-index:9999;pointer-events:none;'
    + 'transition:opacity .8s ease .8s;background:' + W.color + ';left:' + (col.left + scrollX)
    + 'px;width:' + col.width + 'px;top:' + pageY + 'px';
  document.body.appendChild(d);
  requestAnimationFrame(() => requestAnimationFrame(() => { d.style.opacity = '0'; }));
  setTimeout(() => d.remove(), 2000); };
const wScroll = (d, markY) => { const base = window.iuiwTarget ?? scrollY;
  if (markY != null) wLine(base + markY);
  window.iuiwTarget = Math.max(0, base + d);
  clearTimeout(window.iuiwTargetTimer);
  window.iuiwTargetTimer = setTimeout(() => { window.iuiwTarget = null; }, 700);
  window.scrollTo({top: window.iuiwTarget, behavior: 'smooth'}); };
const wSelect = (p) => { if (!p) return; wMark(p);
  const r = wRect(p), top = wHeader(), room = wBottom() - top;
  wScroll(r.top - top - (r.height < room ? Math.round((room - r.height) / 2) : 0)); };
const wClick = (sel, root) => { const e = (root || document).querySelector(sel);
  if (e) e.click(); return !!e; };"
  "JS helpers moving by posts, given W.")

(defconst iuiw-webapp-next-js
  "const ps = wPosts(), c = wCurrent(), top = wHeader(), bottom = wBottom(),
         step = Math.round(innerHeight / 4), page = Math.round((bottom - top) * 0.8);
   if (!c) { wScroll(page, bottom); return; }
   const r = wRect(c), n = ps[ps.indexOf(c) + 1];
   if (r.bottom > bottom + 2 && r.height <= bottom - top) wSelect(c);
   else if (r.bottom > bottom + 2) {
     wMark(c);
     wScroll(Math.min(step, r.bottom - bottom + 12), bottom);
   } else if (n) wSelect(n);
   else wScroll(Math.max(r.bottom - top, step), r.bottom);"
  "JS scrolling through the current post, then selecting the next one.
After the last post, as on a post's own page, bring what follows it to
the top; with no posts on screen, page down.")

(defconst iuiw-webapp-previous-js
  "const ps = wPosts(), c = wCurrent(), top = wHeader(),
         step = Math.round(innerHeight / 4), page = Math.round((wBottom() - top) * 0.8);
   if (!c) { wScroll(-page, top); return; }
   const r = wRect(c);
   if (r.top < top - 2 && r.height <= wBottom() - top) { wSelect(c); return; }
   if (r.top < top - 2) {
     wMark(c);
     wScroll(-Math.min(step, top - r.top), top);
     return;
   }
   const p = ps[ps.indexOf(c) - 1]; if (!p) { wScroll(-page, top); return; }
   const pr = wRect(p);
   if (pr.height > wBottom() - top) { wMark(p); wScroll(pr.bottom - wBottom() + 12); }
   else wSelect(p);"
  "JS scrolling back through the current post, then selecting the previous one.
A previous post taller than the window shows its end, to read on upward.")

;;; Link hints

(defconst iuiw-webapp--hint-chars "asdfghjklqwertyuiopzxcvbnm"
  "Characters hint labels are made of, easiest first.")

(defun iuiw-webapp--hint-js (body)
  "JS running BODY with `h', the hint state, in scope."
  (format "(() => { const h = window.iuiwHints || {}; %s })()" body))

(defun iuiw-webapp-hint (xwidget)
  "Label everything clickable in XWIDGET's page; type a label to click it.
Text boxes get focus instead.  ESC or C-g cancels."
  (let ((labels (iuiw-webapp-js-sync
                 xwidget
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
})()" (json-encode iuiw-webapp--hint-chars))))
        (typed ""))
    (setq labels (and labels (json-read-from-string labels)))
    (unwind-protect
        (progn
          (when (seq-empty-p labels) (user-error "Nothing to click"))
          (while (let ((matches (seq-filter (lambda (l) (string-prefix-p typed l)) labels)))
                   (cond
                    ((member typed (append labels nil))
                     (xwidget-webkit-execute-script
                      xwidget
                      (iuiw-webapp--hint-js (format "const e = h[%s];
  if (e) { if (e.matches('input, textarea, [contenteditable=true]')) e.focus(); else e.click(); }"
                                                    (json-encode typed))))
                     nil)
                    ((null matches) (user-error "No hint %s" typed))
                    (t
                     (xwidget-webkit-execute-script
                      xwidget
                      (iuiw-webapp--hint-js (format "
  document.querySelectorAll('.iuiw-hint').forEach(d =>
    d.style.opacity = d.textContent.startsWith(%s) ? '1' : '0.2');" (json-encode typed))))
                     (let ((key (read-key (format "Hint: %s" typed))))
                       (unless (and (characterp key) (/= key ?\e)) (keyboard-quit))
                       (setq typed (concat typed (string key))))
                     t)))))
      (xwidget-webkit-execute-script
       xwidget "document.querySelectorAll('.iuiw-hint').forEach(e => e.remove()); window.iuiwHints = null;"))))

;;; User agent

;; nsxwidget.m 把 UA 写死成 Safari 11，Lisp 改不了：Google 拒绝这么旧的浏览器
;; 登录，YouTube、Instagram 提示浏览器不受支持。iuiw-webkit-ua.m 是个动态模块，
;; 替换 WKWebView 的 UA setter；第一次用时用 clang 编译到 var/。

(defun iuiw-webapp--safari-version ()
  "The installed Safari's version, or nil."
  (with-temp-buffer
    (when (eq 0 (ignore-errors
                  (call-process "defaults" nil t nil "read"
                                "/Applications/Safari.app/Contents/Info.plist"
                                "CFBundleShortVersionString")))
      (string-trim (buffer-string)))))

(defcustom iuiw-webapp-user-agent
  (format "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/%s Safari/605.1.15"
          (or (iuiw-webapp--safari-version) "18.0"))
  "User agent xwidget webviews send, as the installed Safari; nil keeps Safari 11."
  :type '(choice string (const nil))
  :group 'xwidget)

(defconst iuiw-webapp--ua-source
  (expand-file-name "iuiw-webkit-ua.m" (file-name-directory (or load-file-name buffer-file-name)))
  "Source of the user agent module.")

(defun iuiw-webapp--ua-module ()
  "The user agent module, built first when missing or older than its source.
Nil when it cannot be built."
  (let ((module (expand-file-name (locate-user-emacs-file "var/iuiw-webkit-ua.dylib"))))
    (when (file-newer-than-file-p iuiw-webapp--ua-source module)
      (make-directory (file-name-directory module) t)
      (with-temp-buffer
        (unless (eq 0 (call-process
                       "clang" nil t nil "-dynamiclib" "-O2"
                       (concat "-I" (expand-file-name "../Resources/include" invocation-directory))
                       "-framework" "Cocoa" "-framework" "WebKit"
                       "-o" module iuiw-webapp--ua-source))
          (message "iuiw-webapp: cannot build %s: %s" module (buffer-string))
          (setq module nil))))
    module))

(defun iuiw-webapp-apply-user-agent ()
  "Give webviews created from now on, and those shown, `iuiw-webapp-user-agent'."
  (when (and iuiw-webapp-user-agent module-file-suffix (featurep 'ns))
    (unless (featurep 'iuiw-webkit-ua)
      (when-let* ((module (iuiw-webapp--ua-module)))
        (module-load module)))
    (when (fboundp 'iuiw-webkit-set-user-agent)
      (iuiw-webkit-set-user-agent iuiw-webapp-user-agent))))

;;; Session and window

(defcustom iuiw-webapp-login-hosts
  (rx bos (or "accounts.google.com" "accounts.youtube.com"
              "appleid.apple.com" "idmsa.apple.com")
      eos)
  "Regexp matching sign-in hosts every session stays on.
\"Sign in with Google/Apple\" navigates the session there and redirects
back; sent to `browse-url', the sign-in cannot return to the site."
  :type 'regexp
  :group 'xwidget)

(defun iuiw-webapp-host-p (url hosts)
  "Non-nil when URL's host matches regexp HOSTS, or URL has no host."
  (let ((host (url-host (url-generic-parse-url url))))
    (or (null host) (string-empty-p host) (string-match-p hosts host))))

(defun iuiw-webapp-callback (xwidget event hosts setup)
  "`xwidget-webkit-callback', then keep XWIDGET on HOSTS.
Pages off HOSTS and `iuiw-webapp-login-hosts' go to `browse-url' in the
main area and the session goes back; SETUP runs after each page on HOSTS loads."
  (xwidget-webkit-callback xwidget event)
  (when (eq event 'load-changed)
    (let ((url (xwidget-webkit-uri xwidget)))
      (pcase (nth 3 last-input-event)
        ("load-committed"
         (unless (or (null url) (string-prefix-p "about:" url) (iuiw-webapp-host-p url hosts)
                     (iuiw-webapp-host-p url iuiw-webapp-login-hosts))
           (xwidget-webkit-goto-history xwidget -1)
           (with-selected-window (or (iuiw-layout-main-window) (selected-window))
             (browse-url url))))
        ("load-finished"
         (when (iuiw-webapp-host-p (or url "") hosts)
           (funcall setup)))))))

(defun iuiw-webapp-create (url callback mode)
  "Create a session buffer loading URL with CALLBACK and MODE on; return it.
Leave `xwidget-webkit-last-session-buffer' as it was, so links other
code opens in xwidget do not navigate the session away."
  (iuiw-webapp-apply-user-agent)
  (let* ((last xwidget-webkit-last-session-buffer)
         (buffer (xwidget-webkit--create-new-session-buffer url callback)))
    (with-current-buffer buffer
      (setq iuiw-webapp--app t)
      (funcall mode 1)
      ;; evil 只在切换 state 时重读 minor mode 的 normal 键表。交互地打开时，
      ;; evil-local-mode 在命令结束后才开、顺带读到；从 emacsclient 打开则不会。
      (when (fboundp 'evil-normalize-keymaps)
        (evil-normalize-keymaps))
      (xwidget-webkit-goto-uri (xwidget-webkit-current-session) url))
    (setq xwidget-webkit-last-session-buffer last)
    buffer))

(defun iuiw-webapp-session (buffer)
  "The xwidget of session BUFFER."
  (unless (buffer-live-p buffer)
    (user-error "Not open"))
  (with-current-buffer buffer
    (xwidget-webkit-current-session)))

(defun iuiw-webapp-show (buffer)
  "Show session BUFFER in the right side window and select it.
Hidden webviews are in no window, so their user agent is set here."
  (select-window (or (get-buffer-window buffer)
                     (display-buffer buffer iuiw-layout-right-action)))
  (iuiw-webapp-apply-user-agent))

(defun iuiw-webapp-toggle (buffer show)
  "Hide BUFFER's window when it is selected, else call SHOW."
  (let ((window (and (buffer-live-p buffer) (get-buffer-window buffer))))
    (if (eq window (selected-window))
        (delete-window window)
      (funcall show))))

;;; Across tabs

;; 每个 tab（tabspaces）有自己的窗口布局，切过去右侧的网页 app 就没了。这里记下
;; 最后显示着的 app，切 tab 后在新 tab 的右侧显示它；已经关掉（或右侧换成了
;; 别的）就把新 tab 里残留的也关掉。切 tab 时先运行 post-select 函数，窗口变化
;; 函数在之后的重绘才运行，所以记下的状态不会先被新 tab 的布局冲掉。

(defvar iuiw-webapp--shown nil
  "The web app session buffer last shown in the frame, or nil when none is.")

(defvar iuiw-tabspaces--inhibit)

(defun iuiw-webapp--app-windows (frame)
  "FRAME's windows showing a web app session."
  (seq-filter (lambda (window)
                (buffer-local-value 'iuiw-webapp--app (window-buffer window)))
              (window-list frame 'nomini)))

(defun iuiw-webapp-track-shown (frame)
  "Note which web app FRAME shows.  For `window-buffer-change-functions'."
  (when (eq frame (selected-frame))
    (setq iuiw-webapp--shown
          (when-let* ((window (car (iuiw-webapp--app-windows frame))))
            (window-buffer window)))))

(defun iuiw-webapp-follow-tab (&rest _)
  "Show the web app shown before the tab switch, or close stale ones.
For `tab-bar-tab-post-select-functions'.  Not while tabspaces visits
tabs to save them, so saved layouts stay as they were."
  (unless (bound-and-true-p iuiw-tabspaces--inhibit)
    (let ((shown (and (buffer-live-p iuiw-webapp--shown) iuiw-webapp--shown)))
      (dolist (window (iuiw-webapp--app-windows nil))
        (unless (eq (window-buffer window) shown)
          (ignore-errors (delete-window window))))
      (when (and shown (not (get-buffer-window shown)))
        (let ((selected (selected-window)))
          (display-buffer shown iuiw-layout-right-action)
          (select-window selected))))))

;;; Out of sight

;; 会话常驻，隐藏窗口（q、切 tab）后页面还在跑，正在播的视频不一定停，
;; 所以离开视线时暂停页面里所有媒体。

(defconst iuiw-webapp-pause-js
  "document.querySelectorAll('video, audio').forEach(m => m.pause())"
  "JS pausing every video and audio in the page.")

(defvar-local iuiw-webapp--visible nil
  "Non-nil while the session buffer was last seen in a visible window.")

(defun iuiw-webapp-pause-hidden (_frame)
  "Pause media in web app sessions that just went out of sight.
For `window-buffer-change-functions'."
  (dolist (buffer (buffer-list))
    (when (buffer-local-value 'iuiw-webapp--app buffer)
      (let ((visible (and (get-buffer-window buffer 'visible) t)))
        (with-current-buffer buffer
          (when (and iuiw-webapp--visible (not visible))
            (when-let* ((xwidget (xwidget-at (point-min))))
              (xwidget-webkit-execute-script xwidget iuiw-webapp-pause-js)))
          (setq iuiw-webapp--visible visible))))))

(defun iuiw-webapp-english-input (frame)
  "Switch to the English input source when a web app's window gets selected.
For `window-selection-change-functions': Emacs reads the app's keys
itself, and a Chinese input method would turn them into pinyin."
  (when (and (fboundp 'sis-set-english)
             (buffer-local-value 'iuiw-webapp--app
                                 (window-buffer (frame-selected-window frame))))
    (sis-set-english)))

(provide 'iuiw-webapp)
;;; iuiw-webapp.el ends here
