;;; publish.el --- Publish the site to out/ as static HTML -*- lexical-binding: t; -*-

;; Usage (batch):
;;   emacs --batch -Q -l publish.el -f horimislime/publish   (make export)
;; Usage (interactive): load this file, then
;;   M-x horimislime/publish   (or M-x org-publish RET horimisli.me)
;;
;; Layout (paths relative to the repository root, where this file is):
;;   index.org, 404.org          -> out/index.html, out/404.html
;;   entry/index.org             -> out/entry/index.html (archive)
;;   entry/<slug>/content.org    -> out/entry/<slug>/index.html
;;   external/<slug>.org         -> (archive links to #+URL only)
;;   **/*.{png,jpg}              -> out/** (downsized to 1920px, needs ImageMagick)
;;   **/*.{css,js,gif,svg,txt..} -> out/** (copied as-is)
;;   (generated)                 -> out/{feed.xml,feed-internal.xml,sitemap.xml}
;;   templates/                  -> page markup

(require 'org)
(require 'ox-html)
(require 'ox-publish)
(require 'parse-time)
(require 'url-parse)
(require 'url-util)

(defconst horimislime/root
  (file-name-directory (or load-file-name buffer-file-name))
  "Repository root, where the site sources are.")

(defconst horimislime/site-url "https://horimisli.me")
(defconst horimislime/site-name "horimisli.me")
(defconst horimislime/out-dir (expand-file-name "out" horimislime/root))
(defconst horimislime/entry-dir (expand-file-name "entry" horimislime/root))
(defconst horimislime/external-dir (expand-file-name "external" horimislime/root)
  "Posts published on external sites (external/<slug>.org with #+URL).
Listed in the archive as external links; not published as pages.")

;;; Templates
;; Markup lives in templates/ (a small subset of Mustache):
;;   {{key}}             the value of KEY (inserted as-is: escape it beforehand)
;;   {{#key}}...{{/key}} the enclosed text once per item if KEY is a list of
;;                       alists (looking keys up in the item first), else once
;;                       if KEY is non-empty
;;   {{^key}}...{{/key}} the enclosed text if KEY is empty
;;   {{> file}}          another template
;; Inserted values are not scanned again, so {{...}} in an entry stays as is.

(defconst horimislime/template-dir (expand-file-name "templates" horimislime/root))

(defun horimislime/read-template (name)
  "Contents of template NAME, without its final newline."
  (with-temp-buffer
    (insert-file-contents (expand-file-name name horimislime/template-dir))
    (string-remove-suffix "\n" (buffer-string))))

(defconst horimislime/template-re
  (rx "{{"
      (or (seq (group (any "#^")) (group (+ (not (any "}")))) "}}"
               (group (*? anything))
               "{{/" (backref 2))
          (group (not (any "#^/>}")) (* (not (any "}")))))
      "}}")
  "{{#key}}...{{/key}} or {{^key}}...{{/key}} (groups 1-3), or {{key}} (group 4).")

(defun horimislime/render-string (template vars)
  "Render TEMPLATE (a string, partials already expanded) with VARS, an
alist of (KEY . VALUE)."
  (replace-regexp-in-string
   horimislime/template-re
   (lambda (m)
     (save-match-data
       (string-match horimislime/template-re m)
       (let ((value (cdr (assoc (or (match-string 2 m) (match-string 4 m)) vars))))
         (cond
          ((match-string 4 m) (or value ""))
          ((equal (match-string 1 m) "^")
           (if (member value '(nil "")) (horimislime/render-string (match-string 3 m) vars) ""))
          ((member value '(nil "")) "")
          ((and (consp value) (consp (car value)) (consp (caar value))) ; list of items
           (mapconcat (lambda (item)
                        (horimislime/render-string (match-string 3 m) (append item vars)))
                      value ""))
          (t (horimislime/render-string (match-string 3 m) vars))))))
   template nil t))

(defun horimislime/expand-partials (template)
  "Replace {{> file}} in TEMPLATE with the template FILE, recursively."
  (replace-regexp-in-string
   "{{> *\\([^} ]+\\) *}}"
   (lambda (m) (save-match-data
                 (horimislime/expand-partials
                  (horimislime/read-template (string-trim m "{{> *" " *}}")))))
   template nil t))

(defun horimislime/render (name vars)
  "Render template NAME with VARS (see `horimislime/render-string')."
  (horimislime/render-string
   (horimislime/expand-partials (horimislime/read-template name)) vars))

(defun horimislime/escape-attribute (s)
  "Escape plain text S for an HTML attribute value."
  (replace-regexp-in-string "\"" "&quot;" (org-html-encode-plain-text s) t t))

(defconst horimislime/css-version
  ;; Bust the cache (firebase.json serves CSS with max-age=604800).
  (with-temp-buffer
    (insert-file-contents (expand-file-name "assets/style.css" horimislime/root))
    (substring (secure-hash 'md5 (current-buffer)) 0 8)))

;;; Entries

(defun horimislime/parse-time (s)
  "Return the time of a DATE string such as \"2025-07-08 00:01\", read as JST."
  (let ((d (and s (parse-time-string s))))
    (when (nth 5 d)
      (encode-time (list (or (nth 0 d) 0) (or (nth 1 d) 0) (or (nth 2 d) 0)
                         (nth 3 d) (nth 4 d) (nth 5 d) nil nil (* 9 3600))))))

(defun horimislime/format-date (time &optional format)
  "Format TIME in JST with FORMAT (default \"%Y/%m/%d\")."
  (and time (format-time-string (or format "%Y/%m/%d") time (* 9 3600))))

(defconst horimislime/hidden-tags '("share" "blog")
  "Tags used for feeds only, not shown on pages.")

(defun horimislime/entries ()
  "List entries, newest first: entry/<slug>/content.org and external
posts in external/<slug>.org.
Each element is a plist (:slug :title :time :tags :url :category); :url
is set only for external posts, :category (#+CATEGORY) defaults to \"blog\"."
  (let (entries)
    (dolist (file (append
                   (file-expand-wildcards
                    (expand-file-name "*/content.org" horimislime/entry-dir))
                   (file-expand-wildcards
                    (expand-file-name "*.org" horimislime/external-dir))))
      (with-temp-buffer
        (insert-file-contents file)
        (delay-mode-hooks (org-mode))
        (let* ((kw (org-collect-keywords '("TITLE" "DATE" "TAGS" "URL" "CATEGORY" "DRAFT")))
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
                        :time (horimislime/parse-time date)
                        :tags tags
                        :url url
                        :category (or (cadr (assoc "CATEGORY" kw)) "blog"))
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

(defun horimislime/tag-vars (tags)
  "Template variables for TAGS, minus `horimislime/hidden-tags'."
  (let ((tags (seq-difference tags horimislime/hidden-tags)))
    `(("has-tags" . ,(and tags t))
      ("tags" . ,(mapcar (lambda (tag) `(("tag" . ,(org-html-encode-plain-text tag)))) tags)))))

