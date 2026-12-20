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
           #:+width+ #:+picture-h+ #:+row-h+ #:*library*))

(in-package #:warp-media-glass)

(defconstant +width+ 512 "32 macroblocks.")
(defconstant +picture-h+ 288 "18 macroblocks: 512 x 288 is 16:9.")
(defconstant +row-h+ 32 "2 macroblocks.")
(defconstant +seek-h+ 16 "The seek bar: one macroblock tall.")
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

(defun %picture-h (c)
  "16:9 of the window's width, in whole macroblocks: +PICTURE-H+ at the 512-pixel width the
   window was drawn for, and no black bars in a narrower one (a phone's 393 points) -- but never
   taller than the window: in one wider than 16:9 (a desk's film filling its window) the picture
   ran past the bottom, cut off, and a video plane under it could not be found in place."
  (* 16 (max 1 (min (round (* (viewport-width c) 9) (* 16 16))
                    ;; and the transport and seek rows below it kept in the window: capped at
                    ;; the whole height, a film in a wide window put its stop button off the end
                    (floor (- (viewport-height c) +row-h+ +seek-h+) 16)))))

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
         (x (extent-x e)) (y (extent-y e)) (w (extent-w e)) (h (extent-h e))
         (sel (getf (p-state p) :selected)))
    (ecase (p-type p)
      (m:media-picture (when (eq (%paint-picture fb p x y w h) :plane) (push p *plane-only*)))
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
       (g:fb-text-baseline fb (+ x 10) (g:row-baseline y h 12) (format nil "[ ~a ]" (%cell p 0))
                           :size 12 :color g:+fg+))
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

(defvar *plane-only* nil
  "The picture presentations this pass showed on the hardware video plane without changing a pixel
   (GLASS:*VIDEO-PLANE-HOOK*): a pass that painted only those leaves the window clean.")

(defun %paint-picture (fb p x y w h)
  "Rule 9's hole, filled: scale the frame into the band, letterboxed on black, and the caption
   in the bottom-left because the caption is the part that is true for everyone.  :PLANE when the
   frame went to a hardware video plane and no pixel here changed."
  (let* ((node (p-object p)) (f (m:node-frame node)))
    (cond
      ((null f)
       (setf (glass:fb-video fb) nil)
       (glass:fb-rect fb x y w h +mat+)
       (g:fb-text-baseline fb (+ x 10) (+ y (floor h 2)) (princ-to-string (%cell p 0)) :size 11 :color g:+dim+))
      (t (%blit-frame fb f x y w h)))))

(defun %blit-frame (fb f x y w h)
  (if (m:vf-y f)
      (%blit-frame-yuv fb f x y w h)
      (%blit-frame-rgb fb f x y w h)))

(defun %blit-frame-yuv (fb f x y w h)
  "A Y'CbCr frame (WARP-MEDIA:*FRAME-FORMAT* :I420) into an :I420 framebuffer: planes straight
   in, scaled nearest-neighbour, letterboxed -- never through RGB.  Or, where the display has a
   video plane that takes it (GLASS:*VIDEO-PLANE-HOOK*), not into the framebuffer at all: its
   place is painted the plane's key, once, and :PLANE is answered while that holds."
  (let* ((fw (m:vf-w f)) (fh (m:vf-h f))
         (scale (min (/ w fw) (/ h fh)))
         (dw (max 1 (floor (* fw scale)))) (dh (max 1 (floor (* fh scale))))
         (ox (+ x (floor (- w dw) 2))) (oy (+ y (floor (- h dh) 2)))
         (hook glass:*video-plane-hook*)
         ;; the plane's place on whole 2 x 2 blocks, so the key reads back the same everywhere in
         ;; an :I420 framebuffer (FB-VIDEO-KEYED-P); the odd column or row left is the mat's
         (ex (+ ox (logand ox 1))) (ey (+ oy (logand oy 1)))
         (ew (logandc2 (- (+ ox dw) ex) 1)) (eh (logandc2 (- (+ oy dh) ey) 1))
         (key (and hook (> ew 3) (> eh 3)
                   (funcall hook (m:vf-y f) (m:vf-u f) (m:vf-v f) fw fh fw (ceiling fw 2) ew eh))))
    (when (< dh h) (glass:fb-rect fb x y w (- oy y) +mat+) (glass:fb-rect fb x (+ oy dh) w (- (+ y h) oy dh) +mat+))
    (when (< dw w) (glass:fb-rect fb x oy (- ox x) dh +mat+) (glass:fb-rect fb (+ ox dw) oy (- (+ x w) ox dw) dh +mat+))
    (cond (key
           (progn
             (when (> ex ox) (glass:fb-rect fb ox oy 1 dh +mat+))
             (when (> ey oy) (glass:fb-rect fb ox oy dw 1 +mat+))
             (when (< (+ ex ew) (+ ox dw)) (glass:fb-rect fb (+ ex ew) oy (- (+ ox dw) ex ew) dh +mat+))
             (when (< (+ ey eh) (+ oy dh)) (glass:fb-rect fb ox (+ ey eh) dw (- (+ oy dh) ey eh) +mat+))
             (if (glass:fb-show-video fb ex ey ew eh key) :painted :plane)))
          (t (setf (glass:fb-video fb) nil)
             (glass:fb-blit-yuv fb ox oy dw dh (m:vf-y f) (m:vf-u f) (m:vf-v f) fw fh fw (ceiling fw 2))))))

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

(defun %damage-box (deltas)
  "The box (X Y W H) DELTAS painted, leaving out pictures shown on a video plane; NIL for none."
  (let ((x0 nil) (y0 0) (x1 0) (y1 0))
    (flet ((add (e)
             (when e
               (let ((ex (extent-x e)) (ey (extent-y e)))
                 (if x0
                     (setf x0 (min x0 ex) y0 (min y0 ey)
                           x1 (max x1 (+ ex (extent-w e))) y1 (max y1 (+ ey (extent-h e))))
                     (setf x0 ex y0 ey x1 (+ ex (extent-w e)) y1 (+ ey (extent-h e))))))))
      (dolist (d deltas)
        (let ((p (warp:delta-presentation d)))
          (case (warp:delta-kind d)
            (:gone (add (warp:delta-extent d)))
            (:moved (let ((e (p-extent p)))
                      (add e)
                      (add (list (- (extent-x e) (warp:delta-dx d)) (- (extent-y e) (warp:delta-dy d))
                                 (extent-w e) (extent-h e)))))
            (t (add (warp:delta-from d))
               (unless (and (eq (warp:delta-kind d) :changed) (member p *plane-only*))
                 (add (p-extent p)))))))
      (and x0 (list x0 y0 (- x1 x0) (- y1 y0))))))

(defun make-media-window (fb library &key (budget 3000) (invoker :owner) projection)
  "The WM surface contract: (values on-key on-pointer dirty-p copy-p close-fn consumer)."
  (let ((c (attach-fb (or projection (m:library-projection library)) :fb fb :budget budget :invoker invoker)))
    (glass:with-fb-locked (fb) (glass:fb-fill fb g:+bg+))
    (values
     (lambda (down keysym)
       (when down
         (case keysym
           (#xff1b (when (consumer-menu c) (close-menu c) t))                 ; Escape
           (#x20 (m:toggle (m:library-player library)) t)                    ; space
           (#xff51 (m:skip (m:library-player library) -10) t)                ; Left
           (#xff53 (m:skip (m:library-player library) 10) t)                 ; Right
           (t nil))))
     (lambda (mask x y) (g:on-pointer c mask x y))
     ;; DIRTY-P: the box (X Y W H) the pass painted, so only that is copied and shown -- and
     ;; clean when all it did was hand frames to a video plane (*PLANE-ONLY*)
     (lambda () (let ((*plane-only* nil)) (%damage-box (tick c))))
     nil
     (lambda () (detach c))
     c)))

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
