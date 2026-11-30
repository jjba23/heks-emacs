;;; heks-emacs-packages.el --- Move every package to its latest commit  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:

;; `maak packages-update' runs this, and it exists in two halves because of what
;; the lock does to an update: `init.el' puts `src/elpaca-lock.eld' in front of
;; Elpaca's menu functions, every recipe in it carries a `:ref', and a recipe
;; with a `:ref' is a *pinned* recipe -- `elpaca-update-all' logs "Skipping
;; pinned package" and fetches nothing at all, for every package at once.  So
;; the task moves the installed lock aside, this fetches, merges and rebuilds
;; every package the configuration asks for, and the task puts the lock back and
;; writes the refs that were installed into it.
;;
;; Two states turn that update into a quiet success that moved nothing, and this
;; refuses to start when it finds either of them:
;;
;;   * a queued recipe that still carries a `:ref' -- the lock was not moved
;;     aside, so Elpaca would skip every package;
;;   * a source on a detached HEAD -- the merge step is `git merge --ff-only',
;;     which needs a branch to fast-forward, so a package that was installed
;;     from a pinned ref fails its merge and keeps the commit it has.
;;
;; What a bump looks like is `git diff src/elpaca-lock.eld': one commit per
;; package, which is the shape a lock file is for.
;;
;;   emacs -Q --batch -l test/heks-emacs-packages.el
;;   HEKS_PACKAGES_DRY=1 emacs -Q --batch -l test/heks-emacs-packages.el
;;
;; The second form asks the two questions above and stops: it is how the guards
;; are checked without spending the quarter of an hour an update costs.

;;; Code:

(setq load-prefer-newer t)
(require 'seq)

(defconst heks-packages--dir
  (file-name-as-directory
   (or (getenv "HEKS_PACKAGES_DIR") (expand-file-name "~/.emacs.d/")))
  "The installed configuration whose packages are updated.")

;; The bootstrap is not in the lock and cannot be: `elpaca' and
;; `elpaca-use-package' are read before the lock is, so their recipes are their
;; pin and an update of them is an update of Elpaca itself.
(defconst heks-packages--bootstrap '(elpaca elpaca-use-package)
  "The packages the bootstrap reads before the lock can apply.")

(defvar heks-packages--failures 0)

(defun heks-packages--fail (format-string &rest args)
  "Record a failure and print FORMAT-STRING with ARGS."
  (setq heks-packages--failures (1+ heks-packages--failures))
  (message "  FAIL %s" (apply #'format format-string args)))

(defun heks-packages--git-p (source)
  "Return non-nil when SOURCE is a git checkout."
  (file-exists-p (expand-file-name ".git" source)))

(defun heks-packages--head (source)
  "Return the short commit SOURCE is at, or nil when it is not a git checkout."
  (when (heks-packages--git-p source)
    (car (process-lines "git" "-C" source "log" "-1" "--format=%h"))))

(defun heks-packages--detached (source)
  "Return non-nil when SOURCE is a git checkout on a detached HEAD."
  (when (heks-packages--git-p source)
    (not (ignore-errors
           (process-lines "git" "-C" source "symbolic-ref" "-q" "HEAD")))))

;; The queue is what the `use-package' forms asked for, and it is the same list
;; `elpaca-update-all' walks: reading it here is what makes "a package the
;; configuration uses" a fact rather than a grep.
(setq user-emacs-directory heks-packages--dir)
(load (expand-file-name "init.el" heks-packages--dir) nil t)

(defun heks-packages--queued ()
  "Return the queued (ID . E) pairs, without the bootstrap."
  (seq-remove (lambda (entry) (memq (car entry) heks-packages--bootstrap))
              (elpaca--queued)))

(let* ((queued (heks-packages--queued))
       (pinned (seq-filter (lambda (entry)
                             (plist-get (elpaca<-recipe (cdr entry)) :ref))
                           queued))
       (detached (seq-filter (lambda (entry)
                               (heks-packages--detached
                                (elpaca<-source-dir (cdr entry))))
                             queued)))
  (message "== the packages the configuration uses ==")
  (if (null queued)
      (heks-packages--fail "nothing is queued; the configuration did not load")
    (message "  ok   %d packages are queued" (length queued)))
  ;; One line, not one per package: a lock that was not moved aside pins every
  ;; recipe at once, and a screen of identical failures hides the one fact.
  (if pinned
      (heks-packages--fail "%d recipes are pinned by %s, so Elpaca would skip them all"
                           (length pinned)
                           (abbreviate-file-name
                            (expand-file-name "elpaca-lock.eld" heks-packages--dir)))
    (message "  ok   no recipe is pinned, so Elpaca has something to update"))
  ;; One line per package here: a detached HEAD is fixed one checkout at a time.
  (if detached
      (dolist (entry detached)
        (heks-packages--fail "%s is on a detached HEAD, so its merge would fail (git -C %s checkout -B main origin/HEAD)"
                             (car entry)
                             (elpaca<-source-dir (cdr entry))))
    (message "  ok   every git source is on a branch"))
  (cond
   ((> heks-packages--failures 0)
    (message "\n== %d failures; nothing was fetched ==" heks-packages--failures)
    (kill-emacs 1))
   ((getenv "HEKS_PACKAGES_DRY")
    (message "\n== the two questions asked; nothing was fetched =="))
   (t
    (message "\n== fetch, merge and rebuild ==")
    (elpaca-wait)
    (elpaca-update-all t)
    (elpaca-wait)
    (message "\n== what was installed ==")
    ;; Read the queue again: processing it installs the dependencies the
    ;; declarations do not name, and those are packages this run moved too.
    (dolist (entry (reverse (heks-packages--queued)))
      (let ((e (cdr entry)))
        (if (eq (elpaca<-status e) 'finished)
            (message "  ok   %-28s %s" (car entry)
                     (or (heks-packages--head (elpaca<-source-dir e)) "not git"))
          (heks-packages--fail "%s %s" (car entry) (elpaca<-status e)))))
    (message "\n== %d failures ==" heks-packages--failures)
    (when (> heks-packages--failures 0)
      (kill-emacs 1)))))

;;; heks-emacs-packages.el ends here
