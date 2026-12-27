;;; og-image.el --- Draw the OG image of an entry -*- lexical-binding: t; -*-

;; A card with the title, the author, the date and the site name, written as a
;; PNG in Emacs Lisp only: TrueType outlines are read from the fonts in
;; og-image/ and rasterized here, so that building the site needs neither
;; other programs nor installed fonts. The output depends only on the
;; arguments and the files in og-image/.
;;
;; Entry point: `horimisli.me/write-og-card'. site-generator.el byte-compiles
;; and loads this file when needed (interpreted, it is about 20 times slower).

(require 'cl-lib)
(require 'subr-x)

(defvar horimisli.me/root)              ; site-generator.el

(defconst horimisli.me--card-dir (expand-file-name "og-image" horimisli.me/root)
  "Directory of the fonts and the avatar.")

;;; PNG

(defun horimisli.me--u32 (n)
  "N as 4 big-endian bytes."
  (unibyte-string (logand 255 (ash n -24)) (logand 255 (ash n -16))
                  (logand 255 (ash n -8)) (logand 255 n)))

(defconst horimisli.me--crc-table
  (let ((table (make-vector 256 0)))
    (dotimes (n 256)
      (let ((c n))
        (dotimes (_ 8)
          (setq c (if (= 1 (logand c 1)) (logxor #xedb88320 (ash c -1)) (ash c -1))))
        (aset table n c)))
    table))

(defun horimisli.me--png-chunk (type data)
  "PNG chunk of TYPE with DATA."
  (let ((crc #xffffffff) (body (concat type data)))
    (dotimes (i (length body))
      (setq crc (logxor (aref horimisli.me--crc-table (logand 255 (logxor crc (aref body i))))
                        (ash crc -8))))
    (concat (horimisli.me--u32 (length data)) body
            (horimisli.me--u32 (logxor crc #xffffffff)))))

(defun horimisli.me--reverse-bits (value bits)
  "The low BITS bits of VALUE in reverse order, as Huffman codes are stored."
  (let ((r 0))
    (dotimes (_ bits r)
      (setq r (logior (ash r 1) (logand value 1)) value (ash value -1)))))

(defconst horimisli.me--deflate-codes
  (let ((codes (make-vector 288 nil)))
    (dotimes (i 288)
      (pcase-let ((`(,code . ,bits)
                   (cond ((< i 144) (cons (+ 48 i) 8))
                         ((< i 256) (cons (+ 400 (- i 144)) 9))
                         ((< i 280) (cons (- i 256) 7))
                         (t (cons (+ 192 (- i 280)) 8)))))
        (aset codes i (cons (horimisli.me--reverse-bits code bits) bits))))
    codes)
  "Fixed Huffman codes of deflate (RFC 1951): symbol -> (CODE . BITS).")

