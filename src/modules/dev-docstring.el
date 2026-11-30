;;; dev-docstring.el --- Bragi, the docstrings this configuration reads -*- lexical-binding: t -*-

;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:

;; A docstring is documentation, and this configuration reads it as such:
;; in a Java, Kotlin, Rust, JavaScript, TypeScript, Python, Scheme or Emacs
;; Lisp buffer, the docstring -- or the comment beside it -- is drawn where it
;; is written, and so is a comment in a YAML, Nix, shell or Dockerfile file,
;; which hold no docstring to draw.  What is drawn is an overlay, so what an
;; edit sees and what saving writes is still the source.
;;
;; The renderer is `bragi.el', a package of its own
;; (https://github.com/jjba23/bragi.el).  It was this module: the Javadoc,
;; KDoc and Scheme readers grew here, the Rust and Emacs Lisp readers were
;; added here, and the whole thing moved out once it stood on its own.  What
;; is left is the integration -- the package, pinned by the lock like every
;; other -- and the one thing this configuration decides about it: nothing,
;; because bragi's faces inherit the palette's own families and colours, so
;; a theme that changes `variable-pitch', `fixed-pitch' or `link' changes
;; the rendering with everything else.

;;; Code:

(use-package bragi
  :ensure (:host github :repo "jjba23/bragi.el" :branch "main")
  :demand t)

(provide 'heks/dev-docstring)

;;; dev-docstring.el ends here
