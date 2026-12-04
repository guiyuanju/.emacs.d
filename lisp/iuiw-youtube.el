;;; iuiw-youtube.el --- YouTube in an xwidget in the right side window -*- lexical-binding: t; -*-

;;; Commentary:
;; 一个常驻的 xwidget-webkit 会话看 youtube.com，放在右边的 side window，和
;; iuiw-x、iuiw-instagram 一样由 Emacs 收键、用 JS 操作页面；共用部分见
;; iuiw-webapp.el。
;;
;; - UA 还是 xwidget 写死的 Safari 11 时（iuiw-webapp 的模块没加载），YouTube
;;   先跳到 /supported_browsers；点「以后再提醒我」记一个 cookie 就能正常用，
;;   加载时自动点。Google 也拒绝这个 UA 登录。
;; - 主题在 PREF cookie 的 f6 位里：0x400 深色、0x80000 浅色，加载时读。
;; - 视频广告：播放器带 ad-showing 时静音、16 倍速，「跳过」按钮出现就点。不能
;;   把 currentTime 设到结尾：视频 ended 了 YouTube 却不切下一段，停在广告上。
;;   一段播完后下一段（连播的广告或正片）是暂停的，要 play()。广告和正片是同
;;   一个 <video>，结束后把静音和倍速还原。

;;; Code:

