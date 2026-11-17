;;; publish.el --- Publish org/ to out/ as static HTML -*- lexical-binding: t; -*-

;; Usage (batch):
;;   emacs --batch -Q -l org/publish.el -f horimislime/publish
;; Usage (interactive): load this file, then
;;   M-x horimislime/publish   (or M-x org-publish RET horimisli.me)
;;
;; Layout:
;;   org/index.org                   -> out/index.html
;;   org/entry/index.org             -> out/entry/index.html (archive)
;;   org/entry/<slug>/content.org    -> out/entry/<slug>/index.html
;;   org/external/<slug>.org         -> (archive links to #+URL only)
;;   org/**/*.{png,jpg}              -> out/** (downsized to 1920px, needs ImageMagick)
;;   org/**/*.{css,js,gif,svg..}     -> out/** (copied as-is)
;;   (generated)                     -> out/{feed.xml,feed-internal.xml,sitemap.xml}

(require 'org)
(require 'ox-html)
(require 'ox-publish)
(require 'url-parse)
(require 'url-util)

(defconst horimislime/root
  (file-name-directory (directory-file-name
                        (file-name-directory (or load-file-name buffer-file-name))))
  "Repository root.")

(defconst horimislime/site-url "https://horimisli.me")
(defconst horimislime/site-name "horimisli.me")
(defconst horimislime/org-dir (expand-file-name "org" horimislime/root))
(defconst horimislime/out-dir (expand-file-name "out" horimislime/root))
(defconst horimislime/entry-dir (expand-file-name "entry" horimislime/org-dir))
(defconst horimislime/external-dir (expand-file-name "external" horimislime/org-dir)
  "Posts published on external sites (org/external/<slug>.org with #+URL).
Listed in the archive as external links; not published as pages.")

;;; Shared page parts

(defconst horimislime/html-head
  (format "<link rel=\"icon\" href=\"/favicon.png\">
<link rel=\"stylesheet\" href=\"/assets/style.css?v=%s\">
<link rel=\"author\" href=\"https://www.hatena.ne.jp/horimislime/\">
<link rel=\"alternate\" type=\"application/rss+xml\" title=\"horimisli.me\" href=\"/feed.xml\">
<script defer src=\"https://cdnjs.cloudflare.com/ajax/libs/prism/1.29.0/components/prism-core.min.js\"></script>
<script defer src=\"https://cdnjs.cloudflare.com/ajax/libs/prism/1.29.0/plugins/autoloader/prism-autoloader.min.js\"></script>
<script async src=\"https://www.googletagmanager.com/gtag/js?id=UA-30891696-5\"></script>
<script>window.dataLayer=window.dataLayer||[];function gtag(){dataLayer.push(arguments);}gtag('js',new Date());gtag('config','UA-30891696-5',{page_path:location.pathname});</script>"
          ;; Bust the cache (firebase.json serves CSS with max-age=604800).
          (with-temp-buffer
            (insert-file-contents (expand-file-name "assets/style.css" horimislime/org-dir))
            (substring (secure-hash 'md5 (current-buffer)) 0 8))))

(defconst horimislime/preamble
  "<header>
  <nav>
    <a class=\"home-button\" href=\"/\"><span id=\"home-emoji\">🏠</span> horimisli.me</a>
    <a href=\"/entry/\">Archive</a>
    <a href=\"/feed.xml\">Feed</a>
  </nav>
  <script>(function(){var e=['🍣','🍙','🍵','🐈','🐟','🌸','🌙','⚡','🎧','📷','🚲','🧪','🛠','🍺','🎈'];document.getElementById('home-emoji').textContent=e[Math.floor(Math.random()*e.length)];})();</script>
</header>
<hr>")

(defconst horimislime/postamble
  "<hr>
<footer>
  ©︎ horimislime<br>
  Served by <a href=\"https://github.com/horimislime/horimisli.me\">horimislime/horimisli.me</a>
</footer>")

;;; Entries

(defun horimislime/parse-date (s)
  "Return (YYYY MM DD) from a DATE string such as \"2025-07-08 00:01\" or \"<2025-07-08 Tue>\"."
  (when (and s (string-match "\\([0-9]\\{4\\}\\)-\\([0-9]\\{2\\}\\)-\\([0-9]\\{2\\}\\)" s))
    (list (match-string 1 s) (match-string 2 s) (match-string 3 s))))

(defun horimislime/parse-time (s)
  "Return the time of a DATE string such as \"2025-07-08 00:01\", read as JST."
  (when (and s (string-match "\\([0-9]\\{4\\}\\)-\\([0-9]\\{2\\}\\)-\\([0-9]\\{2\\}\\)\\(?:[ T]\\([0-9]\\{1,2\\}\\):\\([0-9]\\{2\\}\\)\\(?::\\([0-9]\\{2\\}\\)\\)?\\)?" s))
    (let ((n (lambda (i) (string-to-number (or (match-string i s) "0")))))
      (encode-time (list (funcall n 6) (funcall n 5) (funcall n 4)
                         (funcall n 3) (funcall n 2) (funcall n 1)
                         nil nil (* 9 3600))))))

(defconst horimislime/hidden-tags '("share" "blog")
  "Tags used for feeds only, not shown on pages.")

(defun horimislime/entries ()
  "List entries, newest first: org/entry/<slug>/content.org and external
posts in org/external/<slug>.org.
Each element is a plist (:slug :title :date :time :tags :url); :url is set
only for external posts."
  (let (entries)
    (dolist (file (append
                   (file-expand-wildcards
                    (expand-file-name "*/content.org" horimislime/entry-dir))
                   (file-expand-wildcards
                    (expand-file-name "*.org" horimislime/external-dir))))
      (with-temp-buffer
        (insert-file-contents file)
        (delay-mode-hooks (org-mode))
        (let* ((kw (org-collect-keywords '("TITLE" "DATE" "TAGS" "URL" "DRAFT")))
               (title (cadr (assoc "TITLE" kw)))
               (date (cadr (assoc "DATE" kw)))
               (tags (split-string (or (cadr (assoc "TAGS" kw)) "")))
               (url (cadr (assoc "URL" kw)))
               (draft (cadr (assoc "DRAFT" kw))))
          (unless (and draft (not (member draft '("nil" "false" "no"))))
            (push (list :slug (if (string= (file-name-nondirectory file) "content.org")
                                  (file-name-nondirectory
                                   (directory-file-name (file-name-directory file)))
                                (file-name-base file))
                        :title title
                        :date date
                        :time (horimislime/parse-time date)
                        :tags tags
                        :url url)
                  entries)))))
    (sort entries (lambda (a b) (time-less-p (or (plist-get b :time) 0)
                                             (or (plist-get a :time) 0))))))

(defun horimislime/site-entries ()
  "Entries published on this site, i.e. excluding external posts."
  (seq-remove (lambda (e) (plist-get e :url)) (horimislime/entries)))

(defun horimislime/external-site-name (url)
  "Short name of the site an external post URL points to."
  (cond ((string-match-p "\\`https://[^/]*hatenablog\\|\\`https://[^/]*hateblo\\.jp" url) "hatena")
        ((string-match-p "\\`https://qiita\\.com/" url) "qiita")
        (t (url-host (url-generic-parse-url url)))))

;; Font Awesome "up-right-from-square", as on the Next.js site.
(defconst horimislime/external-link-icon
  "<svg class=\"external-icon\" aria-hidden=\"true\" focusable=\"false\" role=\"img\" xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 512 512\"><path fill=\"currentColor\" d=\"M352 0c-12.9 0-24.6 7.8-29.6 19.8s-2.2 25.7 6.9 34.9L370.7 96 201.4 265.4c-12.5 12.5-12.5 32.8 0 45.3s32.8 12.5 45.3 0L416 141.3l41.4 41.4c9.2 9.2 22.9 11.9 34.9 6.9s19.8-16.6 19.8-29.6V32c0-17.7-14.3-32-32-32H352zM80 32C35.8 32 0 67.8 0 112V432c0 44.2 35.8 80 80 80H400c44.2 0 80-35.8 80-80V320c0-17.7-14.3-32-32-32s-32 14.3-32 32V432c0 8.8-7.2 16-16 16H80c-8.8 0-16-7.2-16-16V112c0-8.8 7.2-16 16-16H192c17.7 0 32-14.3 32-32s-14.3-32-32-32H80z\"></path></svg>")

(defun horimislime/entry-list-org (entries &optional with-tags)
  "Return ENTRIES as an org list of dated links, optionally WITH-TAGS.
External posts link to their site, without tags."
  (mapconcat
   (lambda (e)
     (let ((date (string-join (or (horimislime/parse-date (plist-get e :date)) '("")) "/"))
           (url (plist-get e :url)))
       (if url
           (format "- @@html:<time>%s</time><a href=\"%s\" target=\"_blank\" rel=\"noreferrer\">[%s] %s %s</a>@@"
                   date url (horimislime/external-site-name url)
                   (org-html-encode-plain-text (plist-get e :title))
                   horimislime/external-link-icon)
         (format "- @@html:<time>%s</time>%s@@ [[site:/entry/%s/][%s]]"
                 date
                 (if with-tags (horimislime/tags-html (plist-get e :tags)) "")
                 (plist-get e :slug)
                 (plist-get e :title)))))
   entries "\n"))

(defun horimislime/recent-entries-org (&optional n)
  "Return an org list of the N most recent entries with tags (used by the
{{{recent-entries(N)}}} macro)."
  (let ((n (if (and n (not (string-empty-p n))) (string-to-number n) 5)))
    (horimislime/entry-list-org (seq-take (horimislime/entries) n) t)))

(defun horimislime/entry-archive-org ()
  "Return an org list of all entries with tags (used by the
{{{entry-archive}}} macro)."
  (horimislime/entry-list-org (horimislime/entries) t))

;;; Feeds and sitemap
;; Same output as the former Next.js scripts (scripts/feed.ts, scripts/sitemap.ts).

(defun horimislime/rfc822-time (time)
  (let ((system-time-locale "C"))
    (format-time-string "%a, %d %b %Y %H:%M:%S GMT" time t)))

(defun horimislime/iso8601-time (time)
  (format-time-string "%Y-%m-%dT%H:%M:%S.%3NZ" time t))

(defun horimislime/feed-xml (filename entries &optional with-tags)
  "Return an RSS feed of ENTRIES published as FILENAME.
WITH-TAGS appends the entry's tags to each item title."
  (let ((url (concat horimislime/site-url "/" filename)))
    (concat
     "<?xml version=\"1.0\" encoding=\"UTF-8\"?><rss xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:content=\"http://purl.org/rss/1.0/modules/content/\" xmlns:atom=\"http://www.w3.org/2005/Atom\" version=\"2.0\">\n"
     "    <channel>\n"
     (format "        <title><![CDATA[%s]]></title>\n" horimislime/site-name)
     (format "        <description><![CDATA[%s]]></description>\n" horimislime/site-name)
     (format "        <link>%s</link>\n" horimislime/site-url)
     "        <generator>Emacs Org-mode</generator>\n"
     (format "        <lastBuildDate>%s</lastBuildDate>\n" (horimislime/rfc822-time nil))
     (format "        <atom:link href=\"%s\" rel=\"self\" type=\"application/rss+xml\"/>\n" url)
     (mapconcat
      (lambda (e)
        (let ((link (format "%s/entry/%s/" horimislime/site-url (plist-get e :slug)))
              (title (if with-tags
                         (string-join
                          (cons (plist-get e :title)
                                (mapcar (lambda (tag) (concat "#" tag))
                                        (remove "share" (plist-get e :tags))))
                          " ")
                       (plist-get e :title))))
          (concat
           "        <item>\n"
           (format "            <title><![CDATA[%s]]></title>\n" title)
           (format "            <link>%s</link>\n" link)
           (format "            <guid isPermaLink=\"true\">%s</guid>\n" link)
           "            <dc:creator><![CDATA[horimislime]]></dc:creator>\n"
           (format "            <pubDate>%s</pubDate>\n" (horimislime/rfc822-time (plist-get e :time)))
           "        </item>\n")))
      entries "")
     "    </channel>\n"
     "</rss>")))

(defun horimislime/sitemap-xml (entries)
  "Return a sitemap of the top page, the archive and ENTRIES."
  (let ((now (horimislime/iso8601-time nil)))
    (concat
     "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
     "<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n  "
     (mapconcat
      (lambda (item)
        (format "\n  <url>\n    <loc>%s</loc>\n    <lastmod>%s</lastmod>\n  </url>"
                (car item) (cdr item)))
      `((,(concat horimislime/site-url "/") . ,now)
        (,(concat horimislime/site-url "/entry/") . ,now)
        ,@(mapcar (lambda (e)
                    (cons (format "%s/entry/%s/" horimislime/site-url (plist-get e :slug))
                          (horimislime/iso8601-time (plist-get e :time))))
                  entries))
      "")
     "\n</urlset>")))

(defun horimislime/write-feeds-and-sitemap ()
  "Write feed.xml, feed-internal.xml and sitemap.xml into the output directory."
  ;; External posts have no page on this site, so they are left out.
  (let* ((entries (horimislime/site-entries))
         (recent (seq-take entries 10))
         (coding-system-for-write 'utf-8-unix))
    (dolist (file `(("feed.xml" . ,(horimislime/feed-xml "feed.xml" recent))
                    ("feed-internal.xml"
                     . ,(horimislime/feed-xml
                         "feed-internal.xml"
                         (seq-filter (lambda (e) (member "share" (plist-get e :tags))) recent)
                         t))
                    ("sitemap.xml" . ,(horimislime/sitemap-xml entries))))
      (with-temp-file (expand-file-name (car file) horimislime/out-dir)
        (insert (cdr file)))
      (message "Wrote %s" (car file)))))

;;; Links

;; [[site:/entry/foo/][Title]] -> <a href="/entry/foo/">Title</a>
;; Plain [[/entry/foo/]] would be treated as a local file link (file:///...).
(org-link-set-parameters
 "site"
 :follow (lambda (path _) (browse-url (concat horimislime/site-url path)))
 :export (lambda (path desc backend _info)
           (when (org-export-derived-backend-p backend 'html)
             (format "<a href=\"%s\">%s</a>"
                     (url-encode-url path) (or desc path)))))

(defun horimislime/link-filter (text _backend _info)
  "Make links to this site relative; open other external links in a new tab.
Images without an explicit alt get an empty one instead of their file name."
  (let ((self (concat "\\`<a href=\"" (regexp-quote horimislime/site-url) "/?")))
    (cond
     ((string-match-p self text)
      (replace-regexp-in-string self "<a href=\"/" text t t))
     ((string-match-p "\\`<a href=\"https?://" text)
      (replace-regexp-in-string
       "\\`<a " "<a target=\"_blank\" rel=\"noopener noreferrer\" " text t t))
     ((string-match "\\`<img src=\"\\([^\"]*\\)\" alt=\"\\([^\"]*\\)\"" text)
      (if (string= (file-name-nondirectory (match-string 1 text)) (match-string 2 text))
          (replace-match "" t t text 2)
        text))
     (t text))))

;;; Backend

(defun horimislime/page-path (info)
  "Site path of the page being exported, e.g. \"/\" or \"/entry/foo/\"."
  (let* ((rel (file-relative-name (plist-get info :input-file) horimislime/org-dir))
         (dir (file-name-directory rel))
         (base (file-name-base rel)))
    (concat "/" (or dir "")
            (unless (member base '("index" "content")) (concat base ".html")))))

(defun horimislime/inject-meta (output _backend info)
  "Insert per-page OGP / Twitter card meta tags before </head>."
  (let* ((title (org-export-data (plist-get info :title) info))
         (title (if (or (string-empty-p title) (string= title horimislime/site-name))
                    horimislime/site-name
                  title))
         (image (plist-get info :og-image))
         ;; #+IMAGE: ./og.png is relative to the entry directory.
         (image (cond
                 ((or (null image) (string-empty-p image))
                  (concat horimislime/site-url "/images/og_profile.jpg"))
                 ((string-match-p "\\`https?://" image) image)
                 ((string-prefix-p "/" image) (concat horimislime/site-url image))
                 (t (concat horimislime/site-url (horimislime/page-path info)
                            (string-remove-prefix "./" image)))))
         (meta (mapconcat
                (lambda (kv) (format "<meta %s=\"%s\" content=\"%s\">"
                                     (if (string-prefix-p "og:" (car kv)) "property" "name")
                                     (car kv)
                                     (replace-regexp-in-string
                                      "\"" "&quot;" (org-html-encode-plain-text (cdr kv)))))
                `(("og:title" . ,title)
                  ("og:url" . ,(concat horimislime/site-url (horimislime/page-path info)))
                  ("og:type" . "article")
                  ("og:description" . "Personal website by horimislime")
                  ("og:image" . ,image)
                  ("twitter:card" . ,(if (plist-get info :og-image) "summary_large_image" "summary"))
                  ("twitter:site" . "@horimislime")
                  ("twitter:image" . ,image))
                "\n")))
    (replace-regexp-in-string "</head>" (concat meta "\n</head>") output t t)))

(defun horimislime/tags-html (tags)
  "Return TAGS (minus `horimislime/hidden-tags') as tag chips, or \"\"."
  (let ((tags (seq-difference tags horimislime/hidden-tags)))
    (if tags
        (concat "<span class=\"tags\">"
                (mapconcat (lambda (tag)
                             (format "<span class=\"tag\">#%s</span>"
                                     (org-html-encode-plain-text tag)))
                           tags "")
                "</span>")
      "")))

(defun horimislime/inner-template (contents info)
  "Prepend the publish date and tags on entry pages."
  (concat
   (when (plist-get info :entry-page)
     (let ((d (horimislime/parse-date
               (org-export-data (plist-get info :date) info))))
       (when d (format "<p class=\"entry-date\"><time datetime=\"%s\">%s</time>%s</p>\n"
                       (string-join d "-") (string-join d "/")
                       (horimislime/tags-html (plist-get info :entry-tags))))))
   (org-html-inner-template contents info)))

(defun horimislime/src-block (src-block _contents info)
  "Export a source block as <pre><code class=\"language-LANG\">, highlighted
in the browser by Prism.js. Emacs in batch mode has neither htmlize nor
major modes for most languages, so highlighting is not done at export time."
  (let ((lang (org-element-property :language src-block))
        (code (org-html-encode-plain-text
               (string-trim-right (org-export-format-code-default src-block info)))))
    (if lang
        (format "<pre><code class=\"language-%s\">%s</code></pre>" lang code)
      (format "<pre><code>%s</code></pre>" code))))

(defun horimislime/paragraph-filter (text _backend _info)
  "Drop the newlines ox-html puts inside <p>...</p>. They render as spaces,
e.g. between a blockquote's quotation marks and its text.
Show the alt text of a standalone image as its caption (as the Next.js site
did) unless it has a #+CAPTION, and drop the \"図1: \" number from captions."
  (thread-last
    text
    (replace-regexp-in-string
     "\\(<img [^>]*alt=\"\\([^\"]+\\)\"[^>]*>\\)\n\n</figure>"
     "\\1\n<figcaption>\\2</figcaption>\n</figure>")
    (replace-regexp-in-string "<span class=\"figure-number\">[^<]*</span>" "")
    (replace-regexp-in-string "\n</p>" "</p>")
    (replace-regexp-in-string "\\`\\(<p[^>]*>\\)\n" "\\1")))

(org-export-define-derived-backend 'horimislime-html 'html
  :options-alist '((:og-image "IMAGE" nil nil t)
                   (:entry-tags "TAGS" nil nil split))
  :translate-alist '((inner-template . horimislime/inner-template)
                     (src-block . horimislime/src-block))
  :filters-alist '((:filter-link . horimislime/link-filter)
                   (:filter-paragraph . horimislime/paragraph-filter)
                   (:filter-final-output . horimislime/inject-meta)))

;;; Images

(defconst horimislime/image-max-size 1920
  "Images whose long side exceeds this (px) are downsized on publishing.
The content column is about 900px wide, so this is enough for 2x displays.")

(defconst horimislime/image-jpeg-quality 85)

(defun horimislime/imagemagick (&rest args)
  "Run ImageMagick with ARGS (`magick' on IM7, `convert' etc. on IM6).
Signal an error with its output on failure."
  (let* ((im7 (executable-find "magick"))
         (cmd (cond (im7 (cons im7 args))
                    ((equal (car args) "identify") (cons "identify" (cdr args)))
                    (t (cons "convert" args)))))
    (with-temp-buffer
      (unless (eql 0 (apply #'call-process (car cmd) nil t nil (cdr cmd)))
        (error "ImageMagick failed: %s\n%s" (string-join cmd " ") (buffer-string)))
      (buffer-string))))

(defun horimislime/publish-image (_plist filename pub-dir)
  "Publish image FILENAME to PUB-DIR, downsizing it to
`horimislime/image-max-size' if larger. Smaller images are copied as-is to
avoid re-encoding them."
  (let* ((out (expand-file-name (file-name-nondirectory filename) pub-dir))
         (size (mapcar #'string-to-number
                       (split-string (horimislime/imagemagick
                                      "identify" "-format" "%w %h"
                                      (concat filename "[0]"))))))
    (make-directory pub-dir t)
    (if (<= (apply #'max size) horimislime/image-max-size)
        (copy-file filename out t)
      (horimislime/imagemagick
       filename
       "-auto-orient"
       ;; Drop EXIF (location etc.) but keep the color profile.
       "+profile" "!icc,*"
       "-resize" (format "%dx%d>" horimislime/image-max-size horimislime/image-max-size)
       "-quality" (number-to-string horimislime/image-jpeg-quality)
       ;; No timestamps in PNGs, so that the output is reproducible.
       "-define" "png:exclude-chunk=date,time"
       out))
    out))

(defun horimislime/publish-to-html (plist filename pub-dir)
  "Publish FILENAME with `horimislime-html'. content.org becomes index.html."
  (let ((out (org-publish-org-to 'horimislime-html filename ".html" plist pub-dir)))
    (if (string= (file-name-nondirectory out) "content.html")
        (let ((dest (expand-file-name "index.html" (file-name-directory out))))
          (rename-file out dest t)
          dest)
      out)))

;;; Projects

(defconst horimislime/common-page-plist
  `(:base-extension "org"
    :publishing-function horimislime/publish-to-html
    :html-head ,horimislime/html-head
    :html-preamble ,horimislime/preamble
    :html-postamble ,horimislime/postamble
    :html-head-include-default-style nil
    :html-head-include-scripts nil
    :html-validation-link nil
    :html-doctype "html5"
    :html-html5-fancy t
    :html-container "section"
    :html-divs ((preamble "div" "preamble")
                (content "main" "content")
                (postamble "div" "postamble"))
    :language "ja"
    :with-toc nil
    ;; Only a_{b} / a^{b} are sub/superscripts, so for_each stays as is.
    :with-sub-superscript {}
    ;; Keep "...", "--" as written (the Next.js site did not convert them).
    :with-special-strings nil
    :section-numbers nil
    :with-author nil
    :with-date nil
    :time-stamp-file nil))

(setq org-publish-project-alist
      `(("horimisli.me-pages"
         :base-directory ,horimislime/org-dir
         :publishing-directory ,horimislime/out-dir
         ;; entry/index.org (archive) is a page; entry/<slug>/ are entries.
         ;; external/ only feeds the archive.
         :exclude "\\`setup\\.org\\'\\|\\`entry/[^/]+/\\|\\`external/"
         :recursive t
         ,@horimislime/common-page-plist)
        ("horimisli.me-entries"
         :base-directory ,horimislime/entry-dir
         :publishing-directory ,(expand-file-name "entry" horimislime/out-dir)
         :exclude "\\`index\\.org\\'"
         :recursive t
         :entry-page t
         ,@horimislime/common-page-plist)
        ("horimisli.me-images"
         ;; Photos are downsized; GIFs (possibly animated) go to -static.
         :base-directory ,horimislime/org-dir
         :publishing-directory ,horimislime/out-dir
         :base-extension "png\\|jpe?g"
         :recursive t
         :publishing-function horimislime/publish-image)
        ("horimisli.me-static"
         :base-directory ,horimislime/org-dir
         :publishing-directory ,horimislime/out-dir
         :base-extension "css\\|js\\|gif\\|svg\\|webp\\|ico"
         :recursive t
         :publishing-function org-publish-attachment)
        ("horimisli.me-public"
         ;; Copy public/ as-is (favicon, keybase.txt, .well-known/ ...).
         ;; With `any' and :recursive, dot files and directories are included.
         ;; Excluded: the images submodule (entries now carry their own
         ;; images), feeds and sitemap generated by the former Next.js build
         ;; (written by `horimislime/write-feeds-and-sitemap' instead), and
         ;; .DS_Store.
         :base-directory ,(expand-file-name "public" horimislime/root)
         :publishing-directory ,horimislime/out-dir
         :base-extension any
         :recursive t
         :exclude ,(rx (or (seq bos (or "images/" "photos/"))
                           (seq bos (or "feed.xml" "feed-internal.xml"
                                        "feed-photos.xml" "sitemap.xml")
                                eos)
                           (seq (or bos "/") ".DS_Store" eos)))
         :publishing-function org-publish-attachment)
        ("horimisli.me" :components ("horimisli.me-entries"
                                     "horimisli.me-pages"
                                     "horimisli.me-images"
                                     "horimisli.me-static"
                                     "horimisli.me-public"))))

(defun horimislime/publish (&optional force)
  "Publish the whole site. With FORCE (or in batch), ignore the timestamp cache."
  (interactive "P")
  (let ((org-publish-use-timestamps-flag (not (or force noninteractive)))
        (org-html-prefer-user-labels t)
        (org-export-allow-bind-keywords nil)
        (make-backup-files nil))
    (org-publish "horimisli.me" t)
    (horimislime/write-feeds-and-sitemap)))

;;; publish.el ends here
