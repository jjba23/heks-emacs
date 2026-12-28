;;; gh-styr.el --- GitHub repository settings, by gh-styr -*- lexical-binding: t -*-

;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:

;; A GitHub repository's configuration -- its description and topics, the
;; merge buttons it offers, the features it leaves on, the analysis it runs,
;; the ruleset that guards its default branch -- is a file in
;; [[https://github.com/jjba23/gh-styr][gh-styr]], written in Scheme, and the
;; program compares that file with what the forge holds and applies the
;; difference.  `M-x heks/gh-styr' runs it from here:
;;
;;   * `plan' says what `apply' would change, and changes nothing;
;;   * `apply' makes each named repository match the file;
;;   * `check' exits 1 when one of them has drifted, which is what a
;;     pipeline asks;
;;   * `fetch' writes every repository the account can see as a file;
;;   * `gui' is the same comparison in a GTK 4 window.
;;
;; The program runs where it lives and through the environment its
;; `channels.scm' pins -- `guix time-machine' -- because that is where it
;; finds the Guile libraries it reads its own configuration with.  A run is a
;; `compile' buffer like any other, so `C-c ! n' walks what it said and `g'
;; runs it again.
;;
;; It was this configuration's own tool once: a spec in Emacs Lisp, applied
;; through `gh', and a module of this file's name.  The tool is the Scheme
;; program's now, and what is left here is the one command that runs it.

;;; Code:

(defcustom heks/gh-styr-directory "~/Hacking/gh-styr"
  "The gh-styr checkout its program is run from."
  :type 'directory
  :group 'heks)

(defcustom heks/gh-styr-config "~/Hacking/gh-styr/examples/jjba23.scm"
  "The file gh-styr reads: what every repository of the account should be."
  :type 'file
  :group 'heks)

(defun heks/gh-styr (command)
  "Run gh-styr COMMAND, which is `plan', `apply', `check', `fetch' or `gui'.

The command runs in `heks/gh-styr-directory', through the Guile environment
the checkout pins, on `heks/gh-styr-config'."
  (interactive
   (list (completing-read "gh-styr: " '("plan" "apply" "check" "fetch" "gui")
                          nil t nil nil "plan")))
  (let ((default-directory (file-name-as-directory
                            (expand-file-name heks/gh-styr-directory))))
    (unless (file-exists-p (expand-file-name "channels.scm" default-directory))
      (user-error "Set `heks/gh-styr-directory' to a gh-styr checkout"))
    (compile (format "guix time-machine -C channels.scm -- shell -m manifest.scm -- ./bin/gh-styr %s --config %s"
                     command
                     (shell-quote-argument
                      (expand-file-name heks/gh-styr-config))))))

(provide 'heks/gh-styr)

;;; gh-styr.el ends here