(defun horimislime/rfc822-time (time)
  (let ((system-time-locale "C"))
    (format-time-string "%a, %d %b %Y %H:%M:%S GMT" time t)))

(defun horimislime/iso8601-time (time)
  (format-time-string "%Y-%m-%dT%H:%M:%S.%3NZ" time t))

(defun horimislime/entry-vars (e)
  "Template variables for entry E (see `horimislime/entries')."
  (let ((url (plist-get e :url))
        (time (plist-get e :time)))
    `(("slug" . ,(plist-get e :slug))
      ("title" . ,(org-html-encode-plain-text (plist-get e :title)))
      ("date" . ,(horimislime/format-date time))
      ("date-iso" . ,(horimislime/format-date time "%Y-%m-%d"))
      ("md" . ,(horimislime/format-date time "%m/%d"))
      ("url" . ,(format "%s/entry/%s/" horimislime/site-url (plist-get e :slug)))
      ("external-url" . ,url)
      ("external-site" . ,(and url (horimislime/external-site-name url)))
      ("pub-date" . ,(horimislime/rfc822-time time))
      ("lastmod" . ,(horimislime/iso8601-time time))
      ,@(horimislime/tag-vars (plist-get e :tags)))))

(defun horimislime/recent-entries-org (&optional n)
  "The N most recent entries as an org export block (the
{{{recent-entries(N)}}} macro)."
  (let ((n (if (and n (not (string-empty-p n))) (string-to-number n) 5)))
    (format "#+begin_export html\n%s\n#+end_export"
            (horimislime/render
             "entry-list.html"
             `(("entries" . ,(mapcar #'horimislime/entry-vars
                                     (seq-take (horimislime/entries) n))))))))

