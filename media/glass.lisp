;;;; media/glass.lisp — the media player as framebuffer writes.
;;;;
;;;; THE PICTURE IS BLITTED HERE AND NOWHERE ELSE.  The frame's RGB rides on the domain object;
;;;; its fingerprint carries only the caption, the size and the frame number.  So a new frame is
;;;; one :changed delta on the picture's extent, this file paints it, and glass finds exactly that
;;;; rectangle dirty — which is also what the WebRTC encoder then ships as VP8 to a phone.  A
;;;; film decoded from VP8 by cassette, painted here, and encoded back to VP8 by webrtc-media:
;;;; the whole round trip is Lisp.
;;;;
;;;; Geometry snaps to 16 (rule 3): the picture band is 18 macroblocks tall, the transport 2, rows
;;;; 2, and the window is 32 wide — so every extent this encoding claims is exactly the set of
;;;; tiles glass will find dirty.

(defpackage #:warp-media-glass
  (:use #:cl #:warp)
  (:local-nicknames (#:m #:warp-media) (#:g #:warp-glass))
  (:export #:media-fb-consumer #:attach-fb #:make-media-window #:make-media-surface #:register
           #:+width+ #:+picture-h+ #:+row-h+ #:*library* #:*theater*))

(in-package #:warp-media-glass)

(defconstant +width+ 512 "32 macroblocks.")
(defconstant +picture-h+ 288 "18 macroblocks: 512 x 288 is 16:9.")
(defconstant +row-h+ 32 "2 macroblocks.")
(defconstant +control-w+ 48 "3 macroblocks per control.")

(defparameter +head-bg+ #x1e2530)
(defparameter +mat+ #x000000 "Behind the picture.")
(defparameter +playing+ #x5abe82)
(defparameter +control-bg+ #x232a36)

;;; ---- the consumer -----------------------------------------------------------------------------------

(defclass media-fb-consumer (m:media-consumer g:fb-consumer) ())

(defun attach-fb (projection &rest initargs)
  (apply #'warp:attach projection :class 'media-fb-consumer
         (append initargs (list :view 'm:media-view :row-height +row-h+))))

;;; ---- where things are ---------------------------------------------------------------------------------

(defconstant +seek-h+ 16 "The seek bar: one macroblock tall.")
(defconstant +rows-kept+ 4 "List rows kept in view under a picture, outside THEATER.")

(defvar *theater* t
  "True: a window WIDER THAN IT IS TALL with a picture -- a turned phone -- is THEATER, the picture the whole
   window.  NIL where windows are wide as a rule (a Mac's desk): the picture shares the window with the
   transport, the seek bar and the list.")

(defun %picture-h (c)
  "16:9 of the window's width, in whole macroblocks: +PICTURE-H+ at the 512-pixel width the
   window was drawn for, and no black bars in a narrower one (a phone's 393 points).  A window
   WIDER THAN IT IS TALL with a picture -- a turned phone -- is THEATER (*THEATER*): the picture is
   the whole window (letterboxed), and the transport, seek bar and list lie below it, out of view.
   Otherwise a picture is never so tall that the transport, the seek bar and +ROWS-KEPT+ rows of the
   list do not fit under it (a wide window's 16:9 is taller than the window): it is letterboxed."
  (let ((natural (* 16 (max 1 (round (* (viewport-width c) 9) (* 16 16))))))
    (cond ((not (m:has-picture-p c)) natural)
          ((and *theater* (m:has-video-p c) (> (viewport-width c) (viewport-height c))) (viewport-height c))
          (t (let ((room (- (viewport-height c) +row-h+ +seek-h+ (* +rows-kept+ +row-h+))))
               (max (* 16 4) (min natural (* 16 (floor room 16)))))))))

(defmethod m:picture-height ((c media-fb-consumer)) (%picture-h c))

(defmethod m:picture-place ((c media-fb-consumer))
  (snap-extent 0 0 (viewport-width c) (%picture-h c)))

(defun %transport-y (c) (if (m:has-picture-p c) (%picture-h c) 0))

(defmethod m:transport-place ((c media-fb-consumer))
  ;; the title/clock row takes what the four controls leave
  (snap-extent 0 (%transport-y c) (- (viewport-width c) (* 4 +control-w+)) +row-h+))

(defmethod m:control-place ((c media-fb-consumer) kind)
  (let ((i (ecase kind (:prev 0) (:toggle 1) (:next 2) (:stop 3))))
    (snap-extent (+ (- (viewport-width c) (* 4 +control-w+)) (* i +control-w+))
                 (%transport-y c) +control-w+ +row-h+)))

(defparameter +seek-empty+ #x2a3240)
(defparameter +seek-filled+ #x5abe82)
(defparameter +seek-head+ #xdce4ec)

(defmethod m:seek-place ((c media-fb-consumer) index)
  (let ((cw (floor (viewport-width c) m:+seek-cells+)))
    (snap-extent (* index cw) (+ (%transport-y c) +row-h+) cw +seek-h+)))

(defmethod m:list-top ((c media-fb-consumer)) (+ (%transport-y c) +row-h+ +seek-h+))

(defmethod m:row-place ((c media-fb-consumer) index prev-key)
  (declare (ignore prev-key))
  (snap-extent 0 (+ (m:list-top c) (- (* index +row-h+) (consumer-scroll-y c)))
               (viewport-width c) +row-h+))

;;; ---- painting ---------------------------------------------------------------------------------------------

(defun %cell (p n) (nth n (p-fingerprint p)))

(defmethod g:paint (fb p (view (eql 'm:media-view)))
  (let* ((e (p-extent p))
         (x (extent-x e)) (y (extent-y e))
         ;; an extent is whole macroblocks, and a window need not be (a Mac's is any width): what lies past
         ;; the framebuffer's edge is not drawn, so right-aligned text and the letterbox use the edge itself
         (w (max 0 (min (extent-w e) (- (glass:fb-width fb) x)))) (h (extent-h e))
         (sel (getf (p-state p) :selected)))
    (ecase (p-type p)
      (m:media-picture (%paint-picture fb p x y w h))
      (m:media-transport
       (glass:fb-rect fb x y w h +head-bg+)
       (g:fb-text-baseline fb (+ x 8) (g:row-baseline y h 12) (%clip (princ-to-string (%cell p 0)) (- w 120) 6)
                           :size 12 :color g:+fg+)
       (let ((s (princ-to-string (%cell p 1))))
         (g:fb-text-baseline fb (- (+ x w) 8 (glass:text-width s :size 11)) (g:row-baseline y h 11) s
                             :size 11 :color (case (%cell p 2) (:playing +playing+) (:error g:+bad+) (t g:+dim+)))))
      (m:media-seek
       (glass:fb-rect fb x y w h g:+bg+)
       (glass:fb-rect fb x (+ y 6) w 4 (ecase (%cell p 0)
                                          (:empty +seek-empty+) (:filled +seek-filled+) (:head +seek-head+))))
      (m:media-control
       (glass:fb-rect fb x y w h (if sel g:+row-sel+ +control-bg+))
       (glass:fb-vline fb x y h g:+bg+)
       ;; the glyph cell is an icon name: drawn as the icon, or as its text fallback if this
       ;; encoding cannot draw it ("PAUSE" in a 48-pixel box was clipped on a phone)
       (let* ((cell (%cell p 0)) (sz 20))
         (unless (and (keywordp cell)
                      (g:fb-icon fb cell (+ x (floor (- w sz) 2)) (+ y (floor (- h sz) 2)) sz g:+fg+))
           (let ((s (let ((ic (and (keywordp cell) (warp:icon cell))))
                      (if ic (warp::icon-fallback ic) (princ-to-string cell)))))
             (g:fb-text-baseline fb (+ x (floor (- w (glass:text-width s :size 13)) 2)) (g:row-baseline y h 13) s
                                 :size 13 :color g:+fg+)))))
      (m:media-head
       (glass:fb-rect fb x y w h +head-bg+)
       (g:fb-text-baseline fb (+ x 8) (g:row-baseline y h 12)
                           (format nil "~a ~a" (if (eq (%cell p 2) :up) "<" "") (%cell p 0))
                           :size 12 :color g:+fg+)
       (let ((s (princ-to-string (%cell p 1))))
         (g:fb-text-baseline fb (- (+ x w) 8 (glass:text-width s :size 10)) (g:row-baseline y h 10) s
                             :size 10 :color g:+dim+)))
      (m:media-dir
       (glass:fb-rect fb x y w h (if sel g:+row-sel+ g:+row-bg+))
       ;; a place (the person's Music, a folder they chose) is named, and its path is beside it
       (g:fb-text-baseline fb (+ x 10) (g:row-baseline y h 12)
                           (if (eq (%cell p 2) :place) (format nil "> ~a" (%cell p 0)) (format nil "[ ~a ]" (%cell p 0)))
                           :size 12 :color g:+fg+)
       (let ((s (princ-to-string (%cell p 1))))
         (when (plusp (length s))
           (g:fb-text-baseline fb (- (+ x w) 10 (glass:text-width s :size 10)) (g:row-baseline y h 10) s
                               :size 10 :color g:+dim+))))
      (m:media-track
       (let ((st (%cell p 2)))
         (glass:fb-rect fb x y w h (if sel g:+row-sel+ g:+row-bg+))
         (g:fb-text-baseline fb (+ x 10) (g:row-baseline y h 12)
                             (format nil "~a ~a" (case st (:playing ">") (:paused "||") (:track " ") (t "*"))
                                     (%clip (princ-to-string (%cell p 0)) (- w 80) 6))
                             :size 12 :color (if (member st '(:playing :paused :loading)) +playing+ g:+fg+))
         (let ((s (princ-to-string (%cell p 1))))
           (g:fb-text-baseline fb (- (+ x w) 10 (glass:text-width s :size 10)) (g:row-baseline y h 10) s
                               :size 10 :color g:+dim+)))))))

(defun %clip (s px approx-char-w)
  (let ((max (max 1 (floor px approx-char-w))))
    (if (> (length s) max) (subseq s 0 max) s)))

(defun %paint-picture (fb p x y w h)
  "Rule 9's hole, filled: scale the frame into the band, letterboxed on black, and the caption
   in the bottom-left because the caption is the part that is true for everyone."
  (let* ((node (p-object p)) (f (m:node-frame node)))
    (cond
      ((and (null f) (m:node-cover node) (%cover-frame (m:node-cover node)))
       (%blit-frame-rgb fb (%cover-frame (m:node-cover node)) x y w h))
      ((null f)
       (glass:fb-rect fb x y w h +mat+)
       (g:fb-text-baseline fb (+ x 10) (+ y (floor h 2)) (princ-to-string (%cell p 0)) :size 11 :color g:+dim+))
      (t (%blit-frame fb f x y w h)))))

(defvar *cover* nil "(bytes . frame): the last cover decoded, as an RGB frame, so a repaint does not decode again.")

(defun %cover-frame (bytes)
  "BYTES (a JPEG or PNG) as an RGB VIDEO-FRAME, decoded once (pigment); NIL if they do not decode."
  (if (eq bytes (car *cover*))
      (cdr *cover*)
      (let* ((img (ignore-errors (pigment:decode-image-bytes bytes)))
             (frame (when (and img (plusp (pigment:img-w img)) (plusp (pigment:img-h img)))
                      (let* ((w (pigment:img-w img)) (h (pigment:img-h img)) (rgba (pigment:img-rgba img))
                             (rgb (make-array (* w h 3) :element-type '(unsigned-byte 8))))
                        (dotimes (i (* w h))
                          (setf (aref rgb (* 3 i)) (aref rgba (* 4 i))
                                (aref rgb (+ (* 3 i) 1)) (aref rgba (+ (* 4 i) 1))
                                (aref rgb (+ (* 3 i) 2)) (aref rgba (+ (* 4 i) 2))))
                        (m::make-video-frame :w w :h h :rgb rgb)))))
        (setf *cover* (cons bytes frame))
        frame)))

(defun %blit-frame (fb f x y w h)
  (if (m:vf-y f)
      (%blit-frame-yuv fb f x y w h)
      (%blit-frame-rgb fb f x y w h)))

(defun %blit-frame-yuv (fb f x y w h)
  "A Y'CbCr frame (WARP-MEDIA:*FRAME-FORMAT* :I420) into an :I420 framebuffer: planes straight
   in, scaled nearest-neighbour, letterboxed -- never through RGB."
  (let* ((fw (m:vf-w f)) (fh (m:vf-h f))
         (scale (min (/ w fw) (/ h fh)))
         (dw (max 1 (floor (* fw scale)))) (dh (max 1 (floor (* fh scale))))
         (ox (+ x (floor (- w dw) 2))) (oy (+ y (floor (- h dh) 2))))
    (when (< dh h) (glass:fb-rect fb x y w (- oy y) +mat+) (glass:fb-rect fb x (+ oy dh) w (- (+ y h) oy dh) +mat+))
    (when (< dw w) (glass:fb-rect fb x oy (- ox x) dh +mat+) (glass:fb-rect fb (+ ox dw) oy (- (+ x w) ox dw) dh +mat+))
    (glass:fb-blit-yuv fb ox oy dw dh (m:vf-y f) (m:vf-u f) (m:vf-v f) fw fh fw (ceiling fw 2))))

(defun %blit-frame-rgb (fb f x y w h)
  "Nearest-neighbour scale of the frame's RGB into the WxH band at (X,Y), aspect preserved.
   Writes the framebuffer's pixel vector directly: this runs 30 times a second."
  (declare (optimize (speed 3) (safety 0)))
  (let* ((fw (m:vf-w f)) (fh (m:vf-h f))
         (rgb (m:vf-rgb f))
         (scale (min (/ w fw) (/ h fh)))
         (dw (max 1 (floor (* fw scale)))) (dh (max 1 (floor (* fh scale))))
         (ox (+ x (floor (- w dw) 2))) (oy (+ y (floor (- h dh) 2)))
         (px (glass:fb-pixels fb)) (stride (glass:fb-width fb))
         (fbh (glass:fb-height fb)))
    (declare (type fixnum fw fh dw dh ox oy stride fbh)
             (type (simple-array (unsigned-byte 8) (*)) rgb)
             (type (simple-array (unsigned-byte 32) (*)) px))
    ;; the mat, where the picture does not reach
    (when (< dh h) (glass:fb-rect fb x y w (- oy y) +mat+) (glass:fb-rect fb x (+ oy dh) w (- (+ y h) oy dh) +mat+))
    (when (< dw w) (glass:fb-rect fb x oy (- ox x) dh +mat+) (glass:fb-rect fb (+ ox dw) oy (- (+ x w) ox dw) dh +mat+))
    ;; The source column of each destination column, once per frame rather than a FLOOR per
    ;; pixel, already clipped to the framebuffer: X0..X1 are the destination columns that land.
    (let* ((x0 (max 0 (- ox))) (x1 (min dw (- stride ox)))
           (xmap (%blit-xmap fw dw)))
      (declare (type fixnum x0 x1) (type (simple-array fixnum (*)) xmap))
      (dotimes (dy dh)
        (let* ((sy (min (1- fh) (floor (* dy fh) dh)))
               (srow (* 3 sy fw))
               (ty (+ oy dy)))
          (declare (type fixnum sy srow ty))
          (when (and (>= ty 0) (< ty fbh))
            (let ((drow (+ (* ty stride) ox)))
              (declare (type fixnum drow))
              (loop for dx of-type fixnum from x0 below x1
                    do (let ((si (+ srow (aref xmap dx))))
                         (declare (type fixnum si))
                         (setf (aref px (+ drow dx))
                               (logior (ash (aref rgb si) 16) (ash (aref rgb (+ si 1)) 8)
                                       (aref rgb (+ si 2)))))))))))
    (glass:fb-touch fb)))

(defun %blit-xmap (fw dw)
  "For each of DW destination columns, the byte offset in a source row (3 per pixel) of the
   column nearest-neighbour picks from FW.  DW divisions a frame instead of one per pixel."
  (let ((m (make-array dw :element-type 'fixnum)))
    (dotimes (dx dw m)
      (setf (aref m dx) (* 3 (min (1- fw) (floor (* dx fw) dw)))))))

;;; ---- a window -------------------------------------------------------------------------------------------------

(defvar *library* nil "The library the desktop's Media windows share, made on first open.")

(defun %session-mixer ()
  (let ((f (find-symbol "SESSION-MIXER" "GLASS")))
    (and f (fboundp f) (ignore-errors (funcall f)))))

(defun make-media-window (fb library &key (budget 3000) (invoker :owner) projection)
  "The WM surface contract: (values on-key on-pointer dirty-p copy-p close-fn consumer)."
  (let ((c (attach-fb (or projection (m:library-projection library)) :fb fb :budget budget :invoker invoker))
        ;; WHAT WAS SEEN LAST PASS, so an idle window costs nothing (below); and input since, which forces one
        (seen nil) (poked t) (looked 0))
    (glass:with-fb-locked (fb) (glass:fb-fill fb g:+bg+))
    (flet ((poke () (setf poked t)))
      (values
       (lambda (down keysym)
         (poke)
         (when down
           (case keysym
             (#xff1b (when (consumer-menu c) (close-menu c) t))                 ; Escape
             (#x20 (m:toggle (m:library-player library)) t)                    ; space
             (#xff51 (m:skip (m:library-player library) -10) t)                ; Left
             (#xff53 (m:skip (m:library-player library) 10) t)                 ; Right
             (t nil))))
       (lambda (mask x y) (poke) (g:on-pointer c mask x y))
       ;; DIRTY-P, ASKED EVERY FRAME.  A warp pass is the whole pipeline -- the query re-run, laid out, diffed --
       ;; about 3 ms on a Mac, and the desk asks at the display's rate (120 a second): an idle Media was a third
       ;; of a core.  So a pass runs only when something it shows may have changed: a film playing (every
       ;; frame), or a machine whose decoder runs in the pass; input; the player's state,
       ;; track, frame or second; the folder, the scroll, the selection, an open menu, the window's size; work
       ;; a pass left for the next (its budget); and, twice a second, a look anyway (a file arriving in the
       ;; folder, which the listing re-reads every two seconds).
       (lambda ()
         (let* ((p (m:library-player library))
                (now (get-internal-real-time))
                (sig (list (m:player-state p) (m:player-track p) (m:player-frame-no p)
                           (floor (or (ignore-errors (m:player-position p)) 0))
                           (m:player-has-video-p p) (m:library-folder library)
                           (consumer-scroll-y c) (consumer-selected c) (consumer-menu c)
                           (glass:fb-width fb) (glass:fb-height fb))))
           (if (or poked (plusp (consumer-deferred c)) (not (equal sig seen))
                   ;; a film playing: its picture is new every frame, and a pass is what takes the next one off
                   ;; the queue (PLAYER-FRAME-CURRENT); in cooperative mode the pass is where the decoder runs
                   (and (eq (m:player-state p) :playing) (m:player-has-video-p p))
                   m:*cooperative*
                   (> (- now looked) (floor internal-time-units-per-second 2)))
               (progn (setf poked nil seen sig looked now)
                      (and (tick c) t))
               nil)))
       nil
       (lambda () (detach c))
       c))))

(defun make-media-surface (fb)
  "MAKE-FN for ADD-SURFACE / REGISTER-APP: one shared library on the session mixer."
  (unless *library*
    (setf *library* (m:make-library :mixer (%session-mixer))))
  (make-media-window fb *library*))

(defun register (&key (label "Media") (width +width+) (height 640))
  "Put the player in the glass desktop's root menu, as a surface app — no McCLIM anywhere."
  (let ((fn (and (find-package "CLIM-GLASS") (find-symbol "REGISTER-APP" "CLIM-GLASS"))))
    (when (and fn (fboundp fn))
      (funcall fn label (list :surface #'make-media-surface :title label :width width :height height))
      label)))
