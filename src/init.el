;;; init.el --- Custom Emacs configuration for heks-emacs -*- lexical-binding: t -*-

;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Code:

;; ====== Package manager ======

;; Install the Elpaca package manager
(defvar elpaca-installer-version 0.12
  "Version of the Elpaca installer snippet this file is based on.")
(defvar elpaca-directory (expand-file-name "elpaca/" user-emacs-directory)
  "Root directory of the Elpaca package manager data.")
(defvar elpaca-builds-directory (expand-file-name "builds/" elpaca-directory)
  "Directory holding Elpaca package builds.")
(defvar elpaca-sources-directory (expand-file-name "sources/" elpaca-directory)
  "Directory holding Elpaca package sources.")
(defvar elpaca-order '(elpaca :repo "https://github.com/progfolio/elpaca.git"
                              :ref nil :depth 1 :inherit ignore
                              :files (:defaults "elpaca-test.el" (:exclude "extensions"))
                              :build (:not elpaca-activate))
  "Elpaca recipe used to bootstrap Elpaca itself.")
(let* ((repo  (expand-file-name "elpaca/" elpaca-sources-directory))
       (build (expand-file-name "elpaca/" elpaca-builds-directory))
       (order (cdr elpaca-order))
       (default-directory repo))
  (add-to-list 'load-path (if (file-exists-p build) build repo))
  (unless (file-exists-p repo)
    (make-directory repo t)
    (when (<= emacs-major-version 28) (require 'subr-x))
    (condition-case-unless-debug err
        (if-let* ((buffer (pop-to-buffer-same-window "*elpaca-bootstrap*"))
                  ((zerop (apply #'call-process `("git" nil ,buffer t "clone"
                                                  ,@(when-let* ((depth (plist-get order :depth)))
                                                      (list (format "--depth=%d" depth) "--no-single-branch"))
                                                  ,(plist-get order :repo) ,repo))))
                  ((zerop (call-process "git" nil buffer t "checkout"
                                        (or (plist-get order :ref) "--"))))
                  (emacs (concat invocation-directory invocation-name))
                  ((zerop (call-process emacs nil buffer nil "-Q" "-L" "." "--batch"
                                        "--eval" "(byte-recompile-directory \".\" 0 'force)")))
                  ((require 'elpaca))
                  ((elpaca-generate-autoloads "elpaca" repo)))
            (progn (message "%s" (buffer-string)) (kill-buffer buffer))
          (error "%s" (with-current-buffer buffer (buffer-string))))
      ((error) (warn "%s" err) (delete-directory repo 'recursive))))
  (unless (require 'elpaca-autoloads nil t)
    (require 'elpaca)
    (elpaca-generate-autoloads "elpaca" repo)
    (let ((load-source-file-function nil)) (load "./elpaca-autoloads"))))
(add-hook 'after-init-hook #'elpaca-process-queues)
(elpaca `(,@elpaca-order))

;; MELPA renamed its default branch from master to main, and the Elpaca
;; release this file bootstraps still fetches master: the clone fails and
;; leaves a cache it never retries.  Fetch the recipes on main first, so the
;; menu finds them and its own update -- a plain `git pull' -- follows it.
(let* ((melpa (expand-file-name "melpa/" elpaca-cache-directory))
       (recipes (expand-file-name "recipes/" melpa)))
  (unless (and (file-directory-p recipes)
               (directory-files recipes nil "\\`[^.]"))
    (when (file-exists-p melpa) (delete-directory melpa 'recursive))
    (make-directory melpa t)
    (let ((log (get-buffer-create "*melpa-recipes*")))
      (dolist (args '(("clone" "--depth=1" "--filter=blob:none" "--sparse"
                       "https://github.com/melpa/melpa.git" ".")
                      ("sparse-checkout" "set" "recipes")))
        (unless (zerop (apply #'call-process "git" nil log nil "-C" melpa args))
          (error "MELPA recipes were not fetched into %s:\n%s"
                 melpa (with-current-buffer log (buffer-string))))))))

;; Enable integration of use-package with Elpaca
(elpaca elpaca-use-package (elpaca-use-package-mode))

;; ====== The lock file ======
;;
;; Every package after the bootstrap is pinned by commit in
;; `src/elpaca-lock.eld', which `maak lock-update' writes and `maak lock'
;; checks.  It is a *menu*: `elpaca-menu-lock-file' answers for an
;; identifier with the recipe the lock recorded, and putting it first is
;; what makes a recipe resolve from the lock before MELPA's, so a clone on
;; another machine builds the set this repository says rather than the set
;; MELPA is serving today.  A package the lock does not know -- one just
;; added -- falls through to the menus after it and is resolved the old
;; way, which is why adding one is two steps (`use-package' it, then
;; `maak lock-update') and not a wall.
;;
;; The bootstrap is deliberately not in it: `elpaca' and
;; `elpaca-use-package' are read before this file's queue is processed, so
;; their recipes (above) are the pin, and the lock starts where they end.
(let ((lock (expand-file-name "elpaca-lock.eld" user-emacs-directory)))
  (when (file-exists-p lock)
    (setq elpaca-lock-file lock)
    (add-to-list 'elpaca-menu-functions #'elpaca-menu-lock-file)))

;; ====== Waiting for the queue ======

;; A package is the one part of this configuration nobody here controls: a
;; recipe can name a repository that is gone, a clone can sit at a password
;; prompt, a build can fail.  None of those may hold the start.  Git is told
;; there is no terminal to ask, so a clone that needs a credential fails
;; there and then instead of waiting for a password that is not coming, and
;; the wait below keeps one package's error from ending the reading of this
;; file and names every package that did not arrive -- a line in the message
;; log rather than a start that looks stuck.
(setenv "GIT_TERMINAL_PROMPT" "0")

(defvar heks/elpaca-reported nil
  "Packages already named as not installed, so a start says each one once.")

(defun heks/elpaca-wait ()
  "Wait for the queued packages, naming the ones that did not arrive.

`elpaca-wait' blocks until every package in the queue is finished or failed,
and a package that failed is a line in `*elpaca-log*' that no message shows.
This waits the same way, keeps an error in the queue from unwinding this
file, and gives every package that is not `finished' its name in the message
log, so what is missing is said rather than left to look like a stuck start."
  (condition-case-unless-debug err
      (elpaca-wait)
    (error (message "HEKS: the package queue stopped: %s"
                    (error-message-string err))))
  (when (fboundp 'elpaca--queued)
    (dolist (entry (elpaca--queued))
      (let ((id (car entry)))
        (unless (or (eq (elpaca<-status (cdr entry)) 'finished)
                    (memq id heks/elpaca-reported))
          (push id heks/elpaca-reported)
          (message "HEKS: %s is not installed (%s)" id
                   (elpaca<-status (cdr entry))))))))

;; `compat' is built and loaded before `transient' is asked for: Elpaca
;; processes the queue in the order these forms ask, and a library a package
;; is compiled against has to be built before the package.  A configuration
;; that needs another such library ahead of a menu -- `cond-let' and `llama',
;; the way a menu package that wants them pulls them in -- adds it here with
;; its own `elpaca' and `elpaca-wait', not in a module, which is read after
;; this.  The `require' is what `vertico' and `marginalia', both
;; `:after (compat)', wait for: built is not loaded, and a wait for a load
;; that never comes is a package that never loads.
(elpaca compat
  (heks/elpaca-wait)
  ;; A `compat' that did not arrive loses the packages compiled against it,
  ;; which is no reason to lose the rest of this file with it.
  (condition-case-unless-debug err
      (require 'compat)
    (error (message "HEKS: compat is not loaded: %s" (error-message-string err)))))

;; `transient' is queued here, first, so that Elpaca activates it before the
;; packages that want a menu -- `justl' in `modules/dev-formats.el', `magit'
;; in `modules/git.el', `kubed' in `modules/dev-kubernetes.el', `pandoc-mode'.
;; What must not happen is a module requiring it while the modules are read,
;; before `after-init-hook' processes the queue: that loads Emacs' own copy,
;; and Elpaca reports "transient loaded before Elpaca activation" on every
;; start.  A menu's `transient-define-prefix' is hence defined in
;; `with-eval-after-load', and only the byte-compiler requires `transient'.
(elpaca transient (elpaca-wait))

;; ====== Configuration ======

;; Add user Emacs Lisp modules
(defconst user-init-dir
  (cond ((boundp 'user-emacs-directory)
         user-emacs-directory)
        ((boundp 'user-init-directory)
         user-init-directory)
        (t "~/.emacs.d/")))

(defun load-user-file (file)
  "Load FILE in current user's configuration directory, often ~/.emacs.d."
  (interactive "f")
  (if (file-exists-p (expand-file-name file user-init-dir))
      (load-file (expand-file-name file user-init-dir))
    (message (format "file doesn't exist: %s" (expand-file-name file user-init-dir)))))

(defun heks/load-module (module)
  "Load MODULE, and keep the configuration going when it cannot be loaded.

A module that signals -- a package it asks for that will not install, a
form that is broken -- is a part of this configuration that is missing,
not the end of it: it is named in the message log and the modules after it
still load.  What this replaces was the other arrangement, and a module
that could not get ECA took the theme, the Org setup and every key after
it down with it.  A start that is being debugged -- `--debug-init' -- is
still stopped at the error, and `maak verify' is where a module that
should have loaded and did not fails the build."
  (condition-case-unless-debug err
      (load-user-file (format "modules/%s.el" module))
    (error (message "HEKS: modules/%s.el did not load: %s"
                    module (error-message-string err)))))

(defun heks/load-modules (modules)
  "Load MODULES, one at a time, in the order given."
  (mapc #'heks/load-module modules))

(defconst heks/is-gnu-linux-p (equal system-type 'gnu/linux)
  "Any GNU/Linux machine.")

(defconst heks/is-darwin-p (equal system-type 'darwin)
  "Any Darwin (macOS) machine.")

;; ====== Tweak GC =========

(use-package gcmh
  :ensure t
  :config
  (gcmh-mode 1))

(use-package no-littering
  :ensure t
  :config
  (with-eval-after-load 'recentf
    (add-to-list 'recentf-exclude no-littering-var-directory)
    (add-to-list 'recentf-exclude no-littering-etc-directory))
  )

;; ====== Load user modules ======

;; The settings come first, then the modules that read them: this file defines
;; the customization variables, the bridge below gives them this user's own
;; values (which fonts, which theme, where the notes are), and only then is a
;; module loaded.  A module that reads a setting while it is still nil is
;; configured wrongly whatever the setting says a moment later -- the notes,
;; whose notes directory is nobody's default, is where that showed.
(load-user-file "modules/heks-emacs.el")

;; macOS-only module (the PATH Emacs gets from the Dock is not the shell's).
;; Loaded before the module list so programs are findable when they look.
(when heks/is-darwin-p
  (load-user-file "modules/darwin.el"))

;; load heks-linux bridge if available (GNU/Linux system)
(ignore-errors
  (when heks/is-gnu-linux-p
    (load-user-file "heks-linux-bridge.el")))

;; load cask-and-cons bridge if available (macOS system)
(ignore-errors
  (when heks/is-darwin-p
    (load-user-file "cask-and-cons-bridge.el")))

;; Load more user modules
(defvar heks/modules '()
  "List of module symbols under src/modules/ loaded at startup, in order.")
;; `libs' comes first, ahead of every module that wants `f', `compat', `aio'
;; or `queue': those are the libraries the rest is built on, and a module read
;; ahead of them asks for a package after the modules that stand on it.
(setq heks/modules '(
                           libs
                           ai
                           common-lisp
                           completion
                           consult
                           dashboard
                           dev-langs
                           dev-tools
                           dev-flymake
                           dev-hover
                           dev-docstring
                           dev-formats
                           dev-kubernetes
                           dev-folding
                           dev-project
                           dd
                           dired
                           duplicates
                           editor
                           eglot
                           elixir
                           emacs-core
                           irc
                           git
                           github-repo
                           go
                           guile
                           help
                           import
                           live
                           notes
                           notes-graph
                           notes-auto
                           agenda
                           bookmarks
                           contacts
                           macros
                           mail
                           maps
                           markdown
                           misc
                           music
                           onefetch
                           openapi
                           http
                           db
                           org
                           plot
                           present
                           proofreading
                           render
                           rust
                           search
                           shell
                           sift
                           snippets
                           theme
                           ui
                           veritas))
(heks/load-modules heks/modules)

;;; init.el ends here