(defconst horimisli.me--deflate-lengths
  (let ((lengths (make-vector 259 nil)) (symbol 257) (len 3))
    (dolist (extra '(0 0 0 0 0 0 0 0 1 1 1 1 2 2 2 2 3 3 3 3 4 4 4 4 5 5 5 5))
      (dotimes (x (ash 1 extra))
        (when (< len 259) (aset lengths len (list symbol x extra)))
        (setq len (1+ len)))
      (setq symbol (1+ symbol)))
    (aset lengths 258 '(285 0 0))
    lengths)
  "Match length -> (SYMBOL EXTRA-VALUE EXTRA-BITS).")

(defun horimisli.me--deflate-distance (d)
  "Match distance D as (D CODE EXTRA-VALUE EXTRA-BITS)."
  (pcase-let ((`(,code ,value ,bits)
               (if (<= d 4) (list (1- d) 0 0)
                 (let* ((x (1- d)) (bits (1- (logb x))))
                   (list (+ (* 2 bits) (ash x (- bits)))
                         (logand x (1- (ash 1 bits))) bits)))))
    (list d (horimisli.me--reverse-bits code 5) value bits)))

(defun horimisli.me--zlib (data distances)
  "Compress the unibyte string DATA to a zlib stream.
Emacs can only decompress. Repetitions are looked for only at DISTANCES,
which is enough (and fast) for images: the last pixel and the last row."
  (let* ((n (length data)) (i 0) (acc 0) (nbits 0) (o 0) (a 1) (b 0)
         (out (make-string (+ 64 (* 2 n)) 0))
         (distances (mapcar #'horimisli.me--deflate-distance distances)))
    (cl-flet ((put (value bits)
                (setq acc (logior acc (ash value nbits)) nbits (+ nbits bits))
                (while (>= nbits 8)
                  (aset out o (logand acc 255))
                  (setq o (1+ o) acc (ash acc -8) nbits (- nbits 8)))))
      (put 1 1)                         ; the last block,
      (put 1 2)                         ; with fixed Huffman codes
      (while (< i n)
        (let ((best 0) best-distance)
          (dolist (distance distances)
            (let ((k 0) (d (car distance)))
              (when (>= i d)
                (while (and (< k 258) (< (+ i k) n)
                            (= (aref data (+ i k)) (aref data (- (+ i k) d))))
                  (setq k (1+ k)))
                (when (> k best) (setq best k best-distance distance)))))
          (if (< best 3)
              (let ((code (aref horimisli.me--deflate-codes (aref data i))))
                (put (car code) (cdr code))
                (setq i (1+ i)))
            (pcase-let* ((`(,symbol ,value ,bits) (aref horimisli.me--deflate-lengths best))
                         (code (aref horimisli.me--deflate-codes symbol)))
              (put (car code) (cdr code))
              (put value bits)
              (put (nth 1 best-distance) 5)
              (put (nth 2 best-distance) (nth 3 best-distance))
              (setq i (+ i best))))))
      (let ((end (aref horimisli.me--deflate-codes 256))) (put (car end) (cdr end)))
      (when (> nbits 0) (put 0 (- 8 nbits))))
    (dotimes (j n)                      ; Adler-32
      (setq a (% (+ a (aref data j)) 65521) b (% (+ b a) 65521)))
    (concat (unibyte-string #x78 1) (substring out 0 o)
            (horimisli.me--u32 (logior (ash b 16) a)))))

