;;;; t/suite.lisp — every offline suite in t/, each in a fresh image.  bin/test runs this.
;;;;
;;;; A FRESH IMAGE EACH, not one image for all, because some of these assert what is NOT
;;;; loaded: t/core.lisp and t/dom.lisp check that the GLASS package does not exist, and
;;;; t/channel.lisp that the channel needs no I/O system.  Loaded after t/surface.lisp,
;;;; which loads glass, those would fail for a reason that is not a bug.  So each file runs
;;;; on $LISP as its own process, as it does by hand, and its exit code is its verdict.
;;;;
;;;; Not here, and run by hand: t/media.lisp and t/media-seek.lisp (they want audio files
;;;; that are not in cassette's vectors), t/media-coop.lisp (it asserts how far one tick
;;;; decodes, which a busy machine misses now and then), t/nochange.lisp (a dump to diff,
;;;; not assertions), and the t/*.sh browser suites (headless Chromium).

(defpackage #:warp-test (:use #:cl) (:export #:run #:*suites*))
(in-package #:warp-test)

(defparameter *suites*
  '("t/core.lisp" "t/dom.lisp" "t/reconcile.lisp" "t/present.lisp" "t/command.lisp"
    "t/icons.lisp" "t/consumer.lisp" "t/surface.lisp" "t/channel.lisp" "t/files.lisp"
    "t/quire.lisp" "t/widgets.lisp" "t/media-i420.lisp" "t/media-plane.lisp"
    "t/media-pool.lisp" "inspect/command-gate.lisp")
  "Repo-relative files, each a script that exits non-zero when a check fails.")

(defun run-one (file)
  "FILE on $LISP in a fresh process, with ASDF pointed where this image's warp is.
=> (values ok output)."
  (let* ((repo (asdf:system-source-directory "warp"))
         (registry `(:source-registry (:tree ,(namestring (uiop:pathname-parent-directory-pathname repo)))
                                      (:exclude "vendor" "deps" ".claude" ".git")
                                      :inherit-configuration)))
    (multiple-value-bind (out err code)
        (uiop:run-program (list (or (uiop:getenv "LISP") "sbcl") "--non-interactive"
                                "--eval" "(require :asdf)"
                                "--eval" (let ((*package* (find-package "KEYWORD")))
                                           (format nil "(asdf:initialize-source-registry '~s)" registry))
                                "--load" (namestring (merge-pathnames file repo)))
                          :directory repo :output :string :error-output :output
                          :ignore-error-status t)
      (declare (ignore err))
      (values (eql code 0) out))))

(defun run ()
  "Every suite; signals an error naming the ones that failed (test-op ignores what PERFORM
returns).  A failing suite's whole output is printed; a passing one gets a line."
  (let ((failed '()))
    (dolist (file *suites*)
      (let ((start (get-internal-real-time)))
        (multiple-value-bind (ok out) (run-one file)
          (format t "~&  ~:[FAIL~;ok  ~]  ~a  (~,1f s)~%" ok file
                  (/ (- (get-internal-real-time) start) internal-time-units-per-second))
          (unless ok
            (push file failed)
            (format t "~a~%" out))
          (finish-output))))
    (when failed
      (error "warp: ~d suite~:p failed: ~{~a~^ ~}" (length failed) (reverse failed)))
    t))
