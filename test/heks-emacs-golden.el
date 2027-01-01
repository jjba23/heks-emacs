;;; heks-emacs-golden.el --- Compare the renderers with what they produced  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:

;; The renderers are the part of this configuration whose *output* a
;; person reads, so the one thing worth pinning down is the output itself.
;; `test/heks-emacs-render.el' asserts that a heading becomes a heading;
;; this file asserts that a whole document still becomes the whole page it
;; became last time.  The difference matters: a rule that starts matching
;; one word earlier, a table column that changes its alignment, a response
;; code that stops being escaped -- each of those passes a check that says
;; "there is an `<h1>' in there" and changes every page one reads.
;;
;; Each fixture in `test/fixtures/' is rendered, and the result is
;; compared, line by line, with the page kept in `test/golden/'.  A change
;; then arrives as a diff -- what the renderer now says next to what it
;; said before -- rather than as an invitation to look at a page and guess.
;;
;;   emacs -Q --batch -l test/heks-emacs-golden.el
;;   DRUKPROEF_UPDATE=1 emacs -Q --batch -l test/heks-emacs-golden.el
;;
;; The second form is how a golden file is meant to be updated: it writes
;; what the renderers produce now, so that the change becomes a diff in
;; the commit rather than a surprise later.  Do it only when the new page
;; is the page one wanted, and read the diff before committing it.
;;
;; What is compared is the *body* of the rendering, not the document
;; around it: `heks/html-document' carries a stylesheet built from
;; the colours of the current theme, so a document-sized golden file would
;; fail whenever a palette changed and would say nothing about rendering.
;; The wrapper is checked by `maak verify' on an installed configuration.
;;
;; A Markdown document is read twice in this configuration and this file
;; pins both readings: the page `render.el' makes of it, and the note
;; `import.el' makes.  The second is compared the same way, line by line,
;; because it is also output a person reads -- and one a change to the
;; reading would change— without a page to open and look at.
;;
;; The OpenAPI page is rendered twice, once from a JSON fixture and once
;; from a YAML one.  They are the same specification, so they have one
;; golden file between them: the two languages have to read to the same
;; thing, which is exactly the property that used to be broken (a YAML
;; document was parsed with symbol keys, so every lookup missed and the
;; page came out empty).
;;
;; Two of the pages are not renderings but readings: the day's agenda
;; (`C-c n d') over the notes directory in `test/fixtures/notes/', and the
;; summary Gnus draws of the mailbox in `test/fixtures/mail/'.  They are
;; the configuration reading files rather than a function turning a string
;; into one, so they need the two things a fixture of that kind needs: the
;; notes and the mailbox, and a clock.  What a page says on a day is only
;; comparable with the page it said last time if both were read on the same
;; day, so the clock stands at `heks-golden--now' -- 29 December 2026 --
;; while they are read, and the settings that shape them (`org-todo-keywords',
;; `gnus-summary-line-format') are the ones the modules give.
;;
;; It exits non-zero when a page has changed, so `maak golden' fails with
;; it.

;;; Code:

(setq load-prefer-newer t)
(require 'cl-lib)
(require 'subr-x)


(defmacro use-package (&rest _)
  "Stand in for the keybinding macro, which this test does not exercise."
  nil)

(defconst heks-golden--root
  (file-name-as-directory
   (file-name-directory (directory-file-name (file-name-directory load-file-name))))
  "The checkout holding the configuration's source.")

(defconst heks-golden--fixtures
  (expand-file-name "test/fixtures/" heks-golden--root)
  "The documents the renderings are taken from.")

(defconst heks-golden--pages
  (expand-file-name "test/golden/" heks-golden--root)
  "The renderings the fixtures are compared with.")

(defun heks-golden--module (name)
  "Load the module NAME of this configuration and return its feature.

By its own file name rather than through `load-path', which the modules may
not join: this configuration has a module called `org.el', and a `load-path'
that holds the modules would answer Emacs' own Org with a file of settings
that provides no such feature."
  (load (expand-file-name (format "src/modules/%s.el" name) heks-golden--root)
        nil t))

;; `markdown.el' is the reading of a document, and the renderers are what is
;; made of it.
(heks-golden--module "markdown")

;; The renderers themselves.  `openapi.el' asks `render.el' for the
;; document it wraps its page in, so it is loaded second.
(heks-golden--module "render")
;; And the other reading of the same document: the one that makes a note.
(heks-golden--module "import")

;; YAML is read by a package -- whichever one the configuration installs --
;; so it is looked for where Elpaca leaves it.  A machine without it can
;; still check every JSON fixture; the YAML ones are then reported as
;; skipped rather than passed.
(let ((build (expand-file-name "~/.emacs.d/elpaca/builds/")))
  (dolist (package '("yaml" "yaml-mode" "drukproef"))
    (when (file-directory-p (expand-file-name package build))
      (add-to-list 'load-path (expand-file-name package build)))))
(require 'drukproef)

(defvar heks-golden--yaml (and (require 'yaml nil t) t)
  "Whether a YAML reader is installed, which the YAML fixtures need.")

;; `openapi.el' is loaded even when YAML is missing: the JSON fixtures go
;; through the same functions, and a page that cannot be rendered at all
;; has to fail rather than disappear.
(heks-golden--module "openapi")

;;
;; Comparing a rendering with the page it produced last time.
;;

(defun heks-golden--golden-file (page)
  "Return the path of the golden file called PAGE."
  (expand-file-name page heks-golden--pages))

(defconst heks-golden--import-base-directory "/home/someone/docs/"
  "The directory the imported fixture's relative links are resolved against.

A fixed one, and nobody's: a golden file is read on machines that are not
this one, and a note that named the directory this checkout happens to be
in would differ on every other one.  A link in the note is checked for
what it becomes rather than for what it points at.")

(defconst heks-golden--import-id "9e2c5b1a-4d3f-4a7e-8b60-3f2c7d5e9a41"
  "The identifier the imported fixture is given.

Fixed rather than made, because one made of a time and a random number is
new on every run, and a golden file that changes on every run compares
against nothing.")

(defun heks-golden--import (fixture)
  "Return the Org the Markdown of FIXTURE becomes, as an import makes it.

The note is made the way `heks/import-markdown-file' makes one --
the front matter, the identifier and the aliases it asks for, then the
body -- rather than by converting the text alone: the property drawer is
part of the note a person gets, and it is the part most easily written in
a place Org does not read, which is what a golden file is for noticing."
  (let ((file (expand-file-name fixture heks-golden--fixtures))
        ;; A name no file has, so that the identifier written is the fixed
        ;; one rather than one read back out of a note already there.
        (target (make-temp-name (expand-file-name "heks-golden-import-"
                                                  temporary-file-directory))))
    (with-temp-buffer
      (insert-file-contents file)
      (let* ((text (buffer-string))
             (metadata (heks/markdown-metadata text))
             (heks/markdown-base-directory heks-golden--import-base-directory))
        (cl-letf (((symbol-function 'heks/import--id)
                   (lambda () heks-golden--import-id)))
          (heks/markdown-to-org
           text (heks/import--properties metadata target t)))))))

(defun heks-golden--render (fixture)
  "Return the HTML body FIXTURE renders to, through the real dispatcher.

The buffer visits the fixture, so the renderer is chosen the way it is
chosen for a file being read: by the buffer and its name rather than by
anything this file says.  The name sits in a fixed directory, so that the
paths a page carries do not depend on where this checkout is."
  (let ((file (expand-file-name fixture heks-golden--fixtures)))
    (with-temp-buffer
      (insert-file-contents file)
      (setq buffer-file-name
            (expand-file-name (file-name-nondirectory file)
                              heks-golden--import-base-directory))
      ;; The mode a real visit would give it, where the package that
      ;; provides it is installed; the file name decides either way.
      (when (and (string-match-p "\\.ya?ml\\'" file)
                 (require 'yaml-mode nil t))
        (yaml-mode))
      (heks/render-body))))



(defun heks-golden--check (fixture page &optional org)
  "Check that FIXTURE still renders as PAGE, and return the rendering.

ORG says that what is compared is the note the import makes of the
document rather than the page the preview makes of it."
  (drukproef-compare (format "%s -> %s" fixture page)
                     (if org (heks-golden--import fixture) (heks-golden--render fixture))
                     (heks-golden--golden-file page)))

(defun heks-golden--skip (fixture page why)
  "Record that FIXTURE could not be rendered as PAGE, because WHY."
  (drukproef-skip (format "%s -> %s" fixture page) why))

;;
;; The fixtures.
;;

(message "== the renderers, against the pages they produced last time")

(message "\n  a Markdown document")
(heks-golden--check "render-note.md" "render-note.html")

(message "\n  the same document, imported as an Org note")
(heks-golden--check "import-note.md" "import-note.org" :org)

(message "\n  an OpenAPI specification, in the two languages it is written in")
(heks-golden--check "render-petstore.json" "render-petstore.html")
(let ((json (heks-golden--render "render-petstore.json")))
  (if (not heks-golden--yaml)
      (heks-golden--skip "render-petstore.yaml" "render-petstore.html"
                         "no YAML reader is installed (its elpaca build directory was looked in)")
    (let ((yaml (heks-golden--check "render-petstore.yaml" "render-petstore.html")))
      ;; Said out loud because it is the point: two spellings of one
      ;; specification are one document.
      (if (equal json yaml)
          (progn (setq drukproef-passed (1+ drukproef-passed))
                 (message "  ok   the YAML and the JSON render as the same page"))
        (setq drukproef-failed (1+ drukproef-failed))
        (message "  FAIL the YAML and the JSON render differently")
        (message "       %s" (drukproef-diff yaml json))))))

;;
;; The agenda and the mailbox: the configuration reading files.
;;

(defconst heks-golden--now (encode-time (list 0 0 10 29 12 2026 nil nil nil))
  "The moment the agenda and the mailbox are read at: 10:00 on 29 December 2026.

A local time, so that the day the page says it is does not depend on the
zone the check is run in, and an hour past midnight rather than midnight
itself, so that an item scheduled for today and one scheduled for
yesterday are told apart on the page.")

(defun heks-golden--frozen (thunk)
  "Call THUNK with the clock standing at `heks-golden--now'.

Emacs reads the clock through more than one function.  `current-time' is
the one Lisp calls; `float-time', `time-since', `time-to-days',
`time-subtract' and the rest answer with the time of day themselves when
they are given no time, and it is those the habit graph is drawn from -- it
is 21 days wide and where today falls in it is the machine's clock, not the
fixture's.  Standing in front of each of them is what makes the page a page
about the fixture."
  (let* ((now heks-golden--now)
         (answering-with-now
          (lambda (name)
            "Return a stand-in for NAME that answers NOW when its time is nil."
            (let ((original (symbol-function name)))
              (lambda (&rest args)
                (apply original (cons (or (car args) now) (cdr args))))))))
    (cl-letf (((symbol-function 'current-time) (lambda (&rest _) now))
              ((symbol-function 'float-time)
               (funcall answering-with-now 'float-time))
              ((symbol-function 'decode-time)
               (funcall answering-with-now 'decode-time))
              ((symbol-function 'time-convert)
               (funcall answering-with-now 'time-convert))
              ((symbol-function 'current-time-string)
               (funcall answering-with-now 'current-time-string))
              ((symbol-function 'time-to-days)
               (funcall answering-with-now 'time-to-days))
              ((symbol-function 'time-add)
               (funcall answering-with-now 'time-add))
              ((symbol-function 'time-subtract)
               (funcall answering-with-now 'time-subtract))
              ((symbol-function 'time-less-p)
               (funcall answering-with-now 'time-less-p))
              ((symbol-function 'time-since)
               (lambda (then) (time-subtract now then))))
      (funcall thunk))))

(defun heks-golden--sections (args)
  "Return the `use-package' keyword ARGS as an alist of (KEYWORD . FORMS)."
  (let (sections)
    (while args
      (if (keywordp (car args))
          (let ((key (car args))
                (rest (cdr args))
                forms)
            (while (and rest (not (keywordp (car rest))))
              (push (pop rest) forms))
            (push (cons key (nreverse forms)) sections)
            (setq args rest))
        (setq args (cdr args))))
    (nreverse sections)))

(defun heks-golden--use-package (name &rest args)
  "Expand a `use-package' form to the settings and the body it configures.

Only `:custom' and `:config' are of interest here: installing a package and
binding its keys are what `maak lock' and `maak keys' read the forms for,
and neither is a page.  `:config' waits for its package, as it does in a
session, so a machine without the package gets the page the machine with it
would get, minus whatever the package's own settings add."
  (let* ((sections (heks-golden--sections args))
         (custom (cdr (assq :custom sections)))
         (config (cdr (assq :config sections))))
    `(progn
       ,@(cl-loop for (variable value) in custom
                  collect `(customize-set-variable ',variable ,value))
       ,@(when config `((with-eval-after-load ',name ,@config))))))

(defun heks-golden--configure (module)
  "Load the module MODULE, applying the settings its `use-package' forms give.

The renderers above are pure functions and need none of this.  The agenda
and Gnus are read through settings this configuration makes: which keywords
a TODO may have, how a summary line is laid out.  Those are `:custom' and
`:config' forms, and standing in for `use-package' with the part that
applies them is what makes the page the configuration's page rather than
the one Emacs would show with the module's code alone."
  (cl-letf (((symbol-function 'use-package)
             (cons 'macro #'heks-golden--use-package)))
    (heks-golden--module module)))

(defun heks-golden--agenda (key)
  "Return the agenda page the custom command KEY opens.

Read the way `C-c n d' reads it -- `heks/agenda--setup' and then
`org-agenda' -- because the keys under `C-c n' are the interface, and a
page that is pinned without them pins something nobody looks at."
  (heks-golden--frozen
   (lambda ()
     (heks/agenda--setup)
     (org-agenda nil key)
     (with-current-buffer "*Org Agenda*"
       (buffer-substring-no-properties (point-min) (point-max))))))

(defun heks-golden--mail-summary ()
  "Return the summary Gnus draws of the fixture mailbox.

The mailbox is an mbox read by `nndoc' rather than a spool to set up, so
what Gnus is handed is the file itself; everything Gnus writes -- the
newsrc, its own directory -- goes into a temporary one that is removed
afterwards, so that a check leaves nothing behind in the checkout."
  (require 'gnus)
  (require 'gnus-sum)
  (require 'nndoc)
  (heks-golden--configure "mail")
  (let* ((state (make-temp-file "heks-golden-gnus-" t))
         (gnus-home-directory state)
         (gnus-directory (expand-file-name "news/" state))
         (gnus-startup-file (expand-file-name ".newsrc" state))
         (gnus-init-file nil)
         (gnus-no-server t)
         (gnus-verbose 0)
         ;; A machine whose Gnus was killed mid-run keeps an auto-save file
         ;; and is asked about it, which in a batch Emacs is a prompt
         ;; nobody can answer.
         (gnus-always-read-dribble-file t)
         (gnus-select-method
          `(nndoc "inbox"
                  (nndoc-address ,(expand-file-name "mail/inbox.mbox"
                                                    heks-golden--fixtures))
                  (nndoc-article-type mbox))))
    (unwind-protect
        (progn
          (make-directory gnus-directory t)
          (gnus-group-read-ephemeral-group "inbox" gnus-select-method t '(1 . 2))
          (with-current-buffer
              (or (cl-find-if (lambda (buffer)
                                (string-prefix-p "*Summary " (buffer-name buffer)))
                              (buffer-list))
                  (error "Gnus drew no summary of the fixture mailbox"))
            (buffer-substring-no-properties (point-min) (point-max))))
      (delete-directory state t))))

(message "\n  the day's agenda, over the notes in test/fixtures/notes/")
(require 'org)
(require 'org-agenda)
(require 'org-habit)
;; The words a date is spelled in are the machine's, so the locale is
;; pinned as the clock is: the golden file says "29 December 2026" and has
;; to say it on a machine whose month is not called that.
(set-locale-environment "C")
(heks-golden--configure "org")
(heks-golden--module "heks-emacs")
(heks-golden--module "notes")
(heks-golden--module "contacts")
(heks-golden--module "agenda")
(setq heks/notes-dir (expand-file-name "notes" heks-golden--fixtures))

(drukproef-compare "notes/ -> agenda-today.txt"
                   (heks-golden--agenda "d")
                   (heks-golden--golden-file "agenda-today.txt"))

(message "\n  the month of habits, the same notes")
(drukproef-compare "notes/ -> agenda-habits.txt"
                   (heks-golden--agenda "h")
                   (heks-golden--golden-file "agenda-habits.txt"))

(message "\n  a mailbox, as Gnus summarises it")
(drukproef-compare "mail/inbox.mbox -> mail-summary.txt"
                   (heks-golden--mail-summary)
                   (heks-golden--golden-file "mail-summary.txt"))

;;
;; The verdict.
;;

(when (> (drukproef-finish) 0)
  (message "\nRun DRUKPROEF_UPDATE=1 emacs -Q --batch -l test/heks-emacs-golden.el
to write the pages as they are now, then read the diff it produces.")
  (kill-emacs 1))

;;; heks-emacs-golden.el ends here
