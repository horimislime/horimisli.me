;;; site-generator.el --- Generate the site in out/ as static HTML -*- lexical-binding: t; -*-

;; Usage (batch):
;;   emacs --batch -Q -l site-generator.el -f horimisli.me/publish   (make export)
;; Usage (interactive): load this file, then
;;   M-x horimisli.me/publish   (or M-x org-publish RET horimisli.me)
;;
;; Layout (paths relative to the repository root, where this file is):
;;   index.org, 404.org          -> out/index.html, out/404.html
;;   entry/<slug>/content.org    -> out/entry/<slug>/index.html
;;   external/<slug>.org         -> (archive links to #+URL only)
;;   **/*.{png,jpg,css,js,gif..} -> out/** (copied as-is; images are downsized
;;                                  beforehand, see `horimisli.me/optimize-images')
;;   (generated)                 -> out/entry/ (archive), out/feed.xml, out/sitemap.xml
;;   templates/                  -> page markup

(require 'org)
(require 'ox-html)
(require 'ox-publish)
(require 'parse-time)
(require 'url-parse)
(require 'url-util)

(defconst horimisli.me/root
  (file-name-directory (or load-file-name buffer-file-name))
  "Repository root, where the site sources are.")

(defconst horimisli.me/site-url "https://horimisli.me")
(defconst horimisli.me/site-name "horimisli.me")
(defconst horimisli.me/out-dir (expand-file-name "out" horimisli.me/root))
(defconst horimisli.me/entry-dir (expand-file-name "entry" horimisli.me/root))
(defconst horimisli.me/external-dir (expand-file-name "external" horimisli.me/root)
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

(defconst horimisli.me/template-dir (expand-file-name "templates" horimisli.me/root))

(defun horimisli.me/read-template (name)
  "Contents of template NAME, without its final newline."
  (with-temp-buffer
    (insert-file-contents (expand-file-name name horimisli.me/template-dir))
    (string-remove-suffix "\n" (buffer-string))))

(defconst horimisli.me/template-re
  (rx "{{"
      (or (seq (group (any "#^")) (group (+ (not (any "}")))) "}}"
               (group (*? anything))
               "{{/" (backref 2))
          (group (not (any "#^/>}")) (* (not (any "}")))))
      "}}")
  "{{#key}}...{{/key}} or {{^key}}...{{/key}} (groups 1-3), or {{key}} (group 4).")

(defun horimisli.me/render-string (template vars)
  "Render TEMPLATE (a string, partials already expanded) with VARS, an
alist of (KEY . VALUE)."
  (replace-regexp-in-string
   horimisli.me/template-re
   (lambda (m)
     (save-match-data
       (string-match horimisli.me/template-re m)
       (let ((value (cdr (assoc (or (match-string 2 m) (match-string 4 m)) vars))))
         (cond
          ((match-string 4 m) (or value ""))
          ((equal (match-string 1 m) "^")
           (if (member value '(nil "")) (horimisli.me/render-string (match-string 3 m) vars) ""))
          ((member value '(nil "")) "")
          ((and (consp value) (consp (car value)) (consp (caar value))) ; list of items
           (mapconcat (lambda (item)
                        (horimisli.me/render-string (match-string 3 m) (append item vars)))
                      value ""))
          (t (horimisli.me/render-string (match-string 3 m) vars))))))
   template nil t))

(defun horimisli.me/expand-partials (template)
  "Replace {{> file}} in TEMPLATE with the template FILE, recursively."
  (replace-regexp-in-string
   "{{> *\\([^} ]+\\) *}}"
   (lambda (m) (save-match-data
                 (horimisli.me/expand-partials
                  (horimisli.me/read-template (string-trim m "{{> *" " *}}")))))
   template nil t))

(defun horimisli.me/render (name vars)
  "Render template NAME with VARS (see `horimisli.me/render-string')."
  (horimisli.me/render-string
   (horimisli.me/expand-partials (horimisli.me/read-template name)) vars))

(defun horimisli.me/escape-attribute (s)
  "Escape plain text S for an HTML attribute value."
  (replace-regexp-in-string "\"" "&quot;" (org-html-encode-plain-text s) t t))

(defconst horimisli.me/css-version
  ;; Bust the cache (firebase.json serves CSS with max-age=604800).
  (with-temp-buffer
    (insert-file-contents (expand-file-name "assets/style.css" horimisli.me/root))
    (substring (secure-hash 'md5 (current-buffer)) 0 8)))

;;; Entries

(defun horimisli.me/parse-time (s)
  "Return the time of a DATE string such as \"2025-07-08 00:01\", read as JST."
  (let ((d (and s (parse-time-string s))))
    (when (nth 5 d)
      (encode-time (list (or (nth 0 d) 0) (or (nth 1 d) 0) (or (nth 2 d) 0)
                         (nth 3 d) (nth 4 d) (nth 5 d) nil nil (* 9 3600))))))

(defun horimisli.me/format-date (time &optional format)
  "Format TIME in JST with FORMAT (default \"%Y/%m/%d\")."
  (and time (format-time-string (or format "%Y/%m/%d") time (* 9 3600))))

(defconst horimisli.me/hidden-tags '("share" "blog")
  "Tags not shown on pages.")

(defun horimisli.me/entries ()
  "List entries, newest first: entry/<slug>/content.org and external
posts in external/<slug>.org.
Each element is a plist (:slug :title :time :tags :url :category); :url
is set only for external posts, :category (#+CATEGORY) defaults to \"blog\"."
  (let (entries)
    (dolist (file (append
                   (file-expand-wildcards
                    (expand-file-name "*/content.org" horimisli.me/entry-dir))
                   (file-expand-wildcards
                    (expand-file-name "*.org" horimisli.me/external-dir))))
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
                        :time (horimisli.me/parse-time date)
                        :tags tags
                        :url url
                        :category (or (cadr (assoc "CATEGORY" kw)) "blog"))
                  entries)))))
    (sort entries (lambda (a b) (time-less-p (or (plist-get b :time) 0)
                                             (or (plist-get a :time) 0))))))

