;;; site-generator.el --- Generate the site in out/ as static HTML -*- lexical-binding: t; -*-

;; Usage (batch):
;;   emacs --batch -Q -l site-generator.el -f horimisli.me/publish   (make export)
;; Usage (interactive): load this file, then
;;   M-x horimisli.me/publish   (or M-x org-publish RET horimisli.me)
;;
;; Layout (paths relative to the repository root, where this file is):
;;   index.org, 404.org          -> out/index.html, out/404.html
;;   entry/<slug>/content.org    -> out/entry/<slug>/index.html
;;     with #+URL (external post) -> (archive link to #+URL only)
;;   **/*.{png,jpg,css,js,gif..} -> out/** (copied as-is; images are downsized
;;                                  beforehand, see `horimisli.me/optimize-images')
;;   (generated)                 -> out/entry/ (archive), out/feed.xml, out/sitemap.xml
;;                                  out/entry/<slug>/og-card.png (og-image.el)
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
(defconst horimisli.me/repository-url "https://github.com/horimislime/horimisli.me")
(defconst horimisli.me/out-dir (expand-file-name "out" horimisli.me/root))
(defconst horimisli.me/entry-dir (expand-file-name "entry" horimisli.me/root))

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
  "List entries (entry/<slug>/content.org), newest first.
Each element is a plist (:slug :title :time :tags :url :category); :url
is set only for external posts, :category (#+CATEGORY) defaults to \"blog\"."
  (let (entries)
    (dolist (file (file-expand-wildcards
                   (expand-file-name "*/content.org" horimisli.me/entry-dir)))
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
            (push (list :slug (file-name-nondirectory
                               (directory-file-name (file-name-directory file)))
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

(defun horimisli.me/history-url (info)
  "URL of the history on GitHub of the file being exported.
Nil if it is not in entry/, i.e. when previewing a note."
  (let ((file (plist-get info :input-file)))
    (when (file-in-directory-p file horimisli.me/entry-dir)
      (concat horimisli.me/repository-url "/commits/main/"
              (url-encode-url (file-relative-name file horimisli.me/root))))))

(defconst horimisli.me/default-og-image
  (concat horimisli.me/site-url "/images/og_profile.jpg")
  "OG image of the pages other than entries: the profile image.")

(defconst horimisli.me/og-card-name "og-card.png"
  "File name of the OG image generated for entries without #+IMAGE.")

(defun horimisli.me/og-card-url (path)
  "Absolute URL of the OG image generated for the entry at PATH.
It changes with the image: images are cached for a week (firebase.json), and
so is a 404 for one requested before it was deployed."
  (let ((file (expand-file-name (concat "." path horimisli.me/og-card-name)
                                horimisli.me/out-dir)))
    (concat horimisli.me/site-url path horimisli.me/og-card-name
            ;; There is no file when previewing a note.
            (when (file-exists-p file)
              (with-temp-buffer
                (set-buffer-multibyte nil)
                (insert-file-contents-literally file)
                (concat "?v=" (substring (secure-hash 'md5 (current-buffer)) 0 8)))))))

(defun horimisli.me/commit-sha ()
  "Short SHA of the latest commit of the repository, nil if unavailable."
  (with-temp-buffer
    (let ((default-directory horimisli.me/root))
      (when (eql 0 (ignore-errors
                     (call-process "git" nil '(t nil) nil
                                   "rev-parse" "--short=8" "HEAD")))
        (string-trim (buffer-string))))))

(defvar horimisli.me--build-version nil
  "`horimisli.me/commit-sha' while publishing, nil otherwise (previews).")

(defun horimisli.me/versioned-url (url)
  "Append the commit being published to URL, an image of this site.
Images are cached for a week (firebase.json): this makes caches fetch them
again after each deploy."
  (if horimisli.me--build-version
      (concat url "?v=" horimisli.me--build-version)
    url))

(defun horimisli.me/og-image (info)
  "Absolute URL of the page's OG image (#+IMAGE, relative to the entry
directory if not absolute), else the one generated for the entry (see
`horimisli.me/update-og-card'), or `horimisli.me/default-og-image'.
The #+IMAGE ones on this site get `horimisli.me/versioned-url'."
  (let ((image (plist-get info :og-image)))
    (cond
     ((or (null image) (string-empty-p image))
      (if (plist-get info :entry-page)
          (horimisli.me/og-card-url (horimisli.me/page-path info))
        horimisli.me/default-og-image))
     ((string-match-p "\\`https?://" image) image)
     ((string-prefix-p "/" image)
      (horimisli.me/versioned-url (concat horimisli.me/site-url image)))
     (t (horimisli.me/versioned-url
         (concat horimisli.me/site-url (horimisli.me/page-path info)
                 (string-remove-prefix "./" image)))))))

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
                      ("history-url" . ,(horimisli.me/history-url info))
                      ("content" . ,contents)
                      ,@(horimisli.me/tag-vars (plist-get info :entry-tags))))
                 (horimisli.me/render
                  "page.html"
                  `(("title" . ,(and (plist-get info :with-title) title-html))
                    ("content" . ,contents))))))
    (horimisli.me/render-layout title (horimisli.me/page-path info) body
                               (horimisli.me/og-image info)
                               (plist-get info :entry-page))))

(defun horimisli.me/render-layout (title path body &optional image large-image vars)
  "Return the page at PATH with TITLE and BODY, wrapped in templates/layout.html.
IMAGE is the OG image URL (default: `horimisli.me/default-og-image');
LARGE-IMAGE selects a large Twitter card. VARS are more template variables."
  (horimisli.me/render
   "layout.html"
   `(,@vars
     ("title" . ,title)
     ("og-title" . ,(horimisli.me/escape-attribute
                     (if (string-empty-p title) horimisli.me/site-name title)))
     ("url" . ,(concat horimisli.me/site-url path))
     ("image" . ,(horimisli.me/escape-attribute
                  (or image horimisli.me/default-og-image)))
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
                   (:filter-paragraph . horimisli.me/paragraph-filter))
  :menu-entry
  '(?h "Export to horimisli.me"
       ((?p "Preview the entry in a browser"
            (lambda (_a _s _v _b) (horimisli.me/preview-note)))
        (?e "Export the note to the repository and build"
            (lambda (_a _s _v _b) (horimisli.me/export-note))))))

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

(defconst horimisli.me/og-image-size '(1200 630)
  "Width and height (px) of OG images, the size large Twitter cards etc. expect.")

(defconst horimisli.me/og-image-re
  "\\(?:\\`\\|[^a-z]\\)og\\(?:[^a-z].*\\)?\\.\\(?:png\\|jpe?g\\|gif\\|webp\\)\\'"
  "File names of OG images: those with the word \"og\" (og.png, og-image.jpg,
but not blog.png), in the formats that are published and that cards support.")

(defun horimisli.me/image-size (file)
  "Width and height (px) of (the first frame of) image FILE."
  (mapcar #'string-to-number
          (split-string (horimisli.me/imagemagick
                         "identify" "-format" "%w %h" (concat file "[0]")))))

(defun horimisli.me/convert-image (file out &rest resize-args)
  "Write image FILE to OUT, resized with the ImageMagick RESIZE-ARGS."
  (apply #'horimisli.me/imagemagick
         `(,file
           "-auto-orient"
           ;; Drop EXIF (location etc.) but keep the color profile.
           "+profile" "!icc,*"
           ,@resize-args
           "-quality" ,(number-to-string horimisli.me/image-jpeg-quality)
           ;; No timestamps in PNGs, so that the output is reproducible.
           "-define" "png:exclude-chunk=date,time"
           ,out)))

(defun horimisli.me/resize-og-image (file out)
  "Write image FILE to OUT, scaled to cover `horimisli.me/og-image-size' and
cropped to it around the center. An image of that size is copied as-is."
  (if (equal (horimisli.me/image-size file) horimisli.me/og-image-size)
      (copy-file file out t t)
    (let ((size (apply #'format "%dx%d" horimisli.me/og-image-size)))
      ;; Only the first frame: cards do not play animations.
      (horimisli.me/convert-image (concat file "[0]") out
                                  "-resize" (concat size "^")
                                  "-gravity" "center" "-extent" size))))

(defun horimisli.me/optimize-image (file out)
  "Write image FILE to OUT (possibly FILE itself), downsized to
`horimisli.me/image-max-size' if larger. Smaller images are copied as-is to
avoid re-encoding them. Return non-nil if FILE was downsized."
  (if (<= (apply #'max (horimisli.me/image-size file)) horimisli.me/image-max-size)
      (progn (unless (file-equal-p file out) (copy-file file out t t))
             nil)
    (horimisli.me/convert-image
     file out
     "-resize" (format "%dx%d>" horimisli.me/image-max-size horimisli.me/image-max-size))
    t))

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

;;; Generated OG images

(declare-function horimisli.me/write-og-card "og-image")
(defvar byte-compile-dest-file-function) ; bytecomp.el, loaded when needed
(defvar native-comp-jit-compilation)

(defun horimisli.me/og-card-sources ()
  "Files every generated OG image depends on."
  (cons (expand-file-name "og-image.el" horimisli.me/root)
        (directory-files (expand-file-name "og-image" horimisli.me/root) t "\\`[^.]")))

(defun horimisli.me/load-og-image ()
  "Load og-image.el, byte-compiled to .org-timestamps/ (it is slow otherwise)."
  (require 'bytecomp)
  (let* ((source (expand-file-name "og-image.el" horimisli.me/root))
         (compiled (expand-file-name ".org-timestamps/og-image.elc" horimisli.me/root))
         (byte-compile-dest-file-function (lambda (_) compiled))
         (native-comp-jit-compilation nil)
         (stale (not (file-newer-than-file-p compiled source))))
    (when stale
      (make-directory (file-name-directory compiled) t)
      (unless (byte-compile-file source) (error "Cannot compile %s" source)))
    (when (or stale (not (fboundp 'horimisli.me/write-og-card)))
      (load compiled nil t))))

(defun horimisli.me/og-card-title (filename)
  "Title to draw on the OG image of entry FILENAME: its #+OG_TITLE (where
\\\\ breaks the line), else its #+TITLE. Links are reduced to their
description; other markup is drawn as written."
  (let ((title (or (horimisli.me/keyword "OG_TITLE" filename)
                   (horimisli.me/keyword "TITLE" filename) "")))
    ;; Zero-width spaces only separate Org markup from Japanese text.
    (string-replace "\u200b" "" (org-link-display-format title))))

(defun horimisli.me/update-og-card (filename pub-dir)
  "Write the OG image of entry FILENAME to PUB-DIR if it is out of date.
Entries with an #+IMAGE use that instead: delete the one generated before."
  (let ((card (expand-file-name horimisli.me/og-card-name pub-dir))
        (image (horimisli.me/keyword "IMAGE" filename)))
    (cond
     ((not (member image '(nil "")))
      (when (file-exists-p card) (delete-file card)))
     ((seq-some (lambda (source) (file-newer-than-file-p source card))
                (cons filename (horimisli.me/og-card-sources)))
      (horimisli.me/load-og-image)
      (make-directory pub-dir t)
      (horimisli.me/write-og-card
       card (horimisli.me/og-card-title filename) "horimislime"
       (horimisli.me/format-date (horimisli.me/parse-time (horimisli.me/keyword "DATE" filename)))
       horimisli.me/site-name)))))

(defun horimisli.me/publish-entry (plist filename pub-dir)
  "Publish entry FILENAME, unless it is a post on an external site (#+URL)."
  (unless (horimisli.me/keyword "URL" filename)
    ;; First the image: its URL in the page depends on its contents.
    (horimisli.me/update-og-card filename pub-dir)
    (horimisli.me/publish-to-html plist filename pub-dir)))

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
  (rx bos (or "out/" "posts/" "public/" "templates/" "og-image/" ".git/" ".github/" ".claude/" ".org-timestamps/"))
  "Directories under the root that hold no files to publish.")

(defconst horimisli.me/projects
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
         :publishing-function horimisli.me/publish-entry
         ,@horimisli.me/common-page-plist)
        ("horimisli.me-static"
         ;; Images (already downsized), favicon.png, .well-known/ etc.
         :base-directory ,horimisli.me/root
         :publishing-directory ,horimisli.me/out-dir
         :base-extension "png\\|jpe?g\\|css\\|js\\|gif\\|svg\\|webp\\|ico\\|txt"
         :exclude ,horimisli.me/non-source-re
         :recursive t
         :publishing-function org-publish-attachment)
        ("horimisli.me" :components ("horimisli.me-entries"
                                     "horimisli.me-pages"
                                     "horimisli.me-static")))
  "This site's org-publish projects.")

;; Add (or update) them, keeping other projects when this file is loaded in
;; an interactive Emacs.
(dolist (project horimisli.me/projects)
  (setq org-publish-project-alist
        (cons project (seq-remove (lambda (p) (equal (car p) (car project)))
                                  org-publish-project-alist))))

;;; Writing in org-roam
;; Entries are written as org-roam notes (~/Dropbox/org/roam/<id>/content.org)
;; and exported to entry/<slug>/ with `horimisli.me/export-note'. Only notes
;; with #+SLUG: <slug> are exported: notes are private unless marked.
;; `horimisli.me/preview-note' shows a note as an entry page while writing.

(defun horimisli.me/keyword (name &optional file)
  "Value of the #+NAME keyword of FILE, or of the current buffer."
  (if file
      (when (file-exists-p file)
        (with-temp-buffer
          (insert-file-contents file)
          (delay-mode-hooks (org-mode))
          (horimisli.me/keyword name)))
    (cadr (assoc name (org-collect-keywords (list name))))))

(defun horimisli.me/note-slug ()
  "The current note's #+SLUG, or a user error."
  (unless (derived-mode-p 'org-mode) (user-error "Not an org buffer"))
  (or (horimisli.me/keyword "SLUG")
      (user-error "No #+SLUG: in this note; add one to publish it")))

(defun horimisli.me/id-file (id)
  "File of the org entry (or org-roam node) with ID."
  (or (and (fboundp 'org-roam-node-from-id)
           (let ((node (org-roam-node-from-id id)))
             (and node (org-roam-node-file node))))
      (org-id-find-id-file id)))

(defun horimisli.me/convert-id-links (text)
  "Replace [[id:...]] links in TEXT: with site: links to notes that have a
#+SLUG, else with their description."
  (replace-regexp-in-string
   "\\[\\[id:\\([^]]+\\)\\]\\(?:\\[\\([^]]+\\)\\]\\)?\\]"
   (lambda (m)
     (save-match-data
       (string-match "\\[\\[id:\\([^]]+\\)\\]\\(?:\\[\\([^]]+\\)\\]\\)?\\]" m)
       (let* ((id (match-string 1 m))
              (desc (or (match-string 2 m) id))
              (file (horimisli.me/id-file id))
              (slug (and file (horimisli.me/keyword "SLUG" file))))
         (if slug (format "[[site:/entry/%s/][%s]]" slug desc) desc))))
   text t t))

(defun horimisli.me/note-date (slug)
  "Publishing date of the current note: its #+DATE, else the one exported
to entry/SLUG/ before, else now."
  (or (horimisli.me/keyword "DATE")
      (horimisli.me/keyword "DATE" (expand-file-name (concat slug "/content.org")
                                                    horimisli.me/entry-dir))
      (format-time-string "%Y-%m-%d %H:%M" nil (* 9 3600))))

(defun horimisli.me/export-note (&optional no-build)
  "Export the current org-roam note to entry/<slug>/ (its #+SLUG) with the
files next to it (images downsized, see `horimisli.me/optimize-image'; those
named og resized for cards, see `horimisli.me/resize-og-image'), then build
the site with `make export'. With NO-BUILD
(\\[universal-argument]), only export the note."
  (interactive "P")
  (let* ((slug (horimisli.me/note-slug))
         (src-dir (file-name-directory (buffer-file-name)))
         (dest-dir (file-name-as-directory (expand-file-name slug horimisli.me/entry-dir)))
         (dest (expand-file-name "content.org" dest-dir))
         (date (horimisli.me/note-date slug))
         (text (horimisli.me/convert-id-links
                (buffer-substring-no-properties (point-min) (point-max)))))
    (save-buffer)
    (unless (horimisli.me/keyword "DATE")
      (setq text (replace-regexp-in-string
                  "^#\\+title:.*$" (lambda (m) (concat m "\n#+DATE: " date)) text t t 0)))
    (make-directory dest-dir t)
    (let ((coding-system-for-write 'utf-8-unix))
      (with-temp-file dest (insert text)))
    ;; Files next to the note (images etc.); remove those deleted from it.
    (let ((files (seq-remove (lambda (f) (or (equal f (file-name-nondirectory (buffer-file-name)))
                                             (string-suffix-p "~" f)))
                             (directory-files src-dir nil "\\`[^.]"))))
      (dolist (f files)
        (let ((from (expand-file-name f src-dir))
              (to (expand-file-name f dest-dir)))
          (cond ((file-directory-p from))
                ;; Resizing takes a while: skip images exported already.
                ((string-match-p horimisli.me/og-image-re f)
                 (unless (file-newer-than-file-p to from)
                   (horimisli.me/resize-og-image from to)))
                ((string-match-p horimisli.me/image-re f)
                 (unless (file-newer-than-file-p to from)
                   (horimisli.me/optimize-image from to)))
                (t (copy-file from to t t)))))
      (dolist (f (directory-files dest-dir nil "\\`[^.]"))
        (unless (or (equal f "content.org") (member f files))
          (delete-file (expand-file-name f dest-dir)))))
    (message "Exported to entry/%s/" slug)
    (unless no-build
      ;; In a separate `emacs -Q', so that this Emacs's settings do not
      ;; change the output.
      (let ((default-directory horimisli.me/root))
        (compile "make export")))))

(defvar horimisli.me/preview-in-emacs (featurep 'xwidget-internal)
  "Non-nil to show previews in an Emacs buffer (xwidget-webkit), nil to
show them in a browser.")

(defvar horimisli.me--preview-xwidget nil
  "The xwidget-webkit session showing the preview, reused by later previews.")

(declare-function org-roam-node-file "org-roam-node")
(declare-function xwidget-webkit-new-session "xwidget")
(declare-function xwidget-webkit-last-session "xwidget")
(declare-function xwidget-webkit-goto-uri "xwidget.c")
(declare-function xwidget-webkit-goto-history "xwidget.c")
(declare-function xwidget-buffer "xwidget.c")
(declare-function xwidget-webkit-uri "xwidget.c")

(defconst horimisli.me--preview-scroll-script
  "<script>(function(){var k='horimisli.me-preview-scroll:'+location.pathname;
addEventListener('load',function(){var y=sessionStorage.getItem(k);if(y)scrollTo(0,+y);});
addEventListener('scroll',function(){sessionStorage.setItem(k,scrollY);});})();</script>"
  "Keeps the scroll position of a preview across reloads.")

(defun horimisli.me/write-preview ()
  "Write the current note as an entry page to a temporary file; return it.
Exported with this Emacs's settings, so the published page may differ
slightly; `make export' and `make serve' show it exactly."
  (let* ((slug (horimisli.me/note-slug))
         (html (let ((org-html-prefer-user-labels t))
                 (org-export-as 'horimisli.me-html nil nil nil
                                `(:entry-page t :date ,(horimisli.me/note-date slug)
                                  ,@horimisli.me/common-page-plist))))
         (file (expand-file-name (format "horimisli.me-preview-%s.html" slug)
                                 temporary-file-directory)))
    ;; The page refers to /assets/style.css, inlined so that the preview
    ;; reads no file outside its own directory but the note's images.
    (setq html (replace-regexp-in-string
                "<link rel=\"stylesheet\" href=\"/assets/style.css[^\"]*\">"
                (with-temp-buffer
                  (insert-file-contents (expand-file-name "assets/style.css" horimisli.me/root))
                  (concat "<style>\n" (buffer-string) "</style>"))
                html t t))
    (setq html (replace-regexp-in-string
                "<head>" (format "<head>\n<base href=\"file://%s\">"
                                 (file-name-directory (buffer-file-name)))
                html t t))
    (setq html (replace-regexp-in-string
                "</body>" (concat horimisli.me--preview-scroll-script "\n</body>") html t t))
    (let ((coding-system-for-write 'utf-8-unix))
      (with-temp-file file (insert html)))
    file))

(defun horimisli.me--preview-session ()
  "The live xwidget-webkit session showing previews, if any."
  (let ((xw horimisli.me--preview-xwidget))
    (and xw (buffer-live-p (xwidget-buffer xw)) xw)))

(defun horimisli.me/show-preview (file)
  "Show FILE in an Emacs buffer (xwidget-webkit) in another window, keeping
the selected window, or in a browser (see `horimisli.me/preview-in-emacs')."
  (if (not (and horimisli.me/preview-in-emacs (featurep 'xwidget-internal)))
      (browse-url-of-file file)
    (require 'xwidget)
    (let* ((url (concat "file://" file))
           (xw (horimisli.me--preview-session))
           buffer)
      (if xw
          (progn (xwidget-webkit-goto-uri xw url)
                 (setq buffer (xwidget-buffer xw)))
        (setq buffer (save-window-excursion
                       (xwidget-webkit-new-session url)
                       (current-buffer)))
        (setq horimisli.me--preview-xwidget (xwidget-webkit-last-session)))
      (display-buffer buffer '(nil (inhibit-same-window . t))))))

(defun horimisli.me/preview-note ()
  "Show the current note as an entry page of this site, in an Emacs buffer
next to it (or in a browser, see `horimisli.me/show-preview'), and refresh
it whenever the note is saved (`horimisli.me-preview-mode')."
  (interactive)
  (let ((file (horimisli.me/write-preview)))
    (horimisli.me/show-preview file)
    (horimisli.me-preview-mode 1)
    (message "Preview: %s" file)))

(defun horimisli.me/refresh-preview ()
  "Rewrite the preview of the current note and reload it if it is shown in
Emacs. A closed preview is not reopened; nor is a browser opened."
  (condition-case err
      (let ((file (horimisli.me/write-preview))
            (xw (and (featurep 'xwidget-internal) (horimisli.me--preview-session))))
        (when xw
          ;; Another note's preview: show this one; else reload in place.
          (if (equal (xwidget-webkit-uri xw) (concat "file://" file))
              (xwidget-webkit-goto-history xw 0)
            (xwidget-webkit-goto-uri xw (concat "file://" file)))))
    (error (message "Preview not refreshed: %s" (error-message-string err)))))


(define-minor-mode horimisli.me-preview-mode
  "Refresh the preview of this note (`horimisli.me/preview-note') on save."
  :lighter " Preview"
  (if horimisli.me-preview-mode
      (add-hook 'after-save-hook #'horimisli.me/refresh-preview nil t)
    (remove-hook 'after-save-hook #'horimisli.me/refresh-preview t)))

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
          (directory-files horimisli.me/template-dir t "\\`[^.]")
          (horimisli.me/og-card-sources)))

(defun horimisli.me/needs-full-publish-p ()
  "Non-nil when nothing was published yet or a site-wide file changed."
  (or (not (file-exists-p horimisli.me/stamp-file))
      (not (file-exists-p (expand-file-name "index.html" horimisli.me/out-dir)))
      (seq-some (lambda (f) (file-newer-than-file-p f horimisli.me/stamp-file))
                (horimisli.me/site-wide-files))))

(defun horimisli.me/remove-stale-outputs ()
  "Delete out/entry/<slug>/ files whose source is gone, since org-publish
never deletes outputs. What is generated from content.org stays while it
exists."
  (dolist (dir (directory-files (expand-file-name "entry" horimisli.me/out-dir) t "\\`[^.]"))
    (let ((slug (file-name-nondirectory dir))
          (src (expand-file-name (file-name-nondirectory dir) horimisli.me/entry-dir)))
      (when (and (file-directory-p dir)
                 (not (assoc slug horimisli.me/categories)))
        (if (not (file-exists-p (expand-file-name "content.org" src)))
            (progn (delete-directory dir t) (message "Removed out/entry/%s/" slug))
          (dolist (f (directory-files dir nil "\\`[^.]"))
            (unless (or (member f (list "index.html" horimisli.me/og-card-name))
                        (file-exists-p (expand-file-name f src)))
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
         (make-backup-files nil)
         (horimisli.me--build-version (horimisli.me/commit-sha)))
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
