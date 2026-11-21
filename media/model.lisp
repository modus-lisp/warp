;;;; media/model.lisp — the domain: a folder of files, a transport, a clock, and a picture.
;;;;
;;;; WHAT IS SHARED AND WHAT IS THE SEAT'S.  The PLAYER is shared and so is the FOLDER: both are
;;;; arguments to the query, and two windows over one library are two views of one thing playing
;;;; — which is also the honest picture, since the session has one mixer and everybody hears the
;;;; same sound.  Selection, scroll and budget are the consumer's.  Somebody who wants a second
;;;; player wants a second library, exactly as somebody who wants a second file browser wants a
;;;; second browser.
;;;;
;;;; THE PICTURE IS RULE 9's OPAQUE NODE.  Its fingerprint is a caption, the frame's size and the
;;;; frame NUMBER — so a new frame is a :changed delta on one extent, and a consumer that cannot
;;;; blit is told "frame 812 of Big Buck Bunny" and nothing else.  The RGB rides on the object,
;;;; never in the fingerprint, never on any wire.

(in-package #:warp-media)

;;; ---- where the media is --------------------------------------------------------------------------

(defparameter *extensions*
  '("mp3" "opus" "ogg" "oga" "m4a" "aac")
  "What this player can open: AUDIO ONLY, and only the audio the engine can actually decode.
Named after the CONTAINERS rather than the codecs, because which codec is inside is not knowable
from the name anyway.

This list used to carry the video containers too — WebM, Matroska, MP4, and the MPEG program and
transport streams — and the picture band was the point of the app.  It is not any more.  A phone on
a WebRTC link cannot afford a video stream beside the desktop's own, and the honest thing is to
stop offering one: a folder of films is now a folder this player does not list, rather than a
playlist of things that will stutter.  The picture band and rule 9's opaque node are still here and
still correct — the desktop's framebuffer encoding still blits a frame — but nothing in this list
has one, so the band stays empty.

The list is exactly what %MEDIA-KIND opens, and no more: a name here that the engine cannot decode
would be a row that fails on tap, which is worse than a row that is not there.  reed has FLAC, MP2
and AC3 decoders that are not yet wired into the engine; when they are, their extensions belong
here.")

(defun default-media-root ()
  "$GLASS_MEDIA, else the first of ~/Music, ~/Videos, HOME that exists."
  (let ((env (uiop:getenv "GLASS_MEDIA")))
    (or (and env (plusp (length env))
             (ignore-errors (truename (uiop:ensure-directory-pathname env))))
        (loop for sub in '("Music/" "Videos/")
              for d = (merge-pathnames sub (user-homedir-pathname))
              when (probe-file d) do (return (truename d)))
        (user-homedir-pathname))))

(defvar *media-root* nil "Bound lazily by MAKE-LIBRARY so a saved core does not freeze HOME.")

(defun playable-p (path)
  (let ((type (pathname-type path)))
    (and type (member (string-downcase type) *extensions* :test #'string=) t)))

(defun %hidden-p (name)
  "A name that starts with a dot is hidden, as a Finder and ls hide it (~/.cache, .DS_Store)."
  (and (plusp (length name)) (char= (char name 0) #\.)))

(defun folder-tracks (dir)
  (sort (remove-if (lambda (p) (or (not (playable-p p)) (%hidden-p (file-namestring p))))
                   (or (ignore-errors (uiop:directory-files (uiop:ensure-directory-pathname dir))) '()))
        #'string< :key (lambda (p) (string-downcase (file-namestring p)))))

(defun folder-subdirs (dir)
  (sort (remove-if (lambda (d) (%hidden-p (or (car (last (pathname-directory d))) "")))
                   (or (ignore-errors (uiop:subdirectories (uiop:ensure-directory-pathname dir))) '()))
        #'string< :key (lambda (p) (string-downcase (namestring p)))))

;;; ---- the library: shared navigation + the player ----------------------------------------------------

(defclass library ()
  ((root :initarg :root :reader library-root)
   (folder :initarg :folder :accessor library-folder :documentation "The open directory — the query's argument.")
   (player :initarg :player :reader library-player)
   (places :initarg :places :initform nil :accessor library-places
           :documentation "Other folders offered at the root, as (label . directory): a person's Music, Movies,
   a folder they chose.  Opening one leaves the root, and from there UP reaches any folder.")
   (cover-for :initform nil :accessor %cover-for :documentation "The track %COVER was read for.")
   (cover :initform nil :accessor %cover :documentation "That track's cover, its JPEG or PNG bytes, or NIL.")
   (listing :initform nil :accessor %listing)
   (listing-at :initform 0 :accessor %listing-at)
   (listing-for :initform nil :accessor %listing-for)
   (lock :initform (bt:make-lock "warp-media-library") :reader %library-lock))
  (:documentation "A folder being looked at and the player its tracks play on."))

(defun make-library (&key (root (default-media-root)) mixer (mixer-name "media") player)
  (let* ((r (truename (uiop:ensure-directory-pathname root)))
         (lib (make-instance 'library :root r :folder r
                             :player (or player (make-player :mixer mixer
                                                             :mixer-name mixer-name)))))
    (setf (player-on-change (library-player lib))
          (lambda (p what)
            ;; auto-advance: the next track in the folder when this one ends
            (when (eq what :ended) (ignore-errors (play-next p)))))
    lib))

(defun %folder-listing (lib)
  "(values subdirs tracks), re-read at most every two seconds — the query runs at UI rate."
  (bt:with-lock-held ((%library-lock lib))
    (let ((now (get-internal-real-time)) (folder (library-folder lib)))
      (when (or (null (%listing lib))
                (not (equal folder (%listing-for lib)))
                (> (- now (%listing-at lib)) (* 2 internal-time-units-per-second)))
        (setf (%listing lib) (cons (folder-subdirs folder) (folder-tracks folder))
              (%listing-at lib) now
              (%listing-for lib) folder))
      (values (car (%listing lib)) (cdr (%listing lib))))))

(defun library-open (lib dir)
  "Navigate: DIR becomes the folder, and its tracks become the player's queue."
  (bt:with-lock-held ((%library-lock lib))
    (setf (library-folder lib) (truename (uiop:ensure-directory-pathname dir))
          (%listing lib) nil))
  (let ((p (library-player lib)))
    (setf (player-queue p) (folder-tracks (library-folder lib))
          (player-index p) (or (and (player-track p) (position (player-track p) (player-queue p) :test #'equal)) -1)))
  (library-folder lib))

(defun %cover-beside (track)
  "A cover in TRACK's folder (cover, folder or front, .jpg or .png), as its bytes, or NIL."
  (let ((dir (directory-namestring track)))
    (dolist (name '("cover.jpg" "folder.jpg" "front.jpg" "cover.png" "folder.png" "front.png"))
      (let ((f (probe-file (concatenate 'string dir name))))
        (when f
          (return (ignore-errors
                    (with-open-file (in f :element-type '(unsigned-byte 8))
                      (when (<= (file-length in) +artwork-max+)
                        (let ((b (make-array (file-length in) :element-type '(unsigned-byte 8))))
                          (read-sequence b in)
                          b))))))))))

(defun library-cover (lib)
  "The playing track's cover, its JPEG or PNG bytes, when it has no picture of its own (a song): its own,
   read out of the file (TRACK-ARTWORK), else one beside it.  NIL for none.  Read once a track."
  (let* ((p (library-player lib)) (track (player-track p)))
    (cond ((or (null track) (player-has-video-p p)) nil)
          ((equal track (%cover-for lib)) (%cover lib))
          (t (setf (%cover-for lib) track
                   (%cover lib) (or (values (track-artwork track)) (%cover-beside track)))))))

(defun library-up (lib)
  (let* ((f (library-folder lib))
         (parent (uiop:pathname-parent-directory-pathname f)))
    (if (and parent (not (equal parent f)) (probe-file parent))
        (library-open lib parent)
        f)))

;;; ---- the domain objects the query returns ---------------------------------------------------------------

(defclass media-row ()
  ((kind :initarg :kind :reader row-kind :documentation ":head :up :dir :track")
   (path :initarg :path :reader row-path)
   (label :initarg :label :initform nil :reader row-label
          :documentation "A place's name (a :dir row offered at the root), or NIL: the folder's own name.")
   (index :initarg :index :reader row-index :documentation "Position in the folder's track list, or NIL.")
   (library :initarg :library :reader row-library)))

(defclass transport ()
  ((library :initarg :library :reader transport-library))
  (:documentation "The title, the clock and the state: one row that changes once a second."))

(defclass media-button ()
  ((kind :initarg :kind :reader button-kind :documentation ":prev :toggle :next :stop")
   (library :initarg :library :reader button-library)))

(defconstant +seek-cells+ 32
  "The seek bar is 32 cells, one macroblock each at the window's width.  A tap lands on a CELL,
which is an object with an index, so `seek to 5/8 of the way` is an ordinary command against an
ordinary presentation — the protocol carries no coordinates and does not need to.")

(defclass seek-cell ()
  ((index :initarg :index :reader cell-index)
   (library :initarg :library :reader cell-library))
  (:documentation "One cell of the seek bar: filled when the position has passed it."))

(defclass picture-node ()
  ((frame :initarg :frame :reader node-frame :documentation "A VIDEO-FRAME, or NIL.  Never in the fingerprint.")
   (cover :initarg :cover :initform nil :reader node-cover
          :documentation "A song's cover, its JPEG or PNG bytes, shown where a film's picture would be; or NIL.")
   (library :initarg :library :reader node-library))
  (:documentation "Rule 9's hole: the current picture, for whoever can blit it."))

(defun node-caption (node)
  (let* ((p (library-player (node-library node))) (f (node-frame node)))
    (cond ((null f) (format nil "~a — no picture" (or (player-title p) "nothing playing")))
          (t (format nil "~a — ~d x ~d, frame ~d" (or (player-title p) "?") (vf-w f) (vf-h f) (vf-no f))))))

;;; ---- rule 1: keys ---------------------------------------------------------------------------------------

(define-presentation-key media-head (r) (cons :head (namestring (row-path r))))
(define-presentation-key media-dir (r) (list :dir (namestring (row-path r)) (row-label r)))
(define-presentation-key media-track (r) (cons :track (namestring (row-path r))))
(define-presentation-key media-transport (o) (declare (ignore o)) :transport)
(define-presentation-key media-control (b) (cons :control (button-kind b)))
(define-presentation-key media-picture (o) (declare (ignore o)) :picture)
(define-presentation-key media-seek (c) (cons :seek (cell-index c)))

(defun row-type (o)
  (etypecase o
    (transport 'media-transport)
    (media-button 'media-control)
    (seek-cell 'media-seek)
    (picture-node 'media-picture)
    (media-row (ecase (row-kind o) ((:head :up) 'media-head) (:dir 'media-dir) (:track 'media-track)))))

;;; ---- present: the cells are the fingerprint -------------------------------------------------------------

(defun mmss (secs)
  (if (and secs (numberp secs) (>= secs 0))
      (multiple-value-bind (m s) (floor (round secs) 60) (format nil "~d:~2,'0d" m s))
      "--:--"))

;;; ---- what these ARE, for an encoding ----------------------------------------
;;; The three list rows are core's ENTRY, the same three cells warp-files uses -- two apps that
;;; never shared code and agreed exactly, which is why ENTRY is core's now.
(define-widget media-head (label detail tag))
(define-widget media-dir (label detail tag))
(define-widget media-track (label detail tag))
;;; The picture is OPAQUE with one extra detail (the frame number), which is what the repeat in
;;; core's declaration is for.
(define-widget media-picture (caption dimensions (:repeat detail) kind))
;;; And the two that gave core its control widgets: a transport button, and one segment of the
;;; scrubber.  A METER is N presentations because a second of playback changes at most one.
(define-widget media-control (glyph kind))
(define-widget media-seek (state))
;;; The now-playing line is not a widget any other app has needed: title, elapsed/total, state,
;;; and an error string that is usually empty.  Left as its own declaration rather than forced
;;; into ROW -- four cells, and the fourth is a condition rather than a trend.
(define-widget media-transport (title clock state error))

(defmethod present ((r media-row) (type (eql 'media-head)) (view (eql 'media-view)))
  (let ((lib (row-library r)))
    (multiple-value-bind (dirs tracks) (%folder-listing lib)
      (list (car (last (pathname-directory (library-folder lib))))
            (format nil "~d track~:p~[~:;, ~:*~d folder~:p~]" (length tracks) (length dirs))
            (if (eq (row-kind r) :up) :up :head)))))

(defmethod present ((r media-row) (type (eql 'media-dir)) (view (eql 'media-view)))
  (if (row-label r)
      (list (row-label r) (%home-relative (row-path r)) :place)
      (list (car (last (pathname-directory (row-path r)))) "" :dir)))

(defun %home-relative (dir)
  "DIR's path, with the home directory as ~."
  (let ((home (namestring (user-homedir-pathname))) (path (namestring dir)))
    (if (and (>= (length path) (length home)) (string= home path :end2 (length home)))
        (string-right-trim "/" (concatenate 'string "~/" (subseq path (length home))))
        (string-right-trim "/" path))))

(defmethod present ((r media-row) (type (eql 'media-track)) (view (eql 'media-view)))
  (let* ((p (library-player (row-library r)))
         (current (and (player-track p) (equal (player-track p) (row-path r)))))
    (list (pathname-name (row-path r))
          (string-downcase (or (pathname-type (row-path r)) ""))
          (if current (player-state p) :track))))

;;; ONE READING OF THE CLOCK PER PASS.  Each of the +SEEK-CELLS+ cells asked the player for its
;;; position -- twice -- and its duration, and every position takes the player's lock: the seek
;;; bar was most of what a layout cost.  LAY-OUT binds *SEEK-READING* to a fresh cell; the first
;;; seek cell presented fills it and the rest read it, so the bar is also drawn from ONE instant
;;; rather than 32 slightly different ones.  Unbound (a PRESENT outside a pass) reads the player.
(defvar *seek-reading* nil "NIL, or a cons (PLAYER . (TRACK DURATION POSITION)) for this pass.")

(defun %seek-reading (p)
  "(values track duration position reached) of player P, once per layout pass.  REACHED is how
   many of the +SEEK-CELLS+ the position has passed, FLOOR (pos * cells / dur), or NIL: the cells
   compare their index against it rather than each multiplying the duration by its own fraction --
   which, with rational seconds, was bignum arithmetic 64 times a pass and the costliest present."
  (let ((cell *seek-reading*))
    (if (and cell (eq (car cell) p))
        (values-list (cdr cell))
        (let* ((track (player-track p)) (dur (player-duration p)) (pos (player-position p))
               (r (list track dur pos
                        (and track dur pos (plusp dur) (floor (* pos +seek-cells+) dur)))))
          (when cell (setf (car cell) p (cdr cell) r))
          (values-list r)))))

(defmethod present ((tr transport) (type (eql 'media-transport)) (view (eql 'media-view)))
  (let ((p (library-player (transport-library tr))))
    (list (or (player-title p) "—")
          (multiple-value-bind (track dur pos) (%seek-reading p)
            (declare (ignore track))
            (format nil "~a / ~a" (mmss pos) (mmss dur)))
          (player-state p)
          (or (player-error p) ""))))

(defmethod present ((b media-button) (type (eql 'media-control)) (view (eql 'media-view)))
  (let ((p (library-player (button-library b))))
    ;; ICON NAMES, NOT ASCII.  A glyph cell may be a string -- and was, for the whole life of
    ;; this app -- or a KEYWORD naming an icon in warp's set.  An encoding that draws vectors
    ;; draws one; a text consumer prints the icon's own fallback, which is the ASCII this used to
    ;; send.  So nothing is lost on the encoding that had it right already.
    (list (ecase (button-kind b)
            (:prev :prev)
            (:toggle (if (eq (player-state p) :playing) :pause :play))
            (:next :next)
            (:stop :stop))
          (button-kind b))))

(defmethod present ((c seek-cell) (type (eql 'media-seek)) (view (eql 'media-view)))
  "Filled, or not.  Two states per cell means a second of playback changes at most one cell."
  (multiple-value-bind (track dur pos reached) (%seek-reading (library-player (cell-library c)))
    (declare (ignore track dur pos))
    ;; pos >= dur*(i+1)/N  <=>  i+1 <= floor(pos*N/dur), and likewise for i: integers only
    (list (cond ((null reached) :empty)
                ((< (cell-index c) reached) :filled)
                ((<= (cell-index c) reached) :head)
                (t :empty)))))

(defmethod present ((n picture-node) (type (eql 'media-picture)) (view (eql 'media-view)))
  "Caption, size, frame number, and the tag that says THIS IS A HOLE.  No pixels."
  (let ((f (node-frame n)))
    (list (node-caption n)
          (cond (f (format nil "~d x ~d" (vf-w f) (vf-h f))) ((node-cover n) "cover") (t "—"))
          (if f (vf-no f) 0)
          :opaque)))

;;; ---- rule 6: commands, safe defaults ---------------------------------------------------------------------

(define-command (play-track :arg-type media-track :label "play") (r invoker)
  (let* ((lib (row-library r)) (p (library-player lib)))
    (unless (equal (player-queue p) (folder-tracks (library-folder lib)))
      (setf (player-queue p) (folder-tracks (library-folder lib))))
    (let ((i (position (row-path r) (player-queue p) :test #'equal)))
      (if i (progn (play-index p i) (list :playing (namestring (row-path r))))
          (list :missing (namestring (row-path r)))))))

(define-command (open-folder :arg-type media-dir :label "open") (r invoker)
  (list :opened (namestring (library-open (row-library r) (row-path r)))))

(define-command (folder-up :arg-type media-head :label "up") (r invoker)
  (list :folder (namestring (library-up (row-library r)))))

(define-command (press :arg-type media-control :label "press") (b invoker)
  (let ((p (library-player (button-library b))))
    (list (button-kind b)
          (ecase (button-kind b)
            (:prev (play-prev p)) (:next (play-next p)) (:stop (stop p)) (:toggle (toggle p))))))

(define-command (toggle-play :arg-type media-transport :label "play / pause") (tr invoker)
  (list :state (toggle (library-player (transport-library tr)))))

(define-command (back-10 :arg-type media-transport :label "back 10 s") (tr invoker)
  (list :position (skip (library-player (transport-library tr)) -10)))

(define-command (forward-10 :arg-type media-transport :label "forward 10 s") (tr invoker)
  (list :position (skip (library-player (transport-library tr)) 10)))

(define-command (stop-playback :arg-type media-transport :label "stop") (tr invoker)
  (list :state (stop (library-player (transport-library tr)))))

(define-command (seek-to-cell :arg-type media-seek :label "seek here") (c invoker)
  (let ((p (library-player (cell-library c))))
    (list :position (seek-fraction p (/ (cell-index c) +seek-cells+)))))

(define-command (toggle-picture :arg-type media-picture :label "play / pause") (n invoker)
  (list :state (toggle (library-player (node-library n)))))

(define-default-command 'media-track 'media-view 'play-track)
(define-default-command 'media-dir 'media-view 'open-folder)
(define-default-command 'media-head 'media-view 'folder-up)
(define-default-command 'media-control 'media-view 'press)
(define-default-command 'media-transport 'media-view 'toggle-play)
(define-default-command 'media-picture 'media-view 'toggle-picture)
(define-default-command 'media-seek 'media-view 'seek-to-cell)

;;; ---- the query -----------------------------------------------------------------------------------------------

(defun library-rows (lib)
  "The result-set, in running order: the picture, the transport, its four controls, then the
   folder — header, sub-folders, tracks.  Re-run at UI rate; the listing is cached in the library."
  (let* ((p (library-player lib))
         (folder (library-folder lib))
         (frame (player-frame-current p)))
    (multiple-value-bind (dirs tracks) (%folder-listing lib)
      (append
       (list (make-instance 'picture-node :frame frame :cover (and (null frame) (library-cover lib)) :library lib)
             (make-instance 'transport :library lib))
       (loop for k in '(:prev :toggle :next :stop)
             collect (make-instance 'media-button :kind k :library lib))
       (loop for i below +seek-cells+ collect (make-instance 'seek-cell :index i :library lib))
       (list (make-instance 'media-row :kind (if (equal folder (library-root lib)) :head :up)
                                       :path folder :index nil :library lib))
       ;; THE PLACES, at the root: the person's other folders, one tap away
       (when (equal folder (library-root lib))
         (loop for (label . dir) in (library-places lib)
               collect (make-instance 'media-row :kind :dir :path dir :label label :index nil :library lib)))
       (loop for d in dirs collect (make-instance 'media-row :kind :dir :path d :index nil :library lib))
       (loop for tr in tracks for i from 0
             collect (make-instance 'media-row :kind :track :path tr :index i :library lib))))))

(defun library-projection (lib)
  (make-projection (lambda () (library-rows lib)) :type-fn #'row-type))
