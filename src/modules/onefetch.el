;;; onefetch.el --- Vloot, every repository as onefetch describes it -*- lexical-binding: t -*-

;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:

;; `C-c w o' asks onefetch about every repository of `vloot-directories' and
;; puts the answers in one buffer: a block per repository, in the order of
;; their names or of the last change, the screen drawn at once and the
;; reading behind it.  `C-c w O' is the same screen for one repository.
;;
;; The screen, the reading, the cache and the options menu are `vloot.el', a
;; package of its own (https://github.com/jjba23/vloot.el).  It was this
;; module until it stood on its own, and what is left is the recipe and the
;; two keys: the package is pinned by the lock like every other, and the
;; directories it reads are its own `defcustom'.
;;
;; What is in a block is onefetch's own output, character for character: the
;; colours are the program's, turned into faces by `ansi-color', and nothing
;; is reimplemented, which is why the screen cannot drift from the tool it
;; shows.  Nothing waits: one process walks the directories and asks git for
;; the commit each checkout is at, and the repositories are described as the
;; answers arrive, so a checkout with a million commits is a block that
;; arrives a few seconds late rather than a window that does not open.

;;; Code:

(use-package vloot
  :ensure (:host github :repo "jjba23/vloot.el" :branch "trunk")
  :demand t)

(keymap-set global-map "C-c w o" #'vloot)
(keymap-set global-map "C-c w O" #'vloot-project)

(provide 'heks/onefetch)

;;; onefetch.el ends here
