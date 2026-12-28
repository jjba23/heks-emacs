;;; duplicates.el --- Tweeling, the code a project writes more than once -*- lexical-binding: t -*-

;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:

;; `C-c v D' shows what this project writes twice: the blocks that appear in
;; more than one place, worst first, every place a button that opens the
;; file with the clone lit up, and the three things one wants next on single
;; keys.  A block copied inside one file is a function waiting to be written
;; and is hidden until asked for; the same block in two files is the one
;; nobody notices.
;;
;; The scan and the report are `tweeling.el', a package of its own
;; (https://github.com/jjba23/tweeling.el).  It was this module until it
;; stood on its own, and what is left is the integration and the key: the
;; package is pinned by the lock like every other, its faces inherit the
;; palette's own, and the settings it reads are its own `defcustom`s.
;;
;; What it finds is *text* that repeats, spelled the same way -- the honest
;; limit of a comparison that needs no parser and no index, and the kind
;; that catches what actually happens.

;;; Code:

(use-package tweeling
  :ensure (:host github :repo "jjba23/tweeling.el" :branch "trunk")
  :demand t)

(provide 'heks/duplicates)

;;; duplicates.el ends here
