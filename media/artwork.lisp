;;;; media/artwork.lisp — a track's own cover, read out of the file: what a music file carries
;;;; inside it far more often than a cover.jpg beside it.
;;;;
;;;;   (track-artwork path) -> (values OCTETS TYPE), TYPE :jpeg or :png; NIL when the file has none
;;;;
;;;; Three places a cover lives, read by seeking -- never the whole file, which is megabytes:
;;;;   MP3 (and anything with a leading ID3v2 tag)  the APIC frame (PIC in ID3v2.2), the front cover
;;;;                                                 (picture type 3) first
;;;;   MP4, M4A, MOV                                 moov / udta / meta / ilst / covr / data
;;;;   FLAC                                          the PICTURE metadata block (type 6)
;;;; Not yet: Ogg's METADATA_BLOCK_PICTURE (base64 in a Vorbis comment), Matroska attachments.

(in-package #:warp-media)

(defconstant +artwork-max+ (* 16 1024 1024) "A cover bigger than this is not a cover: not read.")

(defun %image-type (octets &optional (start 0))
  "The image's kind by its first bytes: :jpeg, :png, or NIL."
  (cond ((and (>= (- (length octets) start) 3)
              (= (aref octets start) #xFF) (= (aref octets (+ start 1)) #xD8) (= (aref octets (+ start 2)) #xFF))
         :jpeg)
        ((and (>= (- (length octets) start) 8)
              (= (aref octets start) #x89) (= (aref octets (+ start 1)) #x50)
              (= (aref octets (+ start 2)) #x4E) (= (aref octets (+ start 3)) #x47))
         :png)))

(defun %read-octets (in n)
  "N bytes from the stream IN, or NIL if the file ends first or N is unreasonable."
  (when (<= 0 n +artwork-max+)
    (let* ((b (make-array n :element-type '(unsigned-byte 8)))
           (got (read-sequence b in)))
      (and (= got n) b))))

(defun %be (b start n)
  "N bytes of B from START, big-endian."
  (let ((v 0)) (dotimes (i n v) (setf v (+ (* v 256) (aref b (+ start i)))))))

(defun %syncsafe (b start)
  "ID3v2's 28-bit integer: four bytes of seven bits."
  (let ((v 0)) (dotimes (i 4 v) (setf v (+ (* v 128) (logand (aref b (+ start i)) #x7F))))))

(defun %image-in (b start end)
  "The image at START in B (to END), as (values octets type), if it is one."
  (let ((type (%image-type b start)))
    (when (and type (< start end))
      (values (subseq b start end) type))))

;;; ---- ID3v2 -----------------------------------------------------------------------------------

(defun %unsynchronise (b)
  "ID3v2's unsynchronisation undone: every FF 00 becomes FF."
  (let ((out (make-array (length b) :element-type '(unsigned-byte 8) :fill-pointer 0)))
    (loop with i = 0 while (< i (length b))
          do (vector-push (aref b i) out)
             (if (and (= (aref b i) #xFF) (< (1+ i) (length b)) (zerop (aref b (1+ i))))
                 (incf i 2)
                 (incf i)))
    (coerce out '(simple-array (unsigned-byte 8) (*)))))

(defun %skip-terminated (b at encoding end)
  "Past a string at AT ending in its encoding's terminator: one zero byte for Latin-1 and UTF-8 (0 and 3), two
   (on an even offset from AT) for UTF-16 (1 and 2)."
  (if (member encoding '(1 2))
      (loop for i from at below (1- end) by 2
            when (and (zerop (aref b i)) (zerop (aref b (1+ i)))) return (+ i 2)
            finally (return end))
      (let ((z (position 0 b :start at :end end))) (if z (1+ z) end))))

(defun %apic (b start end v22)
  "An APIC (PIC in v2.2) frame's body at START: (values picture-type image-start)."
  (let* ((encoding (aref b start))
         (after-mime (if v22
                         (+ start 1 3)        ; a three-letter image format, JPG or PNG
                         (let ((z (position 0 b :start (1+ start) :end end))) (if z (1+ z) end))))
         (ptype (if (< after-mime end) (aref b after-mime) 0))
         (image (%skip-terminated b (1+ after-mime) encoding end)))
    (values ptype image)))

(defun %id3-artwork (in)
  (let ((h (%read-octets in 10)))
    (when (and h (= (aref h 0) 73) (= (aref h 1) 68) (= (aref h 2) 51))     ; "ID3"
      (let* ((major (aref h 3)) (flags (aref h 5)) (size (%syncsafe h 6))
             (v22 (= major 2))
             (body (%read-octets in size)))
        (when body
          (when (and (logtest flags #x80) (< major 4)) (setf body (%unsynchronise body)))
          (let ((at 0) (n (length body)) (best nil) (best-type nil))
            ;; v2.3 and v2.4 may have an extended header; skip it
            (when (and (logtest flags #x40) (not v22) (>= n 4))
              (incf at (if (= major 4) (%syncsafe body 0) (+ 4 (%be body 0 4)))))
            (loop
              (let ((hl (if v22 6 10)))
                (when (> (+ at hl) n) (return))
                (when (zerop (aref body at)) (return))                    ; padding
                (let* ((id (map 'string #'code-char (subseq body at (+ at (if v22 3 4)))))
                       (fsize (cond (v22 (%be body (+ at 3) 3))
                                    ((= major 4) (%syncsafe body (+ at 4)))
                                    (t (%be body (+ at 4) 4))))
                       (fstart (+ at hl)) (fend (min n (+ fstart fsize))))
                  (when (or (<= fsize 0) (> fstart n)) (return))
                  (when (string= id (if v22 "PIC" "APIC"))
                    (multiple-value-bind (ptype image) (%apic body fstart fend v22)
                      (when (and (or (null best) (= ptype 3)) (%image-type body image))
                        (setf best (cons image fend) best-type ptype))))
                  (when (eql best-type 3) (return))
                  (setf at fend))))
            (when best (%image-in body (car best) (cdr best)))))))))

;;; ---- MP4 ---------------------------------------------------------------------------------------

(defun %mp4-box (in)
  "The next box's (values type size header-length) at the stream's position, or NIL."
  (let ((h (%read-octets in 8)))
    (when h
      (let ((size (%be h 0 4)) (type (map 'string #'code-char (subseq h 4 8))))
        (cond ((= size 1) (let ((x (%read-octets in 8))) (and x (values type (%be x 0 8) 16))))
              ((= size 0) (values type (- (file-length in) (- (file-position in) 8)) 8))
              (t (values type size 8)))))))

(defun %mp4-find (in end path)
  "Down PATH (box types) from the stream's position to END: the stream at the last box's body, and its end."
  (if (null path)
      (values (file-position in) end)
      (loop
        (when (>= (+ (file-position in) 8) end) (return nil))
        (let ((at (file-position in)))
          (multiple-value-bind (type size hl) (%mp4-box in)
            (unless (and type (>= size hl)) (return nil))
            (if (string= type (first path))
                (progn
                  ;; meta is a full box: four bytes of version and flags before its children
                  (when (string= type "meta") (%read-octets in 4))
                  (return (%mp4-find in (+ at size) (rest path))))
                (file-position in (+ at size))))))))

(defun %mp4-artwork (in)
  (file-position in 0)
  (multiple-value-bind (at end) (%mp4-find in (file-length in) '("moov" "udta" "meta" "ilst" "covr" "data"))
    (when at
      ;; data: four bytes of type (13 JPEG, 14 PNG), four of locale, then the image
      (let ((b (%read-octets in (- end at))))
        (when (and b (> (length b) 8)) (%image-in b 8 (length b)))))))

;;; ---- FLAC --------------------------------------------------------------------------------------

(defun %flac-artwork (in)
  (file-position in 0)
  (let ((magic (%read-octets in 4)))
    (when (and magic (equalp magic #(102 76 97 67)))                       ; "fLaC"
      (loop
        (let ((h (%read-octets in 4)))
          (unless h (return nil))
          (let ((last (logtest (aref h 0) #x80)) (type (logand (aref h 0) #x7F)) (len (%be h 1 3)))
            (if (= type 6)
                (let ((b (%read-octets in len)))
                  (unless b (return nil))
                  ;; picture type, MIME (length + text), description (length + text), width, height,
                  ;; depth, colours, then the data's length and the data
                  (let* ((mlen (%be b 4 4)) (dat (+ 8 mlen)) (dlen (%be b dat 4))
                         (at (+ dat 4 dlen 16)) (n (%be b at 4)))
                    (return (%image-in b (+ at 4) (min (length b) (+ at 4 n))))))
                (progn (file-position in (+ (file-position in) len))
                       (when last (return nil))))))))))

;;; ---- the one entry -------------------------------------------------------------------------------

(defun track-artwork (path)
  "PATH's own cover: (values octets type), TYPE :jpeg or :png, or NIL when it has none (or cannot be read)."
  (ignore-errors
    (with-open-file (in path :element-type '(unsigned-byte 8))
      (let ((type (string-downcase (or (pathname-type path) ""))))
        (cond ((member type '("m4a" "mp4" "m4v" "mov" "m4b" "aac") :test #'string=) (%mp4-artwork in))
              ((string= type "flac")
               ;; OR would keep only the first value of the first: the type would be lost
               (multiple-value-bind (b kind) (%flac-artwork in)
                 (if b (values b kind) (progn (file-position in 0) (%id3-artwork in)))))
              (t (%id3-artwork in)))))))