(defun horimisli.me--png (pixels width height palette)
  "PNG of WIDTH x HEIGHT with PIXELS, a vector of indices to PALETTE."
  (let* ((stride (1+ width)) (rows (make-string (* stride height) 0)))
    (dotimes (y height)
      (dotimes (x width)
        (aset rows (+ (* y stride) 1 x) (aref pixels (+ (* y width) x)))))
    (concat (unibyte-string 137 80 78 71 13 10 26 10)
            (horimisli.me--png-chunk "IHDR" (concat (horimisli.me--u32 width)
                                                    (horimisli.me--u32 height)
                                                    (unibyte-string 8 3 0 0 0)))
            (horimisli.me--png-chunk "PLTE" (apply #'unibyte-string (apply #'append palette)))
            (horimisli.me--png-chunk "IDAT" (horimisli.me--zlib rows (list 1 stride)))
            (horimisli.me--png-chunk "IEND" ""))))

;;; TrueType fonts

(cl-defstruct (horimisli.me--font (:constructor horimisli.me--make-font))
  data tables units-per-em metrics-count long-loca cmap)

(defun horimisli.me--file-bytes (file)
  "Contents of FILE as a unibyte string."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (buffer-string)))

(defsubst horimisli.me--u16 (data o)
  (logior (ash (aref data o) 8) (aref data (1+ o))))
(defsubst horimisli.me--s16 (data o)
  (let ((v (horimisli.me--u16 data o))) (if (> v 32767) (- v 65536) v)))
(defsubst horimisli.me--s8 (data o)
  (let ((v (aref data o))) (if (> v 127) (- v 256) v)))
(defsubst horimisli.me--read-u32 (data o)
  (logior (ash (horimisli.me--u16 data o) 16) (horimisli.me--u16 data (+ o 2))))
(defsubst horimisli.me--bit (flags bit) (/= 0 (logand flags bit)))

(defsubst horimisli.me--table (font name)
  "Offset of table NAME of FONT."
  (cdr (assoc name (horimisli.me--font-tables font))))

(defun horimisli.me--read-font (file)
  "Read the TrueType font FILE (with glyf outlines, not CFF)."
  (let* ((data (horimisli.me--file-bytes file))
         (font (horimisli.me--make-font :data data)))
    (dotimes (i (horimisli.me--u16 data 4))
      (let ((o (+ 12 (* 16 i))))
        (push (cons (substring data o (+ o 4)) (horimisli.me--read-u32 data (+ o 8)))
              (horimisli.me--font-tables font))))
    (let ((head (horimisli.me--table font "head"))
          (cmap (horimisli.me--table font "cmap")))
      (setf (horimisli.me--font-units-per-em font) (horimisli.me--u16 data (+ head 18))
            (horimisli.me--font-long-loca font) (= 1 (horimisli.me--u16 data (+ head 50)))
            (horimisli.me--font-metrics-count font)
            (horimisli.me--u16 data (+ (horimisli.me--table font "hhea") 34)))
      (dotimes (i (horimisli.me--u16 data (+ cmap 2)))
        (let ((o (+ cmap (horimisli.me--read-u32 data (+ cmap 8 (* 8 i))))))
          (when (= 4 (horimisli.me--u16 data o))
            (setf (horimisli.me--font-cmap font) o)))))
    font))

(defun horimisli.me--glyph (font char)
  "Glyph number of CHAR in FONT, 0 if it has none."
  (if (> char #xffff) 0
    (let* ((data (horimisli.me--font-data font))
           (cmap (horimisli.me--font-cmap font))
           (size (horimisli.me--u16 data (+ cmap 6)))
           (i 0))
      (while (< (horimisli.me--u16 data (+ cmap 14 i)) char) (setq i (+ i 2)))
      (let* ((start (horimisli.me--u16 data (+ cmap 16 size i)))
             (delta (horimisli.me--u16 data (+ cmap 16 (* 2 size) i)))
             (range (+ cmap 16 (* 3 size) i))
             (offset (horimisli.me--u16 data range)))
        (cond ((< char start) 0)
              ((= offset 0) (logand #xffff (+ char delta)))
              (t (let ((g (horimisli.me--u16 data (+ range offset (* 2 (- char start))))))
                   (if (= g 0) 0 (logand #xffff (+ g delta))))))))))

(defun horimisli.me--glyph-width (font glyph)
  "Advance width of GLYPH in FONT, in em."
  (/ (horimisli.me--u16 (horimisli.me--font-data font)
                        (+ (horimisli.me--table font "hmtx")
                           (* 4 (min glyph (1- (horimisli.me--font-metrics-count font))))))
     (float (horimisli.me--font-units-per-em font))))

(defun horimisli.me--glyph-contours (font glyph)
  "Outline of GLYPH in FONT: a list of contours, lists of (X Y ON-CURVE)."
  (let* ((data (horimisli.me--font-data font))
         (loca (horimisli.me--table font "loca"))
         (offset (if (horimisli.me--font-long-loca font)
                     (lambda (g) (horimisli.me--read-u32 data (+ loca (* 4 g))))
                   (lambda (g) (* 2 (horimisli.me--u16 data (+ loca (* 2 g)))))))
         (o (+ (horimisli.me--table font "glyf") (funcall offset glyph))))
    (when (< (funcall offset glyph) (funcall offset (1+ glyph)))
      (let ((count (horimisli.me--s16 data o)))
        (if (< count 0)
            (horimisli.me--composite-contours font (+ o 10))
          (horimisli.me--simple-contours data (+ o 10) count))))))

(defun horimisli.me--composite-contours (font p)
  "Contours of the glyph of FONT made of other glyphs, described at P."
  (let ((data (horimisli.me--font-data font)) (more t) contours)
    (while more
      (let* ((flags (horimisli.me--u16 data p))
             (glyph (horimisli.me--u16 data (+ p 2)))
             (words (horimisli.me--bit flags 1))
             (dx (if words (horimisli.me--s16 data (+ p 4)) (horimisli.me--s8 data (+ p 4))))
             (dy (if words (horimisli.me--s16 data (+ p 6)) (horimisli.me--s8 data (+ p 5))))
             (sx 1.0) (sy 1.0))
        (setq p (+ p (if words 8 6)))
        (cond ((horimisli.me--bit flags 8)
               (setq sx (/ (horimisli.me--s16 data p) 16384.0) sy sx p (+ p 2)))
              ((horimisli.me--bit flags 64)
               (setq sx (/ (horimisli.me--s16 data p) 16384.0)
                     sy (/ (horimisli.me--s16 data (+ p 2)) 16384.0) p (+ p 4)))
              ((horimisli.me--bit flags 128)
               (error "Rotated parts of glyphs are not supported")))
        (dolist (contour (horimisli.me--glyph-contours font glyph))
          (push (mapcar (pcase-lambda (`(,x ,y ,on)) (list (+ dx (* sx x)) (+ dy (* sy y)) on))
                        contour)
                contours))
        (setq more (horimisli.me--bit flags 32))))
    (nreverse contours)))

(defun horimisli.me--simple-contours (data p count)
  "COUNT contours of the glyph described at P of DATA."
  (let* ((ends (cl-loop for i below count collect (horimisli.me--u16 data (+ p (* 2 i)))))
         (n (1+ (car (last ends))))
         (flags (make-vector n 0)) (xs (make-vector n 0)) (ys (make-vector n 0)) (i 0))
    (setq p (+ p (* 2 count)))
    (setq p (+ p 2 (horimisli.me--u16 data p))) ; skip the hinting instructions
    (while (< i n)
      (let ((flag (aref data p)) (repeat 1))
        (setq p (1+ p))
        (when (horimisli.me--bit flag 8)
          (setq repeat (1+ (aref data p)) p (1+ p)))
        (dotimes (_ repeat) (aset flags i flag) (setq i (1+ i)))))
    (pcase-dolist (`(,coordinates ,short ,same) `((,xs 2 16) (,ys 4 32)))
      (let ((c 0))
        (dotimes (k n)
          (let ((flag (aref flags k)))
            (cond ((horimisli.me--bit flag short)
                   (setq c (funcall (if (horimisli.me--bit flag same) #'+ #'-) c (aref data p))
                         p (1+ p)))
                  ((not (horimisli.me--bit flag same))
                   (setq c (+ c (horimisli.me--s16 data p)) p (+ p 2))))
            (aset coordinates k c)))))
    (let ((start 0))
      (cl-loop for end in ends
               collect (cl-loop for k from start to end
                                collect (list (aref xs k) (aref ys k)
                                              (horimisli.me--bit (aref flags k) 1)))
               do (setq start (1+ end))))))

;;; Drawing
;; The canvas is a vector of palette indices: 0 (ink) to 63 (white), then
;; white to red for the avatar.

(defconst horimisli.me--card-width 1200)
(defconst horimisli.me--card-height 630)
(defconst horimisli.me--white 63)

(defconst horimisli.me--card-palette
  (append (cl-loop for i below 64
                   collect (make-list 3 (+ 17 (/ (* i 238) 63))))
          (cl-loop for i below 64 for f = (/ i 63.0)
                   collect (list (round (- 255 (* f 25))) (round (* 255 (- 1 f)))
                                 (round (- 255 (* f 237)))))))

(defvar horimisli.me--canvas nil)

(defun horimisli.me--fill (x0 y0 x1 y1 color)
  "Fill the rectangle from X0, Y0 to X1, Y1 (exclusive) with COLOR."
  (cl-loop for y from y0 below y1 do
           (cl-loop for x from x0 below x1 do
                    (aset horimisli.me--canvas (+ (* y horimisli.me--card-width) x) color))))

(defun horimisli.me--add-line (cover width height x0 y0 x1 y1)
  "Add the edge from X0, Y0 to X1, Y1 to COVER, a WIDTH x HEIGHT vector.
Each cell gets the change of the area covered to the right of the edge, so
that summing up a row gives the coverage of its pixels."
  (unless (= y0 y1)
    (let* ((sign (if (< y0 y1) 1.0 -1.0))
           (x (if (< y0 y1) x0 x1))
           (top (min y0 y1)) (bottom (max y0 y1))
           (slope (/ (- x1 x0) (- y1 y0))))
      (cl-loop
       for y from (max 0 (floor top)) below (min height (ceiling bottom)) do
       (let* ((row (* y width))
              (dy (- (min (1+ y) bottom) (max y top)))
              (next (+ x (* slope dy)))
              (d (* dy sign))
              (left (min x next)) (right (max x next))
              (first (floor left)) (end (ceiling right)))
         (if (<= end (1+ first))        ; within one pixel
             (let ((middle (- (* 0.5 (+ x next)) first)))
               (cl-incf (aref cover (+ row first)) (- d (* d middle)))
               (cl-incf (aref cover (+ row first 1)) (* d middle)))
           (let* ((s (/ 1.0 (- right left)))
                  (lf (- 1 (- left first))) (rf (+ (- right end) 1.0))
                  (a0 (* 0.5 s lf lf)) (am (* 0.5 s rf rf)))
             (cl-incf (aref cover (+ row first)) (* d a0))
             (if (= end (+ first 2))
                 (cl-incf (aref cover (+ row first 1)) (* d (- 1 a0 am)))
               (let* ((a1 (* s (+ 0.5 lf)))
                      (a2 (+ a1 (* s (- end first 3)))))
                 (cl-incf (aref cover (+ row first 1)) (* d (- a1 a0)))
                 (cl-loop for k from (+ first 2) below (1- end) do
                          (cl-incf (aref cover (+ row k)) (* d s)))
                 (cl-incf (aref cover (+ row (1- end))) (* d (- 1 a2 am)))))
             (cl-incf (aref cover (+ row end)) (* d am))))
         (setq x next))))))

(defun horimisli.me--add-contour (cover width height points)
  "Add the closed contour POINTS, lists of (X Y ON-CURVE), to COVER."
  (let ((previous (car (last points))) path)
    ;; Between two control points there is an implicit point on the curve.
    (dolist (point points)
      (unless (or (nth 2 point) (nth 2 previous))
        (push (list (* 0.5 (+ (car point) (car previous)))
                    (* 0.5 (+ (nth 1 point) (nth 1 previous))) t)
              path))
      (push point path)
      (setq previous point))
    (setq path (nreverse path))
    (while (not (nth 2 (car path)))
      (setq path (append (cdr path) (list (car path)))))
    (setq path (append path (list (car path))))
    (while (cdr path)
      (pcase-let ((`(,x0 ,y0 ,_) (pop path)))
        (if (nth 2 (car path))
            (horimisli.me--add-line cover width height x0 y0 (caar path) (nth 1 (car path)))
          (pcase-let* ((`(,cx ,cy ,_) (pop path))
                       (`(,x1 ,y1 ,_) (car path))
                       (steps (max 2 (min 12 (ceiling (sqrt (+ (abs (- x1 x0)) (abs (- y1 y0))))))))
                       (px x0) (py y0))
            (cl-loop for k from 1 to steps do
                     (let* ((u (/ k (float steps))) (v (- 1 u))
                            (x (+ (* v v x0) (* 2 v u cx) (* u u x1)))
                            (y (+ (* v v y0) (* 2 v u cy) (* u u y1))))
                       (horimisli.me--add-line cover width height px py x y)
                       (setq px x py y)))))))))

(defun horimisli.me--draw-glyph (font glyph x baseline size color)
  "Draw GLYPH of FONT in COLOR at X on BASELINE, SIZE px high."
  (let* ((scale (/ size (float (horimisli.me--font-units-per-em font))))
         (contours (mapcar (lambda (contour)
                             (mapcar (pcase-lambda (`(,px ,py ,on))
                                       (list (+ x (* scale px)) (- baseline (* scale py)) on))
                                     contour))
                           (horimisli.me--glyph-contours font glyph)))
         (points (apply #'append contours)))
    (when points
      (let* ((left (1- (floor (apply #'min (mapcar #'car points)))))
             (top (1- (floor (apply #'min (mapcar #'cadr points)))))
             (width (+ 3 (- (ceiling (apply #'max (mapcar #'car points))) left)))
             (height (+ 2 (- (ceiling (apply #'max (mapcar #'cadr points))) top)))
             (cover (make-vector (* width height) 0.0)))
        (dolist (contour contours)
          (horimisli.me--add-contour
           cover width height
           (mapcar (pcase-lambda (`(,px ,py ,on)) (list (- px left) (- py top) on)) contour)))
        (dotimes (row height)
          (let ((sum 0.0))
            (dotimes (column width)
              (setq sum (+ sum (aref cover (+ (* row width) column))))
              (let ((i (+ (* horimisli.me--card-width (+ top row)) left column)))
                (when (> (abs sum) 0.01)
                  (aset horimisli.me--canvas i
                        (min (aref horimisli.me--canvas i)
                             (round (- horimisli.me--white
                                       (* (min 1.0 (abs sum))
                                          (- horimisli.me--white color)))))))))))))))

;;; Text

(defvar horimisli.me--card-fonts nil "The fonts (LATIN JAPANESE), once read.")

(defun horimisli.me--char-glyph (char)
  "(FONT . GLYPH) for CHAR, or nil if no font has it."
  (cl-loop for font in (if (< char #x2000) horimisli.me--card-fonts
                         (reverse horimisli.me--card-fonts))
           for glyph = (horimisli.me--glyph font char)
           unless (= glyph 0) return (cons font glyph)))

(defun horimisli.me--text-width (text size)
  "Width of TEXT at SIZE px."
  (cl-loop for char across text
           for (font . glyph) = (horimisli.me--char-glyph char)
           when font sum (* size (horimisli.me--glyph-width font glyph))))

(defun horimisli.me--draw-text (text x baseline size color)
  "Draw TEXT in COLOR from X on BASELINE at SIZE px."
  (cl-loop for char across text
           for (font . glyph) = (horimisli.me--char-glyph char)
           if font do
           (horimisli.me--draw-glyph font glyph x baseline size color)
           (setq x (+ x (* size (horimisli.me--glyph-width font glyph))))
           else do (message "No glyph for %c (U+%04X) in the OG image: %s" char char text)))

(defun horimisli.me--text-units (text)
  "Split TEXT into the units lines are made of: words, and runs of kanji or
katakana, with the hiragana (okurigana, particles) and punctuation after them."
  (let ((start 0) units)
    (while (string-match
            (rx (or (seq (+ (any "!-~")) (* " ")) (+ (any "゠-ヿ")) (+ (any "一-龠々"))
                    ;; Long runs of hiragana may be split after these particles.
                    (seq (*? (any "ぁ-ゖ")) (any "をが") (= 3 (any "ぁ-ゖ")))
                    (+ (any "ぁ-ゖ")) anychar))
            text start)
      (let* ((unit (match-string 0 text)) (previous (car units)))
        (setq start (match-end 0))
        (when (string-match (rx bos (*? (any "ぁ-ゖ")) (any "をが") (= 3 (any "ぁ-ゖ")) eos) unit)
          (setq unit (substring unit 0 -3) start (- start 3)))
        (if (and previous
                 (or (string-match-p (rx bos (any "、。，．！？：；」』）】〉》・… ")) unit)
                     (string-match-p (rx (any "「『（【〈《(") eos) previous)
                     (and (string-match-p (rx bos (any "ぁ-ゖ")) unit)
                          (not (string-match-p (rx (any "ぁ-ゖ") eos) previous)))
                     (and (string-match-p (rx bos (any "一-龠")) unit) ; 3年, お手入れ
                          (string-match-p (rx (or digit (any "おご")) eos) previous))))
            (setcar units (concat previous unit))
          (push unit units))))
    (nreverse units)))

(defun horimisli.me--wrap (units size width)
  "Fill lines up to WIDTH at SIZE px with UNITS."
  (let ((line "") lines)
    (dolist (unit units)
      (if (or (string-empty-p line)
              (<= (horimisli.me--text-width (string-trim-right (concat line unit)) size) width))
          (setq line (concat line unit))
        (push (string-trim-right line) lines)
        (setq line unit)))
    (nreverse (cons (string-trim-right line) lines))))

(defun horimisli.me--wrap-evenly (units size width)
  "Like `horimisli.me--wrap', but without a much shorter last line if possible.
Return nil if a unit is wider than WIDTH."
  (cl-flet ((wrap (width)
              (let ((lines (horimisli.me--wrap units size width)))
                (and (cl-every (lambda (l) (<= (horimisli.me--text-width l size) width)) lines)
                     lines))))
    (let* ((lines (wrap width)) (best lines) narrower)
      (while (and best (setq width (- width 20)
                             narrower (wrap width))
                  (= (length narrower) (length lines)))
        (setq best narrower))
      best)))

(defun horimisli.me--card-title-layout (title width)
  "(SIZE . LINES) for TITLE: as large as fits WIDTH and the card.
\\\\ in TITLE breaks the line, as in Org."
  (let* ((parts (mapcar #'string-trim (split-string title (rx "\\\\") t)))
         (units (mapcar #'horimisli.me--text-units parts)))
    (or (cl-loop for (size . max) in '((92 . 2) (80 . 3) (70 . 4) (60 . 5) (50 . 6))
                 for lines = (mapcar (lambda (u) (horimisli.me--wrap-evenly u size width)) units)
                 when (and (not (memq nil lines)) (<= (apply #'+ (mapcar #'length lines)) max))
                 return (cons size (apply #'append lines)))
        ;; Too long: break anywhere, and cut what does not fit.
        (let ((lines (horimisli.me--wrap (mapcar #'string (string-join parts)) 50 width)))
          (cons 50 (if (<= (length lines) 6) lines
                     (append (take 5 lines) (list (concat (substring (nth 5 lines) 0 -1) "…")))))))))

;;; The card

(defun horimisli.me--draw-avatar (x0 y0)
  "Draw og-image/avatar.ppm (P6, square) at X0, Y0 as a circle with a ring."
  (let* ((data (horimisli.me--file-bytes (expand-file-name "avatar.ppm" horimisli.me--card-dir)))
         (size (progn (string-match "\\`P6[ \n]+\\([0-9]+\\)[ \n]+[0-9]+[ \n]+255[ \n]" data)
                      (string-to-number (match-string 1 data))))
         (pixels (match-end 0))
         (center (/ (1- size) 2.0)) (radius (- center 0.5)))
    (dotimes (y size)
      (dotimes (x size)
        (let* ((i (+ pixels (* 3 (+ x (* y size)))))
               (red (aref data i)) (green (aref data (1+ i)))
               (distance (sqrt (+ (expt (- x center) 2) (expt (- y center) 2))))
               (ring (- 2 (max 1 (abs (- distance (1- radius))))))
               (color (cond ((> distance radius) horimisli.me--white)
                            ((> (- red green) 60) (+ 64 (/ (- 255 green) 4)))
                            (t (/ (+ red green) 8)))))
          (when (> ring 0)
            (setq color (min color (round (* horimisli.me--white (- 1 ring))))))
          (aset horimisli.me--canvas
                (+ (* horimisli.me--card-width (+ y0 y)) x0 x) color))))))

(defun horimisli.me/write-og-card (file title author date site)
  "Write the OG image of an entry to FILE: its TITLE, AUTHOR, DATE and SITE."
  (unless horimisli.me--card-fonts
    (setq horimisli.me--card-fonts
          (mapcar (lambda (f) (horimisli.me--read-font (expand-file-name f horimisli.me--card-dir)))
                  '("LiberationSans-Bold.ttf" "BIZUDPGothic-Bold.ttf"))))
  (let ((gc-cons-threshold (max gc-cons-threshold (* 64 1024 1024)))
        (horimisli.me--canvas (make-vector (* horimisli.me--card-width horimisli.me--card-height)
                                           horimisli.me--white)))
    (horimisli.me--fill 38 38 1180 610 0) ; shadow
    (horimisli.me--fill 22 22 1164 594 0) ; border
    (horimisli.me--fill 27 27 1159 589 horimisli.me--white)
    (pcase-let ((`(,size . ,lines) (horimisli.me--card-title-layout title 1030)))
      (cl-loop for line in lines for k from 0 do
               (horimisli.me--draw-text line 74 (+ 66 (* 0.88 size) (* k 1.3 size)) size 0)))
    (horimisli.me--draw-avatar 72 488)
    (horimisli.me--draw-text (string-join (delq nil (list author date)) " ・ ") 164 538 32 12)
    (horimisli.me--draw-text site (- 1112 (horimisli.me--text-width site 40)) 541 40 0)
    (let ((coding-system-for-write 'binary))
      (with-temp-file file
        (set-buffer-multibyte nil)
        (insert (horimisli.me--png horimisli.me--canvas horimisli.me--card-width
                                   horimisli.me--card-height horimisli.me--card-palette))))))

;;; og-image.el ends here
