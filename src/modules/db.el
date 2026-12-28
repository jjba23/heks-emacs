;;; db.el --- Rooster, PostgreSQL, SQLite and MongoDB read as grids -*- lexical-binding: t -*-

;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:

;; `psql' and `mongosh' stay what they are -- `C-c d p' and `C-c d m' open
;; them -- and `C-c d r' is the other way in: put the cursor on a statement,
;; run it, and read the answer as a grid.  `C-c d d' is the menu of
;; everything below, titled with the connection in force.
;;
;; The tool is `rooster.el', a package of its own
;; (https://github.com/jjba23/rooster.el): the grid, the schema and its
;; completion, the charts, the SQLite shell, the history, the query plan and
;; the ER diagram.  It was this module until it stood on its own, and what is
;; left is the recipe and the keys: the package is pinned by the lock like
;; every other, and a connection is a name in its `rooster-connections',
;; which a project sets in `.dir-locals.el'.
;;
;; Nothing secret is on a command line: the SQL goes to `psql' on its
;; standard input, and a password belongs in `~/.pgpass' or the environment,
;; where `psql' looks for it.

;;; Code:

(use-package rooster
  :ensure (:host github :repo "jjba23/rooster.el" :branch "trunk")
  :demand t)

(use-package emacs
  :ensure nil
  :bind (("C-c d d" . rooster-menu-open)
         ("C-c d h" . rooster-history)
         ("C-c d r" . rooster-run)
         ("C-c d c" . rooster-connect)
         ("C-c d s" . rooster-schema)
         ("C-c d e" . rooster-explain)
         ("C-c d t" . rooster-table-select)
         ("C-c d R" . rooster-refresh-schema)
         ("C-c d E" . rooster-er-diagram)))

(provide 'heks/db)

;;; db.el ends here