;;; Archives, feeds and sitemap
;; /entry/ lists every entry and /entry/<category>/ the entries of one
;; category, with tabs linking these pages (no JavaScript). Feeds: /feed.xml
;; (every entry, as the former Next.js site) and /entry/<category>/feed.xml.

(defconst horimislime/categories
  '(("blog" . "ブログ") ("diary" . "日記") ("photos" . "写真"))
  "(CATEGORY . LABEL) of the categories (#+CATEGORY, default \"blog\").")

(defun horimislime/in-category (category entries)
  "ENTRIES of CATEGORY, or all of them if CATEGORY is nil."
  (if category
      (seq-filter (lambda (e) (equal (plist-get e :category) category)) entries)
    entries))

(defun horimislime/archive-path (category)
  (if category (format "/entry/%s/" category) "/entry/"))

(defun horimislime/feed-path (category)
  (if category (format "/entry/%s/feed.xml" category) "/feed.xml"))

(defun horimislime/write-file (path content)
  "Write CONTENT to PATH (a site path such as \"/entry/\") in the output directory."
  (let ((file (expand-file-name (concat (substring path 1)
                                        (if (string-suffix-p "/" path) "index.html" ""))
                                horimislime/out-dir))
        (coding-system-for-write 'utf-8-unix))
    (make-directory (file-name-directory file) t)
    (with-temp-file file (insert content))
    (message "Wrote %s" path)))

(defun horimislime/by-year (entries)
  "ENTRIES (newest first) grouped by year, as template variables."
  (let (years)
    (dolist (e entries)
      (let ((year (horimislime/format-date (plist-get e :time) "%Y")))
        (if (equal year (cdr (assoc "year" (car years))))
            (push (horimislime/entry-vars e) (cdr (assoc "entries" (car years))))
          (push `(("year" . ,year) ("entries" . (,(horimislime/entry-vars e)))) years))))
    (mapcar (lambda (y) `(("year" . ,(cdr (assoc "year" y)))
                          ("entries" . ,(reverse (cdr (assoc "entries" y))))))
            (reverse years))))

(defun horimislime/write-archives ()
  "Write the archive pages: /entry/ and /entry/<category>/."
  (let ((entries (horimislime/entries))
        (pages (cons '(nil . "すべて") horimislime/categories)))
    (pcase-dolist (`(,category . ,label) pages)
      (horimislime/write-file
       (horimislime/archive-path category)
       (horimislime/render-layout
        (if category (format "%s - 記事一覧" label) "記事一覧")
        (horimislime/archive-path category)
        (horimislime/render
         "archive.html"
         `(("tabs" . ,(mapcar (pcase-lambda (`(,c . ,l))
                                `(("label" . ,l)
                                  ("href" . ,(horimislime/archive-path c))
                                  ("current" . ,(equal c category))))
                              pages))
           ("feed-url" . ,(horimislime/feed-path category))
           ("years" . ,(horimislime/by-year (horimislime/in-category category entries)))))
        nil nil
        (and category
             `(("feed-url" . ,(horimislime/feed-path category))
               ("feed-title" . ,(format "horimisli.me - %s" label)))))))))

(defun horimislime/write-feeds-and-sitemap ()
  "Write the feeds and sitemap.xml into the output directory."
  ;; External posts have no page on this site, so they are left out.
  (let* ((entries (horimislime/site-entries))
         ;; The newest entry, rather than the export time, so that exporting
         ;; unchanged entries gives the same files.
         (newest (lambda (es) (plist-get (car (or es entries)) :time)))
         (feed (lambda (category title entries &optional item-title)
                 (horimislime/write-file
                  (horimislime/feed-path category)
                  (horimislime/render
                   "feed.xml"
                   `(("feed-title" . ,title)
                     ("feed-link" . ,(if category
                                         (concat horimislime/site-url (horimislime/archive-path category))
                                       horimislime/site-url))
                     ("feed-url" . ,(concat horimislime/site-url (horimislime/feed-path category)))
                     ("updated" . ,(horimislime/rfc822-time (funcall newest entries)))
                     ("entries" . ,(mapcar (lambda (e)
                                             ;; CDATA: the title as is
                                             `(("title" . ,(if item-title (funcall item-title e) (plist-get e :title)))
                                               ,@(horimislime/entry-vars e)))
                                           (seq-take entries 10)))))))))
    (funcall feed nil horimislime/site-name entries)
    (pcase-dolist (`(,category . ,label) horimislime/categories)
      (funcall feed category (format "%s - %s" horimislime/site-name label)
               (horimislime/in-category category entries)))
    ;; Of the 10 newest entries, those tagged "share", with their tags.
    (horimislime/write-file
     "/feed-internal.xml"
     (horimislime/render
      "feed.xml"
      `(("feed-title" . ,horimislime/site-name)
        ("feed-link" . ,horimislime/site-url)
        ("feed-url" . ,(concat horimislime/site-url "/feed-internal.xml"))
        ("updated" . ,(horimislime/rfc822-time (funcall newest entries)))
        ("entries" . ,(mapcar (lambda (e)
                                `(("title" . ,(string-join
                                               (cons (plist-get e :title)
                                                     (mapcar (lambda (tag) (concat "#" tag))
                                                             (remove "share" (plist-get e :tags))))
                                               " "))
                                  ,@(horimislime/entry-vars e)))
                              (seq-filter (lambda (e) (member "share" (plist-get e :tags)))
                                          (seq-take entries 10)))))))
    (horimislime/write-file
     "/sitemap.xml"
     (horimislime/render
      "sitemap.xml"
      `(("updated" . ,(horimislime/iso8601-time (funcall newest entries)))
        ("archives" . ,(mapcar (pcase-lambda (`(,category . ,_))
                                 `(("url" . ,(concat horimislime/site-url (horimislime/archive-path category)))
                                   ("lastmod" . ,(horimislime/iso8601-time
                                                  (funcall newest (horimislime/in-category category entries))))))
                               horimislime/categories))
        ("entries" . ,(mapcar #'horimislime/entry-vars entries)))))))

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
  (let* ((rel (file-relative-name (plist-get info :input-file) horimislime/root))
         (dir (file-name-directory rel))
         (base (file-name-base rel)))
    (concat "/" (or dir "")
            (unless (member base '("index" "content")) (concat base ".html")))))

(defun horimislime/og-image (info)
  "Absolute URL of the page's OG image (#+IMAGE, relative to the entry
directory if not absolute), or of the profile image."
  (let ((image (plist-get info :og-image)))
    (cond
     ((or (null image) (string-empty-p image))
      (concat horimislime/site-url "/images/og_profile.jpg"))
     ((string-match-p "\\`https?://" image) image)
     ((string-prefix-p "/" image) (concat horimislime/site-url image))
     (t (concat horimislime/site-url (horimislime/page-path info)
                (string-remove-prefix "./" image))))))

(defun horimislime/template (contents info)
  "Return the whole page: CONTENTS in templates/entry.html (entries) or
templates/page.html, wrapped in templates/layout.html."
  (let* ((contents (string-trim-right contents "\n+"))
         (title-html (org-export-data (plist-get info :title) info))
         (title (org-trim (replace-regexp-in-string "<[^>]*>" "" title-html)))
         (time (horimislime/parse-time (org-export-data (plist-get info :date) info)))
         (body (if (plist-get info :entry-page)
                   (horimislime/render
                    "entry.html"
                    `(("title" . ,title-html)
                      ("date" . ,(horimislime/format-date time))
                      ("date-iso" . ,(horimislime/format-date time "%Y-%m-%d"))
                      ("content" . ,contents)
                      ,@(horimislime/tag-vars (plist-get info :entry-tags))))
                 (horimislime/render
                  "page.html"
                  `(("title" . ,(and (plist-get info :with-title) title-html))
                    ("content" . ,contents))))))
    (horimislime/render-layout title (horimislime/page-path info) body
                               (horimislime/og-image info)
                               (and (plist-get info :og-image) t))))

(defun horimislime/render-layout (title path body &optional image large-image vars)
  "Return the page at PATH with TITLE and BODY, wrapped in templates/layout.html.
IMAGE is the OG image URL (default: the profile image); LARGE-IMAGE selects a
large Twitter card. VARS are more template variables."
  (horimislime/render
   "layout.html"
   `(,@vars
     ("title" . ,title)
     ("og-title" . ,(horimislime/escape-attribute
                     (if (string-empty-p title) horimislime/site-name title)))
     ("url" . ,(concat horimislime/site-url path))
     ("image" . ,(horimislime/escape-attribute
                  (or image (concat horimislime/site-url "/images/og_profile.jpg"))))
     ("twitter-card" . ,(if large-image "summary_large_image" "summary"))
     ("css-version" . ,horimislime/css-version)
     ("body" . ,body))))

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
  :translate-alist '((template . horimislime/template)
                     (src-block . horimislime/src-block))
  :filters-alist '((:filter-link . horimislime/link-filter)
                   (:filter-paragraph . horimislime/paragraph-filter)))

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

(defvar horimislime--reference-seed nil
  "While publishing a file, its path relative to the root.")

(defun horimislime/new-reference (orig references)
  "Around `org-export-new-reference': derive the random ids Org gives to
elements (id=\"org1a2b3c4\") from the file and the number of ids so far, so
that the output does not depend on anything else using `random'."
  (when horimislime--reference-seed
    (random (format "%s:%d" horimislime--reference-seed (length references))))
  (funcall orig references))

(advice-add 'org-export-new-reference :around #'horimislime/new-reference)

(defun horimislime/publish-to-html (plist filename pub-dir)
  "Publish FILENAME with `horimislime-html'. content.org becomes index.html."
  ;; org-publish reuses the ids of the previous publishing, stored in its
  ;; cache (~/.org-timestamps/) by file name, for links between files, which
  ;; this site does not use. Drop them so that ids depend only on the file.
  (org-publish-cache-set-file-property (expand-file-name filename) :crossrefs nil)
  (let* ((horimislime--reference-seed (file-relative-name filename horimislime/root))
         (out (org-publish-org-to 'horimislime-html filename ".html" plist pub-dir)))
    (if (string= (file-name-nondirectory out) "content.html")
        (let ((dest (expand-file-name "index.html" (file-name-directory out))))
          (rename-file out dest t)
          dest)
      out)))

;;; Projects

(defconst horimislime/common-page-plist
  `(:base-extension "org"
    :publishing-function horimislime/publish-to-html
    ;; The page skeleton comes from templates/ (see `horimislime/template');
    ;; these affect the markup of the contents.
    :html-doctype "html5"
    :html-html5-fancy t
    :html-container "section"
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

(defconst horimislime/non-source-re
  (rx bos (or "out/" "posts/" "public/" "templates/" ".git/" ".github/" ".claude/"))
  "Directories under the root that hold no files to publish.")

(setq org-publish-project-alist
      `(("horimisli.me-pages"
         ;; index.org and 404.org at the root, and the archive.
         :base-directory ,horimislime/root
         :publishing-directory ,horimislime/out-dir
         :recursive nil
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
         :base-directory ,horimislime/root
         :publishing-directory ,horimislime/out-dir
         :base-extension "png\\|jpe?g"
         :exclude ,horimislime/non-source-re
         :recursive t
         :publishing-function horimislime/publish-image)
        ("horimisli.me-static"
         ;; Including favicon.png (via -images), keybase.txt and .well-known/.
         :base-directory ,horimislime/root
         :publishing-directory ,horimislime/out-dir
         :base-extension "css\\|js\\|gif\\|svg\\|webp\\|ico\\|txt"
         :exclude ,horimislime/non-source-re
         :recursive t
         :publishing-function org-publish-attachment)
        ("horimisli.me" :components ("horimisli.me-entries"
                                     "horimisli.me-pages"
                                     "horimisli.me-images"
                                     "horimisli.me-static"))))

(defun horimislime/publish (&optional force)
  "Publish the whole site. With FORCE (or in batch), ignore the timestamp cache."
  (interactive "P")
  (let ((org-publish-use-timestamps-flag (not (or force noninteractive)))
        (org-html-prefer-user-labels t)
        (org-export-allow-bind-keywords nil)
        (make-backup-files nil))
    (org-publish "horimisli.me" t)
    (horimislime/write-archives)
    (horimislime/write-feeds-and-sitemap)))

;;; publish.el ends here