(defun horimisli.me/site-entries ()
  "Entries published on this site, i.e. excluding external posts."
  (seq-remove (lambda (e) (plist-get e :url)) (horimisli.me/entries)))

(defun horimisli.me/external-site-name (url)
  "Short name of the site an external post URL points to."
  (cond ((string-match-p "\\`https://[^/]*hatenablog\\|\\`https://[^/]*hateblo\\.jp" url) "hatena")
        ((string-match-p "\\`https://qiita\\.com/" url) "qiita")
        (t (url-host (url-generic-parse-url url)))))

(defun horimisli.me/tag-vars (tags)
  "Template variables for TAGS, minus `horimisli.me/hidden-tags'."
  (let ((tags (seq-difference tags horimisli.me/hidden-tags)))
    `(("has-tags" . ,(and tags t))
      ("tags" . ,(mapcar (lambda (tag) `(("tag" . ,(org-html-encode-plain-text tag)))) tags)))))

(defun horimisli.me/rfc822-time (time)
  (let ((system-time-locale "C"))
    (format-time-string "%a, %d %b %Y %H:%M:%S GMT" time t)))

(defun horimisli.me/iso8601-time (time)
  (format-time-string "%Y-%m-%dT%H:%M:%S.%3NZ" time t))

(defun horimisli.me/entry-vars (e)
  "Template variables for entry E (see `horimisli.me/entries')."
  (let ((url (plist-get e :url))
        (time (plist-get e :time)))
    `(("slug" . ,(plist-get e :slug))
      ("title" . ,(org-html-encode-plain-text (plist-get e :title)))
      ("date" . ,(horimisli.me/format-date time))
      ("date-iso" . ,(horimisli.me/format-date time "%Y-%m-%d"))
      ("md" . ,(horimisli.me/format-date time "%m/%d"))
      ("url" . ,(format "%s/entry/%s/" horimisli.me/site-url (plist-get e :slug)))
      ("external-url" . ,url)
      ("external-site" . ,(and url (horimisli.me/external-site-name url)))
      ("pub-date" . ,(horimisli.me/rfc822-time time))
      ("lastmod" . ,(horimisli.me/iso8601-time time))
      ,@(horimisli.me/tag-vars (plist-get e :tags)))))

(defun horimisli.me/recent-entries-org (&optional n)
  "The N most recent entries as an org export block (the
{{{recent-entries(N)}}} macro)."
  (let ((n (if (and n (not (string-empty-p n))) (string-to-number n) 5)))
    (format "#+begin_export html\n%s\n#+end_export"
            (horimisli.me/render
             "entry-list.html"
             `(("entries" . ,(mapcar #'horimisli.me/entry-vars
                                     (seq-take (horimisli.me/entries) n))))))))

