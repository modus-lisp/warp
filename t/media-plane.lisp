;;;; t/media-plane.lisp — the player handing frames to a hardware video plane (GLASS:*VIDEO-PLANE-HOOK*).
;;;;   run:  $LISP --dynamic-space-size 2048 --non-interactive --load t/media-plane.lisp
;;;; A stand-in hook records what it was offered and takes it.  The picture's place is then the
;;;; key, painted once; later frames change no pixel and leave the window clean; a menu drawn over
;;;; the place is noticed and the key put back; a hook that declines gets the picture drawn.

(load (merge-pathnames "quicklisp/setup.lisp" (user-homedir-pathname)))
(handler-bind ((warning #'muffle-warning))
  (let ((*standard-output* (make-broadcast-stream)))
    (asdf:load-system :warp-media/glass)))

(defpackage #:warp-media-plane-test (:use #:cl #:warp)) (in-package #:warp-media-plane-test)
(defvar *fails* 0)
(defun ok (n p) (format t "~&  ~:[FAIL~;ok  ~] ~a~%" p n) (unless p (incf *fails*)))

(defparameter *clip* (merge-pathnames "vectors/t5-av.webm" (asdf:system-source-directory "cassette")))
(defparameter +key+ #xFF00FE)
(defvar *offers* nil)
(defvar *take* t)
(defun hook (y u v fw fh ys cs w h)
  (push (list (length y) (length u) (length v) fw fh ys cs w h) *offers*)
  (and *take* +key+))

(defun frame (n)
  (let* ((wp (cassette:open-media *clip* :audio nil)) (pic nil))
    (dotimes (i n) (setf pic (cassette:next-video-frame wp)))
    (let ((warp-media:*frame-format* :i420)) (warp-media::%picture->frame pic n))))

(format t "~&== one frame, then the next~%")
(let* ((glass:*video-plane-hook* #'hook)
       (f1 (frame 1)) (f2 (frame 2))
       (fb (glass:make-framebuffer 400 300 0 :i420)))
  (let ((r1 (warp-media-glass::%blit-frame fb f1 10 11 380 280))
        (v (glass:fb-video fb)))
    (ok (format nil "the first frame paints the key (~s)" r1) (eq r1 :painted))
    (ok (format nil "FB-VIDEO says where, on whole 2x2 blocks (~s)" v)
        (and v (every #'evenp (subseq v 0 4)) (eql (fifth v) +key+)))
    (destructuring-bind (x y w h key) v
      (declare (ignore key))
      (ok "the place reads back the key's round trip"
          (let ((k (glass:fb-get-keyed fb +key+)))
            (loop for yy from y below (+ y h) by 7
                  always (loop for xx from x below (+ x w) by 5 always (eql (glass:fb-get fb xx yy) k)))))
      (ok "the hook was offered the frame's planes and the place's size"
          (destructuring-bind (ny nu nv fw fh ys cs ow oh) (first *offers*)
            (and (= ny (* fw fh)) (= nu nv (* (ceiling fw 2) (ceiling fh 2))) (= ys fw) (= cs (ceiling fw 2))
                 (= ow w) (= oh h)))))
    (let ((r2 (warp-media-glass::%blit-frame fb f2 10 11 380 280)))
      (ok (format nil "the next frame changes no pixel (~s)" r2) (eq r2 :plane)))
    ;; a menu over the picture, then the frame again
    (glass:fb-rect fb 50 50 40 40 #x334455)
    (let ((r3 (warp-media-glass::%blit-frame fb f2 10 11 380 280)))
      (ok (format nil "something drawn over the place is seen, the key put back (~s)" r3) (eq r3 :painted)))
    (let* ((*take* nil) (r4 (warp-media-glass::%blit-frame fb f2 10 11 380 280)))
      (ok (format nil "a hook that declines: the picture is drawn (~:[not :PLANE~;:PLANE~]), FB-VIDEO cleared" (eq r4 :plane))
          (and (not (eq r4 :plane)) (null (glass:fb-video fb))
               (> (length (remove-duplicates (coerce (subseq (glass:fb-y fb) (* 150 400) (* 151 400)) 'list))) 10))))))

;;; twice: the window it was drawn for, and one wider than 16:9 (the T420's Media filling the
;;; desk), where the picture used to run past the bottom and be painted again every frame
(dolist (size '((512 440) (1358 560)))
(format t "~&== the window (~{~d~^ x ~}): frames go by, the picture's place stays clean~%" size)
(let* ((glass:*default-fb-format* :i420)
       (glass:*video-plane-hook* #'hook)
       (warp-media:*frame-format* :i420)
       (warp-media:*cooperative* t)
       (root #p"/tmp/warp-media-plane/")
       (_ (progn (ensure-directories-exist root)
                 (uiop:copy-file *clip* (merge-pathnames "t5-av.webm" root))))
       (fb (glass:make-framebuffer (first size) (second size) 0))
       (lib (warp-media:make-library :root root))
       (p (warp-media:library-player lib)))
  (declare (ignore _))
  (multiple-value-bind (on-key on-pointer dirty-p) (warp-media-glass:make-media-window fb lib)
    (declare (ignore on-key on-pointer))
    (warp-media:play-path p (merge-pathnames "t5-av.webm" root))
    (let ((t0 (get-internal-real-time)) (seen '()) (passes 0) (dirty 0) (offers0 (length *offers*)) (placed nil) (into-picture 0))
      (loop until (or (member (warp-media:player-state p) '(:ended :error))
                      (> (- (get-internal-real-time) t0) (* 10 internal-time-units-per-second)))
            do (incf passes)
               (let ((d (funcall dirty-p)))
                 (when d
                   (incf dirty)
                   ;; after the first paint, a box that reaches into the picture is a frame drawn
                   (when (and (> passes 3) (consp d) placed
                              ;; (the last pass: the picture goes, its place with it)
                              (not (eq (warp-media:player-state p) :ended))
                              (< (second d) (+ (second placed) (fourth placed)))
                              (< (second placed) (+ (second d) (fourth d))))
                     (incf into-picture))))
               (let ((f (warp-media:player-frame p))) (when f (pushnew (warp-media:vf-no f) seen)))
               (when (glass:fb-video fb) (setf placed (glass:fb-video fb)))
               (sleep 0.01))
      (let ((offered (- (length *offers*) offers0)))
        (format t "~&    ~d passes, ~d dirty, ~d frames seen, ~d offered to the plane~%"
                passes dirty (length seen) offered)
        (ok (format nil "played to the end (~a)" (warp-media:player-state p)) (eq (warp-media:player-state p) :ended))
        (ok "frames went to the plane" (> offered 5))
        (ok (format nil "what the window says changed never reaches into the picture (~d times)" into-picture)
            (zerop into-picture))
        (ok (format nil "FB-VIDEO said where the picture was (~s)" placed) placed)
        (ok (format nil "the picture fits the window (~s in ~d x ~d)" placed (glass:fb-width fb) (glass:fb-height fb))
            (and placed (<= (+ (first placed) (third placed)) (glass:fb-width fb))
                 (<= (+ (second placed) (fourth placed)) (glass:fb-height fb)))))))))

(format t "~&plane: ~:[~d FAILED~;all passed~]~%" (zerop *fails*) *fails*)
(uiop:quit (if (zerop *fails*) 0 1))
