;;; onefetch.el --- Repodetails, every repository and what it has become -*- lexical-binding: t -*-

;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:

;; `C-c w o' asks repodetails about every repository of `repodetails-directories'
;; and puts the answers in one buffer: a block per repository, in the order of
;; their names or of the last change, the screen drawn at once and the
;; reading behind it.  `C-c w O' is the same screen for one repository.
;;
;; The screen, the reading, the cache and the options menu are `repodetails.el',
;; a package of its own (https://github.com/jjba23/repodetails.el).  It was this
;; module until it stood on its own, and what is left is the recipe and the two
;; keys: the package is pinned by the lock like every other, and the directories
;; it reads are its own `defcustom'.
;;
;; What is in a block is read here: git says what the history holds, the files
;; on disk say what the languages are, the manifest says what the project calls
;; itself, and the block is drawn with faces -- a chip in each language's own
;; colour, the palette, the art of the main language -- so what a screen shows
;; cannot drift away from another tool's release.  Nothing waits: one process
;; walks the directories and asks git for the commit each checkout is at, and
;; the repositories are described as the answers arrive, so a checkout with a
;; million commits is a block that arrives a few seconds late rather than a
;; window that does not open.

;;; Code:

(use-package repodetails
  :ensure (:host github :repo "jjba23/repodetails.el" :branch "trunk")
  :demand t)

(keymap-set global-map "C-c w o" #'repodetails)
(keymap-set global-map "C-c w O" #'repodetails-project)

(provide 'heks/onefetch)

;;; onefetch.el ends here