;;; Archives, feeds and sitemap
;; /entry/ lists every entry and /entry/<category>/ the entries of one
;; category, with tabs linking these pages (no JavaScript). Feeds: /feed.xml
;; (every entry, as the former Next.js site) and /entry/<category>/feed.xml.

(defconst horimisli.me/categories
  '(;; Hidden for now: uncomment to bring back the tab, /entry/<category>/
    ;; and /entry/<category>/feed.xml of a category.
    ;; ("blog" . "ブログ") ("diary" . "日記") ("photos" . "写真")
    )
  "(CATEGORY . LABEL) of the categories (#+CATEGORY, default \"blog\").")

(defun horimisli.me/in-category (category entries)
  "ENTRIES of CATEGORY, or all of them if CATEGORY is nil."
  (if category
      (seq-filter (lambda (e) (equal (plist-get e :category) category)) entries)
    entries))

(defun horimisli.me/archive-path (category)
  (if category (format "/entry/%s/" category) "/entry/"))

(defun horimisli.me/feed-path (category)
  (if category (format "/entry/%s/feed.xml" category) "/feed.xml"))

(defun horimisli.me/write-file (path content)
  "Write CONTENT to PATH (a site path such as \"/entry/\") in the output directory."
  (let ((file (expand-file-name (concat (substring path 1)
                                        (if (string-suffix-p "/" path) "index.html" ""))
                                horimisli.me/out-dir))
        (coding-system-for-write 'utf-8-unix))
    (make-directory (file-name-directory file) t)
    (with-temp-file file (insert content))
    (message "Wrote %s" path)))

(defun horimisli.me/by-year (entries)
  "ENTRIES (newest first) grouped by year, as template variables."
  (let (years)
    (dolist (e entries)
      (let ((year (horimisli.me/format-date (plist-get e :time) "%Y")))
        (if (equal year (cdr (assoc "year" (car years))))
            (push (horimisli.me/entry-vars e) (cdr (assoc "entries" (car years))))
          (push `(("year" . ,year) ("entries" . (,(horimisli.me/entry-vars e)))) years))))
    (mapcar (lambda (y) `(("year" . ,(cdr (assoc "year" y)))
                          ("entries" . ,(reverse (cdr (assoc "entries" y))))))
            (reverse years))))

(defun horimisli.me/write-archives ()
  "Write the archive pages: /entry/ and /entry/<category>/."
  (let ((entries (horimisli.me/entries))
        (pages (cons '(nil . "すべて") horimisli.me/categories)))
    (pcase-dolist (`(,category . ,label) pages)
      (horimisli.me/write-file
       (horimisli.me/archive-path category)
       (horimisli.me/render-layout
        (if category (format "%s - 記事一覧" label) "記事一覧")
        (horimisli.me/archive-path category)
        (horimisli.me/render
         "archive.html"
         `(("tabs" . ,(mapcar (pcase-lambda (`(,c . ,l))
                                `(("label" . ,l)
                                  ("href" . ,(horimisli.me/archive-path c))
                                  ("current" . ,(equal c category))))
                              pages))
           ("feed-url" . ,(horimisli.me/feed-path category))
           ("years" . ,(horimisli.me/by-year (horimisli.me/in-category category entries)))))
        nil nil
        (and category
             `(("feed-url" . ,(horimisli.me/feed-path category))
               ("feed-title" . ,(format "horimisli.me - %s" label)))))))))

(defun horimisli.me/write-feeds-and-sitemap ()
  "Write the feeds and sitemap.xml into the output directory."
  ;; External posts have no page on this site, so they are left out.
  (let* ((entries (horimisli.me/site-entries))
         ;; The newest entry, rather than the export time, so that exporting
         ;; unchanged entries gives the same files.
         (newest (lambda (es) (plist-get (car (or es entries)) :time)))
         (feed (lambda (category title entries &optional item-title)
                 (horimisli.me/write-file
                  (horimisli.me/feed-path category)
                  (horimisli.me/render
                   "feed.xml"
                   `(("feed-title" . ,title)
                     ("feed-link" . ,(if category
                                         (concat horimisli.me/site-url (horimisli.me/archive-path category))
                                       horimisli.me/site-url))
                     ("feed-url" . ,(concat horimisli.me/site-url (horimisli.me/feed-path category)))
                     ("updated" . ,(horimisli.me/rfc822-time (funcall newest entries)))
                     ("entries" . ,(mapcar (lambda (e)
                                             ;; CDATA: the title as is
                                             `(("title" . ,(if item-title (funcall item-title e) (plist-get e :title)))
                                               ,@(horimisli.me/entry-vars e)))
                                           (seq-take entries 10)))))))))
    (funcall feed nil horimisli.me/site-name entries)
    (pcase-dolist (`(,category . ,label) horimisli.me/categories)
      (funcall feed category (format "%s - %s" horimisli.me/site-name label)
               (horimisli.me/in-category category entries)))
    (horimisli.me/write-file
     "/sitemap.xml"
     (horimisli.me/render
      "sitemap.xml"
      `(("updated" . ,(horimisli.me/iso8601-time (funcall newest entries)))
        ("archives" . ,(mapcar (pcase-lambda (`(,category . ,_))
                                 `(("url" . ,(concat horimisli.me/site-url (horimisli.me/archive-path category)))
                                   ("lastmod" . ,(horimisli.me/iso8601-time
                                                  (funcall newest (horimisli.me/in-category category entries))))))
                               horimisli.me/categories))
        ("entries" . ,(mapcar #'horimisli.me/entry-vars entries)))))))

;;; Links

;; [[site:/entry/foo/][Title]] -> <a href="/entry/foo/">Title</a>
;; Plain [[/entry/foo/]] would be treated as a local file link (file:///...).
(org-link-set-parameters
 "site"
 :follow (lambda (path _) (browse-url (concat horimisli.me/site-url path)))
 :export (lambda (path desc backend _info)
           (when (org-export-derived-backend-p backend 'html)
             (format "<a href=\"%s\">%s</a>"
                     (url-encode-url path) (or desc path)))))

(defun horimisli.me/link-filter (text _backend _info)
  "Make links to this site relative; open other external links in a new tab.
Images without an explicit alt get an empty one instead of their file name."
  (let ((self (concat "\\`<a href=\"" (regexp-quote horimisli.me/site-url) "/?")))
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

(defun horimisli.me/page-path (info)
  "Site path of the page being exported, e.g. \"/\" or \"/entry/foo/\"."
  (let* ((rel (file-relative-name (plist-get info :input-file) horimisli.me/root))
         (dir (file-name-directory rel))
         (base (file-name-base rel)))
    (concat "/" (or dir "")
            (unless (member base '("index" "content")) (concat base ".html")))))

(defun horimisli.me/og-image (info)
  "Absolute URL of the page's OG image (#+IMAGE, relative to the entry
directory if not absolute), or of the profile image."
  (let ((image (plist-get info :og-image)))
    (cond
     ((or (null image) (string-empty-p image))
      (concat horimisli.me/site-url "/images/og_profile.jpg"))
     ((string-match-p "\\`https?://" image) image)
     ((string-prefix-p "/" image) (concat horimisli.me/site-url image))
     (t (concat horimisli.me/site-url (horimisli.me/page-path info)
                (string-remove-prefix "./" image))))))

(defun horimisli.me/template (contents info)
  "Return the whole page: CONTENTS in templates/entry.html (entries) or
templates/page.html, wrapped in templates/layout.html."
  (let* ((contents (string-trim-right contents "\n+"))
         (title-html (org-export-data (plist-get info :title) info))
         (title (org-trim (replace-regexp-in-string "<[^>]*>" "" title-html)))
         (time (horimisli.me/parse-time (org-export-data (plist-get info :date) info)))
         (body (if (plist-get info :entry-page)
                   (horimisli.me/render
                    "entry.html"
                    `(("title" . ,title-html)
                      ("date" . ,(horimisli.me/format-date time))
                      ("date-iso" . ,(horimisli.me/format-date time "%Y-%m-%d"))
                      ("content" . ,contents)
                      ,@(horimisli.me/tag-vars (plist-get info :entry-tags))))
                 (horimisli.me/render
                  "page.html"
                  `(("title" . ,(and (plist-get info :with-title) title-html))
                    ("content" . ,contents))))))
    (horimisli.me/render-layout title (horimisli.me/page-path info) body
                               (horimisli.me/og-image info)
                               (and (plist-get info :og-image) t))))

(defun horimisli.me/render-layout (title path body &optional image large-image vars)
  "Return the page at PATH with TITLE and BODY, wrapped in templates/layout.html.
IMAGE is the OG image URL (default: the profile image); LARGE-IMAGE selects a
large Twitter card. VARS are more template variables."
  (horimisli.me/render
   "layout.html"
   `(,@vars
     ("title" . ,title)
     ("og-title" . ,(horimisli.me/escape-attribute
                     (if (string-empty-p title) horimisli.me/site-name title)))
     ("url" . ,(concat horimisli.me/site-url path))
     ("image" . ,(horimisli.me/escape-attribute
                  (or image (concat horimisli.me/site-url "/images/og_profile.jpg"))))
     ("twitter-card" . ,(if large-image "summary_large_image" "summary"))
     ("css-version" . ,horimisli.me/css-version)
     ("body" . ,body))))

(defun horimisli.me/src-block (src-block _contents info)
  "Export a source block as <pre><code class=\"language-LANG\">, highlighted
in the browser by Prism.js. Emacs in batch mode has neither htmlize nor
major modes for most languages, so highlighting is not done at export time."
  (let ((lang (org-element-property :language src-block))
        (code (org-html-encode-plain-text
               (string-trim-right (org-export-format-code-default src-block info)))))
    (if lang
        (format "<pre><code class=\"language-%s\">%s</code></pre>" lang code)
      (format "<pre><code>%s</code></pre>" code))))

(defun horimisli.me/paragraph-filter (text _backend _info)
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

(org-export-define-derived-backend 'horimisli.me-html 'html
  :options-alist '((:og-image "IMAGE" nil nil t)
                   (:entry-tags "TAGS" nil nil split))
  :translate-alist '((template . horimisli.me/template)
                     (src-block . horimisli.me/src-block))
  :filters-alist '((:filter-link . horimisli.me/link-filter)
                   (:filter-paragraph . horimisli.me/paragraph-filter)))

;;; Images

(defconst horimisli.me/image-max-size 1920
  "Images whose long side exceeds this (px) are downsized in entry/.
The content column is about 900px wide, so this is enough for 2x displays.")

(defconst horimisli.me/image-jpeg-quality 85)

(defun horimisli.me/imagemagick (&rest args)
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

(defconst horimisli.me/image-re "\\.\\(png\\|jpe?g\\)\\'"
  "Images downsized by `horimisli.me/optimize-image'. GIFs (possibly
animated) are left as they are.")

(defun horimisli.me/optimize-image (file out)
  "Write image FILE to OUT (possibly FILE itself), downsized to
`horimisli.me/image-max-size' if larger. Smaller images are copied as-is to
avoid re-encoding them. Return non-nil if FILE was downsized."
  (let ((size (mapcar #'string-to-number
                      (split-string (horimisli.me/imagemagick
                                     "identify" "-format" "%w %h"
                                     (concat file "[0]"))))))
    (if (<= (apply #'max size) horimisli.me/image-max-size)
        (progn (unless (file-equal-p file out) (copy-file file out t t))
               nil)
      (horimisli.me/imagemagick
       file
       "-auto-orient"
       ;; Drop EXIF (location etc.) but keep the color profile.
       "+profile" "!icc,*"
       "-resize" (format "%dx%d>" horimisli.me/image-max-size horimisli.me/image-max-size)
       "-quality" (number-to-string horimisli.me/image-jpeg-quality)
       ;; No timestamps in PNGs, so that the output is reproducible.
       "-define" "png:exclude-chunk=date,time"
       out)
      t)))

(defun horimisli.me/optimize-images ()
  "Downsize the images in entry/ larger than `horimisli.me/image-max-size'
in place (`make optimize-images'). Images are published as-is, so that
building the site needs no ImageMagick; `horimisli.me/export-note' does the
same for the images of a note."
  (interactive)
  (let ((count 0))
    (dolist (file (directory-files-recursively horimisli.me/entry-dir horimisli.me/image-re))
      (when (horimisli.me/optimize-image file file)
        (setq count (1+ count))
        (message "Downsized %s" (file-relative-name file horimisli.me/root))))
    (message "Downsized %d image(s)" count)))

(defvar horimisli.me--reference-seed nil
  "While publishing a file, its path relative to the root.")

(defun horimisli.me/new-reference (orig references)
  "Around `org-export-new-reference': derive the random ids Org gives to
elements (id=\"org1a2b3c4\") from the file and the number of ids so far, so
that the output does not depend on anything else using `random'."
  (when horimisli.me--reference-seed
    (random (format "%s:%d" horimisli.me--reference-seed (length references))))
  (funcall orig references))

(advice-add 'org-export-new-reference :around #'horimisli.me/new-reference)

(defun horimisli.me/publish-to-html (plist filename pub-dir)
  "Publish FILENAME with `horimisli.me-html'. content.org becomes index.html."
  ;; org-publish reuses the ids of the previous publishing, stored in its
  ;; cache (~/.org-timestamps/) by file name, for links between files, which
  ;; this site does not use. Drop them so that ids depend only on the file.
  (org-publish-cache-set-file-property (expand-file-name filename) :crossrefs nil)
  (let* ((horimisli.me--reference-seed (file-relative-name filename horimisli.me/root))
         (out (org-publish-org-to 'horimisli.me-html filename ".html" plist pub-dir)))
    (if (string= (file-name-nondirectory out) "content.html")
        (let ((dest (expand-file-name "index.html" (file-name-directory out))))
          (rename-file out dest t)
          dest)
      out)))

;;; Projects

(defconst horimisli.me/common-page-plist
  `(:base-extension "org"
    :publishing-function horimisli.me/publish-to-html
    ;; The page skeleton comes from templates/ (see `horimisli.me/template');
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

(defconst horimisli.me/non-source-re
  (rx bos (or "out/" "posts/" "public/" "templates/" ".git/" ".github/" ".claude/" ".org-timestamps/"))
  "Directories under the root that hold no files to publish.")

(setq org-publish-project-alist
      `(("horimisli.me-pages"
         ;; index.org and 404.org at the root.
         :base-directory ,horimisli.me/root
         :publishing-directory ,horimisli.me/out-dir
         :recursive nil
         ,@horimisli.me/common-page-plist)
        ("horimisli.me-entries"
         :base-directory ,horimisli.me/entry-dir
         :publishing-directory ,(expand-file-name "entry" horimisli.me/out-dir)
         :exclude "\\`index\\.org\\'"
         :recursive t
         :entry-page t
         ,@horimisli.me/common-page-plist)
        ("horimisli.me-static"
         ;; Images (already downsized), favicon.png, keybase.txt, .well-known/ etc.
         :base-directory ,horimisli.me/root
         :publishing-directory ,horimisli.me/out-dir
         :base-extension "png\\|jpe?g\\|css\\|js\\|gif\\|svg\\|webp\\|ico\\|txt"
         :exclude ,horimisli.me/non-source-re
         :recursive t
         :publishing-function org-publish-attachment)
        ("horimisli.me" :components ("horimisli.me-entries"
                                     "horimisli.me-pages"
                                     "horimisli.me-static"))))

;;; Publishing
;; Incremental: org-publish's timestamp cache (in .org-timestamps/) skips
;; files unchanged since the last publishing. Everything is published again
;; when a file every page depends on changed, and the top page always is
;; (it lists the latest entries). Archives, feeds and the sitemap are cheap
;; and always written.

(defconst horimisli.me/stamp-file
  (expand-file-name ".org-timestamps/last-publish" horimisli.me/root)
  "Touched after each publishing; files newer than it changed since.")

(defun horimisli.me/site-wide-files ()
  "Files every page depends on."
  (append (list (expand-file-name "site-generator.el" horimisli.me/root)
                (expand-file-name "assets/style.css" horimisli.me/root))
          (directory-files horimisli.me/template-dir t "\\`[^.]")))

(defun horimisli.me/needs-full-publish-p ()
  "Non-nil when nothing was published yet or a site-wide file changed."
  (or (not (file-exists-p horimisli.me/stamp-file))
      (not (file-exists-p (expand-file-name "index.html" horimisli.me/out-dir)))
      (seq-some (lambda (f) (file-newer-than-file-p f horimisli.me/stamp-file))
                (horimisli.me/site-wide-files))))

(defun horimisli.me/remove-stale-outputs ()
  "Delete out/entry/<slug>/ files whose source is gone, since org-publish
never deletes outputs. index.html stays when content.org exists."
  (dolist (dir (directory-files (expand-file-name "entry" horimisli.me/out-dir) t "\\`[^.]"))
    (let ((slug (file-name-nondirectory dir))
          (src (expand-file-name (file-name-nondirectory dir) horimisli.me/entry-dir)))
      (when (and (file-directory-p dir)
                 (not (assoc slug horimisli.me/categories)))
        (if (not (file-exists-p (expand-file-name "content.org" src)))
            (progn (delete-directory dir t) (message "Removed out/entry/%s/" slug))
          (dolist (f (directory-files dir nil "\\`[^.]"))
            (unless (or (equal f "index.html") (file-exists-p (expand-file-name f src)))
              (delete-file (expand-file-name f dir))
              (message "Removed out/entry/%s/%s" slug f))))))))

(defun horimisli.me/publish (&optional force)
  "Publish the site to out/, only what changed since the last publishing
unless FORCE (\\[universal-argument]) or a site-wide file changed (see
`horimisli.me/needs-full-publish-p')."
  (interactive "P")
  (let* ((force (or force (horimisli.me/needs-full-publish-p)))
         (org-publish-use-timestamps-flag (not force))
         (org-publish-timestamp-directory
          (file-name-as-directory (expand-file-name ".org-timestamps" horimisli.me/root)))
         (org-html-prefer-user-labels t)
         (org-export-allow-bind-keywords nil)
         (make-backup-files nil))
    (message (if force "Publishing everything" "Publishing changed files"))
    (org-publish "horimisli.me" force)
    (unless force
      (let ((org-publish-use-timestamps-flag nil))
        (org-publish-file (expand-file-name "index.org" horimisli.me/root))))
    (when (file-directory-p (expand-file-name "entry" horimisli.me/out-dir))
      (horimisli.me/remove-stale-outputs))
    (horimisli.me/write-archives)
    (horimisli.me/write-feeds-and-sitemap)
    (make-directory (file-name-directory horimisli.me/stamp-file) t)
    (with-temp-file horimisli.me/stamp-file)))

(defun horimisli.me/publish-all ()
  "Publish the whole site to out/, ignoring the timestamp cache."
  (interactive)
  (horimisli.me/publish t))

;;; site-generator.el ends here