(require 'iuiw-webapp)

(declare-function evil-define-key* "evil-core")
(declare-function evil-get-auxiliary-keymap "evil-core")

(defgroup iuiw-youtube nil
  "YouTube in an xwidget."
  :group 'xwidget)

(defcustom iuiw-youtube-url "https://www.youtube.com/"
  "Page the YouTube session opens on."
  :type 'string)

(defcustom iuiw-youtube-hosts
  (rx (or bos ".") (or "youtube.com" "youtu.be" "ytimg.com" "accounts.google.com") eos)
  "Regexp matching hosts that stay in the YouTube session."
  :type 'regexp)

(defcustom iuiw-youtube-seek 10
  "Seconds h and l jump back and forward in a video."
  :type 'number)

(defvar iuiw-youtube--buffer nil
  "Buffer of the YouTube session.")

;;; Page

(defconst iuiw-youtube--css
  ".iuiw-current{box-shadow:0 0 0 2px #ff0033;border-radius:12px}
ytd-ad-slot-renderer, ytd-in-feed-ad-layout-renderer, ytd-promoted-sparkles-web-renderer,
ytd-search-pyv-renderer, ytd-companion-slot-renderer, #player-ads, #masthead-ad,
ytd-rich-item-renderer:has(ytd-ad-slot-renderer),
ytd-engagement-panel-section-list-renderer[target-id=engagement-panel-ads]{display:none!important}"
  "CSS always applied: a ring around the selected video, and no ads in lists.")

(defun iuiw-youtube--session ()
  "The xwidget of the YouTube session."
  (iuiw-webapp-session iuiw-youtube--buffer))

(defun iuiw-youtube--js (script &optional callback)
  "Run SCRIPT in the YouTube page; CALLBACK gets its result."
  (xwidget-webkit-execute-script (iuiw-youtube--session) script callback))

(defun iuiw-youtube--setup-page ()
  "Get past the old browser page, style it, skip video ads, match the theme.
A theme change reloads, once per tab session in case the cookie does not
stick."
  (iuiw-youtube--js
   (format "(() => { %s
  %s
  if (location.pathname.startsWith('/supported_browsers')) {
    const later = [...document.querySelectorAll('a[href]')]
      .find(a => /以后再提醒我|remind me later/i.test(a.innerText));
    if (later) later.click();
    else location.assign(new URLSearchParams(location.search).get('next_url') || '/');
    return;
  }
  clearInterval(window.iuiwAdTimer);
  window.iuiwAdTimer = setInterval(() => {
    const p = document.querySelector('#movie_player'), v = p && p.querySelector('video');
    if (!v) return;
    if (p.classList.contains('ad-showing')) {
      if (window.iuiwAdMuted == null) {
        window.iuiwAdMuted = v.muted; window.iuiwAdRate = v.playbackRate; }
      v.muted = true;
      v.playbackRate = 16;
      const skip = p.querySelector('.ytp-skip-ad-button, .ytp-ad-skip-button, .ytp-ad-skip-button-modern');
      if (skip && skip.style.display != 'none') skip.click();
      if (v.paused) v.play().catch(() => {});
    } else if (window.iuiwAdMuted != null) {
      v.muted = window.iuiwAdMuted; v.playbackRate = window.iuiwAdRate || 1;
      window.iuiwAdMuted = null;
      if (v.paused) v.play().catch(() => {});
    }
  }, 300);
  const m = document.cookie.match(/(?:^|; )PREF=([^;]*)/);
  const kv = new URLSearchParams(m ? m[1] : '');
  const old = parseInt(kv.get('f6') || '0', 16), f6 = (old & ~0x80400) | %s;
  if (f6 != old && sessionStorage.getItem('iuiw-yt-theme') != String(f6)) {
    sessionStorage.setItem('iuiw-yt-theme', String(f6));
    kv.set('f6', f6.toString(16));
    document.cookie = 'PREF=' + decodeURIComponent(kv.toString())
      + '; domain=.youtube.com; path=/; max-age=31536000; secure';
    location.reload();
  }
})()"
           iuiw-webapp-focus-js
           (iuiw-webapp-style-js "iuiw-yt-style" iuiw-youtube--css)
           (if (eq (frame-parameter nil 'background-mode) 'dark) "0x400" "0x80000"))))

(defun iuiw-youtube--callback (xwidget event)
  "Keep the YouTube session on YouTube and set up each page."
  (iuiw-webapp-callback xwidget event iuiw-youtube-hosts #'iuiw-youtube--setup-page))

(defun iuiw-youtube-sync-theme (&rest _)
  "Match YouTube's theme to the Emacs background.  For `enable-theme-functions'."
  (when (buffer-live-p iuiw-youtube--buffer)
    (iuiw-youtube--setup-page)))

;;; Keys

;; 列表项的元素名随页面不同：首页 ytd-rich-item-renderer，搜索 ytd-video-renderer，
;; 播放页右侧和新版列表 yt-lockup-view-model（会嵌在前两者里，只取最外层）。
(defconst iuiw-youtube--page-lib
  (concat
   "const ytItemSel = 'ytd-rich-item-renderer, ytd-video-renderer, yt-lockup-view-model, '
  + 'ytd-compact-video-renderer, ytd-playlist-video-renderer, ytd-playlist-renderer, '
  + 'ytd-channel-renderer, ytd-comment-thread-renderer';
const ytVideo = () => document.querySelector('#movie_player video');
const W = {
  posts: () => [...document.querySelectorAll(ytItemSel)]
    .filter(e => !e.parentElement.closest(ytItemSel)),
  header: () => { const m = document.querySelector('#masthead-container');
    return m ? m.getBoundingClientRect().bottom : 0; },
  key: (p) => p.querySelector('a[href*=\"/watch\"], a[href*=\"/shorts/\"], a[href*=\"/playlist\"], a[href^=\"/@\"]')
    ?.getAttribute('href'),
  column: () => wPosts()[0] || document.body,
  color: '#ff0033'};
const ytLink = (p) => p && p.querySelector('a#video-title, a#video-title-link, '
  + 'a[href*=\"/watch\"], a[href*=\"/shorts/\"], a[href*=\"/playlist\"], a[href^=\"/@\"]');
"
   iuiw-webapp-nav-js)
  "JS helpers prepended to each key's script.")

(defun iuiw-youtube--run (body &optional callback)
  "Run BODY in the YouTube page with `iuiw-youtube--page-lib' defined.
CALLBACK gets what BODY returns."
  (iuiw-youtube--js (format "(() => { %s\n%s })()" iuiw-youtube--page-lib body) callback))

(defmacro iuiw-youtube--defkey (name doc body)
  "Define command iuiw-youtube-NAME with DOC running JS BODY in the page.
What BODY returns, when a string, is shown in the echo area."
  (declare (indent 1) (doc-string 2))
  `(defun ,(intern (format "iuiw-youtube-%s" name)) ()
     ,doc
     (interactive)
     (iuiw-youtube--run ,body (lambda (result)
                                (when (and (stringp result) (not (string-empty-p result)))
                                  (message "%s" result))))))

(iuiw-youtube--defkey next "Select the next video in the list, or scroll on."
  iuiw-webapp-next-js)
(iuiw-youtube--defkey previous "Select the previous video in the list, or scroll back."
  iuiw-webapp-previous-js)
(iuiw-youtube--defkey open "Open the selected video, else the topmost one on screen."
  "ytLink(wCurrent())?.click();")

(iuiw-youtube--defkey play "Play or pause the video."
  "const v = ytVideo(); if (!v) return 'No video';
   if (v.paused) v.play(); else v.pause();")
(iuiw-youtube--defkey forward "Jump `iuiw-youtube-seek' seconds forward in the video."
  (format "const v = ytVideo(); if (v) v.currentTime = Math.min(v.duration, v.currentTime + %d);"
          iuiw-youtube-seek))
(iuiw-youtube--defkey backward "Jump `iuiw-youtube-seek' seconds back in the video."
  (format "const v = ytVideo(); if (v) v.currentTime = Math.max(0, v.currentTime - %d);"
          iuiw-youtube-seek))
(iuiw-youtube--defkey mute "Turn the video's sound on or off."
  "const v = ytVideo(); if (!v) return;
   if (window.iuiwAdMuted != null) { window.iuiwAdMuted = !window.iuiwAdMuted;
     return window.iuiwAdMuted ? '静音（广告后）' : '有声音（广告后）'; }
   v.muted = !v.muted; return v.muted ? '静音' : '有声音';")
(iuiw-youtube--defkey faster "Play the video faster."
  "const v = ytVideo(); if (!v) return;
   v.playbackRate = Math.min(4, v.playbackRate + 0.25); return v.playbackRate + 'x';")
(iuiw-youtube--defkey slower "Play the video slower."
  "const v = ytVideo(); if (!v) return;
   v.playbackRate = Math.max(0.25, v.playbackRate - 0.25); return v.playbackRate + 'x';")
(iuiw-youtube--defkey captions "Turn captions on or off."
  "const b = document.querySelector('.ytp-subtitles-button'); if (!b) return;
   b.click(); return b.getAttribute('aria-label');")
(iuiw-youtube--defkey next-video "Play the next video, as YouTube's next button does."
  "wClick('.ytp-next-button');")
(iuiw-youtube--defkey like "Like the video; YouTube asks to sign in when not."
  "wClick('like-button-view-model button');")
(iuiw-youtube--defkey more "Show the video's whole description."
  "wClick('#description #expand') || wClick('#expand');")
(iuiw-youtube--defkey load-new "Go to the top of the page and reload the list."
  "window.scrollTo(0, 0); location.reload();")

(defmacro iuiw-youtube--defplace (name desc path)
  "Define iuiw-youtube-goto-NAME going to DESC at PATH, by its link if shown."
  `(iuiw-youtube--defkey ,(intern (format "goto-%s" name)) ,(format "Go to YouTube: %s." desc)
     ,(format "if (!wClick(%s)) location.assign(%s);"
              (json-encode (format "a[href=\"%s\"]" path)) (json-encode path))))

(iuiw-youtube--defplace home "home" "/")
(iuiw-youtube--defplace subscriptions "subscriptions" "/feed/subscriptions")
(iuiw-youtube--defplace history "history" "/feed/history")
(iuiw-youtube--defplace watch-later "Watch later" "/playlist?list=WL")
(iuiw-youtube--defplace you "your library" "/feed/you")

(defun iuiw-youtube-hint ()
  "Label everything clickable on screen with letters; type one to click it."
  (interactive)
  (iuiw-webapp-hint (iuiw-youtube--session)))

(defun iuiw-youtube-search (query)
  "Search YouTube for QUERY."
  (interactive "sSearch YouTube: ")
  (xwidget-webkit-goto-uri (iuiw-youtube--session)
                           (concat "https://www.youtube.com/results?search_query="
                                   (url-hexify-string query))))

(defun iuiw-youtube-open-externally ()
  "Open the current YouTube page in the system browser, at the current time."
  (interactive)
  (iuiw-youtube--run
   "const v = ytVideo(), u = new URL(location.href);
    if (v && u.pathname == '/watch') u.searchParams.set('t', Math.floor(v.currentTime) + 's');
    return u.href;"
   #'browse-url-default-browser))

(defun iuiw-youtube-copy-url ()
  "Copy the selected video's link; on a video's page, its link at the current time."
  (interactive)
  (iuiw-youtube--run
   "const a = ytLink(wFocused());
    if (a) return a.href.replace(/&pp=[^&]*/, '');
    const v = ytVideo(), u = new URL(location.href);
    if (v && u.pathname == '/watch') u.searchParams.set('t', Math.floor(v.currentTime) + 's');
    return u.href;"
   (lambda (url)
     (kill-new url)
     (message "%s" url))))

(defvar-keymap iuiw-youtube-mode-map
  :doc "Keys in the YouTube session.")

(defvar iuiw-youtube-normal-map nil
  "Normal-state keys of the YouTube session, for `iuiw-youtube-help'.")

(defun iuiw-youtube-help ()
  "Show the YouTube session's keys."
  (interactive)
  (which-key-show-keymap 'iuiw-youtube-normal-map))

(define-minor-mode iuiw-youtube-mode
  "Keys for the YouTube session buffer."
  :keymap iuiw-youtube-mode-map)

(defun iuiw-youtube-evil-keys ()
  "Bind the YouTube keys in normal state, as in the X and Instagram sessions.
h and l move through the video as they move through photos there."
  (evil-define-key* 'normal iuiw-youtube-mode-map
    "j" #'iuiw-youtube-next
    "k" #'iuiw-youtube-previous
    "h" #'iuiw-youtube-backward
    "l" #'iuiw-youtube-forward
    "H" #'xwidget-webkit-back
    "L" #'xwidget-webkit-forward
    (kbd "RET") #'iuiw-youtube-open
    [return] #'iuiw-youtube-open
    "p" #'iuiw-youtube-play
    "n" #'iuiw-youtube-next-video
    "M" #'iuiw-youtube-mute
    ">" #'iuiw-youtube-faster
    "<" #'iuiw-youtube-slower
    "c" #'iuiw-youtube-captions
    "F" #'iuiw-youtube-like
    "m" #'iuiw-youtube-more
    "f" #'iuiw-youtube-hint
    "." #'iuiw-youtube-load-new
    "/" #'iuiw-youtube-search
    "gh" #'iuiw-youtube-goto-home
    "gs" #'iuiw-youtube-goto-subscriptions
    "gy" #'iuiw-youtube-goto-history
    "gw" #'iuiw-youtube-goto-watch-later
    "gp" #'iuiw-youtube-goto-you
    "yy" #'iuiw-youtube-copy-url
    "O" #'iuiw-youtube-open-externally
    "R" #'xwidget-webkit-reload
    "?" #'iuiw-youtube-help
    "q" #'iuiw-youtube)
  (setq iuiw-youtube-normal-map (evil-get-auxiliary-keymap iuiw-youtube-mode-map 'normal)))

;;; Session and window

(defun iuiw-youtube--show ()
  "Show the YouTube session in the right side window and select it."
  (unless (buffer-live-p iuiw-youtube--buffer)
    (setq iuiw-youtube--buffer
          (iuiw-webapp-create iuiw-youtube-url #'iuiw-youtube--callback #'iuiw-youtube-mode)))
  (iuiw-webapp-show iuiw-youtube--buffer))

(defun iuiw-youtube ()
  "Show YouTube in the right side window and select it.
In that window, hide it; the video keeps playing."
  (interactive)
  (iuiw-webapp-toggle iuiw-youtube--buffer #'iuiw-youtube--show))

(defun iuiw-youtube-browse-url (url &rest _)
  "Open URL in the YouTube session.  For `browse-url-handlers'."
  (iuiw-youtube--show)
  (xwidget-webkit-goto-uri (iuiw-youtube--session) url))

(provide 'iuiw-youtube)
;;; iuiw-youtube.el ends here
