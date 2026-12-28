;;; dev-hover.el --- Loep, the documentation that follows the pointer -*- lexical-binding: t -*-

;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:

;; When the mouse rests on a symbol, its signature and its prose appear
;; beside it -- in any buffer a language server is serving, and in Emacs
;; Lisp, where there is no server to need.  The answer is ElDoc's own: the
;; same functions the echo area asks, asked about the position under the
;; pointer, so a symbol is looked up once and the two places cannot
;; disagree.
;;
;; The code is `loep.el', a package of its own
;; (https://github.com/jjba23/loep.el).  It was this module until it stood
;; on its own, and what is left is the integration and the keys: the
;; package is pinned by the lock like every other, its faces inherit the
;; palette's own, and nothing about it is configured here.
;;
;; The keys are the `i' topic's: `C-c i H' turns the popup on and off in the
;; buffer, `C-c i D' shows the whole of a symbol's documentation in a
;; proper buffer (not clipped, and searchable), and `C-c i n' / `C-c i p'
;; scroll the popup when there is more of it than fits.

;;; Code:

(use-package loep
  :ensure (:host github :repo "jjba23/loep.el" :branch "trunk")
  :demand t)

(keymap-set global-map "C-c i H" #'loep-mode)
(keymap-set global-map "C-c i D" #'loep-open)
(keymap-set global-map "C-c i n" #'loep-scroll-down)
(keymap-set global-map "C-c i p" #'loep-scroll-up)

(provide 'heks/dev-hover)

;;; dev-hover.el ends here
