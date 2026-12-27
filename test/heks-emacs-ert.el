;;; heks-emacs-ert.el --- Unit tests for this configuration's own code  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:

;; The other checks in `test/' read this configuration and judge what it
;; says: that it parses, that no key means two things, that the pages the
;; renderers produce are the pages they produced last time, and that the
;; installed configuration loads.  This one is the test suite: it loads the
;; modules and calls the code, which is the only way to find out that a
;; function does what its docstring says rather than what it looks like it
;; does.
;;
;;   emacs -Q --batch -l test/heks-emacs-ert.el
;;   emacs -Q --batch -l test/heks-emacs-ert.el -f ert-run-tests-batch-and-exit
;;
;; or `maak test', which is the same thing.  It exits non-zero when any
;; test fails, so a broken module fails the build rather than the user.
;;
;; Two things about how it loads:
;;
;;   * the modules are loaded by file name with `use-package' stubbed out.
;;     A module's `use-package' forms are how this configuration gets its
;;     packages, and installing packages is not what is being tested; what
;;     is being tested is the code above them.  Stubbing it also keeps the
;;     modules off `load-path', where a file called `org.el' would answer
;;     for the Org that Emacs came with;
;;   * a test that needs something this machine does not have -- a YAML
;;     reader, the `terraform' program -- says so and is skipped rather
;;     than failing.  `maak verify' is where the configuration is checked
;;     as a whole, against everything it expects to be there.

;;; Code:

(setq load-prefer-newer t)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'ert)
;; `treesit-language-source-alist' has to be special before a test binds it,
;; and the module that owns it is the one that defines it.
(require 'treesit nil t)

(defconst heks-ert--source
  (file-name-as-directory
   (or (getenv "HEKS_ERT_SOURCE")
       (expand-file-name "../src" (file-name-directory (file-truename load-file-name)))))
  "The directory holding the modules being tested.")

(defmacro use-package (&rest _)
  "Stand in for the macro that installs packages, which is not under test."
  nil)

(defun heks-ert--module (name)
  "Load the module NAME from the source tree and return its feature."
  (load (expand-file-name (format "modules/%s.el" name) heks-ert--source) nil t))

(dolist (module '("markdown" "live" "render" "import" "present" "heks-emacs" "emacs-core"
                 "notes" "notes-graph" "notes-auto" "contacts" "bookmarks" "agenda" "dev-langs" "dev-tools" "dev-flymake" "dev-formats" "dev-kubernetes" "dev-folding" "dev-project" "dev-hover" "dev-docstring" "openapi" "http" "db" "sift" "duplicates" "shell" "guile" "rust" "elixir" "theme" "ui" "ai" "github-repo" "onefetch"))
  (heks-ert--module module))

(defconst heks-ert--transient-loaded-by-modules (featurep 'transient)
  "Whether reading the modules pulled `transient' in.
A module that requires it at read time loads Emacs' own copy before Elpaca
activates its build, which Elpaca reports on every start.")

;; `htmlize' is what Org colours the code in a note with, and the
;; configuration installs it: where it has been installed it is looked for,
;; so that the test of how a note asks for colours is not always a test of
;; what happens without them.
(let ((build (expand-file-name "htmlize" (expand-file-name "~/.emacs.d/elpaca/builds/"))))
  (when (file-directory-p build)
    (add-to-list 'load-path build)))

;; `which-key' is part of Emacs 30 and later; on anything older the two
;; tests that read its replacement list are skipped.
(require 'which-key nil t)

;;
;; Helpers.
;;

(defun heks-ert--count (needle haystack)
  "Return how many times NEEDLE appears in HAYSTACK."
  (let ((found 0)
        (position 0))
    (while (string-match (regexp-quote needle) haystack position)
      (setq found (1+ found)
            position (match-end 0)))
    found))

(defmacro heks-ert--with-file (name content &rest body)
  "Run BODY in a buffer visiting a temporary file called NAME holding CONTENT.
NAME is the extension: `\".md\"' makes the buffer a Markdown one, which is
what the renderer goes by.  The file is removed afterwards, and so is a
file written next to it."
  (declare (indent 2))
  `(let ((file (make-temp-file "heks-ert-" nil ,name)))
     (unwind-protect
         (progn
           (write-region ,content nil file nil 'silent)
           (with-current-buffer (find-file-noselect file)
             (unwind-protect (progn ,@body)
               (set-buffer-modified-p nil)
               (kill-buffer))))
       (let ((beside (file-name-sans-extension file)))
         (ignore-errors (delete-file (concat beside ".html")))
         (ignore-errors (delete-file (concat beside ".deck.html"))))
       (delete-file file))))

(defmacro heks-ert--in (directory &rest body)
  "Run BODY with DIRECTORY as `default-directory'."
  (declare (indent 1))
  `(let ((default-directory ,directory))
     (let (project-current)
       ,@body)))

(defun heks-ert--temp-directory ()
  "Return a new empty temporary directory."
  (make-temp-file "heks-ert-project-" t))

(defun heks-ert--xref-locations (items)
  "Return the FILE:LINE of the xref ITEMS as a list of (NAME LINE) pairs."
  (mapcar (lambda (item)
            (let ((location (xref-item-location item)))
              (list (file-name-nondirectory (xref-file-location-file location))
                    (xref-file-location-line location))))
          items))

(defun heks-ert--text (buffer)
  "Return BUFFER's text as one line, with the line breaks taken out.

A preview is filled by `shr' into whatever the window is wide, and in
batch that is a guess; what the document *says* is what is checked here,
so the check is not also a check on where the text was wrapped."
  (with-current-buffer buffer
    (string-trim
     (replace-regexp-in-string "[ \t\n]+" " "
                               (buffer-substring-no-properties (point-min) (point-max))))))

;;
;; ====== The renderer ======
;;

(ert-deftest heks/render/code-is-fontified-with-its-modes-faces ()
  "A fenced block of Elisp comes out with Emacs's own faces on it."
  (let ((html (heks/render-highlight "(defun f (x) x)" "elisp")))
    (should (string-match-p "<span class=\"hl-font-lock-keyword-face\">defun</span>" html))
    (should (string-match-p "hl-font-lock-function-name-face" html))))

(ert-deftest heks/render/fontified-code-is-still-escaped ()
  "Highlighting never lets a `<' of the snippet into the page."
  (let* ((html (heks/render-highlight "(if (< a b) \"x\")" "elisp"))
         (text (replace-regexp-in-string "</?span[^>]*>" "" html)))
    (should (string-match-p "&lt; a b" text))
    (should-not (string-match-p "[a-z] < [a-z]" text))))

(ert-deftest heks/render/a-language-without-a-mode-is-left-as-text ()
  "A language no mode reads is escaped and not guessed at."
  (should (equal (heks/render-highlight "a < b" "nosuchlanguage")
                 "a &lt; b")))

(ert-deftest heks/render/the-language-of-a-fence-finds-its-mode ()
  "The names a fence uses are the ones the mode table knows."
  (should (eq (heks/render-language-mode "bash") 'sh-mode))
  (should (eq (heks/render-language-mode "elisp") 'emacs-lisp-mode))
  (should (eq (heks/render-language-mode "shell") 'sh-mode))
  (should (eq (heks/render-language-mode "Scheme") 'scheme-mode))
  (should-not (heks/render-language-mode "nosuchlanguage")))

(ert-deftest heks/render/anchors-are-ids-a-link-can-use ()
  (should (equal (heks/render-anchor "Get /pets and the rest")
                 "get-pets-and-the-rest"))
  (should (equal (heks/render-anchor "A title: with punctuation!") "a-title-with-punctuation"))
  (should (equal (heks/render-anchor "   ") "section")))

(ert-deftest heks/render/headings-get-ids-in-the-order-they-appear ()
  (let* ((rendered (heks/render--headings "<h1>A</h1>\n<h2>B</h2>"))
         (html (car rendered))
         (entries (cdr rendered)))
    (should (string-match-p "<h1 id=\"a\">A</h1>" html))
    (should (string-match-p "<h2 id=\"b\">B</h2>" html))
    (should (equal (mapcar (lambda (entry) (list (car entry) (nth 1 entry)))
                           entries)
                   '((1 "a") (2 "b"))))))

(ert-deftest heks/render/two-headings-with-one-name-get-two-ids ()
  (let* ((rendered (heks/render--headings "<h2>Same</h2>\n<h2>Same</h2>"))
         (ids (mapcar (lambda (entry) (nth 1 entry)) (cdr rendered))))
    (should (equal ids '("same" "same-2")))
    (should-not (string-match-p "<h2 id=\"same\">Same</h2>.*<h2 id=\"same\">" (car rendered)))))

(ert-deftest heks/render/a-heading-that-has-an-id-keeps-it ()
  "The OpenAPI renderer writes ids worth mentioning, and they survive.

They are not decoration: the contents list links to them, so a heading
whose id is thrown away and replaced by a slug of its text is a heading
the list cannot reach."
  (let ((rendered (heks/render--headings "<h3 id=\"get-/pets\">GET /pets</h3>")))
    (should (string-match-p "<h3 id=\"get-/pets\">" (car rendered)))
    (should (equal (nth 1 (car (cdr rendered))) "get-/pets"))))

(ert-deftest heks/render/the-contents-list-reaches-the-operations-it-names ()
  (let ((heks/render-toc-headings 3))
    (let* ((body (mapconcat #'identity
                            '("<h1>Pet Store</h1>"
                              "<h2>pets</h2>"
                              "<h3 id=\"get-/pets\">GET /pets</h3>"
                              "<h3 id=\"post-/pets\">POST /pets</h3>")
                            "\n"))
           (document (heks/html-document "T" body)))
      (should (string-match-p "href=\"#get-/pets\"" document))
      (should (string-match-p "<h3 id=\"get-/pets\">" document)))))

(ert-deftest heks/render/contents-are-listed-when-there-are-enough ()
  (let ((heks/render-toc-headings 3))
    (let* ((two (heks/render-toc
                 (list (list 2 "a" "A") (list 2 "b" "B"))))
           (three (heks/render-toc
                   (list (list 2 "a" "A") (list 2 "b" "B") (list 2 "c" "C")))))
      (should-not two)
      (should (string-match-p "nav class=\"toc\"" three))
      (should (string-match-p "href=\"#b\"" three))
      (should (equal (heks-ert--count "<li" three) 3)))))

(ert-deftest heks/render/contents-do-not-list-the-title ()
  "A document's own heading heads it; the contents start under it."
  (let ((listed (heks/render-toc-entries
                 (list (list 1 "title" "Title") (list 2 "a" "A") (list 2 "b" "B")))))
    (should (equal (mapcar (lambda (entry) (nth 1 entry)) listed) '("a" "b")))))

(ert-deftest heks/render/contents-stop-one-level-under-the-shallowest ()
  (let ((listed (heks/render-toc-entries
                 (list (list 2 "a" "A") (list 2 "b" "B")
                       (list 3 "c" "C") (list 5 "d" "D")))))
    (should (equal (mapcar (lambda (entry) (nth 1 entry)) listed) '("a" "b" "c")))))

(ert-deftest heks/render/contents-are-in-the-document ()
  (let ((heks/render-toc-headings 3))
    (let ((document (heks/html-document
                     "T" "<h1>T</h1>\n<h2>A</h2>\n<h2>B</h2>\n<h3>C</h3>")))
      (should (string-match-p "<nav class=\"toc\"" document))
      (should (string-match-p "<h2 id=\"a\">" document))
      ;; The stylesheet is written after the body, because it colours the
      ;; faces the body turned out to use.
      (should (string-match-p "@media print" document)))))

;;
;; ====== A note, rendered by Org ======
;;

(defconst heks-ert--org-note
  "* One\n\nfirst\n\n* Two\n\nsecond\n\n* Three\n\n#+begin_src elisp\n(setq x \"<not markup>\")\n#+end_src\n"
  "A note with enough headings to want a contents list, and a code block.")

(ert-deftest heks/render/an-org-note-is-exported-by-org-itself ()
  "An Org buffer is rendered, and it is Org's own exporter that renders it.

A note is read as Org and not as text, so what Org knows -- a heading, a
list, a table, a link, a block of code -- arrives as the markup for it."
  (heks-ert--with-file ".org" heks-ert--org-note
    (should (eq major-mode 'org-mode))
    (should (equal (heks/render--variant-name (current-buffer)) "Org"))
    (let ((body (heks/render-body)))
      (should (stringp body))
      (should (string-match-p "One</h" body))
      (should (string-match-p "Three</h" body))
      ;; The code in the note is the note's own text on the page, escaped
      ;; rather than poured in as markup.
      (should (string-match-p "&lt;not markup&gt;" body))
      (should-not (string-match-p "<not markup>" body)))))

(ert-deftest heks/render/a-note-gets-one-contents-list-and-it-is-this-modules ()
  "Org's own contents list is asked for and dropped, not left in the body.

`org-export-with-toc' is on by default, so an export asked for it before
the settings around it were in force would carry Org's list -- and the
page would then have two, one of them linking to ids of Org's making.
The values of a `let' are evaluated before any of them is bound, which is
why these settings are bound one by one."
  (heks-ert--with-file ".org" heks-ert--org-note
    (let* ((body (heks/render-body))
           (document (heks/html-document "A note" body)))
      (should-not (string-match-p "table-of-contents" body))
      (should (equal (heks-ert--count "<nav class=\"toc\"" document) 1))
      (should (string-match-p "Contents" document))
      ;; And the one list there is lists the note's headings.
      (dolist (heading '("One" "Two" "Three"))
        (should (string-match-p heading document))))))

(ert-deftest heks/render/every-link-in-a-notes-contents-list-reaches-a-heading ()
  "Each entry of the list points at an id the page really has.

Org gives its headings ids of its own, so the list has to keep them: a
list that named unanchored slugs would be entries nobody can follow, which
is what the OpenAPI page's list was before this was checked."
  (heks-ert--with-file ".org" heks-ert--org-note
    (let* ((body (heks/render-body))
           (document (heks/html-document "A note" body))
           (position 0)
           (links 0))
      (while (string-match "href=\"#\\([^\"]+\\)\"" document position)
        (let ((target (match-string 1 document)))
          (setq position (match-end 0)
                links (1+ links))
          (should (string-match-p (regexp-quote (format "id=\"%s\"" target)) document))))
      (should (> links 0)))))

(ert-deftest heks/render/a-note-asks-for-colours-htmlize-can-give-it ()
  "Colouring a block of code is asked for when it can be done, and not otherwise.

`htmlize' is what Org colours a source block with.  Where it is here the
preview asks for its colours as inline styles, because the page carries
none of Org's stylesheet and a class name with no stylesheet behind it is
a block with no colour; where it is not, the setting is nil -- Org's plain
text -- because asking Org for colours it cannot produce is a warning on
every export."
  (should (eq (heks/render--org-output-type)
              (if (require 'htmlize nil t) 'inline-css nil))))

(defface heks-ert-coloured-face '((t :foreground "#123456" :weight bold))
  "A face for the test of the stylesheet, with a colour of its own.")

(defface heks-ert-plain-face '((t))
  "A face for the test of the stylesheet, with no colour of its own.")

(ert-deftest heks/render/the-stylesheet-colours-the-faces-that-have-colours ()
  (let* ((heks/render--faces '(heks-ert-coloured-face heks-ert-plain-face
                                                           heks-ert-coloured-face))
         (css (heks/render-highlight-css)))
    (should (string-match-p "color: #123456" css))
    (should (string-match-p "font-weight: 700" css))
    ;; One rule per face, and the same face twice is still one rule.
    (should (equal (heks-ert--count ".hl-" css) 2))
    ;; A face that says nothing about a colour inherits the text's.
    (should (string-match-p "\\.hl-heks-ert-plain-face { *}" css))))

(ert-deftest heks/render/the-palette-has-the-colours-a-page-needs ()
  (let ((palette (heks/render-palette)))
    (dolist (key '(:background :foreground :surface :border :muted :accent))
      (should (stringp (plist-get palette key))))))

;;
;; ====== Where a deck's slides are ======
;;

(ert-deftest heks/present/markdown-divides-on-a-line-of-dashes ()
  (heks-ert--with-file ".md" "# One\n\nA\n\n---\n\n# Two\n\nB\n"
    (should (equal (heks/present-format) 'markdown))
    (should (equal (length (heks/present-slides)) 2))
    (should (string-prefix-p "# One" (car (heks/present-slides))))))

(ert-deftest heks/present/markdown-without-a-break-is-one-slide ()
  (heks-ert--with-file ".md" "# Only\n\nOne section.\n"
    (should (equal (length (heks/present-slides)) 1))))

(ert-deftest heks/present/org-divides-on-its-own-headings ()
  (with-temp-buffer
    (insert "* One\nA\n\n* Two\nB\n\n* Three\nC\n")
    (org-mode)
    (should (equal (heks/present-format) 'org))
    (should (equal (length (heks/present-slides)) 3))
    (should (string-prefix-p "* One" (car (heks/present-slides))))))

(ert-deftest heks/present/org-slides-are-the-level-that-repeats ()
  "One `*' title over several `**' sections means the sections are the slides.

What comes before the first section -- the file's own `#+' lines and its
title -- is the first slide, because a talk does open with its title."
  (with-temp-buffer
    (insert "#+title: Talk\n\n* The title\n\n** One\nA\n\n** Two\nB\n")
    (org-mode)
    (should (equal (heks/present--org-level (buffer-string)) 2))
    (let ((slides (heks/present-slides)))
      (should (equal (length slides) 3))
      (should (string-prefix-p "#+title: Talk" (car slides)))
      (should (string-prefix-p "** One" (nth 1 slides)))
      (should (string-prefix-p "** Two" (nth 2 slides))))))

(ert-deftest heks/present/a-buffer-that-is-not-a-document-has-no-slides ()
  (with-temp-buffer
    (insert "just some text\n")
    (should-not (heks/present-format))
    (should-not (heks/present-slides))
    (should-error (heks/present-deck-html) :type 'user-error)))

(ert-deftest heks/present/an-empty-document-has-no-slides ()
  (heks-ert--with-file ".md" ""
    (should-error (heks/present-deck-html) :type 'user-error)))

;;
;; ====== The deck ======
;;

(ert-deftest heks/present/deck-is-one-section-per-slide ()
  (heks-ert--with-file ".md" "# One\n\nA\n\n---\n\n# Two\n\nB\n\n---\n\n# Three\n\nC\n"
    (let ((deck (heks/present-deck-html)))
      (should (equal (heks-ert--count "<section class=\"slide\"" deck) 3))
      (should (equal (heks-ert--count "</section>" deck) 3))
      (should (string-match-p "<title>" deck)))))

(ert-deftest heks/present/a-deck-of-an-org-note-is-made-too ()
  "A deck is not a Markdown thing: an Org note is exported slide by slide,
which is a different way of reading the same document."
  (with-temp-buffer
    (insert (concat "#+title: Talk\n\n* The title\n\n"
                    "** One\nA paragraph.\n\n"
                    "** Two\nB paragraph.\n"))
    (org-mode)
    (let ((deck (heks/present-deck-html)))
      (should (equal (heks-ert--count "<section class=\"slide\"" deck) 3))
      (should (string-match-p "A paragraph." deck))
      (should (string-match-p "B paragraph." deck)))))

(ert-deftest heks/present/deck-walks-its-slides-with-the-keyboard ()
  (heks-ert--with-file ".md" "# One\n\nA\n\n---\n\n# Two\n\nB\n"
    (let ((deck (heks/present-deck-html)))
      (should (string-match-p "ArrowRight" deck))
      (should (string-match-p "ArrowLeft" deck))
      (should (string-match-p "addEventListener('keydown'" deck))
      ;; The number of slides is on the page, and it is announced.
      (should (string-match-p "1 / 2" deck))
      (should (string-match-p "aria-live=\"polite\"" deck))
      ;; Both buttons can be clicked, and both say what they do.
      (should (string-match-p "id=\"next\"" deck))
      (should (string-match-p "id=\"prev\"" deck))
      (should (string-match-p "aria-label=\"Next slide\"" deck)))))

(ert-deftest heks/present/a-deck-prints-one-slide-per-page ()
  (heks-ert--with-file ".md" "# One\n\nA\n\n---\n\n# Two\n\nB\n"
    (let ((deck (heks/present-deck-html)))
      (should (string-match-p "@page" deck))
      (should (string-match-p "break-after: page" deck))
      (should (string-match-p "page-break-after: always" deck)))))

(ert-deftest heks/present/a-deck-carries-its-own-stylesheet-and-script ()
  "Nothing a deck needs is fetched: it opens from a file:// URL."
  (heks-ert--with-file ".md" "# One\n\nA\n"
    (let ((deck (heks/present-deck-html)))
      (should (string-match-p "<style>" deck))
      (should (string-match-p "<script>" deck))
      (should-not (string-match-p "src=\"http" deck))
      (should-not (string-match-p "href=\"http" deck)))))

(ert-deftest heks/present/the-deck-of-a-file-is-written-beside-it ()
  (heks-ert--with-file ".md" "# One\n\nA\n\n---\n\n# Two\n\nB\n"
    (let* ((source (buffer-file-name))
           (target (concat (file-name-sans-extension source) ".deck.html")))
      (should (equal (heks/present-deck-export) target))
      (should (file-exists-p target))
      (with-temp-buffer
        (insert-file-contents target)
        (should (string-match-p "<section class=\"slide\"" (buffer-string)))))))

(ert-deftest heks/present/a-slide-boundary-is-inserted-in-the-documents-own-way ()
  (heks-ert--with-file ".md" "# One\n\nA\n"
    (goto-char (point-max))
    (heks/present-insert-slide)
    (should (string-match-p "^---$" (buffer-string))))
  (with-temp-buffer
    (insert (concat "#+title: Talk\n\n* The title\n\n"
                    "** One\nA\n\n** Two\nB\n"))
    (org-mode)
    (goto-char (point-max))
    (heks/present-insert-slide)
    (should (string-match-p "^\\*\\* $" (buffer-string))))
  (with-temp-buffer
    (insert "text\n")
    (should-error (heks/present-insert-slide) :type 'user-error)))

;;
;; ====== The preview ======
;;

(ert-deftest heks/preview/the-document-is-shown-in-a-buffer-that-survives ()
  "EWW renders the document into the preview buffer, and it is still there
afterwards.

`eww-render' kills the buffer it is *called from*, because it is the
callback of a retrieval and that buffer is the retrieval's own; a preview
that renders from its own destination buffer is left holding a dead one,
and the document that was rendered is gone with it."
  (heks-ert--with-file ".md" "# Title\n\nSome text.\n"
    (let ((heks/preview-buffer-name "*heks-ert preview*"))
      (unwind-protect
          (progn
            (heks/preview)
            (let ((shown (get-buffer heks/preview-buffer-name)))
              (should (buffer-live-p shown))
              (with-current-buffer shown
                (should (eq major-mode 'eww-mode)))
              (should (string-match-p "Some text\\." (heks-ert--text shown)))))
        (when (get-buffer heks/preview-buffer-name)
          (kill-buffer heks/preview-buffer-name))))))

(ert-deftest heks/preview/rendering-it-again-shows-what-the-buffer-says-now ()
  "The preview follows its buffer: the same call renders the current text."
  (heks-ert--with-file ".md" "# One\n\nfirst\n"
    (let ((source (current-buffer))
          (heks/preview-buffer-name "*heks-ert preview*"))
      (unwind-protect
          (progn
            (heks/preview)
            (with-current-buffer source
              (goto-char (point-max))
              (insert "\nsecond paragraph\n")
              (heks/render-file source)
              (should (heks/preview--reload source)))
            (should (string-match-p "second paragraph"
                                    (heks-ert--text heks/preview-buffer-name))))
        (when (get-buffer heks/preview-buffer-name)
          (kill-buffer heks/preview-buffer-name))))))

;;
;; ====== Where the notes are ======
;;

(ert-deftest heks/notes/a-directory-nobody-set-is-not-a-directory ()
  "A setting that was never given a value cannot be turned into a path.

This is what naming the notes directory after nothing used to do:
`file-truename' of nil stops the configuration where it is loaded."
  (dolist (unset '(nil "" "   "))
    (let ((heks/notes-dir unset))
      (should-not (heks/notes-directory)))))

(ert-deftest heks/notes/a-directory-that-is-set-is-answered-expanded ()
  (dolist (written '("~/Hacking/private-notes" "$HOME/Hacking/private-notes"))
    (let* ((heks/notes-dir written)
           (directory (heks/notes-directory)))
      (should (stringp directory))
      (should (string-suffix-p "private-notes" directory))
      (should (string-prefix-p (file-truename (expand-file-name "~")) directory)))))

;;
;; ====== Reading the notes without reading them twice ======
;;

(defmacro heks-ert--with-notes (directory &rest body)
  "Run BODY over DIRECTORY as the notes directory, with nothing remembered.
The caches are what a prompt is made of, so a test of a prompt starts from
a cache that says nothing rather than from whatever the last test left."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'heks/notes-directory)
              (lambda () (file-name-as-directory ,directory))))
     (heks/notes--forget-cache)
     (unwind-protect (progn ,@body)
       (heks/notes--forget-cache))))

(defun heks-ert--write-note (file title)
  "Write FILE as a note titled TITLE, and return it."
  (make-directory (file-name-directory file) t)
  (write-region (format "#+title: %s\n#+date: [2026-01-01 Thu]\n#+filetags: :one:\n\nBody.\n"
                        title)
                nil file nil 'silent)
  file)

(ert-deftest heks/notes/a-title-changed-on-disk-is-read-again ()
  "A note edited by another program is what the next prompt offers.

The title of a note is remembered, and remembered with the modification
time and the size it was read at: a file that says something else now is
read again, whoever wrote it."
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (heks-ert--with-notes root
          (let ((note (expand-file-name "work/note.org" root)))
            (heks-ert--write-note note "The old title")
            (should (equal (mapcar #'car (heks/notes--candidates))
                           '("The old title")))
            ;; Written again by something that is not this configuration, with
            ;; a title of a different length: nothing depends on how finely the
            ;; filesystem dates a file.
            (heks-ert--write-note note "A title someone else gave it")
            (should (equal (mapcar #'car (heks/notes--candidates))
                           '("A title someone else gave it")))
            (should (equal (alist-get 'title (heks/notes--header note))
                           "A title someone else gave it"))))
      (delete-directory root t))))

(ert-deftest heks/notes/the-archive-is-in-no-prompt ()
  "The dot-folder is not a topic, is not a candidate, and is not scanned."
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (heks-ert--with-notes root
          (heks-ert--write-note (expand-file-name "work/note.org" root) "A working note")
          (heks-ert--write-note (expand-file-name ".archive/old/note.org" root)
                                "A note from a former employer")
          (should (equal (mapcar #'cdr (heks/notes--candidates))
                         (list (expand-file-name "work/note.org" root))))
          (should (equal (heks/notes-topics) '("work")))
          ;; It is still there, for the key that asks for it.
          (should (equal (heks/notes-files t)
                         (list (expand-file-name ".archive/old/note.org" root)))))
      (delete-directory root t))))

(ert-deftest heks/notes/a-note-that-was-created-here-is-offered-at-once ()
  "Creating a note throws the scan away; nothing waits for the cache to expire."
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (heks-ert--with-notes root
          (let ((heks/notes-cache-seconds 3600))
            (heks-ert--write-note (expand-file-name "work/one.org" root) "One")
            (should (= 1 (length (heks/notes--candidates))))
            (heks-ert--write-note (expand-file-name "work/two.org" root) "Two")
            ;; The scan is reused while nothing says otherwise: that is what
            ;; makes the second prompt of a session cost nothing.
            (should (= 1 (length (heks/notes--candidates))))
            ;; And this is what creating a note does -- `heks/notes-new',
            ;; `heks/notes-move' and the save hook all do it.
            (heks/notes--forget-cache)
            (should (= 2 (length (heks/notes--candidates))))))
      (delete-directory root t))))

(ert-deftest heks/notes/what-is-remembered-is-remembered-for-one-directory ()
  "Pointing `heks/notes-dir' elsewhere serves nothing from where it was."
  (let ((one (heks-ert--temp-directory))
        (two (heks-ert--temp-directory)))
    (unwind-protect
        (progn
          (heks-ert--write-note (expand-file-name "work/one.org" one) "The note in one")
          (heks-ert--write-note (expand-file-name "work/two.org" two) "The note in two")
          (heks/notes--forget-cache)
          (cl-letf (((symbol-function 'heks/notes-directory)
                     (lambda () (file-name-as-directory one))))
            (should (equal (mapcar #'car (heks/notes--candidates))
                           '("The note in one"))))
          ;; No forgetting in between: the directory itself is what decides.
          (cl-letf (((symbol-function 'heks/notes-directory)
                     (lambda () (file-name-as-directory two))))
            (should (equal (mapcar #'car (heks/notes--candidates))
                           '("The note in two")))))
      (heks/notes--forget-cache)
      (delete-directory one t)
      (delete-directory two t))))

(ert-deftest heks/notes/an-annotation-says-what-the-note-is ()
  "The columns beside a title are the topic, the tags and the age of the note."
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (heks-ert--with-notes root
          (heks-ert--write-note (expand-file-name "work/infra/note.org" root) "A note")
          (let ((annotation (heks/notes--note-annotation
                             (caar (heks/notes--candidates)))))
            (should (equal (car annotation) "work/infra"))
            ;; Its own tags and the folders it lives in, derived, never written.
            (should (equal (cadr annotation) "one:work:infra"))
            (should (stringp (nth 2 annotation))))
          ;; The annotation a row asks for is the same whether it is given the
          ;; table made for the prompt or the candidate alone.
          (let* ((candidates (heks/notes--candidates))
                 (info (heks/notes--note-info (mapcar #'cdr candidates))))
            (should (equal (heks/notes--note-annotation (caar candidates) info)
                           (heks/notes--note-annotation (caar candidates))))))
      (delete-directory root t))))

;;
;; ====== A hover popup that does not wait ======
;;

(defun heks-ert--asked-with (functions pos settle)
  "Ask POS with FUNCTIONS and return each answer with the delay before it.
The result is a list of (SECONDS . TEXT), in the order the popup would have
shown them; SETTLE is how long to listen for answers before giving up."
  (let ((answers nil)
        (start (float-time)))
    (let ((eldoc-documentation-functions functions))
      (heks/hover--request pos
                           (lambda (text)
                             (push (cons (- (float-time) start) text) answers)))
      ;; The answers arrive through timers, which `sit-for' runs.
      (let ((deadline (+ (float-time) settle)))
        (while (< (float-time) deadline) (sit-for 0.02))))
    (nreverse answers)))

(ert-deftest heks/hover/the-fast-answer-is-not-held-behind-the-slow-one ()
  "A source that answers at once is shown at once, not at the timeout.

Waiting for every source before showing anything is what made a popup
appear a second after the pointer stopped moving, for a server that had
already answered."
  (with-temp-buffer
    (insert "(foo bar)")
    (emacs-lisp-mode)
    (let* ((answers (heks-ert--asked-with
                     (list (lambda (cb) (funcall cb "the fast one") t)
                           (lambda (cb)
                             (run-with-timer 0.4 nil
                                             (lambda () (funcall cb "the slow one")))
                             t))
                     (point-min) 0.9))
           (first (car answers))
           (last (car (last answers))))
      (should (equal (cdr first) "the fast one"))
      ;; It arrived at once, not when the request timed out.
      (should (< (car first) 0.2))
      ;; And when the slow one does answer, the popup says so too.
      (should (string-match-p "the slow one" (cdr last)))
      (should (string-match-p "the fast one" (cdr last))))))

(ert-deftest heks/hover/a-source-with-nothing-to-say-calls-back-nobody ()
  (with-temp-buffer
    (insert "(foo)")
    (emacs-lisp-mode)
    (should-not (heks-ert--asked-with (list (lambda (_cb) nil)) (point-min) 0.7))))

;;; ---- An idle pointer is not looked at again ------------------------

(ert-deftest heks/hover/a-pointer-that-has-not-moved-is-not-asked-about-again ()
  "Three polls of an unmoved pointer look the symbol up once, not three times."
  (let ((buffer (generate-new-buffer " *heks-hover-poll*"))
        (asked 0)
        (heks/hover--sight nil)
        (heks/hover--anchor nil))
    (unwind-protect
        (progn
          (with-current-buffer buffer (setq heks/hover-mode t))
          ;; A batch Emacs has no focused frame, and an unfocused one is asked
          ;; nothing; whether this frame has the focus is not what is tested.
          (cl-letf (((symbol-function 'frame-focus-state)
                     (lambda (&optional _frame) t))
                    ((symbol-function 'heks/hover--target)
                     (lambda () (cl-incf asked) nil)))
            (heks/hover--poll)
            (let ((after-first asked))
              (heks/hover--poll)
              (heks/hover--poll)
              (should (= after-first asked))
              (should (= asked 1)))))
      (with-current-buffer buffer (setq heks/hover-mode nil))
      ;; Once no buffer wants a popup, the poll lets go of the timer.  Which
      ;; buffers want one is the suite's business, not this test's: the one
      ;; this file is read into has `heks/hover-mode' on as well.
      (cl-letf (((symbol-function 'heks/hover--wanted) #'ignore))
        (heks/hover--poll))
      (should-not (timerp heks/hover--poll-timer))
      (kill-buffer buffer))))

;;
;; ====== The JVM build tools ======
;;

(ert-deftest heks/jvm/the-same-goal-has-a-name-in-each-build-tool ()
  (should (equal (heks/jvm-goal-for "test" 'maven) "test"))
  (should (equal (heks/jvm-goal-for "package" 'maven) "package"))
  (should (equal (heks/jvm-goal-for "package" 'gradle) "assemble"))
  (should (equal (heks/jvm-goal-for "verify" 'gradle) "check"))
  (should (equal (heks/jvm-goal-for "dependencies" 'maven) "dependency:tree")))

(ert-deftest heks/jvm/a-goal-nobody-defined-is-refused ()
  (should-error (heks/jvm-goal-for "nosuchgoal" 'maven) :type 'user-error))

(ert-deftest heks/jvm/what-is-offered-is-what-the-table-says ()
  (dolist (entry heks/jvm-goals)
    (should (equal (length entry) 4))
    (should (assoc (car entry) (heks/jvm--read-table) #'equal))
    ;; What is read out of the menu is a goal the table can answer for.
    (should (stringp (heks/jvm-goal-for (car entry) 'gradle)))))

(ert-deftest heks/jvm/the-project-is-the-nearest-one ()
  "A Maven project being migrated to Gradle is two projects at once."
  (let* ((root (heks-ert--temp-directory))
         (inner (expand-file-name "service/" root)))
    (unwind-protect
        (progn
          (make-directory inner t)
          (write-region "" nil (expand-file-name "pom.xml" root) nil 'silent)
          (write-region "" nil (expand-file-name "build.gradle.kts" inner) nil 'silent)
          (heks-ert--in root
            (should (eq (car (heks/jvm--project)) 'maven)))
          (heks-ert--in inner
            (should (eq (car (heks/jvm--project)) 'gradle))))
      (delete-directory root t))))

(ert-deftest heks/jvm/a-directory-that-is-no-project-says-so ()
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (heks-ert--in root
          (should-not (heks/jvm--project)))
      (delete-directory root t))))

(ert-deftest heks/jvm/a-wrapper-is-preferred-to-a-system-program ()
  (let* ((root (heks-ert--temp-directory))
         (wrapper (expand-file-name "mvnw" root)))
    (unwind-protect
        (progn
          (write-region "#!/bin/sh\n" nil wrapper nil 'silent)
          (set-file-modes wrapper #o755)
          (should (equal (heks/jvm-build-program root "mvnw" "mvn") wrapper))
          (set-file-modes wrapper #o644)
          ;; Not executable, so not the wrapper.
          (should (equal (heks/jvm-build-program root "mvnw" "mvn") "mvn")))
      (delete-directory root t))))

(ert-deftest heks/jvm/the-build-file-is-found-above-the-buffer ()
  (let* ((root (heks-ert--temp-directory))
         (inner (expand-file-name "a/b/" root)))
    (unwind-protect
        (progn
          (make-directory inner t)
          (write-region "" nil (expand-file-name "pom.xml" root) nil 'silent)
          (heks-ert--in inner
            ;; `file-truename': macOS keeps its temp directory behind a symlink.
            (should (equal (file-truename
                            (file-name-as-directory (heks/locate-project-file "pom.xml")))
                           (file-truename (file-name-as-directory root)))))
          ;; Above the directory holding it there is nothing.
          (heks-ert--in "/"
            (should-not (heks/locate-project-file "heks/no-such-file"))))
      (delete-directory root t))))

;;
;; ====== Formatting, wherever the buffer is ======
;;

(defvar heks-ert-format-ran nil
  "Whether the stand-in formatter below has run.

A variable of the configuration's own rather than one a test closes over,
because the command is called the way a key calls it -- by name, from
`call-interactively' -- and a shared variable is what survives that.")

(defun heks-ert-format-something ()
  "A stand-in formatter: what a language module would install for a language."
  (interactive)
  (setq heks-ert-format-ran t))

(ert-deftest heks/format/a-language-of-its-own-answers-first ()
  "A module teaches the one key a formatter by adding a predicate."
  (let ((heks-ert-format-ran nil)
        (heks/format-dispatch
         (list (cons (lambda () t) #'heks-ert-format-something))))
    (with-temp-buffer
      (heks/format-buffer)
      (should heks-ert-format-ran))))

(ert-deftest heks/format/a-predicate-that-does-not-hold-is-passed-over ()
  "The dispatcher asks every formatter in turn, and only the one that
answers is the one that formats."
  (let ((heks-ert-format-ran nil)
        (heks/format-dispatch (list (cons (lambda () nil) #'heks-ert-format-something))))
    (with-temp-buffer
      (fundamental-mode)
      ;; What is left after the language's own formatter -- Eglot, then
      ;; `format-all' -- depends on what this machine has installed, and
      ;; saying so is the point of the refusal when it has neither.
      (if (fboundp 'format-all-region-or-buffer)
          (ignore-errors (heks/format-buffer))
        (should-error (heks/format-buffer) :type 'user-error)))
    (should-not heks-ert-format-ran)))

;;
;; ====== Terraform ======
;;

(ert-deftest heks/terraform/the-commands-say-so-when-there-is-no-terraform ()
  (skip-unless (not (executable-find terraform-command)))
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (heks-ert--in root
          (should-error (heks/terraform-run "plan") :type 'user-error))
      (delete-directory root t))))

(ert-deftest heks/terraform/the-configuration-is-the-directory-of-the-file ()
  (let* ((root (heks-ert--temp-directory))
         (file (expand-file-name "main.tf" root)))
    (unwind-protect
        (progn
          (write-region "" nil file nil 'silent)
          (with-current-buffer (find-file-noselect file)
            (unwind-protect
                (should (equal (file-name-as-directory (heks/terraform-root))
                               (file-name-as-directory root)))
              (set-buffer-modified-p nil)
              (kill-buffer))))
      (delete-directory root t))))

;;
;; ====== Shell scripts ======
;;

(ert-deftest heks/shell/shellcheck-is-told-to-follow-the-sources-of-a-script ()
  "Emacs runs shellcheck itself (`sh-shellcheck-flymake'); what this
configuration says to it is that the files a script sources are part of
what is checked, rather than a note on every `source' line."
  (require 'sh-script)
  (should (member "--external-sources" sh-shellcheck-arguments)))

(ert-deftest heks/shell/a-copy-keeps-the-extension-of-the-file ()
  "shfmt and shellcheck read the dialect from the name too."
  (with-temp-buffer
    (setq-local buffer-file-name "/tmp/heks-ert/one/script.bash")
    (should (equal (heks/shell-copy-suffix) ".bash")))
  (with-temp-buffer
    (should (equal (heks/shell-copy-suffix) ".sh"))))

(ert-deftest heks/shell/shfmt-arguments-come-before-the-file ()
  (let ((heks/shfmt-arguments '("-i" "2")))
    (should (equal (heks/shfmt-command "/tmp/a.sh")
                   (list (heks/tool-path heks/shfmt-program)
                         "-w" "-i" "2" "/tmp/a.sh")))))


(ert-deftest heks/shell/both-of-the-modes-of-a-script-are-shell-buffers ()
  (with-temp-buffer
    (sh-mode)
    (should (heks/shell-buffer-p)))
  ;; The other mode a `.sh' file opens in.  It is not run here -- the
  ;; Tree-sitter parser is not what is being tested -- only recognised.
  (with-temp-buffer
    (setq major-mode 'bash-ts-mode)
    (should (heks/shell-buffer-p)))
  (with-temp-buffer
    (fundamental-mode)
    (should-not (heks/shell-buffer-p))))

;;
;; ====== A language server and the checkers of a buffer ======
;;
;; Eglot replaces `flymake-diagnostic-functions' with a list of its own
;; backend alone while it manages a buffer; one function of `dev-flymake.el' puts
;; back what the buffer had.  The swap below is made with the macro Eglot's
;; own mode is written with, so what is read is Eglot's behaviour rather
;; than a list this file made up: if Eglot stops keeping the old value where
;; `heks/flymake-keep-backends' reads it, these tests fail instead of
;; quietly leaving a buffer checked by its server alone.

(ert-deftest heks/flymake/a-server-does-not-take-the-checkers-of-a-buffer ()
  "Whatever checked a buffer before a server manages it checks it still."
  (require 'eglot)
  (with-temp-buffer
    (setq-local flymake-diagnostic-functions
                '(python-flymake sh-shellcheck-flymake heks/shfmt-backend))
    (eval '(eglot--setq-saving flymake-diagnostic-functions
                               '(eglot-flymake-backend))
          t)
    (should (equal flymake-diagnostic-functions '(eglot-flymake-backend)))
    (setq-local eglot--managed-mode t)
    (heks/flymake-keep-backends)
    ;; The buffer is one Flymake is not on in, so being asked to check it --
    ;; which is the other half of what the call above does -- does nothing.
    (should (memq 'eglot-flymake-backend flymake-diagnostic-functions))
    (should (memq 'python-flymake flymake-diagnostic-functions))
    (should (memq 'sh-shellcheck-flymake flymake-diagnostic-functions))
    (should (memq 'heks/shfmt-backend flymake-diagnostic-functions))))

(ert-deftest heks/flymake/a-buffer-no-server-manages-keeps-what-it-has ()
  (require 'eglot)
  (with-temp-buffer
    (setq-local flymake-diagnostic-functions '(python-flymake))
    (heks/flymake-keep-backends)
    (should (equal flymake-diagnostic-functions '(python-flymake)))))

;;
;; ====== What a Scheme definition looks like, and where it is ======
;;

(ert-deftest heks/scheme/a-definition-is-the-head-and-not-a-mention ()
  "A name is defined by the head of a `define', not by being mentioned.

The search itself cannot tell a definition from a use -- it looks for a
name and a `define' on one line -- so what is checked here is what reads
the hits back, which is what keeps a call of `greet' from being offered as
its definition."
  (dolist (case '(("(define (greet name) name)" "greet" t)
                  ("(define-public (pub-fn x) x)" "pub-fn" t)
                  ("(define pub-var 1)" "pub-var" t)
                  ("(define* (f x) x)" "f" t)
                  ("(define-syntax-rule (when-let* ((x y)) x)" "when-let*" t)
                  ("(define-record-type <ping> (fields (name ping-name)))" "<ping>" t)
                  ("(define (publish! x) x)" "publish!" t)
                  ("(define (empty? x) x)" "empty?" t)
                  ("  (define-public (scm->string x) x)" "scm->string" t)
                  ("(define-module (verify demo))" "demo" nil)
                  ("(greet world)" "greet" nil)
                  ("(define pub-var-2 1)" "pub-var" nil)
                  ("(define (greet name) (string-append name))" "string-append" nil)))
    (should (equal (and (heks/scheme-definition-line-p (nth 0 case) (nth 1 case)) t)
                   (nth 2 case)))))

(ert-deftest heks/scheme/the-column-is-where-the-name-is-defined ()
  "The jump lands on the name being defined, not on the name first seen."
  (should (equal (heks/scheme-definition-column "(define (greet name) name)" "greet") 9))
  (should (equal (heks/scheme-definition-column "(define-public pub-var 1)" "pub-var") 15)))

(ert-deftest heks/scheme/the-files-answer-with-the-definitions ()
  "A definition is found in another file, and a use is not a definition.

The files are what answer when no REPL can: the buffer is reading a file
that both calls the name and defines it, the definition that is meant is
in another file of the project, and a file that is not Scheme defining the
name is not searched at all."
  (skip-unless (or (executable-find "rg") (executable-find "grep")))
  ;; A project of its own, so that what is found is what was written here
  ;; and not whatever else the directory happens to hold.
  (let* ((root (file-name-as-directory (heks-ert--temp-directory)))
         (main (expand-file-name "main.scm" root))
         (utility (expand-file-name "utility.scm" root))
         (notes (expand-file-name "notes.txt" root)))
    (unwind-protect
        (progn
          (write-region (concat "(define (main)\n"
                                "  (greet name))\n"
                                "(define-public pub-var 1)\n"
                                "(define (twice x) (+ x x))\n")
                        nil main nil 'silent)
          (write-region (concat "(define (greet name)\n"
                                "  name)\n"
                                "(define (twice x) (* 2 x))\n")
                        nil utility nil 'silent)
          ;; Not Scheme, so not searched, though it defines the name too.
          (write-region "(define (greet name) name)\n" nil notes nil 'silent)
          (heks-ert--in root
            (with-current-buffer (find-file-noselect main)
              (unwind-protect
                  (progn
                    (should (equal (heks-ert--xref-locations
                                    (heks/scheme-definitions-in-files "greet"))
                                   '(("utility.scm" 1))))
                    (should (equal (heks-ert--xref-locations
                                    (heks/scheme-definitions-in-files "pub-var"))
                                   '(("main.scm" 3))))
                    ;; Defined in both: the file being read comes first.
                    (should (equal (heks-ert--xref-locations
                                    (heks/scheme-definitions-in-files "twice"))
                                   '(("main.scm" 4) ("utility.scm" 3))))
                    (should-not (heks/scheme-definitions-in-files "no-such-name")))
                (set-buffer-modified-p nil)
                (kill-buffer))))
      (delete-directory root t)))))

(ert-deftest heks/scheme/the-backend-answers-for-a-scheme-buffer-alone ()
  "The backend of this module is the one a Scheme buffer is jumped with.

`xref' takes the first function of `xref-backend-functions' that answers,
so what makes `M-.' a Scheme jump is this function saying
`heks/scheme' in a Scheme buffer -- and saying nothing in a buffer
that is not one, where the backends the rest of the configuration has
should still answer."
  (with-temp-buffer
    (scheme-mode)
    (should (eq (heks/scheme-xref-backend) 'heks/scheme)))
  (with-temp-buffer
    (emacs-lisp-mode)
    (should-not (heks/scheme-xref-backend))))

(ert-deftest heks/scheme/the-repl-is-asked-before-the-files ()
  "A jump asks the REPL, then the files, then the wider search.

What the REPL says is the answer when it has one; where it has none -- or
where what it says is a module rather than a definition in a file -- the
files are asked, and where the files have nothing the search the rest of
the configuration gives a buffer is asked last (see `dev-flymake.el').  Each of
the four is stubbed, so what is checked is the order they are asked in
rather than what they answer with."
  (let ((asked '()))
    (cl-letf (((symbol-function 'heks/scheme--repl-definition)
               (lambda (_) (push 'repl asked) nil))
              ((symbol-function 'heks/scheme--repl-module)
               (lambda (_) (push 'module asked) nil))
              ((symbol-function 'heks/scheme-definitions-in-files)
               (lambda (_) (push 'files asked) nil))
              ((symbol-function 'heks/scheme--dumb-jump)
               (lambda (_) (push 'dumb-jump asked) 'the-wider-answer)))
      (should (eq (xref-backend-definitions 'heks/scheme "greet")
                  'the-wider-answer)))
    (should (equal (nreverse asked) '(repl module files dumb-jump)))))

(ert-deftest heks/scheme/the-repl-says-a-line-and-the-column-is-read ()
  "What the REPL says is turned into a jump onto the name itself.

Guile's location of a procedure is a file and a line and no column at
all, and a line is where Geiser's own jump goes; here the head that
defines the name is looked for in the file the REPL named, and the point
lands on the name rather than on the parenthesis in front of it.  A file
that is not on this machine is not an answer to jump to."
  (let* ((root (file-name-as-directory (heks-ert--temp-directory)))
         (file (expand-file-name "utility.scm" root)))
    (unwind-protect
        (progn
          (write-region (concat ";; The name is defined twice, on purpose,\n"
                                "(define (greet name)\n"
                                "  name)\n"
                                "(define (other) (greet \"x\"))\n"
                                "(define (greet name)\n"
                                "  name)\n")
                        nil file nil 'silent)
          (cl-letf (((symbol-function 'geiser-edit--location-file)
                     (lambda (location) (cdr (assoc "file" location))))
                    ((symbol-function 'geiser-edit--location-line)
                     (lambda (location) (cdr (assoc "line" location))))
                    ((symbol-function 'geiser-edit--location-name)
                     (lambda (_) nil))
                    ;; Geiser's own two patterns, as they are: the head of a
                    ;; `define' of the name, and the head of the two forms
                    ;; whose names arrive as a list.
                    ((symbol-function 'geiser-edit--def-re)
                     (lambda (name)
                       (concat "[(]define[^[:space:]()]*[[:space:]]+[(]?"
                               (regexp-quote name))))
                    ((symbol-function 'geiser-edit--def-re*)
                     (lambda (name)
                       (concat "[(]define-syntaxes[[:space:]]+[(]"
                               (regexp-quote name)))))
            (let* ((xref (heks/scheme--location-xref
                          `(("file" . ,file) ("line" . 2)) "greet"))
                   (place (xref-item-location xref)))
              (should (equal (file-name-nondirectory (xref-file-location-file place))
                             "utility.scm"))
              (should (equal (xref-file-location-line place) 2))
              (should (equal (xref-file-location-column place) 9))
              (should (equal (xref-item-summary xref) "(define (greet name)")))
              ;; The line the REPL named is looked at first, so the second
              ;; definition is the one that arrives when it named that one.
              (should (equal (xref-file-location-line
                              (xref-item-location
                               (heks/scheme--location-xref
                                `(("file" . ,file) ("line" . 5)) "greet")))
                             5))
              (should-not (heks/scheme--location-xref
                           '(("file" . "/no/such/file.scm") ("line" . 1))
                           "greet")))))
      (delete-directory root t)))

(ert-deftest heks/scheme/a-mention-is-a-name-of-its-own ()
  "A name is mentioned where it is written as a name.

`greet' is not mentioned by `greeting' or by `greet-and-run', and it is
mentioned by `greet?' -- which a word boundary cannot say, because `1+',
`string-append' and `set-x!' are names that a word boundary falls in the
middle of."
  (should (heks/scheme-mention-line-p "(greet name)" "greet"))
  (should (heks/scheme-mention-line-p "  greet" "greet"))
  (should-not (heks/scheme-mention-line-p "(greeting)" "greet"))
  (should-not (heks/scheme-mention-line-p "(greet-and-run)" "greet"))
  (should (heks/scheme-mention-line-p "(greet? x)" "greet?"))
  (should-not (heks/scheme-mention-line-p "(greet? x)" "greet"))
  (should-not (heks/scheme-mention-line-p "(string-append a b)" "append"))
  (should (heks/scheme-mention-line-p "(set-x! v)" "set-x!"))
  (should-not (heks/scheme-mention-line-p "1+" "1"))
  (should (heks/scheme-mention-line-p "(let ((a 1+)) 1+)" "1+")))

(ert-deftest heks/scheme/the-names-the-files-define-are-what-is-asked-for ()
  "What `M-.' can be asked for is what the project's files define.

A `define' of any kind is one name, a name defined twice in two files is
one name, and a file that is not Scheme contributes nothing -- the same
files the definitions are searched in, asked the one question that has no
name in it to search for."
  (skip-unless (or (executable-find "rg") (executable-find "grep")))
  (let* ((root (file-name-as-directory (heks-ert--temp-directory)))
         (main (expand-file-name "main.scm" root))
         (utility (expand-file-name "utility.scm" root))
         (notes (expand-file-name "notes.txt" root)))
    (unwind-protect
        (progn
          (write-region (concat "(define (main) (greet name))\n"
                                "(define-public pub-var 1)\n")
                        nil main nil 'silent)
          (write-region (concat "(define (greet name) name)\n"
                                "(define-syntax-rule (twice x) (* 2 x))\n")
                        nil utility nil 'silent)
          (write-region "(define (greet name) name)\n" nil notes nil 'silent)
          (heks-ert--in root
            (with-current-buffer (find-file-noselect main)
              (unwind-protect
                  (should (equal (heks/scheme-defined-names)
                                 '("greet" "main" "pub-var" "twice")))
                (set-buffer-modified-p nil)
                (kill-buffer))))
      (delete-directory root t)))))

(ert-deftest heks/scheme/the-names-are-read-once-and-remembered ()
  "The search behind the prompt is not made twice in the same minute.

The names a project defines are what `M-.' completes from, so they are
asked for every time a jump is asked for, and reading them is a search of
every Scheme file of the project.  The answer is remembered by the
directory it was read from and by its age: the second question is answered
from it, a question about another directory is not, and neither is one
asked after the lifetime has passed."
  (let ((asked 0)
        (heks/scheme--defined-names-cache nil))
    (cl-letf (((symbol-function 'heks/scheme--search-files)
               (lambda (&rest _) (setq asked (1+ asked)) nil))
              ((symbol-function 'heks/scheme-load-path)
               (lambda () temporary-file-directory)))
      (should-not (heks/scheme-defined-names))
      (should-not (heks/scheme-defined-names))
      (should (equal asked 1))
      ;; Another project, read from another directory, is a new question.
      (let ((temporary-file-directory (file-name-as-directory
                                       (heks-ert--temp-directory))))
        (unwind-protect
            (progn
              (heks/scheme-defined-names)
              (should (equal asked 2)))
          (delete-directory temporary-file-directory t)))
      ;; And so is the same project once the answer has gone stale.
      (let ((heks/scheme-defined-names-lifetime -1))
        (heks/scheme-defined-names)
        (should (equal asked 3))))))

(ert-deftest heks/scheme/the-repls-false-is-no-answer-at-all ()
  "A `#f' from Guile is not a place, whichever question it answers.

Guile answers `#f' for a symbol it has and cannot place -- a procedure
written in C, whose module it knows and whose file it does not -- and the
`#f' of such an answer comes back through Geiser as the keyword `:f'
rather than as nothing at all.  So what is a place is what Geiser's own
jump reads as one (`geiser-edit--try-edit'): a list, and anything else is
no answer, read in the one function that reads a location
(`heks/scheme--location-p') so that every question that carries one
-- a definition, a module, the places a name is called from -- is answered
without a stop."
  (should-not (heks/scheme--location-p :f))
  (should-not (heks/scheme--location-p nil))
  (should (equal (heks/scheme--location-p '(("file" . "/tmp/x"))) '(("file" . "/tmp/x"))))
  (should-not (heks/scheme--location-xref :f "string->number"))
  (cl-letf (((symbol-function 'heks/scheme-repl-connected-p) (lambda () t))
            ((symbol-function 'geiser-edit-symbol-location) (lambda (_) :f))
            ((symbol-function 'geiser-completion--module-at-point)
             (lambda () '(ice-9 popen)))
            ((symbol-function 'geiser-edit-module-location) (lambda (_) :f))
            ;; Nothing may reach the accessors with a `:f', and a stop here
            ;; is how that would arrive.
            ((symbol-function 'geiser-edit--location-file)
             (lambda (_) (error "A `:f' was read as a location")))
            ((symbol-function 'geiser-eval--send/result)
             (lambda (_)
               '( (("location" . :f)
                   ("signature" . ("greet")))))))
    (should-not (heks/scheme--repl-definition "string->number"))
    (should-not (heks/scheme--repl-module "string->number"))
    ;; A caller whose place Guile has as `#f' is dropped, not read as one.
    (should-not (heks/scheme--repl-callers "greet"))))

(ert-deftest heks/scheme/a-head-says-which-name-it-defines ()
  "A line says which name it defines, or that it defines none.

The name is read out of the head of the definition, and a `define' that
begins the line is the only head that counts: one mentioned inside another
form, or commented out, defines nothing this project can jump to."
  (dolist (case '(("(define (greet name) name)" "greet")
                  ("(define-public pub-var 1)" "pub-var")
                  ("  (define* (f x) x)" "f")
                  ("(define-syntax-rule (twice x) (* 2 x))" "twice")
                  ("(define-record-type <ping> (fields (name ping-name)))" "<ping>")
                  ("(define-values (a b) (values 1 2))" "a")
                  ("(greet world)" nil)
                  ("  (greet world)" nil)
                  ("(list (define (greet name) name))" nil)
                  (";; (define (greet name) name)" nil)
                  ("" nil)))
    (should (equal (heks/scheme-definition-name (nth 0 case)) (nth 1 case)))))

(ert-deftest heks/scheme/the-files-answer-with-the-definitions-that-match ()
  "A pattern is answered with the definitions whose name matches it.

One search of the files answers a pattern of any kind, and what makes an
answer is the name the head of the definition defines rather than the line
the search found: a `define' of a name the pattern does not match is not
one.  The entry shows the head itself -- the name, the arguments, the body
-- because that is what one is looking at a list of matches for, and the
name is kept beside it, since the names of the REPL are read against
these."
  (skip-unless (or (executable-find "rg") (executable-find "grep")))
  (let* ((root (file-name-as-directory (heks-ert--temp-directory)))
         (main (expand-file-name "main.scm" root))
         (utility (expand-file-name "utility.scm" root)))
    (unwind-protect
        (progn
          (write-region (concat "(define (main)\n"
                                "  (greet name))\n"
                                "(define-public pub-var 1)\n")
                        nil main nil 'silent)
          (write-region (concat "(define (greet name)\n"
                                "  name)\n"
                                "(define-syntax-rule (greeting name) name)\n")
                        nil utility nil 'silent)
          (heks-ert--in root
            (with-current-buffer (find-file-noselect main)
              (unwind-protect
                  (progn
                    ;; A name, and the names that contain it: a fragment of
                    ;; one is a pattern like any other.
                    (should (equal (mapcar #'car
                                           (heks/scheme-definitions-in-files-matching
                                            "greet"))
                                   '("greet" "greeting")))
                    (should (equal (heks-ert--xref-locations
                                    (mapcar #'cdr
                                            (heks/scheme-definitions-in-files-matching
                                             "greet")))
                                   '(("utility.scm" 1) ("utility.scm" 3))))
                    ;; A pattern of words: all of them, in any order.
                    (should (equal (mapcar #'car
                                           (heks/scheme-definitions-in-files-matching
                                            "var pub"))
                                   '("pub-var")))
                    ;; A regexp, and the head as the line of the entry.
                    (let ((items (mapcar #'cdr
                                         (heks/scheme-definitions-in-files-matching
                                          "^pub-"))))
                      (should (equal (heks-ert--xref-locations items)
                                     '(("main.scm" 3))))
                      (should (equal (xref-item-summary (car items))
                                     "(define-public pub-var 1)"))
                      (should (equal (xref-file-location-column
                                      (xref-item-location (car items)))
                                     15)))
                    ;; A name no head defines is answered with nothing.
                    (should-not (heks/scheme-definitions-in-files-matching
                                 "no-such-name")))
                (set-buffer-modified-p nil)
                (kill-buffer))))
      (delete-directory root t)))))

(ert-deftest heks/scheme/the-repl-answers-with-the-names-it-has-loaded ()
  "The names of the REPL are asked of Guile, and read in Emacs.

What is asked is Guile's own question about the names it has -- the same
one Guile's `apropos' is built on -- named through the module it lives in
rather than imported, because the module a REPL is in is `(guile-user)' or
a project's own.  What comes back is read against the pattern here, so
that a question which is wider than the answer -- the first word of a list
of words, say -- still answers with the pattern's own names."
  (let ((asked nil)
        (names '("string-append" "string-append/shared" "string-copy")))
    (cl-letf (((symbol-function 'heks/scheme-repl-connected-p) (lambda () t))
              ((symbol-function 'geiser-eval--send/result)
               (lambda (question) (setq asked question) names)))
      (should (equal (heks/scheme--repl-names "string-append")
                     '("string-append" "string-append/shared")))
      (should (equal (cadr (nth 1 asked))
                     (concat "(sort (map symbol->string ((@ (ice-9 session) "
                             "apropos-internal) \"string-append\")) string<?)")))
      ;; A list of words is asked for by its first word, and the names are
      ;; read against all of them.
      (setq names '("pub-var" "public-name" "var-pub"))
      (should (equal (heks/scheme--repl-names "pub var")
                     '("pub-var" "var-pub")))
      (should (equal (cadr (nth 1 asked))
                     (concat "(sort (map symbol->string ((@ (ice-9 session) "
                             "apropos-internal) \"pub\")) string<?)"))))))

(ert-deftest heks/scheme/apropos-is-answered-by-both-sources-once-each ()
  "`M-s .' in a Scheme buffer is answered by the files and by the REPL.

The files' answer comes first, with the place each definition is in, and
the names the REPL has that no definition answered for follow it as names;
a name both sources have is one entry, because the files know where it is
and the REPL knows only that it has it."
  (cl-letf (((symbol-function 'heks/scheme-definitions-in-files-matching)
             (lambda (_pattern)
               (list (cons "greet"
                           (xref-make "(define (greet name)"
                                      (xref-make-file-location
                                       "/tmp/heks-greet.scm" 1 9))))))
            ((symbol-function 'heks/scheme--repl-names)
             (lambda (_pattern) '("greet" "greeting" "string-append"))))
    (let ((items (xref-backend-apropos 'heks/scheme "greet")))
      (should (equal (mapcar #'xref-item-summary items)
                     '("(define (greet name)" "greeting" "string-append")))
      (should (equal (mapcar (lambda (item)
                               (xref-location-group (xref-item-location item)))
                             items)
                     '("/tmp/heks-greet.scm" "the REPL" "the REPL"))))))

(ert-deftest heks/scheme/a-name-the-repl-knows-asks-it-where-it-is-when-jumped-to ()
  "What the REPL knows of one of its names is asked when the name is jumped to.

The names a program has loaded are many and their files are files the
project does not hold, so a name of the REPL's arrives as the name alone
and the question of where it is is asked of the one that is chosen -- the
same question `M-.' asks.  A name the REPL has no place for is a jump that
says so rather than one that lands wherever the name was searched for."
  (let* ((root (file-name-as-directory (heks-ert--temp-directory)))
         (file (expand-file-name "greet.scm" root))
         (asked '()))
    (unwind-protect
        (progn
          (write-region "(define (greet name)\n  name)\n" nil file nil 'silent)
          (cl-letf (((symbol-function 'heks/scheme--repl-definition)
                     (lambda (name)
                       (push name asked)
                       (when (equal name "greet")
                         (list (xref-make "greet"
                                          (xref-make-file-location file 1 0)))))))
            (let ((location (heks/scheme--repl-name "greet")))
              ;; The name is all there is until it is jumped to.
              (should-not asked)
              (let ((marker (xref-location-marker location)))
                (should (equal asked '("greet")))
                (should (equal (buffer-file-name (marker-buffer marker)) file))
                (with-current-buffer (marker-buffer marker)
                  (should (equal (line-number-at-pos marker) 1))
                  (set-buffer-modified-p nil)
                  (kill-buffer)))
              (should-error (xref-location-marker
                             (heks/scheme--repl-name "no-such-name"))
                            :type 'user-error)))
      (delete-directory root t)))))

(ert-deftest heks/scheme/the-places-a-name-is-used-are-found-in-the-files ()
  "`M-?' is answered by the files where the REPL has no callers.

Every file that mentions the name is offered -- the call, the definition
and the other call -- with the file being read first, and a name nothing
mentions has no places."
  (skip-unless (or (executable-find "rg") (executable-find "grep")))
  (let* ((root (file-name-as-directory (heks-ert--temp-directory)))
         (main (expand-file-name "main.scm" root))
         (utility (expand-file-name "utility.scm" root)))
    (unwind-protect
        (progn
          (write-region (concat "(define (main)\n"
                                "  (greet name))\n"
                                "(define (greeting) (greet\"hi\"))\n")
                        nil main nil 'silent)
          (write-region (concat "(define (greet name)\n"
                                "  name)\n")
                        nil utility nil 'silent)
          (heks-ert--in root
            (with-current-buffer (find-file-noselect main)
              (unwind-protect
                  (progn
                    (should (equal (heks-ert--xref-locations
                                    (heks/scheme-mentions-in-files "greet"))
                                   '(("main.scm" 2) ("main.scm" 3) ("utility.scm" 1))))
                    (should-not (heks/scheme-mentions-in-files "no-such-name")))
                (set-buffer-modified-p nil)
                (kill-buffer))))
      (delete-directory root t)))))

(ert-deftest heks/scheme/no-repl-is-a-question-the-repl-answers-with-nil ()
  "A buffer with no REPL says so rather than starting one."
  (cl-letf (((symbol-function 'heks/scheme-repl-connected-p) (lambda () nil))
            ((symbol-function 'geiser-edit-symbol-location)
             (lambda (_) (error "The REPL was asked although there is none")))
            ((symbol-function 'geiser-eval--send/result)
             (lambda (_) (error "The REPL was asked although there is none"))))
    (should-not (heks/scheme--repl-definition "greet"))
    (should-not (heks/scheme--repl-callers "greet"))
    (should-not (heks/scheme--repl-names "greet"))
    (should-not (heks/scheme-repl-connected-p))))

;;
;; ====== Importing a Markdown document ======
;;

(defconst heks-ert-import-document
  (concat "---\n"
          "title: A note\n"
          "tags:\n"
          "  - emacs\n"
          "  - org mode\n"
          "aliases: [Things, stuff]\n"
          "author: Josep\n"
          "permalink: /notes/a\n"
          "---\n"
          "\n"
          "# A note\n"
          "\n"
          "Some *emphasis*, some **strong**, some `code` and a [link](docs/a.md).\n"
          "\n"
          "## Why\n"
          "\n"
          "- first\n"
          "  - nested\n"
          "\n"
          "```scheme\n"
          "(display \"* not a headline\")\n"
          "```\n"
          "\n"
          "| Name | Count |\n"
          "|:-----|------:|\n"
          "| a | 1 |\n"
          "\n"
          "A foot[^1].\n"
          "\n"
          "[^1]: The note.\n")
  "A document with the parts of Markdown an import has to have an answer for.")

(ert-deftest heks/import/the-heading-a-document-names-itself-with-is-its-title ()
  "The `# ...' a document opens with names the note, and is not repeated under it."
  (let ((metadata (heks/markdown-metadata "# Heks\n\ntext\n")))
    (should (equal (plist-get metadata :title) "Heks"))
    (should (equal (string-trim (plist-get metadata :body)) "text"))))

(ert-deftest heks/import/a-title-can-be-left-as-a-heading ()
  "With the setting off, every heading stays a heading."
  (let ((heks/import-title-from-heading nil))
    (should (equal (heks/markdown-to-org "# Heks\n\ntext\n")
                   "* Heks\n\ntext\n"))))

(ert-deftest heks/import/front-matter-is-what-the-note-says-about-itself ()
  "Title, tags, aliases and the fields this does not name are all kept."
  (let ((org (heks/markdown-to-org heks-ert-import-document
                                        '(("ID" . "an-id")
                                          ("ALIASES" . "Things, stuff")))))
    (should (string-match-p "^#\\+title: A note$" org))
    (should (string-match-p "^#\\+filetags: :emacs:org_mode:$" org))
    (should (string-match-p "^#\\+author: Josep$" org))
    ;; A field this module knows nothing about is a keyword of its own name
    ;; rather than something dropped on the floor.
    (should (string-match-p "^#\\+permalink: /notes/a$" org))
    (should (string-match-p "^ *:ID: *an-id$" org))
    (should (string-match-p "^ *:ALIASES: *Things, stuff$" org))
    ;; The drawer comes first, then the keywords, then the body: a drawer
    ;; Org reads as the file's properties is the first thing in the file
    ;; (`org-entry-get' finds the id there, and finds nothing when the
    ;; keywords come first), and the keywords belong to the note rather
    ;; than to the first section under it.
    (should (< (string-match ":PROPERTIES:" org) (string-match "#\\+title:" org)))
    (should (< (string-match ":END:" org) (string-match "^\\* Why$" org)))))

(ert-deftest heks/import/the-hierarchy-of-a-document-is-the-hierarchy-of-a-note ()
  "The headings left under the title are shifted up to be its sections."
  (let ((org (heks/markdown-to-org "# Title\n\n## One\n\n### Two\n\n#### Three\n")))
    (should (string-match-p "^\\* One$" org))
    (should (string-match-p "^\\*\\* Two$" org))
    (should (string-match-p "^\\*\\*\\* Three$" org))))

(ert-deftest heks/import/nothing-is-shifted-when-there-is-no-title ()
  "A document that names itself nowhere keeps its own depth."
  (let ((org (heks/markdown-to-org "## One\n\ntext\n")))
    (should (string-match-p "^\\* One$" org))))

(ert-deftest heks/import/a-block-that-says-it-is-not-a-heading-is-not-shifted ()
  "A line of a code block is a line of a code block, whatever it starts with."
  (let ((org (heks/markdown-to-org
              (concat "# Title\n\n```sh\n* not a headline\n** neither\n```\n"
                      "\n## Section\n"))))
    (should (string-match-p "^\\* not a headline$" org))
    (should (string-match-p "^\\*\\* neither$" org))
    (should (string-match-p "^\\* Section$" org))))

(ert-deftest heks/import/emphasis-links-and-images-become-org-markup ()
  "What Markdown says with markers, Org says with its own."
  (let ((org (heks/markdown-to-org
              (concat "*emphasis*, **strong**, `code`, ~~gone~~, a [link](a.md)\n"
                      "an ![image](b.png), <https://example.com/x> and a foot[^2].\n"
                      "\n[^2]: a note\n"))))
    (should (string-match-p
             "^/emphasis/, \\*strong\\*, =code=, \\+gone\\+, a \\[\\[a.md\\]\\[link\\]\\]$"
             org))
    (should (string-match-p
             "^an \\[\\[b.png\\]\\[image\\]\\], \\[\\[https://example.com/x\\]\\] and a foot\\[fn:2\\]\\.$"
             org))
    (should (string-match-p "^\\[fn:2\\] a note$" org))))

(ert-deftest heks/import/a-link-in-a-document-becomes-the-file-it-names ()
  "A relative link is resolved against the document's own directory."
  (let ((heks/markdown-base-directory "/home/someone/docs/"))
    (should (string-match-p "\\[\\[/home/someone/docs/img/a.png\\]\\[d\\]\\]"
                            (heks/markdown-to-org "![d](img/a.png)\n")))
    (should (string-match-p "\\[\\[https://example.com/x\\]\\[a\\]\\]"
                            (heks/markdown-to-org "[a](https://example.com/x)\n")))))

(ert-deftest heks/import/a-table-becomes-a-table-org-can-align ()
  "The columns keep the alignment their delimiter row gave them, and the
header row stays a header row."
  (let ((org (heks/markdown-to-org
              "| Name | Count |\n|:-----|------:|\n| a | 1 |\n")))
    ;; The delimiter row is what tells Org where the header ends, so it is
    ;; written as well as the alignment row rather than only as one, and a
    ;; row is padded to the column it is in, so that the rule under the
    ;; header is the width of what it rules.
    (should (equal org (concat "| Name | Count |\n"
                               "| <l>  | <r>   |\n"
                               "|------+-------|\n"
                               "| a    | 1     |\n")))))

(ert-deftest heks/import/a-checked-box-is-the-box-org-reads ()
  "Markdown checks a box with `[x]' and Org reads `[X]': the box is written
as the one Org reads, so that what was done stays done."
  (let ((org (heks/markdown-to-org
              "- [ ] one\n- [x] two\n- [X] three\n- [ ]done without a space\n")))
    (should (equal org (concat "- [ ] one\n"
                               "- [X] two\n"
                               "- [X] three\n"
                               ;; Not a box Org reads either, so it is left
                               ;; as the text a document made of it.
                               "- [ ]done without a space\n")))))

(ert-deftest heks/import/a-bullet-is-never-written-as-a-headline ()
  "Markdown's `*' bullet is Org's `-', which is what a headline is not."
  (should (equal (heks/markdown-to-org "* one\n* two\n")
                 "- one\n- two\n")))

(ert-deftest heks/import/the-blank-lines-a-document-has-separate-its-blocks ()
  "In Org a blank line decides what a block ends, so the import keeps them."
  (let ((org (heks/markdown-to-org "text\n\nmore text\n")))
    (should (equal org "text\n\nmore text\n"))))

(ert-deftest heks/import/a-fragment-keeps-its-headings-where-they-are ()
  "A piece of a document is not a note: no title is made of it, no heading moves."
  (should (equal (heks/markdown-fragment-to-org "# One\n\n## Two\n\ntext\n")
                 "* One\n\n** Two\n\ntext")))

(ert-deftest heks/import/a-fragment-says-things-the-way-a-note-does ()
  "Emphasis, code, links, lists and fences are spelled as they are in a note."
  (let ((org (heks/markdown-fragment-to-org
              (concat "Some **bold** and `code` and [a](https://example.com/x).\n"
                      "\n"
                      "* one\n"
                      "* two\n"
                      "\n"
                      "```elisp\n(+ 1 2)\n```\n"))))
    (should (string-match-p "\\*bold\\*" org))
    (should (string-match-p "~code~\\|=code=" org))
    (should (string-match-p "\\[\\[https://example.com/x\\]\\[a\\]\\]" org))
    (should (string-match-p "^- one\n- two$" org))
    (should (string-match-p "#\\+begin_src elisp" org))
    (should-not (string-match-p "^#\\+title" org))
    (should-not (string-match-p ":PROPERTIES:" org))))

(ert-deftest heks/import/the-region-is-replaced-by-what-it-says-in-org ()
  "Only the region changes, and a region that ended a line still ends one."
  (with-temp-buffer
    (insert "before\n## Two\n\n* one\n* two\nafter\n")
    (let ((beg (save-excursion (goto-char (point-min)) (forward-line 1) (point)))
          (end (save-excursion (goto-char (point-max)) (forward-line -1) (point))))
      (heks/markdown-region-to-org beg end)
      (should (equal (buffer-string)
                     "before\n** Two\n\n- one\n- two\nafter\n")))))

(ert-deftest heks/import/a-region-without-a-final-newline-gets-none ()
  "What the region did not end with it is not given."
  (with-temp-buffer
    (insert "see **this**")
    (heks/markdown-region-to-org (point-min) (point-max))
    (should (equal (buffer-string) "see *this*"))))

(ert-deftest heks/import/a-prefix-argument-copies-and-leaves-the-buffer-alone ()
  "With a prefix, the Org goes on the kill ring and the Markdown stays."
  (with-temp-buffer
    (insert "## Two\n")
    (let ((kill-ring nil))
      (heks/markdown-region-to-org (point-min) (point-max) t)
      (should (equal (buffer-string) "## Two\n"))
      (should (equal (car kill-ring) "** Two\n")))))

(ert-deftest heks/import/a-buffer-that-cannot-be-written-to-is-copied-from ()
  "A read-only buffer -- a chat, a help buffer -- is the place Markdown comes from."
  (with-temp-buffer
    (insert "## Two\n")
    (setq buffer-read-only t)
    (let ((kill-ring nil))
      (heks/markdown-region-to-org (point-min) (point-max))
      (should (equal (buffer-string) "## Two\n"))
      (should (equal (car kill-ring) "** Two\n")))))

(ert-deftest heks/import/an-identifier-is-a-uuid ()
  "A note is named the way `org-id' names one."
  (let ((id (heks/import--id)))
    (should (string-match-p
             "\\`[0-9a-f]\\{8\\}-[0-9a-f]\\{4\\}-4[0-9a-f]\\{3\\}-[89ab][0-9a-f]\\{3\\}-[0-9a-f]\\{12\\}\\'"
             id))
    (should-not (equal id (heks/import--id)))))

(ert-deftest heks/import/a-file-is-imported-next-to-the-source ()
  "The Org is written beside the Markdown, and the Markdown is left alone."
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (let ((source (expand-file-name "README.md" root)))
          (write-region heks-ert-import-document nil source nil 'silent)
          (should (equal (heks/import-markdown-file source)
                         (expand-file-name "README.org" root)))
          (should (file-exists-p (expand-file-name "README.org" root)))
          (should (equal (with-temp-buffer (insert-file-contents source) (buffer-string))
                         heks-ert-import-document))
          ;; The same document again writes the same file, silently.
          (should (equal (heks/import-markdown-file source)
                         (expand-file-name "README.org" root))))
      (delete-directory root t))))

(ert-deftest heks/import/a-note-somebody-wrote-is-not-written-over-unasked ()
  "A file that is already there and differs is kept unless the reader says otherwise."
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (let ((source (expand-file-name "README.md" root))
              (target (expand-file-name "README.org" root)))
          (write-region "# Heks\n" nil source nil 'silent)
          (write-region "my own note\n" nil target nil 'silent)
          (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) nil)))
            (should-not (heks/import-markdown-file source)))
          (should (equal (with-temp-buffer (insert-file-contents target) (buffer-string))
                         "my own note\n"))
          (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
            (should (heks/import-markdown-file source)))
          (should (string-match-p "^#\\+title: Heks$"
                                  (with-temp-buffer (insert-file-contents target)
                                                    (buffer-string)))))
      (delete-directory root t))))

(ert-deftest heks/import/a-note-imported-into-the-notes-is-a-node ()
  "It carries an identifier and its aliases, and a second import keeps them."
  (let ((root (heks-ert--temp-directory))
        (notes (make-temp-file "heks-ert-notes-" t)))
    (unwind-protect
        (let ((source (expand-file-name "note.md" root)))
          (write-region heks-ert-import-document nil source nil 'silent)
          (cl-letf (((symbol-function 'heks/notes-directory)
                     (lambda () (file-name-as-directory notes))))
            (let* ((target (heks/import-markdown-file source t))
                   (text (with-temp-buffer (insert-file-contents target) (buffer-string)))
                   (id (and (string-match ":ID: *\\([^ \t\n]+\\)" text)
                            (match-string 1 text))))
              (should (equal target (expand-file-name "note.org" notes)))
              (should (string-match-p "^ *:ALIASES: *Things, stuff$" text))
              (should id)
              ;; Importing it again updates the note rather than making a
              ;; second node, which is what keeping the identifier does.
              (heks/import-markdown-file source t)
              (let ((again (with-temp-buffer (insert-file-contents target)
                                             (buffer-string))))
                (should (string-match ":ID: *\\([^ \t\n]+\\)" again))
                (should (equal id (match-string 1 again)))))))
      (delete-directory root t)
      (delete-directory notes t))))

(ert-deftest heks/import/the-project-import-asks-once-and-imports-the-markdown ()
  "Every Markdown file the project has is imported, and nothing else is."
  (let ((root (heks-ert--temp-directory))
        (asked 0))
    (unwind-protect
        (let ((one (expand-file-name "README.md" root))
              (two (expand-file-name "guide.markdown" root))
              (other (expand-file-name "notes.org" root)))
          (write-region "# One\n" nil one nil 'silent)
          (write-region "# Two\n" nil two nil 'silent)
          (write-region "* not markdown\n" nil other nil 'silent)
          (cl-letf (((symbol-function 'project-current) (lambda (&optional _) 'a-project))
                    ((symbol-function 'project-files) (lambda (&optional _) (list one two other)))
                    ((symbol-function 'yes-or-no-p) (lambda (&rest _) (setq asked (1+ asked)) t)))
            (heks/import-markdown-project))
          (should (file-exists-p (expand-file-name "README.org" root)))
          (should (file-exists-p (expand-file-name "guide.org" root)))
          (should (= asked 0)))
      (delete-directory root t))))

(ert-deftest heks/import/a-document-is-what-its-name-says-it-is ()
  "The names a Markdown document is written with, and the ones it is not."
  (should (heks/import-markdown-p "README.md"))
  (should (heks/import-markdown-p "guide.markdown"))
  (should (heks/import-markdown-p "NOTES.MD"))
  (should-not (heks/import-markdown-p "notes.org"))
  (should-not (heks/import-markdown-p "notes.md.org")))

(ert-deftest heks/scheme/an-evaluation-brings-up-the-repl-it-needs ()
  "Evaluating with no REPL starts the project's one; with one, it does not."
  (let ((started 0)
        (evaluated 0))
    (cl-letf (((symbol-function 'heks/scheme-repl-connected-p)
               (lambda () (>= started 1)))
              ((symbol-function 'heks/scheme-repl--start)
               (lambda () (setq started (1+ started))))
              ((symbol-function 'geiser-eval-definition)
               (lambda (_) (setq evaluated (1+ evaluated)))))
      (heks/scheme-repl-needed (lambda () (geiser-eval-definition nil)))
      (should (= started 1))
      (should (= evaluated 1))
      (heks/scheme-repl-needed (lambda () (geiser-eval-definition nil)))
      (should (= started 1))
      (should (= evaluated 2)))))

(ert-deftest heks/scheme/a-repl-that-will-not-come-up-is-said-so ()
  "A machine where the program is missing is told that rather than left waiting."
  (cl-letf (((symbol-function 'heks/scheme-repl-connected-p) (lambda () nil))
            ((symbol-function 'heks/scheme-repl--start) (lambda () nil))
            ((symbol-function 'accept-process-output) (lambda (&rest _) nil)))
    (should-error (heks/scheme-repl-needed (lambda () nil)) :type 'user-error)))

;;
;; ====== Dired ======
;;

(ert-deftest heks/dired/the-contents-of-the-marked-files-are-copied ()
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (progn
          (write-region "first\n" nil (expand-file-name "a.txt" root) nil 'silent)
          (write-region "second\n" nil (expand-file-name "b.txt" root) nil 'silent)
          (dired root)
          (dired-mark-files-regexp "\\.txt\\'")
          (heks/dired-copy-marked-files-content)
          (let ((copied (current-kill 0)))
            (should (string-match-p "=== FILE: a.txt ===" copied))
            (should (string-match-p "first" copied))
            (should (string-match-p "=== FILE: b.txt ===" copied))
            (should (string-match-p "second" copied)))
          (kill-buffer (current-buffer)))
      (delete-directory root t))))

;;
;; ====== The key scheme's own tables ======
;;
;; The audit in `test/heks-emacs-keys.el' reads these tables out of the
;; source and judges the configuration with them; what is checked here is
;; the shape they are read as, which a report of no problems would not
;; notice being wrong.

(ert-deftest heks/keys/every-topic-letter-is-a-key-and-means-one-thing ()
  (let (seen)
    (dolist (topic heks/key-topics)
      (should (stringp (car topic)))
      (should (stringp (cdr topic)))
      (should (not (string-empty-p (cdr topic))))
      ;; A topic has to be a key sequence Emacs can read.
      (should (kbd (concat "C-c " (car topic))))
      (should-not (member (car topic) seen))
      (push (car topic) seen))))

(ert-deftest heks/keys/the-action-alphabet-has-no-duplicates ()
  (let (seen)
    (dolist (action heks/key-actions)
      (should (stringp (cdr action)))
      (should-not (member (car action) seen))
      (push (car action) seen))))

(ert-deftest heks/keys/every-key-is-described-once ()
  (let (seen)
    (dolist (entry heks/key-descriptions)
      (should (string-prefix-p "C-c " (car entry)))
      (should (stringp (cdr entry)))
      (should (not (string-empty-p (cdr entry))))
      (should-not (member (car entry) seen))
      (push (car entry) seen))))

(ert-deftest heks/keys/a-topic-letters-are-letters ()
  (dolist (topic heks/key-letters)
    (should (assoc (car topic) heks/key-topics #'equal))
    (dolist (letter (cdr topic))
      (should (string-match-p "\\`[[:alpha:]]\\'" (car letter)))
      (should (stringp (cdr letter))))))

(ert-deftest heks/keys/a-description-is-found-for-what-the-tables-hold ()
  "The lookup the reference and `which-key' both read is one function."
  (should (equal (heks/key-description "C-c i f")
                 "the buffer, formatted by whoever knows how"))
  ;; A topic's own letter, when the key has no description of its own.
  (should (equal (heks/key-description "C-c f t") "tiny"))
  ;; An action letter, under a topic that says nothing of its own about it.
  (should (equal (heks/key-description "C-c s c")
                 "the snippet at point, completed"))
  ;; A key whose last stroke is not a letter is what its topic is for.
  (should (equal (heks/key-description "C-c C-d z")
                 "diagrams: Mermaid")))

;;
;; ====== The tree-sitter grammars ======
;;

;; The script's own variables, declared so a test can bind them before the
;; script has been loaded -- which is what a test of what it builds does.
(defvar heks/treesit-own-recipes nil
  "The recipes the configuration names itself, declared for a test.")

(defvar heks/treesit-grammar-directory nil
  "The directory grammars are installed into, declared for a test.")

(ert-deftest heks/treesit/the-grammars-are-built-by-a-batch-emacs ()
  "The grammars are built by a child Emacs that is handed what it needs.

The child is a batch Emacs and nothing else -- no configuration to load, no
packages to install first -- so the directory, the recipes this
configuration names itself and the directories a grammar may already be in
are given to it as Lisp it is told before the script is loaded."
  (let* ((command (heks/treesit--batch-command))
         (form (read (nth 4 command))))
    (should (equal (nth 1 command) "-Q"))
    (should (equal (nth 2 command) "--batch"))
    (should (equal (nth 3 command) "--eval"))
    (should (equal (nth 5 command) "-l"))
    (should (equal (nth 6 command) heks/treesit-script))
    (should (eq (car form) 'setq))
    (should (equal (nth 1 form) 'heks/treesit-grammar-directory))
    (should (equal (nth 2 form) heks/treesit-grammar-directory))
    (should (equal (nth 3 form) 'heks/treesit-own-recipes))
    (should (equal (nth 5 form) 'treesit-extra-load-path))))

(ert-deftest heks/treesit/the-grammars-are-installed-where-told-to ()
  "The directory is the one this configuration installs and looks in."
  (should (equal (file-name-nondirectory
                  (directory-file-name heks/treesit-grammar-directory))
                 "tree-sitter"))
  (should (string-prefix-p (file-name-as-directory (expand-file-name "~/.emacs.d"))
                           (file-name-as-directory
                            heks/treesit-grammar-directory))))

(ert-deftest heks/treesit/the-script-builds-the-grammars-emacs-knows ()
  "The script asks for the grammar of every mode Emacs ships, and for ours.

It is loaded here with the installing stubbed out -- nothing in a test has a
network -- and with every grammar reported as missing, so what it would
build is what is checked: Emacs's own recipes come from its own mode files,
which is why the languages Emacs has modes for are in the answer at all."
  (let ((asked nil)
        (heks/treesit-grammar-directory "/tmp/heks-ert-grammars")
        (heks/treesit-own-recipes '((heks-ert-own "https://example.com/own"))))
    (cl-letf (((symbol-function 'treesit-language-available-p)
               (lambda (&rest _) nil))
              ((symbol-function 'treesit-install-language-grammar)
               (lambda (language &optional directory)
                 (push (cons language directory) asked))))
      (load (expand-file-name "treesit-grammars" heks-ert--source) nil t))
    (dolist (language '(java python typescript tsx c-sharp go heks-ert-own))
      (should (assq language asked)))
    ;; Every language of every tree-sitter mode this Emacs ships, and the
    ;; three languages it ships no mode for, are asked for together.
    (should (> (length asked) 25))
    (dolist (entry asked)
      (should (equal (cdr entry) "/tmp/heks-ert-grammars")))))

(ert-deftest heks/treesit/our-recipes-are-where-the-build-looks-for-them ()
  "The build reads a recipe from the alist, not from the list it is given.

`treesit-install-language-grammar' looks its language up in
`treesit-language-source-alist', so a recipe this configuration names
itself is one Emacs cannot find unless it has been put there: the build
stub below fails the way the real function does, and the answer is the
alist rather than a call."
  (let ((treesit-language-source-alist nil)
        (heks/treesit-grammar-directory "/tmp/heks-ert-grammars")
        (heks/treesit-own-recipes
         '((heks-ert-own "https://example.com/own"))))
    (cl-letf (((symbol-function 'treesit-language-available-p)
               (lambda (&rest _) nil))
              ((symbol-function 'treesit-install-language-grammar)
               (lambda (language &optional _directory)
                 (unless (assq language treesit-language-source-alist)
                   (error "Cannot find recipe for this language, %s" language)))))
      (load (expand-file-name "treesit-grammars" heks-ert--source) nil t))
    (should (equal (assq 'heks-ert-own treesit-language-source-alist)
                   '(heks-ert-own "https://example.com/own")))))

(ert-deftest heks/treesit/a-grammar-that-is-here-is-not-built-again ()
  "What is installed is not cloned and compiled a second time."
  (let ((asked nil)
        (heks/treesit-grammar-directory "/tmp/heks-ert-grammars"))
    (cl-letf (((symbol-function 'treesit-language-available-p)
               (lambda (language &rest _) (eq language 'java)))
              ((symbol-function 'treesit-install-language-grammar)
               (lambda (language &optional _directory) (push language asked))))
      (load (expand-file-name "treesit-grammars" heks-ert--source) nil t))
    (should-not (memq 'java asked))
    (should (memq 'python asked))))

(ert-deftest heks/treesit/a-grammar-that-fails-once-is-built-on-the-second-try ()
  "A clone that timed out, or a checkout that was busy, is not a verdict.

What is reported is a grammar that would not build twice, so a language
that fails and then works is built, in the same run, and said to have
taken a second attempt rather than reported as one this machine cannot
build."
  (let ((attempts 0)
        (built nil)
        (heks/treesit-grammar-directory "/tmp/heks-ert-grammars"))
    (cl-letf (((symbol-function 'treesit-language-available-p)
               (lambda (&rest _) built))
              ((symbol-function 'treesit-install-language-grammar)
               ;; The first attempt fails the way a network does, and the
               ;; one after it builds.
               (lambda (&rest _)
                 (setq attempts (1+ attempts))
                 (if (= attempts 1)
                     (error "the clone timed out")
                   (setq built t)))))
      (load (expand-file-name "treesit-grammars" heks-ert--source) nil t))
    ;; The grammar that failed was tried again, and the one that arrived
    ;; was not built a third time: the rest of the languages were already
    ;; here, because the retry made the library loadable.
    (should (equal attempts heks/treesit-attempts))))

(ert-deftest heks/treesit/a-build-that-produces-nothing-is-not-a-grammar ()
  "A build that returns for a library that cannot be loaded is a failure.

Emacs warns rather than errors when the library it built cannot be found or
loaded, so counting the return of the build as success would report a
grammar as built that no mode can use -- and would leave it unbuilt for
ever, since the next run would find it missing and try again from scratch."
  (let ((asked nil)
        (heks/treesit-grammar-directory "/tmp/heks-ert-grammars"))
    (cl-letf (((symbol-function 'treesit-language-available-p)
               (lambda (&rest _) nil))
              ((symbol-function 'treesit-install-language-grammar)
               (lambda (language &optional _directory) (push language asked))))
      (load (expand-file-name "treesit-grammars" heks-ert--source) nil t))
    ;; Every language was missing and none arrived, so each was tried twice
    ;; -- and no language more than that, whatever it said about itself.
    (should (> (length asked) 25))
    (dolist (language (delete-dups (copy-sequence asked)))
      (should (equal (seq-count (lambda (one) (eq one language)) asked)
                     heks/treesit-attempts)))))

(ert-deftest heks/treesit/a-grammar-that-will-not-build-does-not-stop-the-others ()
  "One language failing is a line of output, not the end of the run."
  (let ((asked nil)
        (heks/treesit-grammar-directory "/tmp/heks-ert-grammars"))
    (cl-letf (((symbol-function 'treesit-language-available-p)
               (lambda (&rest _) nil))
              ((symbol-function 'treesit-install-language-grammar)
               (lambda (language &optional _directory)
                 (push language asked)
                 (when (eq language 'java) (error "no compiler here")))))
      (load (expand-file-name "treesit-grammars" heks-ert--source) nil t))
    ;; java was given both of its attempts before anything was said about
    ;; it, and the languages after it were built all the same.
    (should (equal (seq-count (lambda (language) (eq language 'java)) asked)
                   heks/treesit-attempts))
    (should (memq 'python asked))
    (should (memq 'cpp asked))))

(ert-deftest heks/which-key/the-scheme-is-what-which-key-shows ()
  (skip-unless (and (featurep 'which-key) (fboundp 'heks/which-key-setup)))
  (let ((before (length which-key-replacement-alist)))
    (heks/which-key-setup)
    (cl-flet ((shown (key)
                     (let ((entry (seq-find (lambda (candidate)
                                              (equal (car (car candidate))
                                                     (concat "\\`" (regexp-quote key) "\\'")))
                                            which-key-replacement-alist)))
                       (cdr (cdr entry)))))
      ;; A topic prefix is named by the topic.
      (should (equal (shown "C-c i") "IDE: language server, formatting, diagnostics"))
      ;; A key is named by what it does there.
      (should (equal (shown "C-c i f") "the buffer, formatted by whoever knows how"))
      (should (equal (shown "C-c w i") "the providers and state, initialised"))
      ;; And `C-c' itself says what the letters under it are.
      (should (string-match-p "topic" (shown "C-c"))))
    (should (> (length which-key-replacement-alist) before))))

(ert-deftest heks/which-key/a-mode-that-answers-first-says-its-own-wording ()
  "A key a mode owns is described for that mode, in the mode's own words."
  (skip-unless (and (featurep 'which-key) (fboundp 'heks/which-key-setup)))
  (heks/which-key-setup)
  ;; A mode's own table is keyed by the pattern `which-key' stores, not by
  ;; the key: the pattern is what it matches a key being typed against.
  (let* ((replacements (cdr (assq 'java-mode which-key-replacement-alist)))
         (described (cddr (seq-find (lambda (entry)
                                      (string-match-p (regexp-quote "C-c j t")
                                                      (car (car entry))))
                                    replacements))))
    (should replacements)
    (should (equal described "the test at point, through the language server"))))

(ert-deftest heks/which-key/no-sentence-of-the-scheme-is-cut ()
  "The length which-key is told fits every description the scheme gives a key.

`which-key' cuts a description longer than that with `which-key-ellipsis',
and a sentence with its end cut off is not a sentence: at the length this
replaced, `+go to: a definition, an implementation, a location' was shown
as `+go to: a definition, an implementation, a ..'.  Every description is
tried with the `+' of `which-key-prefix-prefix' in front of it, because
that is the character which-key puts in front of a key that opens a keymap
and counts when it cuts.  The cutting is `which-key's own, so the setting
is held to which-key's behaviour rather than to a copy of it, and the
description of `C-c' itself is checked to be among the ones measured -- it
was not when the length was a round number, and it is the longest of them."
  (skip-unless (and (featurep 'which-key) (fboundp 'which-key--truncate-description)))
  (let ((which-key-max-description-length heks/which-key-description-length)
        (cut '()))
    (dolist (text (heks/key-description-texts))
      (let ((cell (concat which-key-prefix-prefix text)))
        (unless (equal (which-key--truncate-description cell 80) cell)
          (push text cut))))
    (should (equal cut '())))
  (should (member heks/key-root-description (heks/key-description-texts))))

(ert-deftest heks/which-key/the-menu-goes-where-the-frame-has-room ()
  "The bottom window needs twice the smallest a frame's window may be.

`which-key' makes the window it shows the menu in by splitting the frame's
main window in two and keeping one half, and it asks `split-window' for
that with `split-window-no-error', whose nil answer it does not read -- so
when the split is refused, the menu is written into `which-key's buffer and
nobody sees it.  `heks/which-key-side-window-p' is the rule that
decides the place instead, and the rule is checked here against
`split-window-no-error' itself: what the predicate answers and what the
split does are the same question, so a change in Emacs's own rule is a
failing test rather than a menu that disappears again."
  (skip-unless (and (featurep 'which-key)
                    (fboundp 'heks/which-key-side-window-p)))
  (let ((configuration (current-window-configuration))
        (min-height window-min-height)
        ;; A refused split is an error `split-window-no-error' is meant to
        ;; swallow, and `ert' stops at every error it is told about.
        (debug-on-error nil))
    (unwind-protect
        (progn
          ;; One window: room for the menu, and the place is the window.
          (delete-other-windows)
          (should (heks/which-key-side-window-p))
          (should (windowp (split-window-no-error (frame-root-window) nil 'below)))
          (heks/which-key-popup-dimensions 80)
          (should-not heks/which-key-echoing)
          (delete-other-windows)
          ;; Windows which are too small to be split in two: no room, and the
          ;; menu is asked for in the echo area, with one line less than the
          ;; echo area has -- the line which-key says about the menu is not
          ;; part of the page but is shown with it.
          (dotimes (_ 2) (split-window-no-error (selected-window) nil 'below))
          (setq window-min-height 5)
          (should-not (heks/which-key-side-window-p))
          (should-not (split-window-no-error (frame-root-window) nil 'below))
          (heks/which-key-popup-dimensions 80)
          (should heks/which-key-echoing)
          (should (equal (car (heks/which-key-popup-dimensions 80))
                         (1- (car (which-key--minibuffer-max-dimensions))))))
      (setq window-min-height min-height)
      (set-window-configuration configuration))))

;;
;; ====== The family a face is given ======
;;

(defvar tekengrootte-scale 1.0
  "The variable tekengrootte owns, declared so a test can bind it.")

(ert-deftest heks/ui/an-eca-face-gets-the-family-of-what-it-prints ()
  "A chat is read, and what a reader copies out of it is not."
  (let ((given nil))
    (cl-letf (((symbol-function 'heks/set-face)
               (lambda (face &rest attributes)
                 (push (cons face attributes) given))))
      (heks/set-eca-faces))
    (should (equal (length given)
                   (+ (length heks/eca-sans-faces)
                      (length heks/eca-mono-faces)
                      1)))
    (should (equal (cdr (assq 'eca-chat-title-face given))
                   (list :font heks/font-sans
                         :weight 'bold
                         :height 1.2)))
    (should (equal (cdr (assq 'eca-chat-tool-call-accept-face given))
                   (list :font heks/font-sans)))
    (should (equal (cdr (assq 'eca-chat-file-path-face given))
                   (list :font heks/font-mono)))
    (should (equal (cdr (assq 'eca-chat-shell-command-face given))
                   (list :font heks/font-mono)))
    (should (equal (cdr (assq 'eca-chat-tool-call-success-face given))
                   (list :font heks/font-sans)))
    (should (equal (cdr (assq 'eca-chat-dictation-face given))
                   (list :font heks/font-sans)))))

(ert-deftest heks/ui/no-eca-face-is-in-both-lists ()
  "A face in both lists would be given whichever family came last."
  (should-not (cl-intersection heks/eca-sans-faces
                               heks/eca-mono-faces))
  (should (cl-every #'symbolp (append heks/eca-sans-faces
                                      heks/eca-mono-faces))))

(ert-deftest heks/ui/face-heights-use-the-text-scale-package ()
  "Once tekengrootte is loaded, its own arithmetic sizes the base face."
  (let ((heks/base-font-size 11.4)
        (asked nil))
    (cl-letf (((symbol-function 'tekengrootte-mk-font-size)
               (lambda (size) (setq asked size) 120)))
      (should (= (heks/font-height 1.0) 120))
      (should (= asked (* 10 heks/base-font-size))))))

(ert-deftest heks/ui/face-heights-follow-the-text-scale ()
  "The base face follows `tekengrootte-scale', with or without the package."
  (let ((heks/base-font-size 11.4)
        (tekengrootte-scale 1.0))
    (let ((one (heks/font-height 1.0)))
      (should (= one (round (* 10 11.4))))
      (let ((tekengrootte-scale 1.5))
        (should (= (heks/font-height 1.0) (round (* 10 11.4 1.5))))))))

(ert-deftest heks/ui/a-face-that-is-not-there-yet-is-skipped ()
  "ECA defines its faces when it is loaded, which is after this module runs."
  (should-not (facep 'heks/no-such-face))
  (heks/set-face 'heks/no-such-face :font heks/font-sans)
  (should-not (facep 'heks/no-such-face)))

;;
;; ====== A font this machine does not have ======
;;
;; A typeface is the machine's business.  Emacs signals `font-not-known' when a
;; `:font' family cannot be found, and at startup that costs every face after
;; it; these tests pin the softer path - substitute, warn, carry on.
;;

(defun heks-ert--call-with-fonts (installed function)
  "Call FUNCTION with INSTALLED as the only families the font backend has.

The three functions are saved and put back by hand rather than through
`cl-letf': `find-font' answers a question that two other functions have to lie
about as well, and saving them explicitly is what makes the stub reachable from
inside `heks/font-available-p'."
  (let ((saved-available (symbol-function 'heks/font-available-p))
        (saved-frame (symbol-function 'selected-frame))
        (saved-graphic (symbol-function 'display-graphic-p)))
    (unwind-protect
        (progn
          (fset 'display-graphic-p (lambda (&optional _) t))
          (fset 'selected-frame (lambda () 'heks-test-frame))
          ;; The question `heks/resolve-font' asks is stubbed at its own door
          ;; rather than at the backend's: what a machine has installed is the
          ;; fact under test, and asking fontconfig for it here would make the
          ;; test pass or fail on which fonts this machine happens to carry.
          (fset 'heks/font-available-p
                (lambda (family &optional _frame)
                  (and (stringp family) (member family installed))))
          (funcall function))
      (fset 'heks/font-available-p saved-available)
      (fset 'selected-frame saved-frame)
      (fset 'display-graphic-p saved-graphic))))

(defmacro heks-ert--with-fonts (installed &rest body)
  "Run BODY with INSTALLED as the only families that exist, on a graphical frame."
  (declare (indent 1))
  `(heks-ert--call-with-fonts ,installed (lambda () ,@body)))

(ert-deftest heks/ui/an-installed-font-is-left-alone ()
  (heks-ert--with-fonts '("Work Sans")
    (setq heks/font-missing nil)
    (should (equal (heks/resolve-font "Work Sans") "Work Sans"))
    (should-not heks/font-missing)))

(ert-deftest heks/ui/a-missing-font-becomes-the-next-best ()
  (heks-ert--with-fonts '("DejaVu Serif")
    (setq heks/font-missing nil)
    (let ((warning nil))
      (cl-letf (((symbol-function 'display-warning)
                 (lambda (_type message &optional _level)
                   (setq warning message))))
        (should (equal (heks/resolve-font "Source Serif 4") "DejaVu Serif"))
        (should (string-match-p "not installed" warning))
        (should (equal heks/font-missing '("Source Serif 4"))))
      ;; A second face asks the same question; the warning is not repeated.
      (cl-letf (((symbol-function 'display-warning)
                 (lambda (&rest _) (ert-fail "warned twice"))))
        (should (equal (heks/resolve-font "Source Serif 4") "DejaVu Serif"))))))

(ert-deftest heks/ui/a-font-nothing-provides-falls-back-to-the-last-resort ()
  (heks-ert--with-fonts '("DejaVu Sans")
    (setq heks/font-missing nil)
    (cl-letf (((symbol-function 'display-warning) #'ignore))
      (should (equal (heks/resolve-font "JuliaMono") "DejaVu Sans")))))

(ert-deftest heks/ui/no-graphical-frame-means-no-resolution ()
  "A daemon or a terminal has no font list; nothing is resolved against it."
  (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) nil)))
    (setq heks/font-missing nil)
    (should (equal (heks/resolve-font "Source Serif 4") "Source Serif 4"))
    (should-not heks/font-missing)))

(ert-deftest heks/ui/a-family-becomes-a-font-spec ()
  (heks-ert--with-fonts '("Work Sans")
    (setq heks/font-missing nil)
    (let ((attributes (heks/resolve-font-attributes (list :font "Work Sans"
                                                          :height 0.7))))
      (should (fontp (plist-get attributes :font)))
      ;; The family of a font spec is a symbol, not a string: `font-spec'
      ;; interns the name it is given, so the comparison goes through the
      ;; printed name rather than through `equal' on the raw value.
      (should (equal (format "%s"
                             (font-get (plist-get attributes :font) :family))
                     "Work Sans"))
      (should (equal (plist-get attributes :height) 0.7)))))

(ert-deftest heks/ui/a-font-that-cannot-be-set-is-a-warning ()
  "The failure mode this replaces: one bad font aborted the rest of startup."
  (let ((warning nil))
    (cl-letf (((symbol-function 'set-face-attribute)
               (lambda (&rest _) (error "Font not known: Source Serif 4")))
              ((symbol-function 'display-warning)
               (lambda (_type message &optional _level)
                 (setq warning message))))
      (heks/set-face 'default :font "Source Serif 4")
      (should (string-match-p "Could not set default" warning)))))

;;
;; ====== Line numbers ======
;;

(ert-deftest heks/ui/a-programming-buffer-shows-its-line-numbers ()
  "A source file is read by line, so every `prog-mode' buffer numbers them."
  (with-temp-buffer
    (emacs-lisp-mode)
    (should display-line-numbers)))

(ert-deftest heks/ui/a-buffer-that-is-not-source-keeps-its-width ()
  "A note, a mail and a shell are read by what they say, not by line number."
  (with-temp-buffer
    (text-mode)
    (should-not display-line-numbers)))

(ert-deftest heks/ui/the-numbers-are-a-quiet-column ()
  "One step under the body text and in the mono family, so digits line up."
  (let (seen)
    (cl-letf (((symbol-function 'set-face-attribute)
               (lambda (face _frame &rest attributes)
                 (push (cons face attributes) seen))))
      (heks/set-line-number-faces))
    (dolist (face '(line-number line-number-current-line))
      (let ((attributes (cdr (assq face seen))))
        (should (equal (plist-get attributes :height) 0.8))
        (should (equal (format "%s" (font-get (plist-get attributes :font) :family))
                       heks/font-mono))))))

;;
;; ====== Which AI account this session is for ======
;;

(defun heks-ert--call-with-environment (variables function)
  "Call FUNCTION with the environment VARIABLES set, an alist of name to value.

A value of nil unsets the variable, and every one of them is put back the
way it was afterwards: a test that sets a key cannot leak it into the ones
that follow, and the suite does not depend on what the shell it runs in
exports."
  (let ((saved (mapcar (lambda (pair) (cons (car pair) (getenv (car pair))))
                       variables)))
    (unwind-protect
        (progn
          (dolist (pair variables) (setenv (car pair) (cdr pair)))
          (funcall function))
      (dolist (pair saved) (setenv (car pair) (cdr pair))))))

(ert-deftest heks/ai/the-key-in-the-environment-is-the-personal-account ()
  "Exporting the DeepSeek key is what makes an Emacs the personal one."
  (heks-ert--call-with-environment
   '(("HEKS_AI_PROVIDER" . nil) ("DEEPSEEK_API_KEY" . "sk-test"))
   (lambda ()
     (let ((heks/ai-provider 'auto))
       (should (eq (heks/ai-provider) 'deepseek))))))

(ert-deftest heks/ai/copilot-is-what-is-left-without-a-key ()
  (heks-ert--call-with-environment
   '(("HEKS_AI_PROVIDER" . nil) ("DEEPSEEK_API_KEY" . nil))
   (lambda ()
     (let ((heks/ai-provider 'auto)
           (heks/ai-deepseek-key-file nil))
       (should (eq (heks/ai-provider) 'copilot))))))

(ert-deftest heks/ai/the-environment-can-name-one-outright ()
  "A machine that must be told does not have to export a key to say so."
  (heks-ert--call-with-environment
   '(("HEKS_AI_PROVIDER" . "copilot") ("DEEPSEEK_API_KEY" . "sk-test"))
   (lambda ()
     (let ((heks/ai-provider 'auto))
       (should (eq (heks/ai-provider) 'copilot))))))

(ert-deftest heks/ai/a-name-it-does-not-know-is-not-obeyed ()
  "A typo should send a prompt nowhere, not to the wrong account."
  (heks-ert--call-with-environment
   '(("HEKS_AI_PROVIDER" . "copilot-work") ("DEEPSEEK_API_KEY" . nil))
   (lambda ()
     (let ((heks/ai-provider 'auto)
           (heks/ai-deepseek-key-file nil))
       (should (eq (heks/ai-provider) 'copilot))))))

(ert-deftest heks/ai/the-setting-does-not-need-the-environment ()
  (heks-ert--call-with-environment
   '(("HEKS_AI_PROVIDER" . nil) ("DEEPSEEK_API_KEY" . nil))
   (lambda ()
     (let ((heks/ai-provider 'deepseek))
       (should (eq (heks/ai-provider) 'deepseek))))))

(ert-deftest heks/ai/the-key-file-is-read-when-the-environment-has-none ()
  "A machine with no exported key can still keep one, and this is how it is read."
  (let ((file (make-temp-file "heks-ai-key-")))
    (unwind-protect
        (progn
          (write-region "sk-from-file\n" nil file nil 'silent)
          (heks-ert--call-with-environment
           '(("DEEPSEEK_API_KEY" . nil))
           (lambda ()
             (let ((heks/ai-deepseek-key-file file))
               (should (equal (heks/ai-deepseek-api-key) "sk-from-file"))))))
      (delete-file file))))

(ert-deftest heks/ai/the-key-file-is-what-makes-it-the-personal-machine ()
  "The file's existence is the sign at startup; it is not decrypted there."
  (let ((file (make-temp-file "heks-ai-key-")))
    (unwind-protect
        (heks-ert--call-with-environment
         '(("HEKS_AI_PROVIDER" . nil) ("DEEPSEEK_API_KEY" . nil))
         (lambda ()
           (let ((heks/ai-provider 'auto)
                 (heks/ai-deepseek-key-file file))
             (should (eq (heks/ai-provider) 'deepseek)))))
      (delete-file file))))

(ert-deftest heks/ai/an-encrypted-key-file-is-decrypted-with-gpg ()
  "A `.gpg' file is GPG's to read, and only its stdout is the key."
  (let ((file (make-temp-file "heks-ai-key-" nil ".gpg"))
        (invocation nil))
    (unwind-protect
        (let ((heks/ai-deepseek-key-file file))
          (cl-letf (((symbol-function 'call-process)
                     (lambda (program _infile destination _display &rest args)
                       (setq invocation (cons program args))
                       (with-current-buffer (if (and (consp destination)
                                                    (eq (car destination) t))
                                                (current-buffer)
                                              (error "GPG's output was not captured"))
                         (insert "sk-from-gpg\n"))
                       0)))
            (should (equal (heks/ai--deepseek-key-file-key) "sk-from-gpg"))
            (should (equal invocation
                           (list "gpg" "--batch" "--quiet" "--decrypt" file)))))
      (delete-file file))))

(ert-deftest heks/ai/eca-names-the-account-its-own-way ()
  "ECA's model id is qualified with the provider it logs in with."
  (let ((heks/ai-copilot-model 'some-copilot-model)
        (heks/ai-deepseek-model 'some-deepseek-model))
    (should (equal (heks/ai-eca-model 'copilot)
                   "github-copilot/some-copilot-model"))
    (should (equal (heks/ai-eca-model 'deepseek)
                   "deepseek/some-deepseek-model"))))

(defvar gptel-backend nil
  "The variable GPTel owns, declared so a test can bind it without GPTel.")

(defvar gptel-model nil
  "The variable GPTel owns, declared so a test can bind it without GPTel.")

(defvar eca-chat-custom-model nil
  "The variable ECA owns, declared so a test can bind it without ECA.")

(defvar eca-chat--selected-model nil
  "The variable ECA owns for the model a chat chose.")

(defvar eca-chat--selected-agent nil
  "The variable ECA owns for the agent a chat chose.")

(defvar eca-custom-command nil
  "The variable ECA owns, declared so a test can bind it without ECA.")

(defun heks-ert--fake-program (directory name output)
  "Write NAME into DIRECTORY as a program whose `--version' says OUTPUT."
  (let ((file (expand-file-name name directory)))
    (write-region (format "#!/bin/sh\necho '%s'\n" output) nil file nil 'silent)
    (set-file-modes file #o755)
    file))

(ert-deftest heks/ai/the-eca-on-path-is-told-apart-from-its-terminal-client ()
  "`eca --version' says which of the two programs is on PATH."
  (let* ((directory (make-temp-file "heks-eca-" t))
         (server (heks-ert--fake-program directory "server" "eca 0.171.1"))
         (client (heks-ert--fake-program directory "client" "eca-cli 0.1.107")))
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'executable-find)
                     (lambda (_program) client)))
            (should (equal (heks/ai-eca-client-on-path) client)))
          (cl-letf (((symbol-function 'executable-find)
                     (lambda (_program) server)))
            (should-not (heks/ai-eca-client-on-path)))
          ;; Nothing on PATH is not this problem: ECA downloads its own server.
          (cl-letf (((symbol-function 'executable-find)
                     (lambda (_program) nil)))
            (should-not (heks/ai-eca-client-on-path))))
      (delete-directory directory t))))

(ert-deftest heks/ai/a-chat-refuses-the-terminal-client-with-a-reason ()
  "The start is refused, and says why, rather than waiting for a server."
  (let ((eca-custom-command nil)
        (orig (lambda (&rest _) 'started)))
    (cl-letf (((symbol-function 'heks/ai-eca-client-on-path)
               (lambda () "/usr/local/bin/eca")))
      (should-error (heks/ai--eca-start-with-the-server orig 'session 'ready 'handle)
                    :type 'user-error))
    ;; A server, or nothing on PATH, is started as it always was.
    (cl-letf (((symbol-function 'heks/ai-eca-client-on-path) (lambda () nil)))
      (should (eq (heks/ai--eca-start-with-the-server orig 'session 'ready 'handle)
                  'started)))
    ;; Naming the server with `eca-custom-command' is the way out of the check.
    (let ((eca-custom-command '("/opt/eca" "server")))
      (cl-letf (((symbol-function 'heks/ai-eca-client-on-path)
                 (lambda () "/usr/local/bin/eca")))
        (should (eq (heks/ai--eca-start-with-the-server orig 'session 'ready 'handle)
                    'started))))))

(ert-deftest heks/ai/switching-points-both-tools-at-the-same-account ()
  "Choosing a provider is one choice, and ECA keeps per-chat choices open."
  (let ((heks/ai-deepseek-model 'some-deepseek-model)
        (gptel-backend nil)
        (gptel-model nil)
        (eca-chat-custom-model nil)
        (heks/ai--current nil))
    (cl-letf (((symbol-function 'heks/ai-gptel-backend)
               (lambda (provider) (list 'backend provider))))
      (heks/ai-use-provider 'deepseek))
    (should (equal gptel-backend '(backend deepseek)))
    (should (eq gptel-model 'some-deepseek-model))
    ;; `eca-chat-custom-model' is what makes ECA refuse `C-c x m', so the
    ;; provider is the default rather than a value forced on every chat.
    (should-not eca-chat-custom-model)
    (should (eq heks/ai--current 'deepseek))
    (with-temp-buffer
      (should (equal (heks/ai--eca-model (lambda () "eca-default"))
                     "deepseek/some-deepseek-model")))))

(ert-deftest heks/ai/a-model-chosen-for-one-chat-is-kept ()
  "A chat that chose a model keeps it; the provider is only the default."
  (let ((heks/ai-deepseek-model 'some-deepseek-model)
        (heks/ai--current 'deepseek)
        (eca-chat-custom-model nil)
        (orig (lambda ()
                (if (local-variable-p 'eca-chat--selected-model)
                    eca-chat--selected-model
                  "eca-default"))))
    (with-temp-buffer
      (should (equal (heks/ai--eca-model orig)
                     "deepseek/some-deepseek-model"))
      (setq-local eca-chat--selected-model "other/model")
      (should (equal (heks/ai--eca-model orig) "other/model")))))

(ert-deftest heks/ai/an-agent-can-be-the-default-of-every-chat ()
  "`heks/ai-eca-agent' is the default; a chat that chose one keeps it."
  (let ((orig (lambda ()
                (if (local-variable-p 'eca-chat--selected-agent)
                    eca-chat--selected-agent
                  "server-default"))))
    (with-temp-buffer
      (let ((heks/ai-eca-agent "plan"))
        (should (equal (heks/ai--eca-agent orig) "plan")))
      (let ((heks/ai-eca-agent nil))
        (should (equal (heks/ai--eca-agent orig) "server-default")))
      (setq-local eca-chat--selected-agent "code")
      (let ((heks/ai-eca-agent "plan"))
        (should (equal (heks/ai--eca-agent orig) "code"))))))

(ert-deftest heks/ai/a-chat-that-finishes-elsewhere-says-so ()
  "A finished turn the reader is not looking at reaches the echo area."
  (let ((said nil)
        (other (generate-new-buffer "heks-other-buffer")))
    (unwind-protect
        (with-temp-buffer
          (cl-letf (((symbol-function 'eca-chat-title) (lambda () "Fix the bug"))
                    ((symbol-function 'selected-window) (lambda () 'window))
                    ((symbol-function 'window-buffer)
                     (lambda (&optional _window) other))
                    ((symbol-function 'message)
                     (lambda (format &rest args)
                       (setq said (apply #'format format args)))))
            (heks/ai-eca-chat-finished))
          (should (string-match-p "ECA finished" said))
          (should (string-match-p "Fix the bug" said)))
      (kill-buffer other))))

(ert-deftest heks/ai/a-chat-that-is-on-screen-is-silent ()
  "The answer is already on the screen, so nothing is said."
  (let ((said nil))
    (with-temp-buffer
      (cl-letf (((symbol-function 'selected-window) (lambda () 'window))
                ((symbol-function 'window-buffer)
                 (lambda (&optional _window) (current-buffer)))
                ((symbol-function 'message)
                 (lambda (format &rest args)
                   (setq said (apply #'format format args)))))
        (heks/ai-eca-chat-finished))
      (should-not said))))

(ert-deftest heks/ai/an-approval-outside-the-chat-says-so ()
  "A tool call waiting for approval reaches the echo area with its chat."
  (let ((said nil)
        (other (generate-new-buffer "heks-other-buffer")))
    (unwind-protect
        (with-temp-buffer
          (cl-letf (((symbol-function 'selected-window) (lambda () 'window))
                    ((symbol-function 'window-buffer)
                     (lambda (&optional _window) other))
                    ((symbol-function 'eca-chat-title) (lambda () "Fix the bug"))
                    ((symbol-function 'message)
                     (lambda (format &rest args)
                       (setq said (apply #'format format args)))))
            (heks/ai-eca-tool-call-notice
             'session (list :type "toolCallRun"
                            :manualApproval t
                            :summary "Run tests"))
            (should (string-match-p "approval" said))
            (should (string-match-p "Fix the bug" said))
            (should (string-match-p "Run tests" said))
            ;; A call that needs no approval is not announced.
            (setq said nil)
            (heks/ai-eca-tool-call-notice
             'session (list :type "toolCallRun" :summary "Run tests"))
            (should-not said)))
      (kill-buffer other))))

(ert-deftest heks/ai/a-fresh-chat-gets-the-whole-frame ()
  "A chat opened from another buffer closes the other windows."
  (let ((closed nil)
        (displayed nil)
        (heks/ai-eca-full-frame t))
    (with-temp-buffer
      (cl-letf (((symbol-function 'derived-mode-p) (lambda (&rest _) nil))
                ((symbol-function 'get-buffer-window) (lambda (&rest _) nil))
                ((symbol-function 'window-minibuffer-p) (lambda (&optional _) nil))
                ((symbol-function 'window-dedicated-p) (lambda (&optional _) nil))
                ((symbol-function 'delete-other-windows)
                 (lambda (&optional _) (setq closed t))))
        (should (eq (heks/ai--eca-display-full-frame
                     (lambda (buffer) (setq displayed buffer) 'shown)
                     'chat-buffer)
                    'shown))))
    (should closed)
    (should (eq displayed 'chat-buffer))))

(ert-deftest heks/ai/an-open-chat-keeps-the-layout-the-reader-gave-it ()
  "A layout the reader made is not undone by switching or reopening a chat."
  (dolist (case '((t nil t) (nil t t) (nil nil nil)))
    (let ((closed nil)
          (derived (nth 0 case))
          (visible (nth 1 case))
          (heks/ai-eca-full-frame (nth 2 case)))
      (cl-letf (((symbol-function 'derived-mode-p) (lambda (&rest _) derived))
                ((symbol-function 'get-buffer-window)
                 (lambda (&rest _) (and visible 'window)))
                ((symbol-function 'window-minibuffer-p) (lambda (&optional _) nil))
                ((symbol-function 'window-dedicated-p) (lambda (&optional _) nil))
                ((symbol-function 'delete-other-windows)
                 (lambda (&optional _) (setq closed t))))
        (heks/ai--eca-display-full-frame (lambda (_buffer) nil) 'chat-buffer))
      (should-not closed))))

(ert-deftest heks/ai/the-chat-title-is-at-the-top-of-the-window ()
  "The header line starts with the title, in the title face."
  (cl-letf (((symbol-function 'eca-chat-title) (lambda () "Fix the bug")))
    (let ((header (heks/ai--eca-header-line-with-title
                   (lambda (_session) '("model: x"))
                   'session)))
      (should (equal (substring-no-properties (car header)) "Fix the bug"))
      (should (eq (get-text-property 0 'face (car header))
                  'eca-chat-title-face))
      (should (equal (cddr header) '("model: x")))))
  ;; Without a session there is no chat to name.
  (should (equal (heks/ai--eca-header-line-with-title
                  (lambda (session) (list session))
                  nil)
                 '(nil))))

(ert-deftest heks/ai/suggested-titles-are-cleaned-and-short ()
  "Numbering, quotes and empty lines are not part of a title."
  (should (equal (heks/ai--title-lines
                  "Here are three titles:\n1. Fix login bug\n2. Debug auth flow\n\n- \"Quoted title\".\n(3) Third title\n```\n")
                 '("Fix login bug" "Debug auth flow" "Quoted title" "Third title")))
  (should-not (heks/ai--title-lines nil)))

(ert-deftest heks/ai/a-suggested-title-is-chosen-and-set ()
  "The first suggestion is offered first and the chosen one is applied."
  (let ((buffer (generate-new-buffer " *heks-eca-chat*"))
        (title nil)
        (candidates nil))
    (unwind-protect
        (with-current-buffer buffer
          (cl-letf (((symbol-function 'derived-mode-p) (lambda (&rest _) t))
                    ((symbol-function 'heks/ai--gptel-request-sync)
                     (lambda (_prompt)
                       "1. Fix login bug\n2. Debug auth flow\n"))
                    ((symbol-function 'heks/ai--eca-set-title)
                     (lambda (_buffer new) (setq title new)))
                    ((symbol-function 'eca-session) (lambda () 'session))
                    ((symbol-function 'eca-chat-title) (lambda () "Old title"))
                    ((symbol-function 'completing-read)
                     (lambda (_prompt choices &rest _)
                       (setq candidates choices)
                       (car choices))))
            (heks/ai-eca-suggest-title)))
      (kill-buffer buffer))
    (should (equal title "Fix login bug"))
    (should (equal candidates '("Fix login bug" "Debug auth flow" "Old title")))))

(ert-deftest heks/ai/a-chosen-title-is-written-to-the-chat ()
  "The title is set locally and the server is told to persist it."
  (let ((buffer (generate-new-buffer " *heks-eca-chat*"))
        (sent nil))
    (unwind-protect
        (with-current-buffer buffer
          (cl-letf (((symbol-function 'eca-session) (lambda () 'session))
                    ((symbol-function 'eca-api-request-sync)
                     (lambda (_session &rest args) (setq sent args)))
                    ((symbol-function 'eca-chat--notify-status-changed) #'ignore))
            (setq-local eca-chat--id "chat-1")
            (heks/ai--eca-set-title buffer "Fix login bug")
            (should (equal eca-chat--title "Fix login bug"))
            (should (null eca-chat--custom-title))
            (should (equal (plist-get sent :method) "chat/update"))
            (should (equal (plist-get (plist-get sent :params) :title)
                           "Fix login bug"))))
      (kill-buffer buffer))))

;;
;; ====== Preparing ECA before it is asked for ======
;;

(ert-deftest heks/ai/a-prepared-chat-is-made-without-a-window ()
  "The chat is still created; what it is not given is a window."
  (let ((displayed nil)
        (opened nil))
    (cl-letf (((symbol-function 'eca-chat--display-buffer)
               (lambda (buffer) (push buffer displayed))))
      (let ((heks/ai--eca-quiet t))
        (heks/ai--eca-open-without-window
         (lambda (session)
           (setq opened session)
           (eca-chat--display-buffer (current-buffer)))
         'the-session))
      (should (eq opened 'the-session))
      (should-not displayed))))

(ert-deftest heks/ai/the-chat-the-reader-asks-for-shows-itself ()
  "The preparation spends the quietness, so the next chat opens normally."
  (let ((displayed nil))
    (cl-letf (((symbol-function 'eca-chat--display-buffer)
               (lambda (buffer) (push buffer displayed))))
      (let ((heks/ai--eca-quiet t))
        (heks/ai--eca-open-without-window (lambda (_session) nil) 'the-session))
      (heks/ai--eca-open-without-window
       (lambda (_session) (eca-chat--display-buffer (current-buffer)))
       'the-session)
      (should displayed))))

(ert-deftest heks/ai/a-chat-that-is-asked-for-is-not-quiet ()
  "The quietness is for the start, and asking is what ends it."
  (let ((heks/ai--eca-quiet t)
        (heks/ai--eca-quiet-timer nil))
    (heks/ai--eca-quiet-off)
    (should-not heks/ai--eca-quiet)))

(ert-deftest heks/ai/giving-up-cancels-the-timer ()
  "A timer that would clear the flag twice is one timer too many."
  (let ((timer (run-with-timer 60 nil #'ignore))
        (heks/ai--eca-quiet t))
    (let ((heks/ai--eca-quiet-timer timer))
      (heks/ai--eca-quiet-off)
      (should-not (memq timer timer-list))
      (should-not heks/ai--eca-quiet-timer))))

(ert-deftest heks/ai/nothing-is-said-while-preparing ()
  "A start nobody asked for is not a message in the echo area."
  (let ((said nil)
        (heks/ai--eca-quiet t))
    (heks/ai--eca-say-nothing (lambda (&rest args) (setq said args)) "ECA")
    (should-not said))
  (let ((said nil))
    (heks/ai--eca-say-nothing (lambda (&rest args) (setq said args)) "ECA")
    (should (equal said '("ECA")))))

(ert-deftest heks/ai/there-is-nothing-to-prepare-outside-a-project ()
  "A session rooted where there is no project would claim every project under it."
  (let ((starts 0)
        (heks/ai-eca-prepare t)
        (heks/ai--eca-prepared nil))
    (cl-letf (((symbol-function 'heks/ai--project-root)
               (lambda (&optional _directory) nil))
              ((symbol-function 'heks/ai--eca-start-for-project)
               (lambda (_root) (cl-incf starts))))
      (heks/ai-eca-prepare))
    (should (= starts 0))
    ;; Nothing was prepared, so the file that does name a project can be.
    (should-not heks/ai--eca-prepared)))

(ert-deftest heks/ai/eca-is-prepared-once ()
  "One server is prepared at startup, not one per buffer that follows."
  (let ((roots nil)
        (heks/ai-eca-prepare t)
        (heks/ai--eca-prepared nil))
    (cl-letf (((symbol-function 'heks/ai--project-root)
               (lambda (&optional _directory) "/tmp/heks-project/"))
              ((symbol-function 'heks/ai--eca-start-for-project)
               (lambda (root) (push root roots))))
      (heks/ai-eca-prepare)
      (heks/ai-eca-prepare))
    (should (equal roots '("/tmp/heks-project/")))
    (should heks/ai--eca-prepared)))

(ert-deftest heks/ai/a-start-that-is-not-asked-for-is-not-started ()
  "The setting is what decides, not a hook that was left in place."
  (let ((starts 0)
        (heks/ai-eca-prepare nil)
        (heks/ai--eca-prepared nil))
    (cl-letf (((symbol-function 'heks/ai--project-root)
               (lambda (&optional _directory) "/tmp/heks-project/"))
              ((symbol-function 'heks/ai--eca-start-for-project)
               (lambda (_root) (cl-incf starts))))
      (heks/ai-eca-prepare))
    (should (= starts 0))))

(ert-deftest heks/ai/a-start-that-fails-is-reported-and-is-not-quiet ()
  "A failure is said once, and the chat the reader asks for is theirs."
  (let ((messages nil)
        (real-require (symbol-function 'require))
        (heks/ai--eca-quiet nil))
    (cl-letf (((symbol-function 'require)
               (lambda (feature &optional filename noerror)
                 (if (eq feature 'eca) t
                   (funcall real-require feature filename noerror))))
              ((symbol-function 'eca-session-for-root) (lambda (_root) nil))
              ((symbol-function 'eca) (lambda (&optional _arg) (error "no network")))
              ((symbol-function 'run-with-timer) (lambda (&rest _) nil))
              ((symbol-function 'message)
               (lambda (format &rest args) (push (apply #'format format args) messages))))
      (heks/ai--eca-start-for-project "/tmp/heks-project/"))
    (should-not heks/ai--eca-quiet)
    (should (seq-some (lambda (one) (string-match-p "no network" one)) messages))))

(ert-deftest heks/ai/a-session-that-is-already-there-is-not-started-again ()
  "Preparing what is prepared would open a second server."
  (let ((started 0)
        (real-require (symbol-function 'require))
        (heks/ai--eca-quiet nil))
    (cl-letf (((symbol-function 'require)
               (lambda (feature &optional filename noerror)
                 (if (eq feature 'eca) t
                   (funcall real-require feature filename noerror))))
              ((symbol-function 'eca-session-for-root) (lambda (_root) 'a-session))
              ((symbol-function 'eca) (lambda (&optional _arg) (cl-incf started)))
              ((symbol-function 'run-with-timer) (lambda (&rest _) nil)))
      (heks/ai--eca-start-for-project "/tmp/heks-project/"))
    (should (= started 0))))

(ert-deftest heks/ai/the-watch-for-a-project-removes-itself ()
  "Watching for a project stops once there is one to prepare.
The project is handed to the timer: by the time the timer runs, the
buffer that said which project it is is not the current one any more."
  (let ((timers nil)
        (heks/ai-eca-prepare t)
        (heks/ai-eca-prepare-delay 1))
    (cl-letf (((symbol-function 'heks/ai--project-root)
               (lambda (&optional _directory) "/tmp/heks-project/"))
              ((symbol-function 'run-with-idle-timer)
               (lambda (seconds _repeat function &rest args)
                 (push (cons seconds (cons function args)) timers))))
      (add-hook 'find-file-hook #'heks/ai--eca-prepare-when-visiting)
      (heks/ai--eca-prepare-when-visiting))
    (should-not (memq 'heks/ai--eca-prepare-when-visiting find-file-hook))
    (should (equal timers '((1 heks/ai-eca-prepare "/tmp/heks-project/"))))))

(ert-deftest heks/ai/the-daemon-waits-for-the-first-project-file ()
  "There is no project at startup, so the first one visited is the one prepared."
  (let ((heks/ai-eca-prepare t))
    (cl-letf (((symbol-function 'heks/ai--project-root)
               (lambda (&optional _directory) nil)))
      (unwind-protect
          (progn
            (heks/ai--eca-prepare-soon)
            (should (memq 'heks/ai--eca-prepare-when-visiting find-file-hook)))
        (remove-hook 'find-file-hook #'heks/ai--eca-prepare-when-visiting)))))

(ert-deftest heks/ai/starting-inside-a-project-needs-no-file-visited ()
  "`emacs .' knows its project before anything is opened."
  (let ((timers nil)
        (heks/ai-eca-prepare t))
    (cl-letf (((symbol-function 'heks/ai--project-root)
               (lambda (&optional _directory) "/tmp/heks-project/"))
              ((symbol-function 'run-with-idle-timer)
               (lambda (seconds _repeat function &rest args)
                 (push (cons seconds (cons function args)) timers))))
      (heks/ai--eca-prepare-soon))
    (should (equal timers '((1 heks/ai-eca-prepare "/tmp/heks-project/"))))
    (should-not (memq 'heks/ai--eca-prepare-when-visiting find-file-hook))))

;;
;; ====== The fold indicators are quiet ======
;;

(ert-deftest heks/dev-folding/an-indicator-is-faded-toward-the-background ()
  "The marker colour is `shadow' moved part of the way to the background."
  (cl-letf (((symbol-function 'face-attribute)
             (lambda (face attribute &optional _frame _inherit)
               (pcase (cons face attribute)
                 ('(shadow . :foreground) "#989898")
                 ('(default . :background) "#000000")
                 (_ (error "The colour of %S %S was asked for" face attribute))))))
    (let ((heks/fold-indicator-fade 50))
      (should (equal (heks/fold-indicator-color) "#4c4c4c4c4c4c")))))

(ert-deftest heks/dev-folding/no-fade-leaves-the-markers-alone ()
  (let ((heks/fold-indicator-fade 0))
    (should-not (heks/fold-indicator-color))))

(ert-deftest heks/dev-folding/every-engine-gets-the-quiet-colour ()
  "Hideshow and Tree-sitter draw the same element and get the same face."
  (let ((given nil))
    (cl-letf (((symbol-function 'heks/fold-indicator-color)
               (lambda () "#4c4c4c4c4c4c"))
              ((symbol-function 'facep) (lambda (_face) t))
              ((symbol-function 'set-face-attribute)
               (lambda (face _frame &rest attributes)
                 (push (cons face attributes) given))))
      (heks/fold-indicator-faces))
    (should (= (length given) 5))
    (should (cl-every (lambda (one)
                        (equal (plist-get (cdr one) :foreground) "#4c4c4c4c4c4c"))
                      given))
    (should (cl-every (lambda (one) (eq (plist-get (cdr one) :inherit) 'shadow))
                      given))))

;;
;; ====== The guides of a fold are unbroken ======
;;

(ert-deftest heks/dev-folding/the-guide-is-given-back-five-points ()
  "The indicators are five points less faded now that the guide is solid."
  (should (= heks/fold-indicator-fade 50)))

(ert-deftest heks/dev-folding/a-line-is-as-tall-as-its-font-and-spacing ()
  "A line here is the font's 23 pixels and the six `line-spacing' adds."
  (with-temp-buffer
    (setq-local line-spacing 6)
    (cl-letf (((symbol-function 'window-font-height)
               (lambda (&optional _window) 23)))
      (should (= (heks/fold-indicator-line-height) 29)))))

(ert-deftest heks/dev-folding/the-marker-of-an-open-block-ends-in-its-guide ()
  "The guide of an open block runs from its marker to the line below it."
  (let ((rows (heks/fold-indicator-fringe-rows 'open 29)))
    (should (= (length rows) 29))
    ;; Nothing above the box: this is the line the block starts on.
    (should (equal (seq-take rows 11) (make-vector 11 0)))
    ;; The box is centred in the line...
    (should (equal (append (seq-subseq rows 11 18) nil)
                   (append heks/fold-indicator-box-open nil)))
    ;; ...and the guide runs from it to the last row, where the guide of
    ;; the next line picks it up.
    (should (equal (seq-drop rows 18)
                   (make-vector 11 heks/fold-indicator-line-row)))))

(ert-deftest heks/dev-folding/a-folded-block-shows-only-its-marker ()
  "A folded block has no guide to draw, so its line is just the marker."
  (let ((rows (heks/fold-indicator-fringe-rows 'closed 29)))
    (should (equal (append (seq-subseq rows 11 18) nil)
                   (append heks/fold-indicator-box-closed nil)))
    (should (equal (seq-subseq rows 0 11) (make-vector 11 0)))
    (should (equal (seq-subseq rows 18 29) (make-vector 11 0)))))

(ert-deftest heks/dev-folding/the-guide-of-a-block-ends-where-the-block-does ()
  "The last line of a block turns the guide toward the text and stops."
  (let ((rows (heks/fold-indicator-fringe-rows 'end 29)))
    (should (= (aref rows 0) heks/fold-indicator-line-row))
    (should (= (aref rows 13) heks/fold-indicator-line-row))
    (should (= (aref rows 14) heks/fold-indicator-elbow))
    (should (= (aref rows 15) heks/fold-indicator-elbow))
    (should (seq-every-p #'zerop (seq-drop rows 16)))))

(ert-deftest heks/dev-folding/a-marker-is-cut-to-the-height-of-a-line ()
  "A marker is a bitmap of the height of a line, made once per height."
  (with-temp-buffer
    (setq-local line-spacing 6)
    (cl-letf (((symbol-function 'window-font-height)
               (lambda (&optional _window) 23)))
      (should (eq (heks/fold-indicator-fringe-bitmap 'open)
                  'heks/fold-indicator-open-29))
      (should (eq (heks/fold-indicator-fringe-bitmap 'open)
                  'heks/fold-indicator-open-29)))))

(ert-deftest heks/dev-folding/the-guide-is-one-row-repeated ()
  "A guide is a single row, which `define-fringe-bitmap' repeats, so no
line height can leave a gap in it."
  (should (eq (heks/fold-indicator-fringe-bitmap 'guide)
              'heks/fold-indicator-guide))
  ;; What the bitmap is made of is asked of the definition rather than read
  ;; back from Emacs: a batch Emacs built without a window system keeps no
  ;; fringe bitmaps, and gives a defined one no `fringe' property at all, so
  ;; there the bitmap cannot be looked up after the fact.
  (let (defined)
    (cl-letf (((symbol-function 'define-fringe-bitmap)
               (lambda (&rest arguments)
                 (setq defined arguments)
                 (car arguments))))
      (heks/fold-indicator-define-guide))
    ;; The one row, and `top' with a period: that is what repeats the row
    ;; down the line, whatever the height of the line is.
    (should (equal defined
                   (list 'heks/fold-indicator-guide
                         (vector heks/fold-indicator-line-row)
                         nil nil '(top t))))))

(ert-deftest heks/dev-folding/every-line-of-a-block-is-drawn-by-its-own-bitmap ()
  "The head of a block, its middle and its end are drawn differently."
  (with-temp-buffer
    (insert "x")
    (let ((overlay (make-overlay 1 2))
          (drawn nil))
      (cl-letf (((symbol-function 'heks/fold-indicator-fringe-bitmap)
                 (lambda (kind &optional _window) (push kind drawn) kind))
                ((symbol-function 'heks/fold-indicator-fringe)
                 (lambda () 'left-fringe)))
        (dolist (case '((treesit-fold-indicators-fr-plus . closed)
                        (treesit-fold-indicators-fr-minus-tail . open)
                        (treesit-fold-indicators-fr-center . guide)
                        (treesit-fold-indicators-fr-end-left . end)))
          (let* ((string (heks/fold-indicator-tree-sitter
                          nil overlay (car case)))
                 (display (get-text-property 0 'display string)))
            (should (eq (car drawn) (cdr case)))
            (should (equal (nth 0 display) 'left-fringe))
            (should (eq (nth 1 display) (cdr case)))
            (should (eq (nth 2 display) 'treesit-fold-fringe-face))))
        ;; A folded block shows the line it starts on and nothing else.
        (should-not (heks/fold-indicator-tree-sitter
                     t overlay 'treesit-fold-indicators-fr-center))
        (should (heks/fold-indicator-tree-sitter
                 t overlay 'treesit-fold-indicators-fr-plus))
        ;; A drawing that is not the package's own is left alone.
        (should-not (heks/fold-indicator-tree-sitter
                     nil overlay 'some-other-drawing))))))

;;
;; ====== A definition, whichever way it is found ======
;;

(ert-deftest heks/xref/the-chaining-backend-is-a-servers-buffers ()
  "The backend that falls back is in the hook only while a server manages.

It is added to the buffer's own value of `xref-backend-functions' -- where
the entry `eglot--managed-mode' put is -- so it can come before it; a
buffer no server manages is left with the backends it had, which is the
whole point of not putting it in the global hook."
  (let ((managed nil))
    (with-temp-buffer
      (cl-letf (((symbol-function 'eglot-managed-p)
                 (lambda (&optional _buffer) managed)))
        (heks/xref-install)
        (should-not (heks/xref-backend))
        (should-not (local-variable-p 'xref-backend-functions))
        (setq managed t)
        (heks/xref-install)
        (should (eq (heks/xref-backend) 'heks/xref))
        (should (local-variable-p 'xref-backend-functions))
        (should (eq (car xref-backend-functions) 'heks/xref-backend))
        ;; The server goes away and takes the entry with it.
        (setq managed nil)
        (heks/xref-install)
        (should-not (memq 'heks/xref-backend xref-backend-functions))))))

(ert-deftest heks/xref/the-global-backends-are-part-of-the-chain ()
  "A buffer's hook holds its own functions and a `t' for the global ones.

`add-hook' with a LOCAL argument makes `t' a member of the value, which is
how the global functions are run at that place in the list; the chain this
module asks is the same list with that marker expanded, so that the
server's entry and the configuration's are asked in one pass."
  (with-temp-buffer
    (add-hook 'xref-backend-functions #'ignore nil t)
    (should (memq t xref-backend-functions))
    (should (equal (heks/xref--backend-functions)
                   (append (list #'ignore)
                           (default-value 'xref-backend-functions))))))

(ert-deftest heks/xref/the-server-is-asked-first-and-the-others-after ()
  "The server's answer is the first one, and the other backends' the next.

A backend that has nothing to say says nil and the next one is asked, and
one that signals -- which is what Eglot's own methods do where the server
does not support the request -- is a backend with nothing to say rather
than an error."
  (let ((asked '()))
    (cl-letf (((symbol-function 'xref-backend-definitions)
               (lambda (backend identifier)
                 (push (cons backend identifier) asked)
                 (when (eq backend 'the-others) 'the-other-answer))))
      (should (eq (heks/xref--first #'xref-backend-definitions
                                    '(eglot the-others) "greet")
                  'the-other-answer))
      (should (equal (nreverse asked)
                     '((eglot . "greet") (the-others . "greet")))))
    (cl-letf (((symbol-function 'xref-backend-definitions)
               (lambda (backend _identifier)
                 (if (eq backend 'eglot)
                     (user-error "Server does not support Definition")
                   'the-other-answer))))
      (should (eq (heks/xref--first #'xref-backend-definitions
                                    '(eglot the-others) "greet")
                  'the-other-answer)))))

(ert-deftest heks/xref/the-name-is-read-by-the-buffers-own-tool ()
  "The name the fallbacks are given is a name, not the server's stand-in.

Eglot sets `xref-prompt-for-identifier' to nil in the buffers it manages,
so its reading of the name at point is usually a stand-in -- the server
is asked about the place point is at, not about a name -- and the
backends that follow the server are searches for a name.  The buffer's
own backend is asked for it, and the server's reading is what is left
where there is no other."
  (require 'eglot)
  (cl-letf (((symbol-function 'heks/xref--backends)
             (lambda () '(eglot heks/scheme)))
            ((symbol-function 'xref-backend-identifier-at-point)
             (lambda (backend)
               (if (eq backend 'eglot) "LSP identifier at point" "greet"))))
    (should (equal (heks/xref--identifier-at-point) "greet")))
  (cl-letf (((symbol-function 'heks/xref--backends)
             (lambda () '(eglot)))
            ((symbol-function 'xref-backend-identifier-at-point)
             (lambda (_backend) "LSP identifier at point")))
    (should (equal (heks/xref--identifier-at-point) "LSP identifier at point"))))

;;
;; ====== The things a document has, and a preview needs ======
;;

(ert-deftest heks/render/a-reference-link-is-the-link-it-names ()
  (let ((html (heks/markdown-to-html
               "A [link][docs] and another [one][].\n\n[docs]: https://example.com/d \"Docs\"\n[one]: https://example.com/one\n")))
    (should (string-match-p "<a href=\"https://example.com/d\">link</a>" html))
    (should (string-match-p "<a href=\"https://example.com/one\">one</a>" html))
    ;; The definition is not a paragraph of its own.
    (should-not (string-match-p "<p>\\[docs\\]" html))))

(ert-deftest heks/render/a-label-this-document-does-not-define-is-left-alone ()
  (let ((html (heks/markdown-to-html "A [link][nowhere].\n")))
    (should (string-match-p "\\[link\\]\\[nowhere\\]" html))))

(ert-deftest heks/render/a-footnote-is-answered-at-the-end ()
  (let ((html (heks/markdown-to-html
               "Text[^a] and more[^b].\n\n[^a]: The first note.\n[^b]: The second note.\n")))
    (should (string-match-p "<sup class=\"footnote-ref\"><a id=\"fnref-1\" href=\"#fn-1\">1</a></sup>" html))
    (should (string-match-p "<sup class=\"footnote-ref\"><a id=\"fnref-2\" href=\"#fn-2\">2</a></sup>" html))
    (should (string-match-p "<li id=\"fn-1\">The first note\\." html))
    (should (string-match-p "<li id=\"fn-2\">The second note\\." html))))

(ert-deftest heks/render/footnotes-are-numbered-in-the-order-they-are-read ()
  "The order of the notes is the order of the reading, not of the file."
  (let ((html (heks/markdown-to-html
               "Text[^second] and more[^first].\n\n[^first]: Written first.\n[^second]: Read first.\n")))
    (should (string-match-p "<li id=\"fn-1\">Read first\\." html))
    (should (string-match-p "<li id=\"fn-2\">Written first\\." html))))

(ert-deftest heks/render/a-callout-is-a-quote-that-says-what-it-is ()
  (let ((html (heks/markdown-to-html
               "> [!WARNING]\n> Mind the gap.\n")))
    (should (string-match-p "<div class=\"callout callout-warning\">" html))
    (should (string-match-p "class=\"callout-title\">Warning" html))
    (should (string-match-p "<p>Mind the gap\\.</p>" html)))
  ;; A quote that says nothing about itself is still a quote.
  (let ((html (heks/markdown-to-html "> Just a quote.\n")))
    (should (string-match-p "<blockquote>" html))
    (should-not (string-match-p "callout" html))))

(ert-deftest heks/render/a-formula-is-readable-without-a-network ()
  (should (equal (heks/render-math-text "E = mc^2") "E = mc²"))
  (should (equal (heks/render-math-text "\\alpha \\leq \\beta") "α ≤ β"))
  (should (equal (heks/render-math-text "x_0 + y_{12}") "x₀ + y₁₂"))
  (should (equal (heks/render-math-text "\\frac{a}{b}") "a/b"))
  (let ((html (heks/markdown-to-html "So $E = mc^2$ holds, and $$x_1$$ too.")))
    (should (string-match-p "<span class=\"math\">E = mc²</span>" html))
    (should (string-match-p "class=\"math math-display\">x₁</span>" html))))

(ert-deftest heks/render/an-emoji-is-written-as-its-shortcode ()
  (let ((html (heks/markdown-to-html "Ship it :rocket: and :no_such_emoji: too.")))
    (should (string-match-p "Ship it 🚀" html))
    ;; A name this does not know is left as it was written.
    (should (string-match-p ":no_such_emoji:" html))))

(ert-deftest heks/render/escaped-markup-is-text-and-not-markup ()
  (let ((html (heks/markdown-to-html "An \\*asterisk\\* and a \\_underscore\\_.")))
    (should (string-match-p "An \\*asterisk\\*" html))
    (should-not (string-match-p "<em>" html))))

(ert-deftest heks/render/a-highlighted-phrase-is-marked ()
  (should (string-match-p "<mark>this</mark>"
                          (heks/markdown-to-html "A ==this== phrase."))))

(ert-deftest heks/render/a-fence-says-what-language-it-is ()
  "A code block is labelled the way a documentation site labels one."
  (let ((html (heks/markdown-to-html "```elisp\n(setq x 1)\n```\n")))
    (should (string-match-p "<figure class=\"code-block\">" html))
    (should (string-match-p "<figcaption class=\"code-language\">elisp</figcaption>" html))
    (should (string-match-p "class=\"language-elisp\"" html)))
  ;; A fence with no language has no label to give.
  (let ((html (heks/markdown-to-html "```\nplain\n```\n")))
    (should-not (string-match-p "figcaption" html))))

(ert-deftest heks/render/the-section-point-is-in-is-the-one-a-preview-follows ()
  (with-temp-buffer
    (insert "# One\n\ntext\n\n## Two\n\nmore text\n")
    (setq buffer-file-name (expand-file-name "heks-ert-sync.md" temporary-file-directory))
    ;; The file name is what makes the buffer Markdown here, so the test
    ;; does not need the mode that a real visit would give it.
    (goto-char (point-max))
    (should (equal (heks/preview--section-heading) "Two"))
    (goto-char (point-min))
    (forward-line 2)
    (should (equal (heks/preview--section-heading) "One")))
  ;; An Org note says it with asterisks, and says the same thing.
  (with-temp-buffer
    (insert "* One\n\ntext\n\n** Two\n\nmore\n")
    (org-mode)
    (goto-char (point-max))
    (should (equal (heks/preview--section-heading) "Two"))))

(ert-deftest heks/render/a-buffer-with-no-heading-has-no-section-to-follow ()
  (with-temp-buffer
    (insert "just a paragraph\n")
    (setq buffer-file-name (expand-file-name "heks-ert-sync.md" temporary-file-directory))
    (goto-char (point-max))
    (should-not (heks/preview--section-heading))))

;;
;; ====== sift, and the package that is its editor side ======
;;
;; What talks to sift -- the Flymake backend, the formatting, the fixes, the
;; explanation of a rule -- is the `sift' package, and `modules/sift.el' is
;; what this configuration says to it.  So the tests here are of this
;; configuration's own half: which mode is which dialect, which dialects are
;; formatted, the copy the drift backend hands the formatter, and what a buffer
;; is set up with.  What the package makes of an answer is the package's to
;; test, against the same executable; the tests below that need it say so and
;; are skipped where it is not there, because a machine with no sift is not a
;; machine where this configuration is broken -- it is a machine where a Scheme
;; buffer falls back to the checkers of `guile.el'.
;;

(defconst heks-ert--sift-sources
  (list (expand-file-name "elpaca/builds/sift" user-emacs-directory)
        (expand-file-name "Hacking/sift/emacs" (expand-file-name "~")))
  "Where the sift package is found when this suite runs in a bare Emacs.

The packages are not installed here (see the commentary at the top of this
file), so the suite loads the one this configuration is developed against from
the checkout, and from Elpaca's builds where there is one.  A machine with
neither skips the tests that need it rather than failing them.")

(defun heks-ert--load-sift ()
  "Load the sift package and point it at the program.

Return non-nil when the package is there, which is what the tests below ask
before they run: the package is a program's editor side, and half of what is
tested here is what the program answers."
  (or (require 'sift nil t)
      (seq-some (lambda (directory)
                  (let ((file (expand-file-name "sift.el" directory)))
                    (and (file-exists-p file) (load file nil t))))
                heks-ert--sift-sources))
  (when (fboundp 'sift-flymake)
    (setq sift-executable (heks/sift-program-path))
    t))

(defun heks-ert--sift-await (start)
  "Run START, which starts one of the asynchronous backends, and answer.

START is called with the report function Flymake would give it, and the
process it returns is waited on the way Flymake waits rather than by calling
the code it would have called.  Both backends hand back the process they
started: the package's own, and the drift report's."
  (let* ((reported 'nothing)
         (process (funcall start (lambda (report &rest _arguments)
                                   (setq reported report)))))
    (let ((tries 0))
      (while (and (processp process) (process-live-p process) (< tries 400))
        (accept-process-output nil 0.05)
        (setq tries (1+ tries))))
    (accept-process-output nil 0.2)
    reported))

(ert-deftest heks/sift/the-copy-the-formatter-sees-is-named-for-its-dialect ()
  "The file `sift format' is handed is read as the Lisp the buffer is.

The drift report formats a copy of the buffer rather than the buffer, and a
copy called `something` would be a file sift has to be told the dialect of
twice -- once in the arguments and once in the name.  The suffix is the
dialect, so the two cannot disagree about the same file."
  (skip-unless (heks-ert--load-sift))
  (dolist (case '((scheme-mode . ".scm")
                  (emacs-lisp-mode . ".el")
                  (lisp-mode . ".lisp")))
    ;; A mode whose library is not part of this Emacs is one this buffer
    ;; cannot be put in, and the answer for it is not something to read.
    (when (fboundp (car case))
      (with-temp-buffer
        (funcall (car case))
        (should (equal (heks/sift-suffix) (cdr case)))))))

(ert-deftest heks/sift/the-dialect-is-read-from-the-major-mode ()
  "sift is told which Lisp it is, and the mode is what says so."
  (skip-unless (heks-ert--load-sift))
  (dolist (case '((scheme-mode . "scheme")
                  (scheme-ts-mode . "scheme")
                  (emacs-lisp-mode . "elisp")
                  (lisp-mode . "cl")))
    ;; A mode whose library is not part of this Emacs -- `scheme-ts-mode' is
    ;; a package here -- is one this buffer cannot be put in, and the
    ;; answer for it is not something this test can read.
    (when (fboundp (car case))
      (with-temp-buffer
        (funcall (car case))
        (should (equal (heks/sift-dialect) (cdr case))))))
  (with-temp-buffer
    (fundamental-mode)
    (should-not (heks/sift-dialect))))

(ert-deftest heks/sift/emacs-lisp-is-checked-and-not-formatted ()
  "The three dialects are checked, and only Scheme is formatted by default.

Formatting Emacs Lisp with sift is a decision a person makes by adding the
dialect to `heks/sift-format-dialects'; it is not one this configuration
makes for them, since sift's idea of how an Elisp file is laid out is its
own.  What the checker does in all three is the same, and that is on by
default."
  (skip-unless (heks-ert--load-sift))
  (skip-unless (heks/sift-available-p))
  (with-temp-buffer
    (emacs-lisp-mode)
    (should (heks/sift-lint-applies-p))
    (should-not (heks/sift-formats-p)))
  (let ((heks/sift-format-dialects '("scheme" "elisp")))
    (with-temp-buffer
      (emacs-lisp-mode)
      (should (heks/sift-formats-p)))))

(ert-deftest heks/sift/a-buffer-is-set-up-with-the-mode-and-both-reports ()
  "What `heks/sift-setup' puts in a Scheme buffer, and with what.

`sift-mode' is the package's and it is what the keys come from; the findings
are the package's backend, the drift is this configuration's, and the
before-save hook is this module's rather than the mode's -- because the
dialects sift formats are `heks/sift-format-dialects'.  A buffer that has one
of those and not the others has half of sift."
  (skip-unless (heks-ert--load-sift))
  (skip-unless (heks/sift-available-p))
  (with-temp-buffer
    (scheme-mode)
    ;; Flymake is started by the setup, and a check started here would be a
    ;; process the test does not wait for.
    (setq-local flymake-start-on-flymake-mode nil)
    (heks/sift-setup)
    (should sift-mode)
    (should (memq 'sift-flymake flymake-diagnostic-functions))
    (should (memq 'heks/sift-drift-backend flymake-diagnostic-functions))
    (should (memq 'heks/sift--format-before-save before-save-hook))
    ;; The mode adds a before-save hook of its own, which formats whichever
    ;; Lisp it is on in; it is taken back out so that the dialects this
    ;; configuration formats are the only ones formatted.
    (should-not (memq 'sift--format-before-save before-save-hook))
    (should flymake-mode)))

(ert-deftest heks/sift/the-keys-are-the-scheme-s-own ()
  "`sift-mode' is on, and its map says what this configuration says.

The package's `C-c s' prefix is the one thing of it that could not be used:
`C-c s' is the snippets topic here.  So the prefix is taken out of the map
and its commands are bound to the letters the scheme already promises, which
is what makes the mode's keys the same keys in every Lisp."
  (skip-unless (heks-ert--load-sift))
  (should (keymapp sift-mode-map))
  ;; The package's prefix, and with it the ten keys under it, is gone: the
  ;; map has no binding of its own for `C-c s', and `C-c s f' -- which
  ;; `lookup-key' answers with the length of the prefix it walked, now that
  ;; nothing is under it -- is not a command.
  (should-not (lookup-key sift-mode-map (kbd "C-c s")))
  (should-not (commandp (lookup-key sift-mode-map (kbd "C-c s f"))))
  ;; …and the three actions have the letters of the scheme.
  (should (eq (lookup-key sift-mode-map (kbd "C-c g a")) #'sift-fix-at-point))
  (should (eq (lookup-key sift-mode-map (kbd "C-c g A")) #'sift-fix-buffer))
  (should (eq (lookup-key sift-mode-map (kbd "C-c g H")) #'sift-explain-at-point))
  ;; Formatting is not bound here: `C-c i f' is the configuration's format
  ;; key, and `C-c g f' is the Scheme buffer's, with its fallback to
  ;; indentation where sift is not installed.
  (should-not (lookup-key sift-mode-map (kbd "C-c g f"))))

(ert-deftest heks/sift/the-mode-s-keys-answer-in-every-lisp ()
  "The three keys are sift's mode rather than a Scheme buffer's.

That is the point of binding them there: the same letters in a Scheme file,
an Emacs Lisp file and a Common Lisp file, rather than in one of the three."
  (skip-unless (heks-ert--load-sift))
  (skip-unless (heks/sift-available-p))
  (dolist (mode '(scheme-mode emacs-lisp-mode lisp-mode))
    (when (fboundp mode)
      (with-temp-buffer
        (funcall mode)
        (setq-local flymake-start-on-flymake-mode nil)
        (heks/sift-setup)
        (should (eq (key-binding (kbd "C-c g a")) #'sift-fix-at-point))
        (should (eq (key-binding (kbd "C-c g A")) #'sift-fix-buffer))
        (should (eq (key-binding (kbd "C-c g H")) #'sift-explain-at-point))))))

(ert-deftest heks/sift/eglot-is-told-that-sift-serves-the-lisps ()
  "The three Lisps have one language server here, and it is sift's.

`sift lsp' answers with the findings of `sift lint' and with sift's own
fixes as code actions, so what Eglot is told is the same program the Flymake
backend runs.  The contact is the package's, which is why the entry names it
rather than carrying a copy of the command."
  (require 'eglot)
  (let ((entry (seq-find (lambda (entry)
                           (member 'emacs-lisp-mode
                                   (if (listp (car entry)) (car entry) (list (car entry)))))
                         eglot-server-programs)))
    (should entry)
    (should (equal (sort (copy-sequence (car entry)) #'string<)
                   (sort (copy-sequence heks/sift-modes) #'string<)))
    (should (eq (cdr entry) #'sift-eglot-contact))
    (should (member 'scheme-ts-mode (car entry)))
    (should (member 'lisp-data-mode (car entry)))))

(ert-deftest heks/sift/a-server-that-is-sift-is-recognised ()
  "Which server a buffer has is read from the command it was started with.

That is the one thing about a connection Eglot does not make up: the
process behind it, and the program that process is.  A server that is
something else, and a buffer with no server at all, are not sift."
  (skip-unless (heks-ert--load-sift))
  (skip-unless (heks/sift-available-p))
  (require 'eglot)
  (let ((sift-process (make-process :name "heks-ert-sift-lsp"
                                    :command (list (heks/sift-program-path) "lsp")
                                    :noquery t))
        (other-process (make-process :name "heks-ert-other-lsp"
                                     :command '("sleep" "30")
                                     :noquery t)))
    (unwind-protect
        (cl-letf (((symbol-function 'eglot-managed-p) (lambda (&optional _) t)))
          (cl-letf (((symbol-function 'eglot-current-server)
                     (lambda (&optional _) (eglot-lsp-server :process sift-process))))
            (should (heks/sift-eglot-p)))
          (cl-letf (((symbol-function 'eglot-current-server)
                     (lambda (&optional _) (eglot-lsp-server :process other-process))))
            (should-not (heks/sift-eglot-p)))
          (cl-letf (((symbol-function 'eglot-current-server) (lambda (&optional _) nil)))
            (should-not (heks/sift-eglot-p))))
      (delete-process sift-process)
      (delete-process other-process))))

(ert-deftest heks/sift/the-server-takes-over-what-the-backend-was-reporting ()
  "One finding, one note: the backend steps aside for the server, and back.

`sift lsp' publishes the findings of `sift lint', which is what
`sift-flymake' gets from the same program; a buffer with both says
everything twice.  The drift report is left alone, because the server sends
lint findings and not formatting ones."
  (skip-unless (heks-ert--load-sift))
  (with-temp-buffer
    (add-hook 'flymake-diagnostic-functions #'sift-flymake nil t)
    (add-hook 'flymake-diagnostic-functions #'heks/sift-drift-backend nil t)
    (cl-letf (((symbol-function 'heks/sift-eglot-p) (lambda () t)))
      (heks/sift--eglot-stand-aside))
    (should-not (memq 'sift-flymake flymake-diagnostic-functions))
    (should (memq 'heks/sift-drift-backend flymake-diagnostic-functions))
    ;; A server that is not sift says nothing about sift's findings, so the
    ;; backend stays where it was.
    (add-hook 'flymake-diagnostic-functions #'sift-flymake nil t)
    (cl-letf (((symbol-function 'heks/sift-eglot-p) (lambda () nil)))
      (heks/sift--eglot-stand-aside))
    (should (memq 'sift-flymake flymake-diagnostic-functions))))

(ert-deftest heks/sift/the-lint-backend-reports-what-the-program-found ()
  "The package's backend, and the rule's name where the keys read it."
  (skip-unless (heks-ert--load-sift))
  (skip-unless (heks/sift-available-p))
  (with-temp-buffer
    (setq buffer-file-name (expand-file-name "heks-ert-sift.scm"
                                             temporary-file-directory))
    (insert "(define (f x)\n  (if x 1))\n")
    (scheme-mode)
    (let ((diagnostics (heks-ert--sift-await #'sift-flymake)))
      (should (listp diagnostics))
      (should (seq-some (lambda (diagnostic)
                          (equal (plist-get (flymake-diagnostic-data diagnostic) :checker)
                                 'if-without-else))
                        diagnostics))
      (should (seq-every-p (lambda (diagnostic)
                             (equal (line-number-at-pos (flymake-diagnostic-beg diagnostic))
                                    2))
                           (seq-filter (lambda (diagnostic)
                                         (string-match-p "if-without-else"
                                                         (flymake-diagnostic-text diagnostic)))
                                       diagnostics))))))

(ert-deftest heks/sift/the-drift-backend-reports-the-lines-that-would-change ()
  "The lines `sift format' would rewrite, reported and not applied."
  (skip-unless (heks-ert--load-sift))
  (skip-unless (heks/sift-available-p))
  (with-temp-buffer
    (setq buffer-file-name (expand-file-name "heks-ert-drift.scm"
                                             temporary-file-directory))
    ;; Three spaces where sift writes two, which is the drift a pipeline
    ;; fails on; nothing is written, so the buffer has to be untouched after.
    (insert "(define (f x)\n   x)\n")
    (scheme-mode)
    (let ((source (buffer-substring-no-properties (point-min) (point-max)))
          (reported (heks-ert--sift-await #'heks/sift-drift-backend)))
      (should reported)
      (should (equal (line-number-at-pos (flymake-diagnostic-beg (car reported))) 2))
      (should (string-match-p "reformat" (flymake-diagnostic-text (car reported))))
      (should (equal (buffer-substring-no-properties (point-min) (point-max))
                     source)))))

(ert-deftest heks/sift/formatting-replaces-the-buffer-and-nothing-else ()
  "Formatting is the package's command, and it writes no file."
  (skip-unless (heks-ert--load-sift))
  (skip-unless (heks/sift-available-p))
  (with-temp-buffer
    (setq buffer-file-name (expand-file-name "heks-ert-format.scm"
                                             temporary-file-directory))
    (insert "(define (f x)\n   (+ x 1))\n")
    (scheme-mode)
    (sift-format-buffer)
    (should (equal (buffer-substring-no-properties (point-min) (point-max))
                   "(define (f x)\n  (+ x 1))\n"))
    ;; Nothing was written: the answer replaced the text, and a buffer that
    ;; is visiting a file it never saved is still that.
    (should-not (file-exists-p buffer-file-name))))

(ert-deftest heks/sift/a-file-that-does-not-parse-is-said-so ()
  "A formatter that quietly did nothing would teach a person it worked."
  (skip-unless (heks-ert--load-sift))
  (skip-unless (heks/sift-available-p))
  (with-temp-buffer
    (insert "(define (f x)\n   (+ x 1)\n")
    (scheme-mode)
    (should-error (sift-format-buffer) :type 'user-error)))

(ert-deftest heks/sift/a-fix-changes-the-rule-it-was-asked-for ()
  (skip-unless (heks-ert--load-sift))
  (skip-unless (heks/sift-available-p))
  (with-temp-buffer
    (insert "(define (f x)\n   (if x 1))\n")
    (scheme-mode)
    (let ((fixed (sift--fix-string
                  (buffer-substring-no-properties (point-min) (point-max))
                  '(if-without-else))))
      ;; The habit is fixed -- `if' with no else becomes `when' -- and the
      ;; indentation, which is another finding, is left as it was.
      (should (string-match-p "(when x 1)" fixed))
      (should (string-match-p "^   (when" fixed)))))

;;
;; ====== The page an OpenAPI specification becomes ======
;;

(defconst heks-ert--spec
  (concat
   "{\"openapi\": \"3.0.3\","
   "\"info\": {\"title\": \"Pets\", \"version\": \"1.0.0\"},"
   "\"tags\": [{\"name\": \"pets\", \"description\": \"Everything the store keeps.\","
   " \"externalDocs\": {\"url\": \"https://example.com/guide\", \"description\": \"The guide\"}}],"
   "\"externalDocs\": {\"url\": \"https://example.com/api\", \"description\": \"The API docs\"},"
   "\"paths\": {\"/pets\": {\"get\": {\"tags\": [\"pets\"], \"summary\": \"List them\","
   " \"responses\": {\"200\": {\"description\": \"The pets\", \"content\":"
   " {\"application/json\": {\"schema\": {\"$ref\": \"#/components/schemas/Pet\"},"
   " \"example\": [{\"name\": \"Rex\", \"id\": 42}]}}}}}}},"
   "\"components\": {"
   "\"securitySchemes\": {\"key\": {\"type\": \"apiKey\", \"name\": \"X-Key\","
   " \"in\": \"header\", \"description\": \"The caller's key.\"}},"
   "\"schemas\": {\"Pet\": {\"type\": \"object\", \"description\": \"A pet.\","
   " \"required\": [\"name\"],"
   " \"properties\": {\"id\": {\"type\": \"integer\", \"format\": \"int64\", \"example\": 42},"
   " \"name\": {\"type\": \"string\", \"description\": \"Its name.\"},"
   " \"status\": {\"type\": \"string\", \"enum\": [\"available\", \"sold\"],"
   " \"default\": \"available\"},"
   " \"kind\": {\"oneOf\": [{\"type\": \"string\"}, {\"type\": \"integer\"}]}}}}}}")
  "A specification written to be small and to have everything once.")

(defmacro heks-ert--with-spec (&rest body)
  "Run BODY in a buffer visiting `heks-ert--spec' as JSON."
  (declare (indent 0))
  `(with-temp-buffer
     (setq buffer-file-name (expand-file-name "heks-ert-spec.json" temporary-file-directory))
     (insert heks-ert--spec)
     ,@body))

(ert-deftest heks/openapi/a-schema-says-what-a-value-of-it-looks-like ()
  (heks-ert--with-spec
    (let* ((spec (heks/openapi-parse))
           (schemas (heks/openapi-get (heks/openapi-get spec "components") "schemas"))
           (pet (gethash "Pet" schemas))
           (property (lambda (name)
                       (heks/openapi--schema-html
                        spec (gethash name (heks/openapi-get pet "properties"))))))
      (should (string-match-p "<code>integer</code> (int64) (example: <code>42</code>)"
                              (funcall property "id")))
      (should (string-match-p "one of <code>available</code>, <code>sold</code>"
                              (funcall property "status")))
      (should (string-match-p "(default: <code>available</code>)"
                              (funcall property "status")))
      (should (string-match-p "<code>one of</code> <code>string</code>, <code>integer</code>"
                              (funcall property "kind"))))))

(ert-deftest heks/openapi/an-object-is-a-table-of-what-it-holds ()
  (heks-ert--with-spec
    (let* ((spec (heks/openapi-parse))
           (pet (gethash "Pet" (heks/openapi-get
                                (heks/openapi-get spec "components") "schemas")))
           (html (heks/openapi--properties-html spec pet)))
      (should (string-match-p "<th>Property</th><th>Type</th><th>Required</th>" html))
      (should (string-match-p "<td><code>name</code></td>.*<td>yes</td>.*<td>Its name\\.</td>" html))
      (should (string-match-p "<td><code>id</code></td>.*<td></td>" html)))))

(ert-deftest heks/openapi/an-example-is-the-json-it-is ()
  (should (equal (heks/openapi--json :false)
                 "false"))
  (heks-ert--with-spec
    (let* ((spec (heks/openapi-parse))
           (pet (gethash "Pet" (heks/openapi-get
                                (heks/openapi-get spec "components") "schemas"))))
      (should (equal (heks/openapi--json pet)
                     (concat "{\n  \"description\": \"A pet.\",\n  \"properties\": {\n    \"id\": {\n"
                             "      \"example\": 42,\n      \"format\": \"int64\",\n"
                             "      \"type\": \"integer\"\n    },\n"
                             "    \"kind\": {\n      \"oneOf\": [\n        {\n"
                             "          \"type\": \"string\"\n        },\n        {\n"
                             "          \"type\": \"integer\"\n        }\n      ]\n    },\n"
                             "    \"name\": {\n      \"description\": \"Its name.\",\n"
                             "      \"type\": \"string\"\n    },\n"
                             "    \"status\": {\n      \"default\": \"available\",\n"
                             "      \"enum\": [\n        \"available\",\n        \"sold\"\n      ],\n"
                             "      \"type\": \"string\"\n    }\n  },\n"
                             "  \"required\": [\n    \"name\"\n  ],\n"
                             "  \"type\": \"object\"\n}"))))))

(ert-deftest heks/openapi/the-page-says-what-there-is-before-what-there-is ()
  (heks-ert--with-spec
    (let ((html (heks/openapi-html)))
      ;; How much there is, where to read more, and who may call.
      (should (string-match-p "<p class=\"headline\">1 operation · 1 tag" html))
      (should (string-match-p "href=\"https://example.com/api\"" html))
      (should (string-match-p "<h2>Authentication</h2>" html))
      (should (string-match-p "<td>apiKey</td>" html))
      ;; What the tag is for, and the guide it comes with.
      (should (string-match-p "<p class=\"tag-description\">Everything the store keeps\\.</p>" html))
      (should (string-match-p "href=\"https://example.com/guide\"" html))
      ;; The operation, and the example of what it answers.
      (should (string-match-p "<h3 id=\"get-/pets\">" html))
      (should (string-match-p "class=\"example\"" html))
      (should (string-match-p "\"name\": \"Rex\"" html))
      ;; And the schemas, as the tables they are.
      (should (string-match-p "<h2>Schemas</h2>" html))
      (should (string-match-p "table class=\"properties\"" html)))))

(ert-deftest heks/openapi/a-specification-that-cannot-be-read-says-nothing-it-does-not-know ()
  (with-temp-buffer
    (setq buffer-file-name (expand-file-name "heks-ert-spec.json" temporary-file-directory))
    (insert "{\"openapi\": ")
    (let ((html (heks/openapi-html)))
      (should (string-match-p "<pre class=\"plain\">" html))
      (should-not (string-match-p "<h1>" html)))))

(ert-deftest heks/openapi/the-outline-folds-and-holds-the-parts-of-an-operation ()
  (heks-ert--with-spec
    (let ((org (heks/openapi-org (heks/openapi-parse) "https://api.example.com/")))
      (should (string-match-p "^#\\+TITLE: Pets$" org))
      (should (string-match-p "^\\* pets$" org))
      (should (string-match-p "^\\*\\* GET /pets — List them$" org))
      (should (string-match-p "^\\*\\*\\* Responses$" org))
      (should (string-match-p "^\\*\\*\\*\\* 200 — The pets$" org))
      ;; The example is a block of code, and so is the request.
      (should (string-match-p "#\\+begin_src json\n\\[\n  {" org))
      (should (string-match-p "curl -X GET 'https://api.example.com/pets'" org))
      ;; A named schema is a link to the section that describes it.
      (should (string-match-p "\\[\\[#schema-Pet\\]\\[Pet\\]\\]" org))
      (should (string-match-p "^:CUSTOM_ID: schema-Pet$" org))
      ;; A property of an object is a row, and the example is made of them.
      (should (string-match-p "| =name= .* | yes |" org))
      (should (string-match-p "\"status\": \"available\"" org)))))

(ert-deftest heks/openapi/a-description-is-markdown-and-cannot-break-the-outline ()
  (should (equal (heks/openapi--org-markdown "Has `code` and **bold**.")
                 "Has =code= and *bold*.\n\n"))
  (let ((text (heks/openapi--org-markdown "# Big\n\ntext\n\n```json\n{}\n```")))
    (should-not (string-match-p "^\\* " text))
    (should (string-match-p "^\\*Big\\*$" text))
    (should (string-match-p "#\\+begin_src json" text))))

(defconst heks-ert--fixtures
  (expand-file-name "fixtures/" (file-name-directory (file-truename load-file-name)))
  "The directory of the documents the tests read.")

(let ((build (expand-file-name "yaml" "~/.emacs.d/elpaca/builds/")))
  (when (file-directory-p build)
    (add-to-list 'load-path build)))

(defun heks-ert--orders-org ()
  "Return the Org outline of the YAML fixture `openapi-orders.yaml'."
  (with-temp-buffer
    (insert-file-contents (expand-file-name "openapi-orders.yaml" heks-ert--fixtures))
    (setq buffer-file-name (expand-file-name "openapi-orders.yaml" heks-ert--fixtures))
    (heks/openapi-org (heks/openapi-parse) "https://x.test")))

(ert-deftest heks/openapi/the-tags-come-in-the-order-the-document-declares ()
  (skip-unless (require 'yaml nil t))
  (let ((org (heks-ert--orders-org)))
    (should (< (string-match "^\\* zeta$" org) (string-match "^\\* alpha$" org)))))

(ert-deftest heks/openapi/every-named-example-is-shown-and-the-first-feeds-curl ()
  (skip-unless (require 'yaml nil t))
  (let ((org (heks-ert--orders-org)))
    (should (string-match-p "^Example big:$" org))
    (should (string-match-p "^Example small — A small one:$" org))
    (should (string-match-p "-d '{\n  \"qty\": 100" org))))

(ert-deftest heks/openapi/an-object-that-extends-another-holds-both-sets-of-properties ()
  (skip-unless (require 'yaml nil t))
  (let ((org (heks-ert--orders-org)))
    (should (string-match-p "^\\*\\* Order\n[^*]*| =sku= | =string= | yes |" org))
    (should (string-match-p "| =id= | =string= (read only) |" org))
    (should (string-match-p "| =qty= | =integer= (nullable) |" org))
    (should (string-match-p "| =meta= | map of =string= |" org))))

(ert-deftest heks/openapi/security-is-said-where-it-differs-from-the-document ()
  (skip-unless (require 'yaml nil t))
  (let ((org (heks-ert--orders-org)))
    ;; The default is in the overview; an operation that writes `[]' is public.
    (should (string-match-p "^- Security :: =bearer=$" org))
    (should (string-match-p "^Security: none$" org)))
  (should (equal (heks/openapi--security-text
                  (list (let ((table (make-hash-table :test #'equal)))
                          (puthash "oauth" '("read" "write") table)
                          (puthash "key" nil table)
                          table)))
                 "=key= and =oauth= (read, write)")))

(ert-deftest heks/openapi/a-response-header-is-a-row ()
  (skip-unless (require 'yaml nil t))
  (should (string-match-p "| =Location= | =string= | Where it is |"
                          (heks-ert--orders-org))))

(ert-deftest heks/openapi/the-source-is-found-from-the-outline ()
  (skip-unless (require 'yaml nil t))
  (let ((source (find-file-noselect (expand-file-name "openapi-orders.yaml" heks-ert--fixtures)))
        preview)
    (unwind-protect
        (progn
          (setq preview (heks/openapi-preview--update source))
          (with-current-buffer preview
            (heks/openapi-preview-levels 0)
            (goto-char (point-min))
            (search-forward "** POST /orders")
            (save-window-excursion
              (heks/openapi-preview-goto-source)
              (should (eq (current-buffer) source))
              (should (looking-at "    post:")))
            (goto-char (point-min))
            (search-forward "** Address")
            (save-window-excursion
              (heks/openapi-preview-goto-source)
              (should (looking-at "    Address:")))))
      (when (buffer-live-p preview) (kill-buffer preview))
      (kill-buffer source))))

(defmacro heks-ert--with-spec-text (text &rest body)
  "Run BODY in a buffer visiting TEXT as JSON."
  (declare (indent 1))
  `(with-temp-buffer
     (setq buffer-file-name (expand-file-name "heks-ert-try.json" temporary-file-directory))
     (insert ,text)
     ,@body))

(defconst heks-ert--try-spec
  (concat
   "{\"openapi\":\"3.0.3\",\"info\":{\"title\":\"T\",\"version\":\"1\"},"
   "\"servers\":[{\"url\":\"https://{env}.example.com/v1\","
   "\"variables\":{\"env\":{\"default\":\"api\"}}}],"
   "\"security\":[{\"key\":[]}],"
   "\"paths\":{\"/pets/{id}\":{\"post\":{"
   "\"parameters\":[{\"name\":\"id\",\"in\":\"path\",\"required\":true,\"schema\":{\"type\":\"string\"}},"
   "{\"name\":\"tag\",\"in\":\"query\",\"schema\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}},"
   "{\"name\":\"q\",\"in\":\"query\",\"schema\":{\"type\":\"string\"}},"
   "{\"name\":\"X-Trace\",\"in\":\"header\",\"schema\":{\"type\":\"string\"}}],"
   "\"responses\":{\"200\":{\"description\":\"ok\"}}},"
   "\"get\":{\"security\":[],\"responses\":{\"200\":{\"description\":\"ok\"}}}}},"
   "\"components\":{\"securitySchemes\":{\"key\":{\"type\":\"apiKey\",\"in\":\"query\",\"name\":\"api_key\"},"
   "\"basic\":{\"type\":\"http\",\"scheme\":\"basic\"},"
   "\"tok\":{\"type\":\"http\",\"scheme\":\"bearer\"}}}}")
  "A specification with one operation of each kind of parameter.")

(defun heks-ert--try (method &rest args)
  "Build the request of METHOD on /pets/{id} of `heks-ert--try-spec' with ARGS."
  (heks-ert--with-spec-text heks-ert--try-spec
    (let* ((spec (heks/openapi-parse))
           (operation (heks/openapi--find-operation spec "/pets/{id}" method)))
      (apply #'heks/openapi-build-request spec operation args))))

(ert-deftest heks/openapi/a-request-is-built-from-the-values-given ()
  (let ((request (heks-ert--try
                  "post" :base "https://x.test/v1/"
                  :values '((("path" . "id") . "a b") (("query" . "tag") . "x, y")
                            (("query" . "q") . "") (("header" . "X-Trace") . "t1"))
                  :body "{}" :media-type "application/json"
                  :credentials '(("key" . "SECRET")))))
    (should (equal (plist-get request :method) "POST"))
    ;; The path is escaped, an array is one pair per item, an empty value is
    ;; left out, and the api key goes where the scheme says.
    (should (equal (plist-get request :url)
                   "https://x.test/v1/pets/a%20b?tag=x&tag=y&api_key=SECRET"))
    (should (equal (plist-get request :shown-url)
                   "https://x.test/v1/pets/a%20b?tag=x&tag=y&api_key=***"))
    (should (equal (cdr (assoc "X-Trace" (plist-get request :headers))) "t1"))
    (should (equal (cdr (assoc "Content-Type" (plist-get request :headers)))
                   "application/json"))
    (should (equal (plist-get request :body) "{}"))
    (should-not (string-match-p "SECRET" (heks/openapi--curl-of request)))))

(ert-deftest heks/openapi/a-path-without-its-value-is-not-sent ()
  (should-error (heks-ert--try "post" :base "https://x.test" :values nil)
                :type 'user-error))

(ert-deftest heks/openapi/an-operation-that-writes-no-security-sends-no-credential ()
  (let ((request (heks-ert--try "get" :base "https://x.test"
                                :values '((("path" . "id") . "1"))
                                :credentials '(("key" . "SECRET")))))
    (should-not (string-match-p "SECRET" (plist-get request :url)))))

(ert-deftest heks/openapi/credentials-are-applied-as-the-scheme-says ()
  (heks-ert--with-spec-text heks-ert--try-spec
    (let ((spec (heks/openapi-parse)))
      (should (equal (heks/openapi--credential-applied spec "tok" "T")
                     '(:header ("Authorization" . "Bearer T"))))
      (should (equal (heks/openapi--credential-applied spec "basic" "u:p")
                     '(:header ("Authorization" . "Basic dTpw")))))))

(ert-deftest heks/openapi/a-server-variable-is-at-its-default ()
  (heks-ert--with-spec-text heks-ert--try-spec
    (should (equal (heks/openapi--servers (heks/openapi-parse))
                   '("https://api.example.com/v1")))))

(ert-deftest heks/openapi/a-response-is-read-from-what-the-server-sent ()
  (let ((response (heks/openapi--parse-response
                   (concat "HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\n"
                           "X-Id: 7\r\n\r\n{\"a\":1}"))))
    (should (= (plist-get response :status) 404))
    (should (equal (plist-get response :reason) "Not Found"))
    (should (equal (cdr (assoc "X-Id" (plist-get response :headers))) "7"))
    (should (equal (plist-get response :body) "{\"a\":1}")))
  (should-not (heks/openapi--parse-response "not http")))

(ert-deftest heks/openapi/a-request-goes-over-the-wire-and-its-answer-is-shown ()
  (let* ((seen nil)
         (server (make-network-process
                  :name "heks-ert-http" :server t :host "127.0.0.1" :service t
                  :family 'ipv4 :noquery t
                  :filter (lambda (process input)
                            (setq seen (concat seen input))
                            (when (string-match-p "\r\n\r\n" seen)
                              (process-send-string
                               process (concat "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                                               "Content-Length: 7\r\nConnection: close\r\n\r\n{\"a\":1}"))
                              (delete-process process)))))
         (port (process-contact server :service))
         (request (list :method "GET" :url (format "http://127.0.0.1:%d/pets?q=1" port)
                        :shown-url "x" :headers '(("X-Trace" . "t1")) :secrets nil))
         (answer nil))
    (unwind-protect
        (progn
          (heks/openapi--send request (lambda (response) (setq answer response)))
          (let ((deadline (+ (float-time) 5)))
            (while (and (not answer) (< (float-time) deadline))
              (accept-process-output nil 0.1)))
          (should answer)
          (should (= (plist-get answer :status) 200))
          (should (equal (plist-get answer :body) "{\"a\":1}"))
          (should (string-match-p "GET /pets\\?q=1" seen))
          (should (string-match-p "X-Trace: t1" seen))
          (let ((org (heks/openapi--response-org "GET /pets" request answer)))
            (should (string-match-p "^\\* 200 OK" org))
            (should (string-match-p "#\\+begin_src json\n{\n +\"a\": 1\n}" org))))
      (delete-process server))))

(ert-deftest heks/openapi/executing-from-the-outline-shows-the-answer-in-its-own-buffer ()
  (let* ((server (make-network-process
                  :name "heks-ert-http2" :server t :host "127.0.0.1" :service t
                  :family 'ipv4 :noquery t
                  :filter (lambda (process _input)
                            (process-send-string
                             process "HTTP/1.1 201 Created\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
                            (delete-process process))))
         (port (process-contact server :service))
         (file (make-temp-file "heks-ert-exec" nil ".json"))
         (source (find-file-noselect file))
         (shown nil)
         preview)
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert (string-replace
                     "\"get\":{\"security\":[],"
                     (concat "\"get\":{\"security\":[],\"parameters\":[{\"name\":\"id\",\"in\":\"path\","
                             "\"required\":true,\"schema\":{\"type\":\"string\"}}],")
                     (replace-regexp-in-string "https://{env}.example.com/v1"
                                               (format "http://127.0.0.1:%d" port)
                                               heks-ert--try-spec t t)))
            (save-buffer))
          (setq preview (heks/openapi-preview--update source))
          (with-current-buffer preview
            (goto-char (point-min))
            (search-forward "GET /pets/{id}")
            (cl-letf (((symbol-function 'read-string) (lambda (_prompt &optional initial &rest _) (if (string-empty-p (or initial "")) "42" initial)))
                      ((symbol-function 'pop-to-buffer) (lambda (buffer &rest _) (setq shown buffer))))
              (heks/openapi-preview-execute)
              (let ((deadline (+ (float-time) 5)))
                (while (and (not shown) (< (float-time) deadline))
                  (accept-process-output nil 0.1)))))
          (should shown)
          (with-current-buffer shown
            (should (derived-mode-p 'heks/openapi-response-mode))
            (should (string-match-p "^\\* 201 Created" (buffer-string)))
            (should (string-match-p "^ok$" (buffer-string)))
            (should (string-match-p "curl -X GET '[^']*/pets/42'" (buffer-string)))))
      (delete-process server)
      (when (buffer-live-p shown) (kill-buffer shown))
      (when (buffer-live-p preview) (kill-buffer preview))
      (set-buffer-modified-p nil)
      (kill-buffer source)
      (delete-file file))))

(defun heks-ert--write-tree (directory files)
  "Write FILES, an alist of relative name to text, under DIRECTORY."
  (dolist (entry files)
    (let ((file (expand-file-name (car entry) directory)))
      (make-directory (file-name-directory file) t)
      (write-region (cdr entry) nil file nil 'silent))))

(defconst heks-ert--bundle-files
  '(("openapi.json" . "{\"openapi\":\"3.0.3\",\"info\":{\"title\":\"B\",\"version\":\"1\"},
 \"paths\":{
  \"/pets\":{\"get\":{\"parameters\":[{\"$ref\":\"common.json#/components/parameters/Limit\"}],
    \"responses\":{\"200\":{\"description\":\"ok\",\"content\":{\"application/json\":{\"schema\":{\"$ref\":\"schemas/pet.json\"}}}},
                  \"default\":{\"description\":\"no\",\"content\":{\"application/json\":{\"schema\":{\"$ref\":\"common.json#/components/schemas/Error\"}}}}}}},
  \"/owners\":{\"$ref\":\"paths/owners.json\"},
  \"/bad\":{\"get\":{\"responses\":{\"200\":{\"description\":\"x\",\"content\":{\"application/json\":{\"schema\":{\"$ref\":\"missing.json#/a\"}}}},
     \"201\":{\"description\":\"x\",\"content\":{\"application/json\":{\"schema\":{\"$ref\":\"https://evil.test/x.json\"}}}},
     \"202\":{\"description\":\"x\",\"content\":{\"application/json\":{\"schema\":{\"$ref\":\"/etc/passwd.json\"}}}}}}}},
 \"components\":{\"schemas\":{\"Error\":{\"type\":\"string\"}}}}")
    ("common.json" . "{\"components\":{\"schemas\":{
 \"Error\":{\"type\":\"object\",\"properties\":{\"code\":{\"type\":\"integer\"},\"cause\":{\"$ref\":\"#/components/schemas/Cause\"}}},
 \"Cause\":{\"type\":\"object\",\"properties\":{\"parent\":{\"$ref\":\"#/components/schemas/Cause\"}}}},
 \"parameters\":{\"Limit\":{\"name\":\"limit\",\"in\":\"query\",\"schema\":{\"type\":\"integer\"}}}}}")
    ("schemas/pet.json" . "{\"type\":\"object\",\"properties\":{\"owner\":{\"$ref\":\"../common.json#/components/schemas/Error\"}}}")
    ("paths/owners.json" . "{\"get\":{\"responses\":{\"200\":{\"description\":\"owners\"}}}}"))
  "A specification split over files, with every kind of reference in it.")

(defmacro heks-ert--with-bundle (&rest body)
  "Run BODY in a buffer visiting the `openapi.json' of `heks-ert--bundle-files'."
  (declare (indent 0))
  `(let ((dir (make-temp-file "heks-ert-bundle" t)))
     (unwind-protect
         (progn
           (heks-ert--write-tree dir heks-ert--bundle-files)
           (with-temp-buffer
             (setq buffer-file-name (expand-file-name "openapi.json" dir))
             (insert-file-contents buffer-file-name)
             ,@body))
       (delete-directory dir t))))

(ert-deftest heks/openapi/a-reference-to-another-file-is-followed-and-keeps-its-name ()
  (heks-ert--with-bundle
    (let* ((spec (heks/openapi-parse))
           (schemas (heks/openapi-get (heks/openapi-get spec "components") "schemas"))
           (ref (lambda (value) (heks/openapi-get value "$ref"))))
      ;; The document's own `Error' is not replaced by the other file's: the
      ;; moved one takes the next free name, and everything that meant it
      ;; follows.
      (should (equal (heks/openapi-get (gethash "Error" schemas) "type") "string"))
      (should (equal (funcall ref (heks/openapi-get
                                   (heks/openapi-get (gethash "Error-2" schemas) "properties")
                                   "cause"))
                     "#/components/schemas/Cause"))
      ;; A schema that holds itself is one entry that refers to itself.
      (should (equal (funcall ref (heks/openapi-get
                                   (heks/openapi-get (gethash "Cause" schemas) "properties")
                                   "parent"))
                     "#/components/schemas/Cause"))
      ;; A parameter is moved to where parameters live.
      (should (heks/openapi-get (heks/openapi-get (heks/openapi-get spec "components")
                                                  "parameters")
                                "Limit"))
      (let* ((operations (heks/openapi-operations spec))
             (listing (seq-find (lambda (o) (equal (plist-get o :path) "/pets")) operations))
             (pet (heks/openapi-get
                   (gethash "application/json"
                            (heks/openapi-get
                             (gethash "200" (heks/openapi-get (plist-get listing :operation) "responses"))
                             "content"))
                   "schema")))
        ;; A whole file is put where it was named, and what it names in turn
        ;; is the same moved schema, not a second copy.
        (should (equal (funcall ref (heks/openapi-get (heks/openapi-get pet "properties") "owner"))
                       "#/components/schemas/Error-2"))
        (should (equal (funcall ref (heks/openapi-get
                                     (gethash "application/json"
                                              (heks/openapi-get
                                               (gethash "default" (heks/openapi-get
                                                                   (plist-get listing :operation)
                                                                   "responses"))
                                               "content"))
                                     "schema"))
                       "#/components/schemas/Error-2")))
      ;; A path item written in another file is an operation of this one.
      (should (seq-find (lambda (o) (equal (plist-get o :path) "/owners"))
                        (heks/openapi-operations spec))))))

(ert-deftest heks/openapi/a-reference-this-may-not-follow-stays-and-is-reported ()
  (heks-ert--with-bundle
    (let* ((spec (heks/openapi-parse))
           (messages (mapcar #'caddr (heks/openapi-problems spec))))
      (dolist (reference '("missing.json#/a" "https://evil.test/x.json" "/etc/passwd.json"))
        (should (seq-some (lambda (message) (string-match-p (regexp-quote reference) message))
                          messages)))
      ;; And nothing that could be followed is reported.
      (should-not (seq-some (lambda (message) (string-match-p "common.json\\|pet.json\\|owners.json" message))
                            messages)))))

(ert-deftest heks/openapi/a-reference-is-only-followed-to-a-document ()
  (should (heks/openapi--external-ref-p "a/b.yaml#/x"))
  (should (heks/openapi--external-ref-p "../b.json"))
  (dolist (reference '("#/a" "http://x/y.json" "/etc/x.json" "~/x.json" "notes.txt" "x" nil))
    (should-not (heks/openapi--external-ref-p reference))))

(ert-deftest heks/openapi/the-outline-of-a-split-specification-is-whole ()
  (heks-ert--with-bundle
    (let ((org (heks/openapi-org (heks/openapi-parse) "https://x.test")))
      (should (string-match-p "^\\*\\* GET /owners$" org))
      (should (string-match-p "^\\*\\* Error-2$" org))
      (should (string-match-p "^\\*\\* Cause$" org)))))

(ert-deftest heks/openapi/an-object-inside-an-object-is-opened-in-the-table ()
  (heks-ert--with-spec-text
      (concat "{\"openapi\":\"3.0.3\",\"info\":{\"title\":\"N\",\"version\":\"1\"},\"paths\":{},"
              "\"components\":{\"schemas\":{"
              "\"Order\":{\"type\":\"object\",\"required\":[\"lines\"],\"properties\":{"
              "\"lines\":{\"type\":\"array\",\"items\":{\"$ref\":\"#/components/schemas/Line\"}},"
              "\"ship\":{\"type\":\"object\",\"required\":[\"city\"],\"properties\":{\"city\":{\"type\":\"string\"}}},"
              "\"self\":{\"$ref\":\"#/components/schemas/Order\"}}},"
              "\"Line\":{\"type\":\"object\",\"required\":[\"sku\"],\"properties\":{\"sku\":{\"type\":\"string\"}}}}}}")
    (let* ((spec (heks/openapi-parse))
           (order (gethash "Order" (heks/openapi-get (heks/openapi-get spec "components") "schemas")))
           (rows (heks/openapi--schema-rows spec order))
           (names (mapcar #'car rows)))
      ;; Objects are opened under their parent, arrays by what they hold.
      (should (equal (seq-take names 5)
                     '("lines" "lines[].sku" "self" "self.lines" "self.lines[].sku")))
      (should (member "ship.city" names))
      ;; Each level is as required as its own `required' says.
      (should (nth 2 (assoc "lines[].sku" rows)))
      (should (nth 2 (assoc "ship.city" rows)))
      (should-not (nth 2 (assoc "self" rows)))
      ;; A schema that holds itself stops at its second visit.
      (should-not (member "self.self.self" names)))))

(defconst heks-ert--hooks-spec
  (concat
   "{\"openapi\":\"3.1.0\",\"info\":{\"title\":\"H\",\"version\":\"1\"},"
   "\"webhooks\":{\"petAdded\":{\"post\":{\"summary\":\"A pet arrived\","
   "\"requestBody\":{\"content\":{\"application/json\":{\"schema\":{\"type\":\"object\","
   "\"properties\":{\"id\":{\"type\":\"integer\"}}}}}},"
   "\"responses\":{\"200\":{\"description\":\"Got it\"}}}}},"
   "\"paths\":{\"/subscribe\":{\"servers\":[{\"url\":\"https://hooks.example.com\"}],"
   "\"post\":{\"responses\":{\"201\":{\"description\":\"Subscribed\","
   "\"links\":{\"Unsub\":{\"operationId\":\"unsubscribe\",\"description\":\"Take it back\"}}}},"
   "\"callbacks\":{\"onEvent\":{\"{$request.body#/url}\":{\"post\":{\"description\":\"Sent per event.\","
   "\"requestBody\":{\"content\":{\"application/json\":{\"schema\":{\"type\":\"object\","
   "\"properties\":{\"event\":{\"type\":\"string\"}}}}}},"
   "\"responses\":{\"204\":{\"description\":\"Thanks\"}}}}}}}}}}")
  "A specification with a webhook, a callback, a link and a server on a path.")

(ert-deftest heks/openapi/a-webhook-a-callback-a-link-and-a-server-are-shown ()
  (heks-ert--with-spec-text heks-ert--hooks-spec
    (let* ((spec (heks/openapi-parse))
           (org (heks/openapi-org spec "https://main.test")))
      ;; A webhook has a name where a path would be, and no request to copy.
      (should (string-match-p "^\\* Webhooks$" org))
      (should (string-match-p "^\\*\\* POST petAdded — A pet arrived$" org))
      (should (string-match-p "^:WEBHOOK: t$" org))
      (should (string-match-p "^- Webhooks :: 1$" org))
      (should (equal (heks-ert--count "curl -X" org) 1))
      ;; A callback is what the API sends, and what it expects back.
      (should (string-match-p "^\\*\\*\\* Callbacks$" org))
      (should (string-match-p "^\\*\\*\\*\\* onEvent: POST {\\$request.body#/url}$" org))
      (should (string-match-p "Sent per event\\." org))
      (should (string-match-p "| =event= | =string= |" org))
      (should (string-match-p "- =204= :: Thanks" org))
      ;; A link says what can be called next.
      (should (string-match-p "| =Unsub= | =unsubscribe= | Take it back |" org))
      ;; The server written on a path item is where its examples point.
      (should (string-match-p "^Servers: =https://hooks.example.com=$" org))
      (should (string-match-p "curl -X POST 'https://hooks.example.com/subscribe'" org)))))

(ert-deftest heks/openapi/the-server-the-reader-chose-wins-over-the-one-on-the-path ()
  (heks-ert--with-spec-text heks-ert--hooks-spec
    (let ((org (let ((heks/openapi--server-chosen t))
                 (heks/openapi-org (heks/openapi-parse) "http://localhost:9"))))
      (should (string-match-p "curl -X POST 'http://localhost:9/subscribe'" org)))))

(ert-deftest heks/openapi/a-webhook-is-not-sent-and-is-found-in-the-source ()
  (let ((source (generate-new-buffer "hooks.json"))
        preview)
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq buffer-file-name (expand-file-name "hooks-ert.json" temporary-file-directory))
            (insert heks-ert--hooks-spec))
          (setq preview (heks/openapi-preview--update source))
          (with-current-buffer preview
            (goto-char (point-min))
            (search-forward "** POST petAdded")
            (should-error (heks/openapi-preview-execute) :type 'user-error)
            (save-window-excursion
              (heks/openapi-preview-goto-source)
              (should (looking-at "[{,]?\"post\"[ \t]*:"))
              ;; ...and it is the one under the webhook, not the one under /subscribe.
              (should (< (point) (save-excursion (goto-char (point-min))
                                                 (search-forward "\"/subscribe\"")))))))
      (when (buffer-live-p preview) (kill-buffer preview))
      (kill-buffer source))))

(ert-deftest heks/openapi/the-html-page-says-what-the-outline-says ()
  (skip-unless (require 'yaml nil t))
  (let ((html (with-temp-buffer
                (insert-file-contents (expand-file-name "openapi-orders.yaml" heks-ert--fixtures))
                (setq buffer-file-name (expand-file-name "openapi-orders.yaml" heks-ert--fixtures))
                (heks/openapi-html))))
    ;; The tags are in the declared order, the named examples are all there.
    (should (< (string-match "<h2>zeta</h2>" html) (string-match "<h2>alpha</h2>" html)))
    (should (string-match-p "Example big</p>" html))
    (should (string-match-p "Example small — A small one</p>" html))
    ;; An object that extends another holds both, and says what a value may be.
    (should (string-match-p "<td><code>id</code></td><td><code>string</code> (read only)" html))
    (should (string-match-p "<code>map</code> of <code>string</code>" html))
    (should (string-match-p "<code>qty</code></td><td><code>integer</code> (nullable)" html))
    ;; Security, where it differs, and the headers of a response.
    (should (string-match-p "Security: <code>bearer</code>" html))
    (should (string-match-p "Security: none" html))
    (should (string-match-p "Header <code>Location</code>" html)))
  (heks-ert--with-spec-text heks-ert--hooks-spec
    (let ((html (heks/openapi-html)))
      (should (string-match-p "<h2>Webhooks</h2>" html))
      (should (string-match-p "<code>petAdded</code>" html))
      (should (string-match-p "Servers: <code>https://hooks.example.com</code>" html))
      (should (string-match-p "<strong>onEvent</strong>: POST <code>{\\$request.body#/url}</code>" html))
      (should (string-match-p "Link <code>Unsub</code> → <code>unsubscribe</code>" html)))))

(ert-deftest heks/openapi/a-strange-specification-is-shown-not-crashed-on ()
  (dolist (text
           (list
            "{\"openapi\":\"3.0.0\"}"
            "{\"openapi\":\"3.0.0\",\"paths\":[]}"
            "{\"openapi\":\"3.0.0\",\"paths\":{\"/a\":null,\"/b\":{\"get\":null},\"/c\":{\"get\":{\"responses\":[]}}}}"
            ;; A reference to itself, and to a loop of two.
            (concat "{\"openapi\":\"3.0.0\",\"paths\":{\"/a\":{\"get\":{\"responses\":{\"200\":{\"description\":\"x\","
                    "\"content\":{\"application/json\":{\"schema\":{\"$ref\":\"#/components/schemas/A\"}}}}}}}},"
                    "\"components\":{\"schemas\":{\"A\":{\"$ref\":\"#/components/schemas/A\"},"
                    "\"B\":{\"$ref\":\"#/components/schemas/C\"},\"C\":{\"$ref\":\"#/components/schemas/B\"}}}}")
            ;; Text that means something to Org, and a number where text goes.
            (concat "{\"openapi\":\"3.0.0\",\"info\":{\"title\":1,\"version\":2.5,\"description\":\"* not a heading\\n#+end_src\\n| a | b |\"},"
                    "\"tags\":[7,{\"name\":null}],"
                    "\"paths\":{\"/a|b\":{\"get\":{\"summary\":\"a | b\\nsecond\",\"tags\":[3],"
                    "\"parameters\":[{\"name\":5,\"in\":\"query\",\"schema\":{\"enum\":[1,true,null]}}],"
                    "\"responses\":{\"200\":{\"description\":\"* x\"}}}}},"
                    "\"components\":{\"schemas\":{\"P\":{\"properties\":[1,2],\"allOf\":3,\"required\":\"x\"}}}}")))
    (heks-ert--with-spec-text text
      (let ((spec (heks/openapi-parse)))
        (should spec)
        (let ((org (heks/openapi-org spec "https://x.test")))
          (should (string-prefix-p "#+TITLE:" org))
          ;; Nothing a description wrote is a heading of the outline.
          (should-not (string-match-p "^\\* not a heading\\|^\\* x" org))
          (should-not (string-match-p "^\\*\\* not a heading" org)))
        (should (stringp (heks/openapi-html)))
        (should (listp (heks/openapi-problems spec)))))))

(defun heks-ert--param (json)
  "Return the parameter JSON text describes, parsed."
  (heks/openapi--parse-text json t))

(ert-deftest heks/openapi/a-query-parameter-is-written-in-its-style ()
  (let* ((array (lambda (style explode)
                  (heks-ert--param
                   (format "{\"name\":\"id\",\"in\":\"query\",%s%s\"schema\":{\"type\":\"array\"}}"
                           (if style (format "\"style\":\"%s\"," style) "")
                           (if explode (format "\"explode\":%s," explode) "")))))
         (object (lambda (style explode)
                   (heks-ert--param
                    (format "{\"name\":\"f\",\"in\":\"query\",%s%s\"schema\":{\"type\":\"object\"}}"
                            (if style (format "\"style\":\"%s\"," style) "")
                            (if explode (format "\"explode\":%s," explode) ""))))))
    ;; The default is `form', exploded.
    (should (equal (heks/openapi--query-pairs nil (funcall array nil nil) "a, b")
                   '(("id" . "a") ("id" . "b"))))
    (should (equal (heks/openapi--query-pairs nil (funcall array nil "false") "a,b")
                   '(("id" . "a,b"))))
    (should (equal (heks/openapi--query-pairs nil (funcall array "spaceDelimited" "false") "a,b")
                   '(("id" . "a b"))))
    (should (equal (heks/openapi--query-pairs nil (funcall array "pipeDelimited" "false") "a,b")
                   '(("id" . "a|b"))))
    (should (equal (heks/openapi--query-pairs nil (funcall object nil nil) "x=1,y=2")
                   '(("x" . "1") ("y" . "2"))))
    (should (equal (heks/openapi--query-pairs nil (funcall object nil "false") "x=1,y=2")
                   '(("f" . "x,1,y,2"))))
    (should (equal (heks/openapi--query-pairs nil (funcall object "deepObject" nil) "{\"x\":1,\"y\":\"b\"}")
                   '(("f[x]" . "1") ("f[y]" . "b"))))))

(ert-deftest heks/openapi/a-path-parameter-is-written-in-its-style ()
  (let ((parameter (lambda (style explode type)
                     (heks-ert--param
                      (format "{\"name\":\"id\",\"in\":\"path\",\"style\":\"%s\",\"explode\":%s,\"schema\":{\"type\":\"%s\"}}"
                              style explode type)))))
    (should (equal (heks/openapi--path-text nil (funcall parameter "simple" "false" "array") "a b,c")
                   "a%20b,c"))
    (should (equal (heks/openapi--path-text nil (funcall parameter "label" "true" "array") "a,b")
                   ".a.b"))
    (should (equal (heks/openapi--path-text nil (funcall parameter "label" "false" "array") "a,b")
                   ".a,b"))
    (should (equal (heks/openapi--path-text nil (funcall parameter "matrix" "true" "array") "a,b")
                   ";id=a;id=b"))
    (should (equal (heks/openapi--path-text nil (funcall parameter "matrix" "false" "array") "a,b")
                   ";id=a,b"))
    (should (equal (heks/openapi--path-text nil (funcall parameter "matrix" "true" "string") "5")
                   ";id=5"))
    (should (equal (heks/openapi--path-text nil (funcall parameter "simple" "true" "object") "x=1,y=2")
                   "x=1,y=2"))
    (should (equal (heks/openapi--path-text nil (funcall parameter "simple" "false" "object") "x=1,y=2")
                   "x,1,y,2"))))

(ert-deftest heks/openapi/a-challenge-is-the-one-the-standard-gives ()
  ;; RFC 7636, appendix B.
  (should (equal (heks/openapi--pkce-challenge "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
                 "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"))
  (should-not (equal (heks/openapi--random-text 32) (heks/openapi--random-text 32)))
  (should (string-match-p "\\`[A-Za-z0-9_-]\\{43\\}\\'" (heks/openapi--random-text 32))))

(ert-deftest heks/openapi/a-token-request-says-who-is-asking-and-hides-it ()
  (let ((with-secret (heks/openapi--token-request "https://p.test/token" '(("grant_type" "x")) "id" "s3"))
        (public (heks/openapi--token-request "https://p.test/token" '(("grant_type" "x")) "id" "")))
    (should (equal (cdr (assoc "Authorization" (plist-get with-secret :headers)))
                   (concat "Basic " (base64-encode-string "id:s3"))))
    (should (equal (plist-get with-secret :body) "grant_type=x"))
    (should (member "Authorization" (plist-get with-secret :secrets)))
    (should-not (assoc "Authorization" (plist-get public :headers)))
    (should (equal (plist-get public :body) "grant_type=x&client_id=id"))))

(defun heks-ert--serve (handler)
  "Start an HTTP server on 127.0.0.1 answering each request with HANDLER's value.

HANDLER gets the request as text, body included, and returns the answer
as (STATUS CONTENT-TYPE BODY).  The server is returned; its port is its
`:service'."
  (make-network-process
   :name "heks-ert-serve" :server t :host "127.0.0.1" :service t
   :family 'ipv4 :noquery t
   :filter (lambda (process input)
             (let ((seen (concat (process-get process 'seen) input)))
               (process-put process 'seen seen)
               (when (string-match "\r\n\r\n" seen)
                 (let ((length (if (string-match "[Cc]ontent-[Ll]ength: *\\([0-9]+\\)" seen)
                                   (string-to-number (match-string 1 seen)) 0)))
                   (when (>= (- (length seen) (match-end 0)) length)
                     (pcase-let ((`(,status ,type ,body) (funcall handler seen)))
                       (process-send-string
                        process
                        (format "HTTP/1.1 %d X\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
                                status type (string-bytes body) body))
                       (delete-process process)))))))))

(defun heks-ert--wait (predicate &optional seconds)
  "Let Emacs run until PREDICATE is true, for at most SECONDS (5)."
  (let ((deadline (+ (float-time) (or seconds 5))))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (funcall predicate)))

(ert-deftest heks/openapi/a-client-credentials-token-is-fetched ()
  (let* ((seen nil)
         (server (heks-ert--serve
                  (lambda (request)
                    (setq seen request)
                    '(200 "application/json" "{\"access_token\":\"TOK\",\"expires_in\":60}"))))
         (result nil))
    (unwind-protect
        (progn
          (heks/openapi--fetch-token
           (format "http://127.0.0.1:%d/token" (process-contact server :service))
           '(("grant_type" "client_credentials") ("scope" "read write")) "id" "s3"
           (lambda (token) (setq result token)))
          (should (heks-ert--wait (lambda () result)))
          (should (equal result '("TOK" . 60)))
          (should (string-match-p "^POST /token" seen))
          (should (string-match-p "grant_type=client_credentials&scope=read%20write" seen))
          (should (string-match-p "Authorization: Basic aWQ6czM=" seen)))
      (delete-process server))))

(ert-deftest heks/openapi/a-refused-token-says-why ()
  (let* ((server (heks-ert--serve
                  (lambda (_) '(400 "application/json" "{\"error\":\"invalid_client\",\"error_description\":\"Bad secret\"}"))))
         (result nil))
    (unwind-protect
        (progn
          (heks/openapi--fetch-token
           (format "http://127.0.0.1:%d/token" (process-contact server :service))
           '(("grant_type" "client_credentials")) "id" "no" (lambda (token) (setq result token)))
          (should (heks-ert--wait (lambda () result)))
          (should (eq (car result) :error))
          (should (string-match-p "Bad secret" (cdr result))))
      (delete-process server))))

(ert-deftest heks/openapi/an-authorization-code-is-exchanged-with-the-proof-of-the-verifier ()
  (let* ((token-request nil)
         (authorize-url nil)
         (token-server (heks-ert--serve
                        (lambda (request)
                          (setq token-request request)
                          '(200 "application/json" "{\"access_token\":\"CODE-TOK\"}"))))
         (flow (heks/openapi--parse-text
                (format "{\"authorizationUrl\":\"https://p.test/auth\",\"tokenUrl\":\"http://127.0.0.1:%d/token\"}"
                        (process-contact token-server :service))
                t))
         (result nil))
    (unwind-protect
        (cl-letf (((symbol-function 'browse-url)
                   ;; The reader's browser: approves, and is sent back.
                   (lambda (url &rest _)
                     (setq authorize-url url)
                     (let* ((query (url-parse-query-string (cdr (url-path-and-query (url-generic-parse-url url)))))
                            (redirect (cadr (assoc "redirect_uri" query)))
                            (state (cadr (assoc "state" query))))
                       (run-at-time 0.05 nil
                                    (lambda ()
                                      (url-retrieve (format "%s?code=THECODE&state=%s" redirect state)
                                                    #'ignore nil t)))))))
          (heks/openapi--authorization-code flow "cid" "" '("read") (lambda (token) (setq result token)))
          (should (heks-ert--wait (lambda () result)))
          (should (equal result '("CODE-TOK")))
          (let* ((query (url-parse-query-string (cdr (url-path-and-query (url-generic-parse-url authorize-url)))))
                 (challenge (cadr (assoc "code_challenge" query))))
            (should (equal (cadr (assoc "code_challenge_method" query)) "S256"))
            (should (equal (cadr (assoc "scope" query)) "read"))
            ;; The token request carries the verifier whose hash was announced.
            (should (string-match "code_verifier=\\([^&]+\\)" token-request))
            (should (equal (heks/openapi--pkce-challenge (match-string 1 token-request)) challenge))
            (should (string-match-p "grant_type=authorization_code" token-request))
            (should (string-match-p "code=THECODE" token-request))))
      (delete-process token-server))))

(ert-deftest heks/openapi/an-answer-with-another-state-is-refused ()
  (let* ((called nil)
         (flow (heks/openapi--parse-text
                "{\"authorizationUrl\":\"https://p.test/auth\",\"tokenUrl\":\"http://127.0.0.1:1/token\"}" t))
         (result nil))
    (cl-letf (((symbol-function 'browse-url)
               (lambda (url &rest _)
                 (let* ((query (url-parse-query-string (cdr (url-path-and-query (url-generic-parse-url url)))))
                        (redirect (cadr (assoc "redirect_uri" query))))
                   (run-at-time 0.05 nil
                                (lambda ()
                                  (url-retrieve (format "%s?code=X&state=forged" redirect) #'ignore nil t)))))))
      (heks/openapi--authorization-code flow "cid" "" nil (lambda (token) (setq called t result token)))
      (should (heks-ert--wait (lambda () called)))
      (should (eq (car result) :error))
      (should (string-match-p "state" (cdr result))))))

(defconst heks-ert--auth-spec
  (concat
   "{\"openapi\":\"3.0.3\",\"info\":{\"title\":\"A\",\"version\":\"1\"},"
   "\"paths\":{\"/h\":{\"get\":{\"security\":[{\"hk\":[]}],\"responses\":{\"200\":{\"description\":\"ok\"}}}},"
   "\"/c\":{\"get\":{\"security\":[{\"ck\":[]}],\"responses\":{\"200\":{\"description\":\"ok\"}}}},"
   "\"/b\":{\"get\":{\"security\":[{\"basic\":[]}],\"responses\":{\"200\":{\"description\":\"ok\"}}}},"
   "\"/t\":{\"get\":{\"security\":[{\"bearer\":[]}],\"responses\":{\"200\":{\"description\":\"ok\"}}}},"
   "\"/both\":{\"get\":{\"security\":[{\"hk\":[],\"bearer\":[]}],\"responses\":{\"200\":{\"description\":\"ok\"}}}}},"
   "\"components\":{\"securitySchemes\":{"
   "\"hk\":{\"type\":\"apiKey\",\"in\":\"header\",\"name\":\"X-Key\"},"
   "\"ck\":{\"type\":\"apiKey\",\"in\":\"cookie\",\"name\":\"sid\"},"
   "\"basic\":{\"type\":\"http\",\"scheme\":\"basic\"},"
   "\"bearer\":{\"type\":\"http\",\"scheme\":\"bearer\"}}}}")
  "A specification with one operation for each way of sending a credential.")

(ert-deftest heks/openapi/every-kind-of-credential-reaches-the-server ()
  (let* ((seen nil)
         (server (heks-ert--serve (lambda (request) (setq seen request) '(200 "text/plain" "ok"))))
         (base (format "http://127.0.0.1:%d" (process-contact server :service))))
    (unwind-protect
        (heks-ert--with-spec-text heks-ert--auth-spec
          (let ((spec (heks/openapi-parse)))
            (dolist (case `(("/h" (("hk" . "KEY1")) "X-Key: KEY1")
                            ("/c" (("ck" . "SESS")) "Cookie: sid=SESS")
                            ("/b" (("basic" . "u:p")) "Authorization: Basic dTpw")
                            ("/t" (("bearer" . "TOK")) "Authorization: Bearer TOK")
                            ;; Two schemes of one requirement are both sent.
                            ("/both" (("hk" . "K2") ("bearer" . "T2")) "X-Key: K2")))
              (setq seen nil)
              (let* ((operation (heks/openapi--find-operation spec (nth 0 case) "get"))
                     (request (heks/openapi-build-request spec operation :base base
                                                          :credentials (nth 1 case)))
                     (answer nil))
                (heks/openapi--send request (lambda (response) (setq answer response)))
                (should (heks-ert--wait (lambda () answer)))
                (should (= (plist-get answer :status) 200))
                (should (string-match-p (regexp-quote (nth 2 case)) seen))
                ;; Whatever was sent, it is not shown.
                (dolist (secret (mapcar #'cdr (nth 1 case)))
                  (should-not (string-match-p (regexp-quote secret) (heks/openapi--curl-of request))))
                (when (equal (nth 0 case) "/both")
                  (should (string-match-p "Authorization: Bearer T2" seen)))))))
      (delete-process server))))

(ert-deftest heks/openapi/a-browser-that-never-answers-times-out ()
  (let* ((flow (heks/openapi--parse-text
                "{\"authorizationUrl\":\"https://p.test/auth\",\"tokenUrl\":\"http://127.0.0.1:1/t\"}" t))
         (result nil))
    (cl-letf (((symbol-function 'browse-url) #'ignore))
      (heks/openapi--authorization-code flow "cid" "" nil (lambda (token) (setq result token)) 0.1)
      (should (heks-ert--wait (lambda () result)))
      (should (string-match-p "Timed out" (cdr result))))))

(ert-deftest heks/openapi/authorizing-an-oauth-scheme-keeps-the-token-for-the-preview ()
  (let* ((server (heks-ert--serve
                  (lambda (_) '(200 "application/json" "{\"access_token\":\"T-OK\",\"expires_in\":3600}"))))
         (port (process-contact server :service))
         (source (generate-new-buffer "oauth.json"))
         preview)
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq buffer-file-name (expand-file-name "oauth-ert.json" temporary-file-directory))
            (insert (format (concat "{\"openapi\":\"3.0.3\",\"info\":{\"title\":\"O\",\"version\":\"1\"},"
                                    "\"servers\":[{\"url\":\"http://127.0.0.1:%d\"}],\"paths\":{},"
                                    "\"components\":{\"securitySchemes\":{\"oa\":{\"type\":\"oauth2\",\"flows\":{"
                                    "\"clientCredentials\":{\"tokenUrl\":\"/token\",\"scopes\":{\"read\":\"Read\"}}}}}}}")
                            port)))
          (setq preview (heks/openapi-preview--update source))
          (with-current-buffer preview
            (cl-letf (((symbol-function 'completing-read) (lambda (_p choices &rest _) (car choices)))
                      ((symbol-function 'completing-read-multiple) (lambda (&rest _) '("read")))
                      ((symbol-function 'read-string) (lambda (&rest _) "client-id"))
                      ((symbol-function 'read-passwd) (lambda (&rest _) "client-secret")))
              (heks/openapi-preview-authorize))
            (should (heks-ert--wait (lambda () heks/openapi-preview--credentials)))
            (should (equal heks/openapi-preview--credentials '(("oa" . "T-OK"))))
            (should (cdr (assoc "oa" heks/openapi-preview--expiries)))
            (should (string-match-p "authorized: oa" (heks/openapi-preview--status-line)))
            ;; A token that has run out is not used.
            (setf (alist-get "oa" heks/openapi-preview--expiries nil nil #'equal) (- (float-time) 1))
            (cl-letf (((symbol-function 'read-passwd) (lambda (&rest _) "")))
              (should-not (heks/openapi--credential-for "oa")))))
      (delete-process server)
      (when (buffer-live-p preview) (kill-buffer preview))
      (kill-buffer source))))

(ert-deftest heks/openapi/each-specification-has-a-preview-of-its-own ()
  (let ((buffers nil))
    (unwind-protect
        (let ((one (generate-new-buffer "one.json"))
              (two (generate-new-buffer "two.json")))
          (with-current-buffer one
            (setq buffer-file-name "/tmp/a/openapi.json")
            (insert heks-ert--spec))
          (with-current-buffer two
            (setq buffer-file-name "/tmp/b/openapi.json")
            (insert (string-replace "Pets" "Cats" heks-ert--spec)))
          (let ((first (heks/openapi-preview--update one))
                (second (heks/openapi-preview--update two)))
            (setq buffers (list one two first second))
            (should-not (eq first second))
            (should (equal (buffer-name first) "*OpenAPI: Pets (a/openapi.json)*"))
            (should (equal (buffer-name second) "*OpenAPI: Cats (b/openapi.json)*"))
            ;; Showing one again reuses its buffer rather than making another.
            (should (eq first (heks/openapi-preview--update one)))
            (with-current-buffer first
              (should (derived-mode-p 'heks/openapi-preview-mode))
              (should buffer-read-only)
              ;; Only the headings down to the operations are open at first,
              ;; and a response is open after one asks for four levels.
              (goto-char (point-min))
              (search-forward "GET /pets")
              (should (invisible-p (save-excursion (search-forward "Responses"))))
              (heks/openapi-preview-levels 4)
              (should-not (invisible-p (save-excursion (search-forward "Responses")))))))
      (mapc (lambda (buffer) (when (buffer-live-p buffer)
                               (set-buffer-modified-p nil)
                               (kill-buffer buffer)))
            buffers))))

;;
;; ====== What a project writes twice ======
;;
;; The scan is a function of a directory, so these tests are a directory
;; of small files in and the clusters out.  What matters is not the exact
;; numbers -- those are in the report, where a person reads them -- but
;; that a block written twice is one cluster and not four, that a block
;; written once is not a cluster, and that the report says where.
;;

(defconst heks-ert--shared-block
  "(define (helper x y)
  (let* ((sum (+ x y))
         (product (* x y))
         (difference (- x y)))
    (when (> sum 100)
      (error \"too big: %s\" sum))
    (list sum product difference
          (string-append (number->string sum)
                         \"/\"
                         (number->string product)))))
"
  "A block of Scheme this configuration's tests copy into two files.")

(defmacro heks-ert--with-project (files &rest body)
  "Run BODY in a temporary project holding FILES, an alist of name and text."
  (declare (indent 1))
  `(let ((directory (heks-ert--temp-directory)))
     (unwind-protect
         (progn
           (dolist (entry ',files)
             (let ((file (expand-file-name (car entry) directory)))
               (make-directory (file-name-directory file) t)
               (with-temp-file file (insert (cdr entry)))))
           (let ((default-directory directory))
             (let (project-current)
               ,@body)))
       (delete-directory directory t))))

(ert-deftest heks/duplicates/a-block-in-two-files-is-one-cluster ()
  (heks-ert--with-project (("a.scm" . ";;; a\n(define-module (a))\n\n")
                           ("b.scm" . ";;; b\n(define-module (b))\n\n"))
    ;; The same block, written twice, and nothing else.
    (with-temp-file (expand-file-name "a.scm" default-directory)
      (insert ";;; a\n(define-module (a))\n\n" heks-ert--shared-block))
    (with-temp-file (expand-file-name "b.scm" default-directory)
      (insert ";;; b\n(define-module (b))\n\n" heks-ert--shared-block))
    (let ((runs (heks/duplicates-scan default-directory)))
      (should (= 1 (length runs)))
      (let ((run (car runs)))
        (should (= 10 (plist-get run :length)))
        (should (= 2 (length (plist-get run :occurrences))))
        (should (= 10 (heks/duplicates-wasted-lines run)))
        (should (equal (sort (mapcar (lambda (occurrence)
                                       (file-name-nondirectory (nth 0 occurrence)))
                                     (plist-get run :occurrences))
                             #'string<)
                       '("a.scm" "b.scm")))
        ;; The occurrence starts where the block does: line 4 of each file,
        ;; after the comment, the module and the blank line.
        (should (equal (sort (mapcar (lambda (occurrence)
                                       (list (file-name-nondirectory (nth 0 occurrence))
                                             (nth 1 occurrence) (nth 2 occurrence)))
                                     (plist-get run :occurrences))
                             (lambda (one two) (string< (car one) (car two))))
                       '(("a.scm" 4 13) ("b.scm" 4 13))))))))

(ert-deftest heks/duplicates/a-block-written-once-is-not-a-cluster ()
  (heks-ert--with-project (("a.scm" . ";;; a\n")
                           ("b.scm" . ";;; b\n"))
    (with-temp-file (expand-file-name "a.scm" default-directory)
      (insert ";;; a\n(define-module (a))\n\n" heks-ert--shared-block))
    (with-temp-file (expand-file-name "b.scm" default-directory)
      (insert ";;; b\n(define (b-only) 1)\n"))
    (should-not (heks/duplicates-scan default-directory))))

(ert-deftest heks/duplicates/a-short-block-is-an-idiom-and-not-reported ()
  (heks-ert--with-project (("a.el" . "(require 'cl-lib)\n")
                           ("b.el" . "(require 'cl-lib)\n"))
    (should-not (heks/duplicates-scan default-directory))))

(ert-deftest heks/duplicates/a-block-copied-inside-one-file-is-hidden-until-asked-for ()
  (let ((heks/duplicates-across-files-only t))
    (heks-ert--with-project (("a.scm" . ""))
      (with-temp-file (expand-file-name "a.scm" default-directory)
        (insert heks-ert--shared-block "\n" heks-ert--shared-block))
      (should-not (heks/duplicates-scan default-directory))
      (let ((heks/duplicates-across-files-only nil))
        (should (= 1 (length (heks/duplicates-scan default-directory))))))))

(ert-deftest heks/duplicates/indentation-is-not-a-difference ()
  "The same code indented differently is the same code."
  (heks-ert--with-project (("a.scm" . "")
                           ("b.scm" . ""))
    (with-temp-file (expand-file-name "a.scm" default-directory)
      (insert "(define (helper x y)\n  (let* ((sum (+ x y))\n         (product (* x y))\n         (difference (- x y)))\n    (when (> sum 100)\n      (error \"too big\"))\n    (list sum product difference)))\n"))
    (with-temp-file (expand-file-name "b.scm" default-directory)
      (insert "(define (helper x y)\n      (let* ((sum (+ x y))\n   (product (* x y))\n               (difference (- x y)))\n  (when (> sum 100)\n      (error \"too big\"))\n      (list sum product difference)))\n"))
    (should (= 1 (length (heks/duplicates-scan default-directory))))))

(ert-deftest heks/duplicates/a-comment-is-not-code-and-is-not-compared ()
  "Two copies of a block are one cluster, whatever is said about them."
  (heks-ert--with-project (("a.scm" . "")
                           ("b.scm" . ""))
    (with-temp-file (expand-file-name "a.scm" default-directory)
      (insert ";; the helper, written once\n    ;; and explained\n"
              heks-ert--shared-block))
    (with-temp-file (expand-file-name "b.scm" default-directory)
      (insert ";;; a different explanation\n;;; of the same thing\n"
              heks-ert--shared-block))
    (let ((runs (heks/duplicates-scan default-directory)))
      (should (= 1 (length runs)))
      ;; The comment lines are not part of what is compared, so the
      ;; cluster is the code and starts where the code starts.
      (should-not (string-match-p "written once" (plist-get (car runs) :text))))))

(ert-deftest heks/duplicates/the-report-says-where-and-how-much ()
  (let ((run (list :text "(a)\n(b)\n(c)" :length 3
                   :occurrences '(("/p/a.el" 10 12) ("/p/b.el" 40 42)))))
    (with-temp-buffer
      (heks/duplicates-render (list run) "duplicated code · /p")
      (let ((text (buffer-string)))
        (should (string-match-p "1 cluster" text))
        (should (string-match-p "3 lines in 2 places" text))
        (should (string-match-p "3 lines wasted" text))
        (should (string-match-p "a\\.el:10-12" text))
        (should (string-match-p "b\\.el:40-42" text))
        ;; The excerpt is there, so a reader can tell at a glance whether
        ;; the block is worth opening.
        (should (string-match-p "(b)" text))
        ;; And every place is a button, which is what makes the report
        ;; something to act on rather than something to read.
        (goto-char (point-min))
        (should (next-button (point-min)))))))

(ert-deftest heks/duplicates/an-empty-report-says-so ()
  (with-temp-buffer
    (heks/duplicates-render nil "duplicated code · /p")
    (should (string-match-p "Nothing is written twice" (buffer-string)))))

(ert-deftest heks/duplicates/the-report-has-a-mode-and-keys ()
  (with-temp-buffer
    (heks/duplicates-report-mode)
    (should (derived-mode-p 'special-mode))
    (should (keymapp heks/duplicates-report-mode-map))
    (should (eq (key-binding (kbd "n")) 'heks/duplicates-next))
    (should (key-binding (kbd "s")))
    (should (key-binding (kbd "q")))))

(ert-deftest heks/duplicates/the-report-walks-its-clusters ()
  (let ((one (list :text "(a)\n(b)" :length 2
                   :occurrences '(("/p/a.el" 1 2) ("/p/b.el" 1 2))))
        (two (list :text "(c)\n(d)" :length 2
                   :occurrences '(("/p/c.el" 5 6) ("/p/d.el" 5 6)))))
    (with-temp-buffer
      (heks/duplicates-report-mode)
      (let ((inhibit-read-only t))
        (heks/duplicates-render (list one two) "duplicated code · /p"))
      (goto-char (point-min))
      (should (equal (heks/duplicates--clusters) '(1 2)))
      (heks/duplicates-next)
      (should (equal (get-text-property (point) 'heks/duplicates-cluster) 1))
      (heks/duplicates-next)
      (should (equal (get-text-property (point) 'heks/duplicates-cluster) 2))
      ;; The last cluster is the last one: walking past it says so rather
      ;; than moving nowhere, and walking back arrives at the first.
      (heks/duplicates-next)
      (should (equal (get-text-property (point) 'heks/duplicates-cluster) 2))
      (heks/duplicates-next t)
      (should (equal (get-text-property (point) 'heks/duplicates-cluster) 1)))))

(ert-deftest heks/duplicates/the-scan-reads-what-is-code ()
  "A file that is not written to be read is not read."
  (heks-ert--with-project (("a.scm" . "") ("image.png" . "not really a png"))
    (should (equal (mapcar #'file-name-nondirectory
                           (heks/duplicates--candidate-files default-directory))
                   '("a.scm")))))

;;
;; Run.
;;

;;
;; ====== The notes: indexes, links, contacts, bookmarks ======
;;

(defvar date)

(defmacro heks-ert--with-notes (&rest body)
  "Run BODY with `root' a fresh, empty notes directory."
  `(let* ((root (file-name-as-directory (file-truename (heks-ert--temp-directory))))
          (heks/notes-dir root)
          (heks/contacts--cache nil)
          (heks/bookmarks--cache nil))
     (unwind-protect (progn ,@body)
       (delete-directory root t))))

(defun heks-ert--write (file text)
  "Write TEXT to FILE, making its folder."
  (make-directory (file-name-directory file) t)
  (write-region text nil file nil 'silent))

(defun heks-ert--read (file)
  "Return the text of FILE."
  (with-temp-buffer (insert-file-contents file) (buffer-string)))

(ert-deftest heks/notes/an-index-lists-what-is-in-its-folder ()
  (heks-ert--with-notes
    (heks-ert--write (expand-file-name "eng/haskell/monads.org" root) "#+title: Monads\n\ntext\n")
    (heks-ert--write (expand-file-name "eng/overview.org" root) "#+title: Overview\n")
    (heks/notes-regenerate-indexes)
    (let ((eng (heks-ert--read (expand-file-name "eng/index.org" root)))
          (haskell (heks-ert--read (expand-file-name "eng/haskell/index.org" root))))
      (should (string-match-p "^- \\[\\[file:\\./haskell/index\\.org\\]\\[Haskell\\]\\]$" eng))
      (should (string-match-p "^- \\[\\[file:\\./overview\\.org\\]\\[Overview\\]\\]$" eng))
      (should (string-match-p "^- \\[\\[file:\\./monads\\.org\\]\\[Monads\\]\\]$" haskell))
      (should (string-match-p "^#\\+title: Eng$" eng)))))

(ert-deftest heks/notes/regenerating-an-index-changes-nothing-and-keeps-its-description ()
  (heks-ert--with-notes
    (heks-ert--write (expand-file-name "a/one.org" root) "#+title: One\n")
    (heks/notes-regenerate-indexes)
    (let* ((file (expand-file-name "a/index.org" root))
           (text (heks-ert--read file)))
      (heks-ert--write file (replace-regexp-in-string "\n\n# BEGIN" "\n\nWhat a is for.\n\n# BEGIN" text))
      (should-not (heks/notes-index-update (expand-file-name "a" root)))
      (should (string-match-p "What a is for\\." (heks-ert--read file))))))

(ert-deftest heks/notes/an-index-written-by-hand-is-left-alone ()
  (heks-ert--with-notes
    (heks-ert--write (expand-file-name "a/one.org" root) "#+title: One\n")
    (heks-ert--write (expand-file-name "a/index.org" root) "#+title: Mine\n\nMy own page.\n")
    (heks/notes-regenerate-indexes)
    (should (equal (heks-ert--read (expand-file-name "a/index.org" root))
                   "#+title: Mine\n\nMy own page.\n"))))

(ert-deftest heks/notes/moving-a-note-repairs-the-links-to-it-and-in-it ()
  (heks-ert--with-notes
    (let* ((from (expand-file-name "a/x.org" root))
           (to (expand-file-name "b/c/x.org" root)))
      (should (equal (heks/notes--relink-text "[[file:./x.org][X]] [[file:../a/y.org][Y]]"
                                              (expand-file-name "a/" root) (expand-file-name "a/" root)
                                              from to)
                     "[[file:../b/c/x.org][X]] [[file:../a/y.org][Y]]"))
      ;; the moved note's own links are made relative to where it now is
      (should (equal (heks/notes--relink-text "[[file:./y.org][Y]] [[https://example.org][E]]"
                                              (expand-file-name "a/" root) (expand-file-name "b/c/" root)
                                              from to)
                     "[[file:../../a/y.org][Y]] [[https://example.org][E]]")))))

(ert-deftest heks/contacts/a-birthday-is-read-with-or-without-its-year ()
  (should (equal (heks/contacts-parse-birthday "1992-11-23") '(1992 11 23)))
  (should (equal (heks/contacts-parse-birthday "11-23") '(nil 11 23)))
  (should (equal (heks/contacts-parse-birthday "--02-29") '(nil 2 29)))
  (should-not (heks/contacts-parse-birthday "soon"))
  (should-not (heks/contacts-parse-birthday "1992-13-01")))

(ert-deftest heks/contacts/the-agenda-is-told-whose-birthday-it-is ()
  (heks-ert--with-notes
    (heks-ert--write (expand-file-name "contacts.org" root)
                     "* Manon\n:PROPERTIES:\n:BIRTHDAY: 1992-11-23\n:END:\n* Joe\n:PROPERTIES:\n:BIRTHDAY: 03-04\n:END:\n* Nobody\n")
    (let ((date '(11 23 2026)))
      (should (equal (heks/contacts-birthdays) "🎂 Manon (34)")))
    (let ((date '(3 4 2026)))
      (should (equal (heks/contacts-birthdays) "🎂 Joe")))
    (let ((date '(5 5 2026)))
      (should-not (heks/contacts-birthdays)))))

(ert-deftest heks/contacts/a-contact-is-added-with-only-the-details-given ()
  (heks-ert--with-notes
    (heks-ert--write (expand-file-name "contacts.org" root) "#+title: Contacts\n")
    (heks/contact-new "Ada" "ada@example.org" "" "12-10")
    (let ((contact (car (heks/contacts-all))))
      (should (equal (plist-get contact :name) "Ada"))
      (should (equal (plist-get contact :email) "ada@example.org"))
      (should-not (plist-get contact :phone))
      (should (equal (plist-get contact :birthday) "12-10")))
    (should-error (heks/contact-new "Bad" "" "" "tomorrow") :type 'user-error)))

(ert-deftest heks/bookmarks/the-links-under-a-heading-are-its-bookmarks ()
  (heks-ert--with-notes
    (heks-ert--write (expand-file-name "bookmarks.org" root)
                     "* Dev\n- [[https://gnu.org/][GNU]]\n** Haskell\n- [[https://haskell.org/][Haskell]]\n")
    (let ((all (heks/bookmarks-all)))
      (should (equal (mapcar (lambda (b) (plist-get b :category)) all) '("Dev" "Dev / Haskell")))
      (should (equal (plist-get (cadr all) :url) "https://haskell.org/")))))

(ert-deftest heks/bookmarks/a-bookmark-is-filed-under-its-category-and-only-once ()
  (heks-ert--with-notes
    (heks-ert--write (expand-file-name "bookmarks.org" root)
                     "* Dev\n- [[https://gnu.org/][GNU]]\n\n* Fun\n")
    (heks/bookmark-add "https://example.org/a" "A" "Dev")
    (heks/bookmark-add "https://example.org/b" "B" "Music / Guitar")
    (let ((text (heks-ert--read (expand-file-name "bookmarks.org" root))))
      (should (string-match-p "\\* Dev\n- \\[\\[https://gnu.org/\\]\\[GNU\\]\\]\n- \\[\\[https://example.org/a\\]\\[A\\]\\]\n" text))
      (should (string-match-p "\\* Music\n\\*\\* Guitar\n- \\[\\[https://example.org/b\\]\\[B\\]\\]" text)))
    (heks/bookmark-add "https://example.org/a" "A again" "Dev")
    (should (= 1 (seq-count (lambda (b) (equal (plist-get b :url) "https://example.org/a"))
                            (heks/bookmarks-all))))
    (kill-matching-buffers "bookmarks.org" t t)))

(ert-deftest heks/graph/notes-and-topics-are-nodes-and-links-and-folders-are-edges ()
  (heks-ert--with-notes
    (heks-ert--write (expand-file-name "eng/a.org" root)
                     "#+title: A\n\nSee [[file:./b.org][B]] and [[file:../food/c.org][C]].\n#+begin_src org\n[[file:./hidden.org][not a link]]\n#+end_src\n")
    (heks-ert--write (expand-file-name "eng/b.org" root) "#+title: B\n")
    (heks-ert--write (expand-file-name "food/c.org" root) "#+title: C\n")
    (heks-ert--write (expand-file-name "eng/hidden.org" root) "#+title: Hidden\n")
    (heks-ert--write (expand-file-name "todo.org" root) "#+title: Todo\n[[file:eng/a.org][A]]\n")
    (heks-ert--write (expand-file-name "eng/index.org" root) "#+title: Eng\n")
    (let* ((data (heks/notes-graph-data))
           (nodes (append (plist-get data :nodes) nil))
           (edges (append (plist-get data :edges) nil))
           (ids (mapcar (lambda (n) (plist-get n :id)) nodes))
           (pairs (lambda (kind) (sort (mapcar (lambda (e) (cons (plist-get e :s) (plist-get e :t)))
                                               (seq-filter (lambda (e) (equal (plist-get e :k) kind)) edges))
                                       (lambda (a b) (string< (format "%S" a) (format "%S" b)))))))
      (should (member "eng/a.org" ids))
      (should (member "t:eng" ids))
      (should (member "t:" ids))
      ;; the personal file and the index page are not notes of the map
      (should-not (member "todo.org" ids))
      (should-not (member "eng/index.org" ids))
      ;; a link in a source block is not a link
      (should (equal (funcall pairs "link")
                     '(("eng/a.org" . "eng/b.org") ("eng/a.org" . "food/c.org"))))
      (should (member '("t:eng" . "eng/a.org") (funcall pairs "tree")))
      (should (member '("t:" . "t:eng") (funcall pairs "tree")))
      (should (= 3 (plist-get (seq-find (lambda (n) (equal (plist-get n :id) "t:eng")) nodes) :total))))))

(ert-deftest heks/graph/the-page-carries-its-data-and-cannot-close-its-script ()
  (heks-ert--with-notes
    (heks-ert--write (expand-file-name "t/x.org" root) "#+title: </script><b>x\n")
    (let ((page (heks/notes-graph--page (list :serve :false :data (heks/notes-graph-data)))))
      (should (string-match-p "\"serve\":false" page))
      (should (string-match-p "<\\\\/script><b>x" page))
      (should-not (string-match-p "/\\*@CONFIG@\\*/ {}" page)))))

(ert-deftest heks/graph/the-page-has-a-title ()
  "The browser tab and the header both name the map (issue #1)."
  (heks-ert--with-notes
    (heks-ert--write (expand-file-name "t/x.org" root) "#+title: X\n")
    (let ((page (heks/notes-graph--page (list :serve :false :data (heks/notes-graph-data)))))
      (should (string-match-p "<title>Notes map</title>" page))
      (should (string-match-p "<h1>Notes map</h1>" page)))))

;;
;; ====== Markdown prettifying ======
;;

(defmacro heks-ert--with-markdown (text &rest body)
  "Run BODY in a text buffer holding TEXT, with the Markdown hiding applied."
  (declare (indent 1))
  `(with-temp-buffer
     (insert ,text)
     (heks/markdown-hide-markers (point-min) (point-max))
     (heks/markdown-prettify-blocks (point-min) (point-max))
     ,@body))

(defun heks-ert--has-face (pos face)
  "Return non-nil when FACE is among the faces at POS."
  (let ((f (get-text-property pos 'face)))
    (if (listp f) (memq face f) (eq face f))))

(defun heks-ert--hidden (string)
  "Return the text of the buffer without what is invisible, given STRING is in it."
  (let ((out ""))
    (dotimes (i (- (point-max) (point-min)))
      (let ((pos (+ (point-min) i)))
        (unless (get-text-property pos 'invisible)
          (setq out (concat out (string (char-after pos)))))))
    (ignore string)
    out))

(ert-deftest heks/markdown/inline-delimiters-are-hidden ()
  (heks-ert--with-markdown "a `code` **bold** *it* ~~gone~~ z\n"
    (should (equal (heks-ert--hidden nil) "a code bold it gone z\n"))))

(ert-deftest heks/markdown/heading-marks-are-hidden-except-in-code-and-at-point ()
  (heks-ert--with-markdown "# One\n## Two\n```\n# not\n```\n"
    (should (equal (heks-ert--hidden nil) "One\nTwo\n```\n# not\n```\n"))
    (goto-char 2)
    (heks/markdown--refresh-line 1 (point))
    (should (string-prefix-p "# One" (heks-ert--hidden nil)))))

(ert-deftest heks/markdown/links-show-only-their-text-and-know-their-target ()
  (heks-ert--with-markdown "see [the docs](https://x.y/z) and ![img](a.png)\n"
    (should (equal (heks-ert--hidden nil) "see the docs and ![img](a.png)\n"))
    (should (equal (get-text-property 7 'heks-md-url) "https://x.y/z"))))

(ert-deftest heks/markdown/bullets-and-checkboxes-become-glyphs ()
  (heks-ert--with-markdown "- plain\n* [ ] todo\n+ [x] done\n"
    (should (equal (get-text-property 1 'display) "•"))
    (should (equal (get-text-property 11 'display) "☐"))
    (should (equal (get-text-property 23 'display) "☑"))
    (should (eq (get-text-property 11 'keymap) heks/markdown-checkbox-map))))

(ert-deftest heks/markdown/code-blocks-keep-their-characters ()
  "Nothing inside a fenced block, nor its fences, is hidden."
  (let ((text "x\n```bash\nls *.md `a` **b** _c_ snake_case_name\n```\ny *z*\n"))
    (heks-ert--with-markdown text
      (should (equal (heks-ert--hidden nil)
                     "x\n```bash\nls *.md `a` **b** _c_ snake_case_name\n```\ny z\n")))))

(ert-deftest heks/markdown/intraword-underscores-are-not-emphasis ()
  (heks-ert--with-markdown "use snake_case_name and _this_\n"
    (should (equal (heks-ert--hidden nil) "use snake_case_name and this\n"))))

(ert-deftest heks/markdown/an-unclosed-fence-hides-nothing-after-it ()
  (let ((text "```\n*a* `b`\n"))
    (heks-ert--with-markdown text
      (should (equal (heks-ert--hidden nil) text)))))

(ert-deftest heks/markdown/blocks-get-a-label-and-a-body-face ()
  (heks-ert--with-markdown "```elisp\n(+ 1 2)\n```\n"
    (should (string-match-p "elisp" (get-text-property 1 'display)))
    (should (heks-ert--has-face 10 'heks/markdown-code-block))
    (should (get-text-property (- (point-max) 4) 'display))))

(ert-deftest heks/markdown/two-blocks-are-paired-correctly ()
  "A refontify starting between two blocks must not pair a closing fence with the next opening one."
  (let ((text "```a\nx\n```\nprose\n```b\ny\n```\n"))
    (with-temp-buffer
      (insert text)
      (heks/markdown-prettify-blocks (point-min) (point-max))
      ;; Refontify only the prose between them.
      (heks/markdown-prettify-blocks 12 18)
      (should (string-match-p "a" (get-text-property 1 'display)))
      (should-not (get-text-property 12 'display))
      (should-not (heks-ert--has-face 19 'heks/markdown-code-fence))
      (goto-char (point-min))
      (search-forward "y")
      (should (heks-ert--has-face (1- (point)) 'heks/markdown-code-block)))))

(ert-deftest heks/markdown/removing-a-fence-removes-its-look ()
  (with-temp-buffer
    (insert "```\nx\n```\n")
    (heks/markdown-prettify-blocks (point-min) (point-max))
    (should (get-text-property 1 'display))
    (goto-char (point-min))
    (delete-char 3)
    (heks/markdown-prettify-blocks (point-min) (point-max))
    (should-not (get-text-property 1 'display))))

(ert-deftest heks/markdown/rehiding-is-idempotent-and-refreshes ()
  (with-temp-buffer
    (insert "*a*\n")
    (heks/markdown-hide-markers (point-min) (point-max))
    (heks/markdown-hide-markers (point-min) (point-max))
    (should (equal (heks-ert--hidden nil) "a\n"))
    (goto-char 3) (delete-char 1)
    (heks/markdown-hide-markers (point-min) (point-max))
    (should (equal (heks-ert--hidden nil) "*a\n"))))

(ert-deftest heks/markdown/markup-shows-while-point-is-in-it ()
  (with-temp-buffer
    (insert "a *b* c\n*d*\n")
    (heks/markdown-hide-markers (point-min) (point-max))
    (goto-char 4)
    (heks/markdown-reveal)
    (should (equal (heks-ert--hidden nil) "a *b* c\nd\n"))
    (goto-char 10)
    (heks/markdown-reveal)
    (should (equal (heks-ert--hidden nil) "a b c\n*d*\n"))))

(ert-deftest heks/markdown/huge-buffers-are-left-alone ()
  (let ((heks/markdown-max-size 5))
    (heks-ert--with-markdown "*abc* *def*\n"
      (should (equal (heks-ert--hidden nil) "*abc* *def*\n")))))

(ert-deftest heks/markdown/the-readme-style-document-has-balanced-hiding ()
  "Sanity: across a realistic document, hiding never removes a code character."
  (let ((text (concat "# T\n\n| a | b |\n|---|---|\n| `x` | y |\n\n"
                      "```bash\nmvn test -Dtest=A#b\n# *not* hidden\n```\n\n"
                      "- **Port:** 8087\n")))
    (heks-ert--with-markdown text
      (let ((shown (heks-ert--hidden nil)))
        (should (string-match-p "mvn test -Dtest=A#b\n# \\*not\\* hidden" shown))
        (should (string-match-p "- Port: 8087" shown))))))
(ert-deftest heks/markdown/reveal-inside-a-code-block-does-not-signal ()
  "Skipping a block must not leave point past the end of the scanned line."
  (with-temp-buffer
    (insert "```\nx *a* y\n```\n")
    (heks/markdown-hide-markers (point-min) (point-max))
    (goto-char 8)
    (heks/markdown-reveal)
    (should (equal (heks-ert--hidden nil) "```\nx *a* y\n```\n"))))

(ert-deftest heks/markdown/markers-clamp-an-out-of-range-scan ()
  (with-temp-buffer
    (insert "a *b*\n")
    (let (seen)
      (heks/markdown--markers -5 9999 (lambda (mb me _o) (push (cons mb me) seen)))
      (should (equal seen '((3 . 6)))))))

(ert-deftest heks/markdown/reveal-copes-with-an-empty-buffer-and-a-stale-region ()
  (with-temp-buffer
    (heks/markdown-reveal)
    (insert "*a*")
    (setq heks/markdown--revealed (cons 50 60))
    (heks/markdown-reveal)
    (should (equal heks/markdown--revealed '(1 . 4)))))

(ert-deftest heks/markdown/double-backtick-code-holds-a-backtick ()
  (heks-ert--with-markdown "a ``b ` c`` z\n"
    (should (equal (heks-ert--hidden nil) "a b ` c z\n"))))

(ert-deftest heks/markdown/emphasis-inside-code-is-code ()
  (heks-ert--with-markdown "`a*b*c` and `x_y_z`\n"
    (should (equal (heks-ert--hidden nil) "a*b*c and x_y_z\n"))))

(ert-deftest heks/markdown/an-escaped-delimiter-is-text ()
  (heks-ert--with-markdown "\\*a\\* and \\`b\\`\n"
    (should (equal (heks-ert--hidden nil) "\\*a\\* and \\`b\\`\n"))))

(ert-deftest heks/markdown/emphasis-does-not-swallow-a-code-span ()
  (heks-ert--with-markdown "*a `b* c`\n"
    (should (equal (heks-ert--hidden nil) "*a b* c\n"))))

(ert-deftest heks/markdown/an-unclosed-code-quote-stays-plain ()
  (heks-ert--with-markdown "a `b and *c*\n"
    (should (equal (heks-ert--hidden nil) "a `b and c\n"))))

(ert-deftest heks/markdown/tilde-fences-are-fences ()
  (let ((text "~~~sh\n*a* `b` _c_\n~~~\n*d*\n"))
    (heks-ert--with-markdown text
      (should (equal (heks-ert--hidden nil) "~~~sh\n*a* `b` _c_\n~~~\nd\n"))
      (should (string-match-p "sh" (get-text-property 1 'display))))))

(ert-deftest heks/markdown/a-longer-fence-holds-a-shorter-one ()
  "Four backticks are closed by four or more, not by three."
  (let ((text "````md\n```\n*a*\n```\n````\n*b*\n"))
    (heks-ert--with-markdown text
      (should (equal (heks-ert--hidden nil) "````md\n```\n*a*\n```\n````\nb\n"))
      (should (= 1 (length (heks/markdown--blocks)))))))

(ert-deftest heks/markdown/a-tilde-fence-is-not-closed-by-backticks ()
  (let ((text "~~~\n```\n*a*\n~~~\n*b*\n"))
    (heks-ert--with-markdown text
      (should (equal (heks-ert--hidden nil) "~~~\n```\n*a*\n~~~\nb\n")))))

(ert-deftest heks/markdown/a-backtick-line-with-backticks-after-is-inline-code ()
  (heks-ert--with-markdown "```a`` and *b*\n"
    (should (null (heks/markdown--blocks)))))

(ert-deftest heks/markdown/an-indented-fence-works ()
  (heks-ert--with-markdown "- item\n  ```go\n  *a*\n  ```\n"
    (should (equal (heks-ert--hidden nil) "- item\n  ```go\n  *a*\n  ```\n"))))

;;
;; github-repo: the spec, and what GitHub is sent.
;;

(ert-deftest heks/github-repo/a-false-setting-is-sent-as-false ()
  "A setting that is off is `false', which is not the same as unset."
  (should (equal (json-encode (heks/github-repo--get
                               (alist-get 'repo heks/github-repo-spec)
                               'has_wiki))
                 "false"))
  (should (equal (json-encode (list (cons 'description nil)))
                 "{\"description\":null}")))

(ert-deftest heks/github-repo/the-whole-spec-encodes ()
  "The rulesets, the empty arrays and the booleans all reach the API as JSON."
  (let ((json (json-encode heks/github-repo-spec)))
    (should (string-match-p "\"rulesets\":\\[" json))
    (should (string-match-p "\"required_reviewers\":\\[\\]" json))
    (should (string-match-p "\"bypass_actors\"" json))
    (should (string-match-p "\"require_code_owner_review\":true" json))))

(ert-deftest heks/github-repo/what-a-repository-cannot-take-is-dropped-last ()
  "The extra approval goes first, then the rules of a newer plan, one at a time."
  (let* ((ruleset (car (alist-get 'rulesets heks/github-repo-spec)))
         (pull (lambda (ruleset)
                 (seq-find (lambda (rule)
                             (equal (alist-get 'type rule) "pull_request"))
                           (alist-get 'rules ruleset))))
         (types (lambda (ruleset)
                  (mapcar (lambda (rule) (alist-get 'type rule))
                          (alist-get 'rules ruleset))))
         (one (heks/github-repo-reduce-ruleset ruleset)))
    (should-not (assq 'require_extra_approval_for_unattributed_changes
                      (alist-get 'parameters (funcall pull one))))
    (should (equal (funcall types one)
                   '("deletion" "non_fast_forward" "required_linear_history"
                     "required_signatures" "pull_request"
                     "copilot_code_review" "code_scanning" "code_quality")))
    (let ((rest one)
          (left nil))
      (while (let ((next (heks/github-repo-reduce-ruleset rest)))
               (if next (setq rest next) (setq left rest))
               next))
      (should (equal (funcall types left)
                     '("deletion" "non_fast_forward" "required_linear_history"
                       "required_signatures" "pull_request")))
      ;; And when nothing unsupported is left, it says so rather than
      ;; taking a rule away for nothing.
      (should-not (heks/github-repo-reduce-ruleset left)))))

(ert-deftest heks/github-repo/normalize-ignores-the-capture-not-the-settings ()
  "When it was captured and how it is spelled are not differences in settings."
  (let* ((want (heks/github-repo-normalize heks/github-repo-spec))
         (other (heks/github-repo-normalize
                 (cons (cons 'captured_at "2020-01-01T00:00:00Z")
                       (reverse (copy-tree heks/github-repo-spec)))))
         (changed (copy-tree heks/github-repo-spec)))
    (should (equal want other))
    (setf (alist-get 'has_wiki (alist-get 'repo changed)) t)
    (should-not (equal want (heks/github-repo-normalize changed)))))

(ert-deftest heks/github-repo/the-most-specific-spec-wins ()
  "A repository's own spec comes before its owner's, and the default last."
  (let ((heks/github-repo-specs '(("jjba23" . owner)
                                  ("jjba23/sift" . repository))))
    (should (eq (heks/github-repo-specification "jjba23/sift") 'repository))
    (should (eq (heks/github-repo-specification "jjba23/heks-emacs") 'owner))
    (should (eq (heks/github-repo-specification "someone/else")
                heks/github-repo-spec))))

(ert-deftest heks/github-repo/a-remote-url-names-its-repository ()
  "Every way GitHub writes a remote names the same OWNER/REPO, and Codeberg none."
  (should (equal (heks/github-repo--slug-from-url
                  "git@personal.github.com:jjba23/symbanta.git")
                 "jjba23/symbanta"))
  (should (equal (heks/github-repo--slug-from-url
                  "https://github.com/jjba23/sift.git")
                 "jjba23/sift"))
  (should (equal (heks/github-repo--slug-from-url
                  "https://github.com/jjba23/sift")
                 "jjba23/sift"))
  (should-not (heks/github-repo--slug-from-url
               "https://codeberg.org/jjba23/heks-emacs.git")))

;;
;; ====== onefetch: every repository, as the program describes it ======
;;

(defmacro heks-ert--with-repositories (names &rest body)
  "Run BODY with `root' holding directories NAMES, some of them repositories.

A name ending in `/' is a repository with a `.git' directory in it, a name
ending in `!' is one with a `.git' file, as a worktree keeps, and a plain
name is a directory that is not a repository at all."
  (declare (indent 1))
  `(let ((root (file-name-as-directory (heks-ert--temp-directory))))
     (unwind-protect
         (progn
           (dolist (name ,names)
             (let* ((repository (string-suffix-p "/" name))
                    (worktree (string-suffix-p "!" name))
                    (plain (string-remove-suffix "!" (string-remove-suffix "/" name)))
                    (directory (expand-file-name plain root)))
               (make-directory directory t)
               (cond (repository (make-directory (expand-file-name ".git" directory) t))
                     (worktree (with-temp-file (expand-file-name ".git" directory)
                                 (insert "gitdir: /elsewhere\n"))))))
           (let ((heks/onefetch-directories (list root)))
             ,@body))
       (delete-directory root t))))

(defun heks-ert--git-init (directory)
  "Make DIRECTORY a repository git itself agrees is one.

The fixtures above make the `.git' a checkout has, which is all the reading
looks for; a question git is asked -- what the root of the repository is --
is answered only by a repository git initialised."
  (call-process "git" nil nil nil "-C" directory "init" "-q"))

(ert-deftest heks/onefetch/what-the-reading-says-is-read-in-records ()
  "The records are pairs of NUL-ended fields, and a field may arrive alone."
  (let ((answer (heks/onefetch--split-records
                 "/repos/alpha/\0abc 100\0/repos/beta/\0\0")))
    ;; The repository with no commit is a record with an empty revision.
    (should (equal (car answer)
                   '(("/repos/alpha/" . "abc 100") ("/repos/beta/" . ""))))
    (should (equal (cdr answer) "")))
  ;; The answer is a pipe and says what it has when it has it: a directory
  ;; whose revision has not arrived yet is kept and read again, not dropped.
  (let* ((first (heks/onefetch--split-records "/repos/alpha/\0"))
         (second (heks/onefetch--split-records (concat (cdr first) "\0"))))
    (should-not (car first))
    (should (equal (cdr first) "/repos/alpha/\0"))
    (should (equal (car second) '(("/repos/alpha/" . ""))))
    (should (equal (cdr second) "")))
  (let* ((first (heks/onefetch--split-records "/repos/al"))
         (second (heks/onefetch--split-records (concat (cdr first) "pha/\0abc 1")))
         (third (heks/onefetch--split-records (concat (cdr second) "00\0"))))
    (should-not (car first))
    (should-not (car second))
    (should (equal (car third) '(("/repos/alpha/" . "abc 100"))))
    (should (equal (cdr third) ""))))

(ert-deftest heks/onefetch/the-directories-are-read-in-the-background ()
  "The screen opens at once, and what is under the directories arrives after it."
  (skip-unless (and (executable-find "sh") (executable-find "git")))
  (heks-ert--with-repositories '("alpha/" "beta!" "gamma" ".hidden/")
    ;; `true' stands in for onefetch: what is being checked is the reading,
    ;; and a program that says nothing says it quickly.
    (let ((buffer (generate-new-buffer "*heks/onefetch test*"))
          (heks/onefetch-executable "true"))
      (unwind-protect
          (with-current-buffer buffer
            (heks/onefetch-mode)
            (heks/onefetch--read)
            ;; Nothing was waited for: the screen is drawn and the reading is
            ;; still going on, with no repository on it yet.
            (heks/onefetch--render)
            (should (process-live-p heks/onefetch--reader))
            (should-not heks/onefetch--repositories)
            (should (string-match-p "reading the repositories" (buffer-string)))
            (let ((waited 0))
              (while (and (process-live-p heks/onefetch--reader) (< waited 100))
                (accept-process-output nil 0.1)
                (setq waited (1+ waited))))
            ;; What has a `.git' is a repository, a directory or the file a
            ;; worktree keeps, and a repository with no commit has no date.
            (should (equal (mapcar (lambda (repository) (plist-get repository :name))
                                   heks/onefetch--repositories)
                           '("alpha" "beta")))
            (should (equal (mapcar (lambda (repository) (plist-get repository :head))
                                   heks/onefetch--repositories)
                           '(nil nil))))
        (kill-buffer buffer)))))

(ert-deftest heks/onefetch/a-repository-is-shown-by-name-or-by-its-last-change ()
  (let ((repositories (list (list :name "beta" :time 300)
                            (list :name "alpha" :time 200)
                            (list :name "gamma" :time nil))))
    (let ((heks/onefetch-order 'name))
      (should (equal (mapcar (lambda (one) (plist-get one :name))
                             (heks/onefetch--in-order (copy-sequence repositories)))
                     '("alpha" "beta" "gamma"))))
    (let ((heks/onefetch-order 'recent))
      ;; Newest first, and a repository with no commit yet -- no date to be
      ;; new by -- comes last rather than first.
      (should (equal (mapcar (lambda (one) (plist-get one :name))
                             (heks/onefetch--in-order (copy-sequence repositories)))
                     '("beta" "alpha" "gamma"))))))

(ert-deftest heks/onefetch/a-description-keeps-the-colours-and-loses-the-codes ()
  "What onefetch printed comes back as text, with its colours as faces."
  (let ((described (heks/onefetch--described
                    "\e[?7l\e[35;1mheks-emacs\e[0m \e[38;2;192;101;219m●\e[0m\e[?7h\n")))
    (should (equal described "heks-emacs ●\n"))
    ;; The title is the language's colour, bold, as onefetch prints it.
    (should (equal (get-text-property 0 'face described)
                   '(ansi-color-bold (:foreground "magenta3"))))
    ;; And a chip is the language's own colour, in true colours.
    (should (equal (get-text-property (string-match "●" described) 'face described)
                   '(:foreground "#C065DB")))))

(ert-deftest heks/onefetch/a-remote-names-the-page-it-is-at ()
  "Every way a remote is written names one page, and a path names none."
  ;; Without the reader's own ssh config, which may alias github.com.
  (let ((heks/onefetch-ssh-config "/nonexistent/heks-ert-ssh-config"))
    (should (equal (heks/onefetch-web-url "git@github.com:jjba23/sift.git")
                   "https://github.com/jjba23/sift"))
    (should (equal (heks/onefetch-web-url "https://github.com/o2sh/onefetch.git")
                   "https://github.com/o2sh/onefetch"))
    (should (equal (heks/onefetch-web-url "ssh://git@codeberg.org/joe/thing.git")
                   "https://codeberg.org/joe/thing"))
    (should (equal (heks/onefetch-web-url "/home/joe/Hacking/sift")
                   "/home/joe/Hacking/sift"))))

(ert-deftest heks/onefetch/a-host-alias-is-the-machine-it-stands-for ()
  "The alias an ssh remote names is looked up in the ssh configuration."
  (let* ((config (make-temp-file "heks-ert-ssh-config-"))
         (heks/onefetch-ssh-config config))
    (unwind-protect
        (progn
          (with-temp-file config
            (insert "Host *\n  ServerAliveInterval 60\n\n"
                    "Host personal.github.com\n  HostName github.com\n"
                    "  User git\n\n"
                    "Host elsewhere\n  HostName example.org\n"))
          (should (equal (heks/onefetch--ssh-hostname "personal.github.com")
                         "github.com"))
          (should (equal (heks/onefetch--ssh-hostname "elsewhere") "example.org"))
          (should-not (heks/onefetch--ssh-hostname "github.com"))
          (should (equal (heks/onefetch-web-url
                          "git@personal.github.com:jjba23/heks-emacs.git")
                         "https://github.com/jjba23/heks-emacs")))
      (delete-file config))))

(ert-deftest heks/onefetch/a-date-is-said-the-way-onefetch-says-it ()
  (let ((now 1000000000))
    (should (equal (heks/onefetch--ago now now) "now"))
    (should (equal (heks/onefetch--ago (- now 30) now) "now"))
    (should (equal (heks/onefetch--ago (- now 200) now) "3 minutes ago"))
    (should (equal (heks/onefetch--ago (- now 3600) now) "an hour ago"))
    (should (equal (heks/onefetch--ago (- now 40000) now) "11 hours ago"))
    (should (equal (heks/onefetch--ago (- now 2000000) now) "23 days ago"))
    (should (equal (heks/onefetch--ago (- now 20000000) now) "8 months ago"))
    (should (equal (heks/onefetch--ago (+ now 86400) now) "in a day"))))

(ert-deftest heks/onefetch/what-onefetch-refuses-is-said-in-one-line ()
  "The reason is the last thing onefetch said, not the whole report."
  (should (equal (heks/onefetch--reason
                  1 "Error: Failed to traverse Git commit history\n\nCaused by:\n    Branch 'refs/heads/trunk' does not have any commits\n"
                  "")
                 "Branch 'refs/heads/trunk' does not have any commits"))
  (should (equal (heks/onefetch--reason 1 "" "") "onefetch exited with 1")))

(ert-deftest heks/onefetch/the-arguments-are-onefetch-s-own ()
  "An option is set, replaced, and taken out again, in onefetch's own order."
  (let ((heks/onefetch-arguments '("--true-color" "always")))
    (heks/onefetch--set-option "--number-of-authors" '("5"))
    (should (equal heks/onefetch-arguments
                   '("--true-color" "always" "--number-of-authors" "5")))
    (heks/onefetch--set-option "--number-of-authors" '("2"))
    (should (equal heks/onefetch-arguments
                   '("--true-color" "always" "--number-of-authors" "2")))
    ;; A count of none is not asked for: the option goes, and onefetch's own
    ;; default is what answers.
    (heks/onefetch--set-option "--number-of-authors" nil)
    (should (equal heks/onefetch-arguments '("--true-color" "always")))
    ;; A list-valued option keeps its values together, and reading it back
    ;; stops at the next flag.
    (heks/onefetch--set-option "--disabled-fields" '("authors" "url"))
    (heks/onefetch-toggle-flag "--no-art")
    (should (equal (heks/onefetch--option-values "--disabled-fields")
                   '("authors" "url")))
    (heks/onefetch-toggle-flag "--no-art")
    (should-not (member "--no-art" heks/onefetch-arguments))))

(ert-deftest heks/onefetch/the-screen-has-a-mode-and-keys ()
  (with-temp-buffer
    (heks/onefetch-mode)
    (should (derived-mode-p 'special-mode))
    (should (keymapp heks/onefetch-mode-map))
    (should (eq (key-binding (kbd "n")) 'heks/onefetch-next))
    (should (key-binding (kbd "p")))
    (should (eq (key-binding (kbd "TAB")) 'heks/onefetch-toggle))
    (should (key-binding (kbd "RET")))
    (should (eq (key-binding (kbd "o")) 'heks/onefetch-dired))
    (should (eq (key-binding (kbd "b")) 'heks/onefetch-browse))
    ;; `g' is the one the screen inherits, and what it reverts is this module.
    (should (eq (key-binding (kbd "g")) 'revert-buffer))
    (should (eq revert-buffer-function 'heks/onefetch--revert))
    (should (eq (key-binding (kbd "q")) 'quit-window))))

(ert-deftest heks/onefetch/the-screen-draws-a-block-and-folds-it ()
  (let ((first (list :name "alpha" :directory "/repos/alpha/" :status 'done
                     :text (heks/onefetch--described "\e[35;1mProject\e[0m: alpha\n")
                     :time nil))
        (second (list :name "beta" :directory "/repos/beta/" :status 'failed
                      :message "no commits" :time nil)))
    (let ((buffer (generate-new-buffer "*heks/onefetch test*")))
      (unwind-protect
          (with-current-buffer buffer
            (heks/onefetch-mode)
            (setq heks/onefetch--repositories (list first second)
                  heks/onefetch-directories '("/repos"))
            (heks/onefetch--render)
            ;; Every repository is a heading, what onefetch said is under it,
            ;; and what it would not say is why.
            (should (equal (buffer-substring-no-properties (point-min)
                                                           (line-end-position))
                           "onefetch · 2 repositories in /repos"))
            (should (string-match-p "^▾ alpha$" (buffer-string)))
            (should (string-match-p "Project: alpha" (buffer-string)))
            (should (string-match-p "^  no commits$" (buffer-string)))
            ;; The heading and the block are the repository, so a key pressed
            ;; anywhere in it knows which one.
            (goto-char (point-min))
            (heks/onefetch-next)
            (should (equal (plist-get (heks/onefetch--repository-at-point) :name)
                           "alpha"))
            (forward-line 2)
            (should (equal (plist-get (heks/onefetch--repository-at-point) :name)
                           "alpha"))
            ;; Folding it leaves the heading and takes the rest away.
            (heks/onefetch-toggle)
            (should (string-match-p "^▸ alpha$" (buffer-string)))
            (should-not (string-match-p "Project: alpha" (buffer-string)))
            (should (equal (plist-get (heks/onefetch--repository-at-point) :name)
                           "alpha")))
        (kill-buffer buffer)))))

(ert-deftest heks/onefetch/the-screen-walks-its-repositories ()
  (let ((buffer (generate-new-buffer "*heks/onefetch test*")))
    (unwind-protect
        (with-current-buffer buffer
          (heks/onefetch-mode)
          (setq heks/onefetch--repositories
                (mapcar (lambda (name)
                          (list :name name :directory (format "/repos/%s/" name)
                                :status 'done :text "  text\n"))
                        '("alpha" "beta" "gamma"))
                heks/onefetch-directories '("/repos"))
          (heks/onefetch--render)
          (goto-char (point-min))
          (dolist (name '("alpha" "beta" "gamma"))
            (heks/onefetch-next)
            (should (equal (plist-get (heks/onefetch--repository-at-point) :name)
                           name)))
          ;; The last is the last: walking past it stays there.
          (heks/onefetch-next)
          (should (equal (plist-get (heks/onefetch--repository-at-point) :name)
                         "gamma"))
          (heks/onefetch-previous)
          (should (equal (plist-get (heks/onefetch--repository-at-point) :name)
                         "beta")))
      (kill-buffer buffer))))

(ert-deftest heks/onefetch/the-filter-shows-only-what-matches ()
  (with-temp-buffer
    (heks/onefetch-mode)
    (setq heks/onefetch--repositories
          (mapcar (lambda (name)
                    (list :name name :directory (format "/repos/%s/" name)
                          :status 'done :text "  text\n"))
                  '("alpha" "beta.el" "gamma.el")))
    (let ((heks/onefetch--filter "et"))
      (should (equal (mapcar (lambda (one) (plist-get one :name))
                             (heks/onefetch--shown))
                     '("beta.el"))))
    (let ((heks/onefetch--filter nil))
      (should (= 3 (length (heks/onefetch--shown)))))))

(ert-deftest heks/onefetch/a-repository-is-asked-about-once ()
  "What was described in this session is not asked for again."
  (let ((heks/onefetch--cache (make-hash-table :test #'equal))
        (heks/onefetch-executable "true"))
    (with-temp-buffer
      (heks/onefetch-mode)
      (setq heks/onefetch--repositories
            (list (list :name "alpha" :directory "/repos/alpha/"
                        :head "abc" :status 'pending)))
      (puthash (heks/onefetch--cache-key (car heks/onefetch--repositories))
               "  the description\n" heks/onefetch--cache)
      (heks/onefetch--describe)
      (should (equal (plist-get (heks/onefetch--repository "/repos/alpha/") :text)
                     "  the description\n"))
      (should (equal (plist-get (heks/onefetch--repository "/repos/alpha/") :status)
                     'done))
      ;; And nothing was started: the queue is empty and no process is here.
      (should-not heks/onefetch--queue)
      (should-not heks/onefetch--running))))

(ert-deftest heks/onefetch/one-project-is-a-screen-of-its-own ()
  "`C-c w O' draws one repository, named in the buffer and in the header."
  (skip-unless (executable-find "git"))
  (heks-ert--with-repositories '("alpha/" "beta/")
    (let* ((repository (expand-file-name "alpha/" root))
           (heks/onefetch-executable "true"))
      (heks-ert--git-init repository)
      (heks/onefetch-project repository)
      (let ((buffer (get-buffer "*heks/onefetch: alpha*")))
        (unwind-protect
            (with-current-buffer buffer
              (should (derived-mode-p 'heks/onefetch-mode))
              (should (equal heks/onefetch--only
                             (heks/onefetch--toplevel repository)))
              ;; One repository, and not the ones beside it: no reading was
              ;; started to find the others, and none of them is on the
              ;; screen.
              (should (equal (mapcar (lambda (one) (plist-get one :name))
                                     heks/onefetch--repositories)
                             '("alpha")))
              (should-not heks/onefetch--reader)
              ;; The header is the repository, rather than a count of them.
              (should (equal (buffer-substring-no-properties (point-min)
                                                             (line-end-position))
                             (format "onefetch · alpha · %s"
                                     (abbreviate-file-name
                                      (directory-file-name heks/onefetch--only)))))
              ;; And the keys that would do nothing with one are not named.
              (should-not (string-match-p
                           "s order"
                           (buffer-substring-no-properties (point-min) (point-max)))))
          (kill-buffer buffer))))))

(ert-deftest heks/onefetch/the-project-is-the-repository-point-is-in ()
  "What `C-c w O' asks about by default is the block or the project at point."
  (with-temp-buffer
    (heks/onefetch-mode)
    (setq heks/onefetch--repositories
          (list (list :name "alpha" :directory "/repos/alpha/" :status 'done
                      :text "  text\n")))
    (heks/onefetch--render)
    (goto-char (point-min))
    (heks/onefetch-next)
    (should (equal (heks/onefetch--project-directory) "/repos/alpha/"))))

(ert-deftest heks/onefetch/a-directory-that-is-not-a-repository-is-refused ()
  "A screen of one is a description, and a directory with no description has none."
  (skip-unless (executable-find "git"))
  (heks-ert--with-repositories '("plain")
    (let ((heks/onefetch-executable "true"))
      (should-error (heks/onefetch-project (expand-file-name "plain/" root))
                    :type 'user-error))))

(ert-deftest heks/onefetch/the-one-screen-is-asked-again-not-the-fleet ()
  "`g' on a screen of one asks about it, and starts no reading."
  (skip-unless (executable-find "git"))
  (heks-ert--with-repositories '("alpha/" "beta/")
    (let* ((repository (expand-file-name "alpha/" root))
           (heks/onefetch-executable "true"))
      (heks-ert--git-init repository)
      (heks/onefetch-project repository)
      (let ((buffer (get-buffer "*heks/onefetch: alpha*")))
        (unwind-protect
            (with-current-buffer buffer
              (heks/onefetch-refresh)
              (should-not heks/onefetch--reader)
              (should (equal (mapcar (lambda (one) (plist-get one :name))
                                     heks/onefetch--repositories)
                             '("alpha"))))
          (kill-buffer buffer))))))

;;
;; ====== Explaining a key where it is written ======
;;

(ert-deftest heks/key-scheme/the-key-at-point-is-the-sequence-around-it ()
  "A key written in a document is read back as the key the scheme knows.

The reference and the notes write keys the way Emacs does -- `C-c', then
a topic, then an action -- so the command that explains one has to read
the strokes on the line around point rather than a word."
  (with-temp-buffer
    (insert "| ~C-c n f~ | a note, found by title |\n")
    (search-backward "n f")
    (should (equal (heks/key-at-point) "C-c n f"))
    (goto-char (point-min))
    (should-not (heks/key-at-point))))

(ert-deftest heks/key-scheme/a-topic-prefix-is-read-too ()
  "`C-c n' is a key the scheme describes, and the reading stops there."
  (with-temp-buffer
    (insert "press C-c n and then f")
    (search-backward "C-c n")
    (should (equal (heks/key-at-point) "C-c n"))))

(ert-deftest heks/key-scheme/explaining-a-key-says-both-the-key-and-its-sentence ()
  "The sentence comes from the same table which-key shows while typing.

The key is part of the answer: the reader is looking at a stroke, and the
sentence alone would leave them to remember which stroke it was."
  (with-temp-buffer
    (insert "C-c n f")
    (goto-char (point-min))
    (let ((said nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (format &rest args)
                   (setq said (apply #'format format args)))))
        (heks/key-describe-at-point))
      (should (equal said (format "C-c n f: %s" (heks/key-description "C-c n f")))))))

;;
;; ====== What this Emacs is running ======
;;

(ert-deftest heks/about/it-answers-what-is-running ()
  "One buffer answers the question a bug report starts with."
  (let ((buffer (heks/about)))
    (unwind-protect
        (with-current-buffer buffer
          (should (string-match-p (regexp-quote heks/version) (buffer-string)))
          (should (string-match-p (regexp-quote emacs-version) (buffer-string)))
          (should (string-match-p "theme" (buffer-string)))
          (should (string-match-p "module" (buffer-string)))
          (should (string-match-p "text scale" (buffer-string)))
          (should (string-match-p "AI model" (buffer-string))))
      (kill-buffer buffer))))

(ert-deftest heks/tour/it-walks-the-first-five-keys ()
  "The tour is the five keys a beginner needs, with their own sentences."
  (let ((buffer (heks/tour)))
    (unwind-protect
        (with-current-buffer buffer
          (dolist (key '("C-c SPC SPC" "C-c n c" "C-c n s" "C-c w g" "C-c r p"))
            (should (string-match-p (regexp-quote key) (buffer-string))))
          (should (string-match-p
                   (regexp-quote (heks/key-description "C-c n c"))
                   (buffer-string))))
      (kill-buffer buffer))))

;;
;; ====== The doctor ======
;;

(ert-deftest heks/doctor/a-missing-program-is-a-line-not-an-error ()
  "A program nobody installed is what the report is for."
  (let ((heks/doctor-programs
         '(("heks-no-such-program" . ("a test" . "nothing works")))))
    (let ((buffer (heks/doctor)))
      (unwind-protect
          (with-current-buffer buffer
            (should (string-match-p "heks-no-such-program" (buffer-string)))
            (should (string-match-p "missing" (buffer-string)))
            (should (string-match-p "nothing works" (buffer-string))))
        (kill-buffer buffer)))))

(ert-deftest heks/doctor/a-version-is-read-from-the-program ()
  "A program that is there is asked its version rather than guessed at."
  (skip-unless (executable-find "git"))
  (let ((version (heks/doctor-version "git")))
    (should (stringp version))
    (should (string-match-p "[0-9]" version))))

;;
;; ====== Asking the notes a question ======
;;

(ert-deftest heks/notes/a-query-answers-with-the-notes-that-fit ()
  "A tag, an open TODO and an age are the question a file store can answer."
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (heks-ert--with-notes root
          (let ((wanted (expand-file-name "engineering/old.org" root))
                (recent (expand-file-name "engineering/recent.org" root))
                (personal (expand-file-name "personal/old.org" root)))
            (dolist (note (list (cons wanted "engineering")
                                (cons recent "engineering")
                                (cons personal "personal")))
              (make-directory (file-name-directory (car note)) t)
              (write-region (format "#+title: %s\n#+filetags: :%s:\n\n* TODO something\n"
                                    (file-name-base (car note)) (cdr note))
                            nil (car note) nil 'silent)
              (set-file-times (car note) (time-subtract nil (* 60 86400))))
            (set-file-times recent (current-time))
            (let ((buffer (heks/notes-query "engineering" "TODO" 30)))
              (unwind-protect
                  (with-current-buffer buffer
                    (should (string-match-p "old" (buffer-string)))
                    (should-not (string-match-p "recent" (buffer-string)))
                    ;; The personal note is old and has a TODO, and is not
                    ;; tagged engineering: the tag is the question.
                    (should-not (string-match-p "personal" (buffer-string))))
                (kill-buffer buffer)))))
      (delete-directory root t))))

(ert-deftest heks/notes/a-query-with-no-answer-says-so ()
  "An empty list is a result, and the buffer says which question was asked."
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (heks-ert--with-notes root
          (heks-ert--write-note (expand-file-name "work/one.org" root) "One")
          (let ((buffer (heks/notes-query "nosuchtag" nil nil)))
            (unwind-protect
                (with-current-buffer buffer
                  (should (string-match-p "No note" (buffer-string))))
              (kill-buffer buffer))))
      (delete-directory root t))))

(ert-deftest heks/journal/today-is-the-entry-dagboek-opens ()
  "The journal is dagboek's: this is the notes topic's key onto it."
  (let ((called nil))
    (cl-letf (((symbol-function 'dagboek-today-entry)
               (lambda () (interactive) (setq called t))))
      (heks/journal-today)
      (should called))))

;;
;; ====== A provider per project ======
;;

(ert-deftest heks/ai/the-provider-is-recorded-for-the-project ()
  "Choosing a provider for a project writes the project's own setting."
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name ".git" root) t)
          (let ((file (heks/ai-project-provider 'deepseek root)))
            (should (equal file (expand-file-name ".dir-locals.el" root)))
            (with-temp-buffer
              (insert-file-contents file)
              (should (string-match-p "heks/ai-provider" (buffer-string)))
              (should (string-match-p "deepseek" (buffer-string))))))
      (delete-directory root t))))

(ert-deftest heks/ai/a-project-setting-is-not-applied-twice ()
  "Opening a second file of the project does not restart the choice."
  (let ((applied '()))
    (cl-letf (((symbol-function 'heks/ai-use-provider)
               (lambda (provider) (push provider applied)))
              ((symbol-function 'local-variable-p)
               (lambda (_) t)))
      (let ((heks/ai-provider 'copilot)
            (heks/ai--current 'deepseek))
        (heks/ai--apply-local-provider)
        (should (equal applied '(copilot)))
        ;; The same value again is not a choice, it is a file being opened.
        (heks/ai--apply-local-provider)
        (should (equal applied '(copilot)))))))

;;
;; ====== A page of every palette ======
;;

(ert-deftest heks/theme/the-gallery-shows-every-palette-it-is-given ()
  "The gallery is one page, one section per palette, with no network."
  (let ((page (heks/theme-gallery-html
               '(("one" . "<p>the first \"document\"</p>")
                 ("two" . "<p>the second</p>")))))
    (should (equal (heks-ert--count "<iframe" page) 2))
    (should (string-match-p "id=\"one\"" page))
    (should (string-match-p "id=\"two\"" page))
    (should (string-match-p "the second" page))
    ;; The document is an attribute value, so its quotes are escaped rather
    ;; than ending the attribute.
    (should (string-match-p "&quot;document&quot;" page))
    (should-not (string-match-p "src=\"http" page))))

(ert-deftest heks/theme/a-short-name-is-a-palette-here ()
  "`catppuccin' is two flavors, so the name alone is the one Emacs loads."
  (should (eq (heks/theme-resolve 'catppuccin) 'catppuccin-mocha))
  ;; A palette's own name is a name Emacs loads already.
  (should (eq (heks/theme-resolve 'catppuccin-latte) 'catppuccin-latte))
  (should (eq (heks/theme-resolve 'modus-vivendi) 'modus-vivendi))
  ;; No palette asked for is not a palette to change.
  (should-not (heks/theme-resolve nil)))

(ert-deftest heks/theme/kanagawa-is-the-wave-palette ()
  "`kanagawa' is the palette the package of that name loads.

The recipe pointed at a fork that is no longer on GitHub, so the clone could
not be made and the palette arrived nowhere.  The package that carries the
name now ships three palettes, and `kanagawa-wave' is the one `kanagawa' was."
  (should (eq (heks/theme-resolve 'kanagawa) 'kanagawa-wave))
  (dolist (palette '(kanagawa-wave kanagawa-dragon kanagawa-lotus))
    (should (memq palette heks/themes))))

(ert-deftest heks/theme/a-palette-no-block-claimed-loads-when-emacs-has-it ()
  "A theme of the person's own is loaded rather than quietly ignored."
  (let ((dir (heks-ert--temp-directory))
        (heks/theme 'heks-ert-test)
        (custom-enabled-themes nil))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "heks-ert-test-theme.el" dir)
            (insert "(deftheme heks-ert-test \"a theme for a test\")\n"
                    "(provide-theme 'heks-ert-test)\n"))
          (add-to-list 'custom-theme-load-path dir)
          (heks/theme-load-unclaimed)
          (should (custom-theme-enabled-p 'heks-ert-test)))
      (ignore-errors (disable-theme 'heks-ert-test))
      (setq custom-theme-load-path (delete dir custom-theme-load-path))
      (delete-directory dir t))))

(ert-deftest heks/theme/a-palette-nothing-can-load-is-said-out-loud ()
  "A palette name that loads nothing at all is a warning, not a silent default."
  (let ((heks/theme 'no-such-palette-anywhere)
        (custom-enabled-themes nil)
        (warning nil))
    (cl-letf (((symbol-function 'display-warning)
               (lambda (_type message &optional _level)
                 (setq warning message))))
      (heks/theme-load-unclaimed)
      (should (string-match-p "no-such-palette-anywhere" warning))
      (should (string-match-p "heks/theme" warning)))))

(ert-deftest heks/theme/a-palette-already-loaded-is-left-alone ()
  (let ((heks/theme 'no-such-palette-anywhere)
        (custom-enabled-themes '(something-else)))
    (cl-letf (((symbol-function 'load-theme)
               (lambda (&rest _) (ert-fail "loaded a theme over one that is on"))))
      (heks/theme-load-unclaimed))))

;;
;; ====== Elixir: the project, and what mix runs ======
;;

(ert-deftest heks/elixir/the-project-is-the-nearest-mix-exs ()
  "A file in a Mix project is in the project, whatever directory it is in."
  (let* ((root (heks-ert--temp-directory))
         (inner (expand-file-name "lib/app/deep" root)))
    (unwind-protect
        (progn
          (make-directory inner t)
          (write-region "defmodule App.MixProject do\nend\n" nil
                        (expand-file-name "mix.exs" root) nil 'silent)
          (should (equal (heks/elixir-root inner)
                         (file-name-as-directory root))))
      (delete-directory root t))))

(ert-deftest heks/elixir/no-mix-exs-is-no-project ()
  "A directory with no `mix.exs' anywhere above it is not an Elixir project."
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (should-not (heks/elixir-root root))
      (delete-directory root t))))

(ert-deftest heks/elixir/mix-is-run-in-the-project-the-buffer-is-in ()
  "The keys run mix, in the project, and say so in a compilation buffer."
  (let* ((root (heks-ert--temp-directory))
         (ran nil))
    (unwind-protect
        (progn
          (write-region "defmodule App.MixProject do\nend\n" nil
                        (expand-file-name "mix.exs" root) nil 'silent)
          (heks-ert--in root
            (cl-letf (((symbol-function 'compile)
                       (lambda (command &rest _) (setq ran command)))
                      ((symbol-function 'executable-find)
                       (lambda (program) (and (equal program "mix") "/usr/bin/mix"))))
              (heks/elixir-compile)
              (should (equal ran "mix compile"))
              (heks/elixir-test)
              (should (equal ran "mix test"))
              ;; The tests that failed last time, without learning a new key.
              (heks/elixir-test t)
              (should (equal ran "mix test --failed"))
              ;; A release is built in the environment a release is built in.
              (heks/elixir-release)
              (should (equal ran "MIX_ENV=prod mix release"))
              ;; A task of the project's own, with its arguments, by its name.
              (heks/elixir-task "ecto.migrate -r App.Repo")
              (should (equal ran "mix ecto.migrate -r App.Repo")))))
      (delete-directory root t))))

(ert-deftest heks/elixir/an-expression-is-evaluated-in-the-project ()
  "The code is handed to mix as one argument, not pasted into a shell."
  (let* ((root (heks-ert--temp-directory))
         (ran nil))
    (unwind-protect
        (progn
          (write-region "defmodule App.MixProject do\nend\n" nil
                        (expand-file-name "mix.exs" root) nil 'silent)
          (heks-ert--in root
            (cl-letf (((symbol-function 'compile)
                       (lambda (command &rest _) (setq ran command)))
                      ((symbol-function 'executable-find)
                       (lambda (program) (and (equal program "mix") "/usr/bin/mix"))))
              (heks/elixir-eval "1 + 1")
              (should (equal ran
                             (format "mix run -e %s"
                                     (shell-quote-argument "1 + 1")))))))
      (delete-directory root t))))

(ert-deftest heks/elixir/no-mix-says-what-is-missing ()
  "A machine without mix gets a sentence, not a compilation of nothing."
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (progn
          (write-region "" nil (expand-file-name "mix.exs" root) nil 'silent)
          (heks-ert--in root
            (cl-letf (((symbol-function 'executable-find) (lambda (_) nil)))
              (should-error (heks/elixir-compile) :type 'user-error))))
      (delete-directory root t))))

(ert-deftest heks/elixir/a-breakpoint-is-a-line-of-its-own ()
  "`IEx.pry()' goes above the line, at that line's indentation."
  (with-temp-buffer
    (insert "defmodule App do\n  def run, do: :ok\nend\n")
    (goto-char (point-min))
    (forward-line 1)
    (heks/elixir-pry)
    (should (equal (buffer-string)
                   "defmodule App do\n  IEx.pry()\n  def run, do: :ok\nend\n"))))

(ert-deftest heks/elixir/the-formatter-is-mix-format-in-the-project ()
  "`mix format' is run in the project root, which is where `mix' works."
  (let* ((root (heks-ert--temp-directory))
         (inner (expand-file-name "lib/app" root))
         (command nil)
         (directory nil))
    (unwind-protect
        (progn
          (make-directory inner t)
          (write-region "defmodule App.MixProject do\nend\n" nil
                        (expand-file-name "mix.exs" root) nil 'silent)
          (let ((file (expand-file-name "app.ex" inner)))
            (write-region "defmodule App do\nend\n" nil file nil 'silent)
            (with-current-buffer (find-file-noselect file)
              (unwind-protect
                  (cl-letf (((symbol-function 'heks/tool-run)
                             (lambda (_name run-command _report
                                          &optional dir _env)
                               (setq command run-command
                                     directory dir)))
                            ((symbol-function 'executable-find)
                             (lambda (program)
                               (and (equal program "mix") "/usr/bin/mix"))))
                    (heks/elixir-format-buffer)
                    ;; Compared as Emacs names them: where the temporary
                    ;; directory is a symbolic link (macOS) the buffer's file
                    ;; is the one the link points at.
                    (should (equal command (list "/usr/bin/mix" "format" (file-truename file))))
                    ;; `mix' is the project's task runner: a subdirectory has
                    ;; no `mix.exs' of its own, and `mix format' run there
                    ;; would not find the project.
                    (should (equal (file-name-as-directory (file-truename directory))
                                   (file-name-as-directory (file-truename root)))))
                (set-buffer-modified-p nil)
                (kill-buffer)))))
      (delete-directory root t))))

;;
;; ====== Broken programs: C, GTK and the JVM ======
;;

(ert-deftest heks/c/the-build-command-is-the-build-system-s ()
  "A project says how it is built, and the debugger runs that first."
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (progn
          (write-region "" nil (expand-file-name "meson.build" root) nil 'silent)
          (make-directory (expand-file-name "build" root) t)
          (should (equal (heks/c-debug-build-command root)
                         "meson compile -C build"))
          (should (equal (heks/c-debug--debug-build-hint root)
                         "meson configure build -Dbuildtype=debug -Ddebug=true"))
          (delete-file (expand-file-name "meson.build" root))
          (delete-directory (expand-file-name "build" root))
          (write-region "" nil (expand-file-name "CMakeLists.txt" root) nil 'silent)
          (make-directory (expand-file-name "build" root) t)
          (should (equal (heks/c-debug-build-command root)
                         "cmake --build build"))
          (should (equal (heks/c-debug--debug-build-hint root)
                         "cmake -S . -B build -DCMAKE_BUILD_TYPE=Debug"))
          (delete-file (expand-file-name "CMakeLists.txt" root))
          (delete-directory (expand-file-name "build" root))
          (write-region "" nil (expand-file-name "Makefile" root) nil 'silent)
          (should (equal (heks/c-debug-build-command root) "make"))
          (delete-file (expand-file-name "Makefile" root))
          ;; A directory with nothing to build is not a build system.
          (should-not (heks/c-debug-build-command root)))
      (delete-directory root t))))

(ert-deftest heks/c/one-binary-in-the-build-directory-is-the-program ()
  "The program a debugger starts is the one the build produced."
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "build" root) t)
          (let ((binary (expand-file-name "build/mijn-app" root))
                (source (expand-file-name "build/main.c" root)))
            (write-region "#!/bin/sh\n" nil binary nil 'silent)
            (set-file-modes binary #o755)
            (write-region "int main (void) { return 0; }\n" nil source nil 'silent)
            ;; The source is not the program, even in the build directory.
            (should (equal (heks/c-debug-guess-program root) binary))))
      (delete-directory root t))))

(ert-deftest heks/c/gtk-warnings-are-fatal-under-the-debugger ()
  "GTK's own diagnostics are the reason its debugging keys exist."
  (should (equal (cdr (assoc "G_DEBUG" heks/gtk-debug-environment))
                 "fatal-criticals"))
  (should (equal (cdr (assoc "GSK_RENDERER" heks/gtk-debug-environment))
                 "cairo"))
  ;; And the alist becomes the plist the debug adapter is given.
  (should (equal (heks/debug--environment-plist heks/gtk-debug-environment)
                 '(:G_DEBUG "fatal-criticals" :GSK_RENDERER "cairo"))))

(ert-deftest heks/c/the-gtk-environment-keeps-the-display ()
  "A program started under the debugger still has the desktop's display."
  (let ((process-environment (cons "DISPLAY=:7" process-environment)))
    (let ((environment (heks/gtk-debug--environment)))
      (should (equal (cdr (assoc "DISPLAY" environment)) ":7"))
      (should (equal (cdr (assoc "G_DEBUG" environment)) "fatal-criticals")))))

(ert-deftest heks/c/a-binary-without-debug-information-is-recognised ()
  "A binary without a line table cannot take a line breakpoint."
  (skip-unless (and (executable-find "gcc") (executable-find "gdb")))
  (let* ((root (heks-ert--temp-directory))
         (source (expand-file-name "hello.c" root))
         (debug (expand-file-name "hello-debug" root))
         (stripped (expand-file-name "hello-stripped" root)))
    (unwind-protect
        (progn
          (write-region "int main(void) { return 0; }\n" nil source nil 'silent)
          (should (zerop (call-process "gcc" nil nil nil "-g" "-O0" "-o" debug source)))
          (should (zerop (call-process "gcc" nil nil nil "-s" "-O0" "-o" stripped source)))
          (should (heks/c-debug--line-info-p debug))
          (should-not (heks/c-debug--line-info-p stripped)))
      (delete-directory root t))))

(ert-deftest heks/jvm/a-kotlin-file-names-the-class-its-main-function-is-in ()
  "Kotlin puts a file's top-level functions in the file's own class."
  (with-temp-buffer
    (setq buffer-file-name "/tmp/Main.kt")
    (insert "package com.example.app\n\nfun main () = (display \"hi\")\n")
    (should (equal (heks/jvm-main-class) "com.example.app.MainKt"))))

(ert-deftest heks/jvm/a-java-file-names-its-own-class ()
  "A Java main method lives in the class the file is named after."
  (with-temp-buffer
    (setq buffer-file-name "/tmp/Main.java")
    (insert "package com.example.app;\n\npublic class Main { }\n")
    (should (equal (heks/jvm-main-class) "com.example.app.Main"))))

(ert-deftest heks/jvm/a-file-in-no-package-still-names-a-class ()
  (with-temp-buffer
    (setq buffer-file-name "/tmp/Standalone.kt")
    (insert "fun main () = (display \"hi\")\n")
    (should (equal (heks/jvm-main-class) "StandaloneKt"))))

;;
;; ====== Debugging Guile, with and without Artanis ======
;;

(ert-deftest heks/guile/the-debug-repl-evaluates-guiles-debug-settings ()
  "The REPL is asked for the settings before the code is."
  (let ((asked '()))
    (cl-letf (((symbol-function 'heks/scheme-repl-needed)
               (lambda (function) (funcall function)))
              ((symbol-function 'heks/scheme--repl-buffer)
               (lambda () (current-buffer)))
              ((symbol-function 'geiser-repl--send)
               (lambda (form &optional _history) (push form asked))))
      (heks/scheme-debug-repl))
    (should (= (length asked) (length heks/scheme-debug-forms)))
    (should (equal (reverse asked) heks/scheme-debug-forms))
    (should (string-match-p "debug-set!" (car (last asked))))
    (should (string-match-p "debug-enable" (car asked)))))

(ert-deftest heks/guile/the-debugger-menu-says-when-there-is-no-debugger ()
  (let ((buffer (get-buffer "*Geiser Debug*")))
    (when buffer (kill-buffer buffer))
    (cl-letf (((symbol-function 'geiser-debug-active-p) (lambda () nil)))
      (should-error (heks/scheme-debugger-menu) :type 'user-error))))

(ert-deftest heks/guile/the-debugger-menu-is-geiser-s-own ()
  "The debugger's commands are Geiser's; this is the key onto them."
  (let ((opened nil)
        (buffer (get-buffer-create "*Geiser Debug*")))
    (unwind-protect
        (cl-letf (((symbol-function 'geiser-debug-active-p) (lambda () t))
                  ((symbol-function 'geiser-guile-debug-menu)
                   (lambda () (setq opened t))))
          (heks/scheme-debugger-menu)
          (should opened))
      (kill-buffer buffer))))

(ert-deftest heks/guile/the-debugger-is-the-buffer-it-lives-in ()
  "`C-c g d' goes to the debug buffer, where Geiser's state is."
  (let ((buffer (get-buffer-create "*Geiser Debug*")))
    (unwind-protect
        (cl-letf (((symbol-function 'geiser-debug-active-p) (lambda () t)))
          (heks/scheme-debugger)
          (should (eq (current-buffer) buffer)))
      (kill-buffer buffer))))

(ert-deftest heks/guile/an-artanis-project-is-the-nearest-entry-file ()
  "Artanis starts at `ENTRY', the name its own template uses."
  (let* ((root (heks-ert--temp-directory))
         (inner (expand-file-name "app/views/" root)))
    (unwind-protect
        (progn
          (make-directory inner t)
          ;; `ENTRY', with no extension, is the real Artanis name.
          (write-region "" nil (expand-file-name "ENTRY" root) nil 'silent)
          (heks-ert--in inner
            (should (equal (file-name-as-directory (heks/artanis-root))
                           (file-name-as-directory root)))))
      (delete-directory root t))))

(ert-deftest heks/guile/the-artanis-log-with-no-file-is-what-the-app-prints ()
  "Artanis writes to standard output by default; that is its log too."
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (progn
          (write-region "" nil (expand-file-name "ENTRY" root) nil 'silent)
          (heks-ert--in root
            (let ((buffer (get-buffer-create heks/artanis-buffer-name)))
              (unwind-protect
                  (progn
                    (with-current-buffer buffer (insert "the application's output"))
                    (heks/artanis-log)
                    (should (eq (current-buffer) buffer)))
                (kill-buffer buffer)))))
      (delete-directory root t))))

(ert-deftest heks/guile/the-artanis-log-is-the-file-that-exists ()
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "log" root) t)
          (should-not (heks/artanis-log-file root))
          (write-region "" nil (expand-file-name "log/artanis.log" root) nil 'silent)
          (should (equal (heks/artanis-log-file root)
                         (expand-file-name "log/artanis.log" root))))
      (delete-directory root t))))

;;
;; ====== One set of debugger keys, whichever debugger answers ======
;;

(ert-deftest heks/debug/a-key-with-no-session-says-what-to-press ()
  "A debugger key with nothing to drive fails in the words of the scheme."
  (cl-letf (((symbol-function 'heks/debug--dape-p) (lambda () nil))
            ((symbol-function 'heks/debug--gud-p) (lambda () nil))
            ((symbol-function 'heks/debug--scheme-p) (lambda () nil)))
    (should-error (heks/debug-next) :type 'user-error)
    (should-error (heks/debug-toggle-breakpoint) :type 'user-error)))

(ert-deftest heks/debug/dape-answers-when-it-has-the-session ()
  "The key is the same one; dape is asked when it is what is running."
  (let ((ran nil))
    (cl-letf (((symbol-function 'heks/debug--dape-p) (lambda () t))
              ((symbol-function 'heks/debug--gud-p) (lambda () nil))
              ((symbol-function 'heks/debug--scheme-p) (lambda () nil))
              ((symbol-function 'dape-next) (lambda (&rest _) (setq ran 'next))))
      (heks/debug-next)
      (should (eq ran 'next)))))

(ert-deftest heks/debug/gud-answers-when-that-is-what-is-running ()
  "An older gdb is driven by GUD, and the keys are still `C-c b'."
  (let ((ran nil))
    (cl-letf (((symbol-function 'heks/debug--dape-p) (lambda () nil))
              ((symbol-function 'heks/debug--gud-p) (lambda () t))
              ((symbol-function 'heks/debug--scheme-p) (lambda () nil))
              ((symbol-function 'gud-step) (lambda (&rest _) (setq ran 'step)))
              ((symbol-function 'gud-finish) (lambda (&rest _) (setq ran 'finish))))
      (heks/debug-step-in)
      (should (eq ran 'step))
      (heks/debug-step-out)
      (should (eq ran 'finish)))))

(ert-deftest heks/debug/guile-is-given-guiles-own-debugger-commands ()
  "Scheme steps with the same four keys, as Guile's debugger spells them."
  (let ((sent nil))
    (cl-letf (((symbol-function 'heks/debug--dape-p) (lambda () nil))
              ((symbol-function 'heks/debug--gud-p) (lambda () nil))
              ((symbol-function 'heks/debug--scheme-p) (lambda () t))
              ((symbol-function 'heks/scheme-repl--command)
               (lambda (command) (setq sent command))))
      (dolist (step '((heks/debug-next . ",next")
                      (heks/debug-step-in . ",step")
                      (heks/debug-step-out . ",finish")
                      (heks/debug-continue . ",q")))
        (funcall (car step))
        (should (equal sent (cdr step)))))))

(ert-deftest heks/guile/no-repl-is-not-a-debug-prompt ()
  "A question about a debugger nobody started answers no, rather than failing.

The shared debugger keys ask this from every buffer, so it has to be safe
where Geiser was never loaded."
  (cl-letf (((symbol-function 'heks/scheme-repl-connected-p) (lambda () nil)))
    (should-not (heks/scheme-debug-prompt-p))))

(ert-deftest heks/guile/traps-are-read-out-of-what-guile-prints ()
  "Guile's own trap list is what says a breakpoint is there.

Both of the shapes Guile prints are read: the line that places a trap, and
the indented one `,traps' lists it with."
  (should (equal (heks/scheme--traps-in
                  "Trap 0: Breakpoint at /tmp/a.scm:3.\nTrap 1: Breakpoint at /tmp/b.scm:12\n")
                 '((0 "/tmp/a.scm" 3) (1 "/tmp/b.scm" 12))))
  (should (equal (heks/scheme--traps-in "  0: Breakpoint at /tmp/a.scm:3\n")
                 '((0 "/tmp/a.scm" 3))))
  (should-not (heks/scheme--traps-in "No traps.\n")))

(ert-deftest heks/guile/a-breakpoint-is-a-trap-on-the-line-at-point ()
  "Setting one asks the REPL for the trap list, then breaks at the source."
  (let ((sent '()))
    (with-temp-buffer
      (setq buffer-file-name "/tmp/heks-trap.scm")
      (insert "(define (f x) x)\n(display (f 1))\n")
      (goto-char (point-min))
      (forward-line 1)
      (cl-letf (((symbol-function 'heks/scheme-repl-needed)
                 (lambda (function) (funcall function)))
                ((symbol-function 'heks/scheme-repl--command)
                 (lambda (command) (push command sent) "")))
        (heks/scheme-breakpoint-toggle))
      (should (equal (reverse sent)
                     '(",traps" ",break-at-source \"/tmp/heks-trap.scm\" 2"))))))

(ert-deftest heks/guile/a-breakpoint-taken-off-is-the-trap-deleted ()
  "Pressing it again deletes the trap the REPL says is on that line."
  (let ((sent '()))
    (with-temp-buffer
      (setq buffer-file-name "/tmp/heks-trap.scm")
      (insert "(define (f x) x)\n")
      (goto-char (point-min))
      (cl-letf (((symbol-function 'heks/scheme-repl-needed)
                 (lambda (function) (funcall function)))
                ((symbol-function 'heks/scheme-repl--command)
                 (lambda (command)
                   (push command sent)
                   (if (equal command ",traps")
                       "Trap 4: Breakpoint at /tmp/heks-trap.scm:1.\n"
                     ""))))
        (heks/scheme-breakpoint-toggle))
      (should (equal (reverse sent) '(",traps" ",delete 4"))))))

;;
;; ====== Rust: the crate, its program and what cargo runs ======
;;

(ert-deftest heks/rust/the-crate-is-the-nearest-cargo-toml ()
  "A file in a crate is in the crate whatever directory it is in."
  (let* ((root (heks-ert--temp-directory))
         (inner (expand-file-name "src/deep" root)))
    (unwind-protect
        (progn
          (make-directory inner t)
          (write-region "[package]\nname = \"app\"\n" nil
                        (expand-file-name "Cargo.toml" root) nil 'silent)
          (should (equal (file-name-as-directory (heks/rust-root inner))
                         (file-name-as-directory root))))
      (delete-directory root t))))

(ert-deftest heks/rust/no-cargo-toml-is-no-crate ()
  "A directory with no manifest anywhere above it is not a Rust project."
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (should-not (heks/rust-root root))
      (delete-directory root t))))

(ert-deftest heks/rust/the-program-is-the-crate-s-own-binary ()
  "`cargo metadata' says which targets are binaries, and where they land."
  (let ((metadata
         '((target_directory . "/tmp/target")
           (workspace_default_members . ("app 0.1.0"))
           (packages
            . (((name . "app") (id . "app 0.1.0")
                (manifest_path . "/tmp/project/Cargo.toml")
                (targets . (((name . "app") (kind . ("bin"))
                             (src_path . "/tmp/project/src/main.rs"))
                            ((name . "helper") (kind . ("bin"))
                             (src_path . "/tmp/project/src/bin/helper.rs"))
                            ((name . "app") (kind . ("lib"))
                             (src_path . "/tmp/project/src/lib.rs"))))))))))
    (should (equal (heks/rust-program-from metadata "/tmp/project/")
                   "/tmp/target/debug/app"))
    ;; A buffer in another binary target debugs that one.
    (should (equal (heks/rust-program-from metadata "/tmp/project"
                                            "/tmp/project/src/bin/helper.rs")
                   "/tmp/target/debug/helper"))))

(ert-deftest heks/rust/cargo-is-run-in-the-crate-the-buffer-is-in ()
  "The keys run cargo, in the crate, and say so in a compilation buffer."
  (let* ((root (heks-ert--temp-directory))
         (ran nil))
    (unwind-protect
        (progn
          (write-region "[package]\nname = \"app\"\n" nil
                        (expand-file-name "Cargo.toml" root) nil 'silent)
          (heks-ert--in root
            (cl-letf (((symbol-function 'compile)
                       (lambda (command &rest _) (setq ran command)))
                      ((symbol-function 'executable-find)
                       (lambda (program) (and (equal program "cargo") "/usr/bin/cargo"))))
              (heks/rust-test)
              (should (equal ran "cargo test"))
              ;; clippy is asked for every target: the tests are code too.
              (heks/rust-clippy)
              (should (equal ran "cargo clippy --all-targets"))
              ;; a run is asked for a backtrace, because a panic without one
              ;; is a note that says to set the variable and try again.
              (heks/rust-run)
              (should (equal ran "RUST_BACKTRACE=1 cargo run --")))))
      (delete-directory root t))))

(ert-deftest heks/rust/the-adapter-is-the-debugger-this-machine-has ()
  "lldb first, then a gdb that speaks DAP, and nothing when neither does."
  (let ((heks/rust-debug-adapter 'auto))
    (cl-letf (((symbol-function 'executable-find) (lambda (_) nil))
              ((symbol-function 'heks/c-debug--dap-capable-p) (lambda () nil)))
      (should-not (heks/rust-adapter)))
    (cl-letf (((symbol-function 'executable-find) (lambda (_) nil))
              ((symbol-function 'heks/c-debug--dap-capable-p) (lambda () t)))
      (should (eq (heks/rust-adapter) 'gdb)))
    (cl-letf (((symbol-function 'executable-find)
               (lambda (program) (and (equal program "lldb-dap") "/usr/bin/lldb-dap"))))
      (should (eq (heks/rust-adapter) 'lldb-dap)))))

(ert-deftest heks/rust/the-adapter-can-be-named ()
  "A machine with several debuggers says which one it wants."
  (let ((heks/rust-debug-adapter 'lldb-vscode))
    (cl-letf (((symbol-function 'executable-find)
               (lambda (program) (and (equal program "lldb-vscode") "/usr/bin/lldb-vscode")))
              ((symbol-function 'heks/c-debug--dap-capable-p) (lambda () t)))
      (should (eq (heks/rust-adapter) 'lldb-vscode)))
    ;; named and absent: GUD, rather than a session that cannot start
    (cl-letf (((symbol-function 'executable-find) (lambda (_) nil)))
      (should-not (heks/rust-adapter))))
  ;; and GUD can be asked for by name
  (let ((heks/rust-debug-adapter 'gud))
    (cl-letf (((symbol-function 'executable-find) (lambda (_) "/usr/bin/lldb-dap")))
      (should-not (heks/rust-adapter)))))

;;
;; ====== Which mode a file opens in, by the name it carries ======
;;

(defun heks-ert--mode-for (name)
  "Return the major mode `auto-mode-alist' gives the file NAME."
  (cdr (seq-find (lambda (entry)
                   (and (stringp (car entry))
                        (string-match-p (car entry) name)))
                 auto-mode-alist)))

(ert-deftest heks/modes/a-package-recipe-opens-in-the-mode-that-reads-it ()
  "Void's templates and RPM's two files open in the mode each one is.

Emacs itself maps `*.spec' to `sh-mode' for Ruby's sake, which is the wrong
language for an RPM spec: the shell a spec holds is what a `%build' or a
`%install' section runs, and the headers and sections around it are not
shell at all.

A Void template has no extension and no shebang -- `xbps-src' sources it --
so `sh-mode' is right for it exactly where one lives, under `srcpkgs/'.  An
OBS `_service' file is the XML that names a package's sources."
  ;; an RPM spec
  (should (eq (heks-ert--mode-for "/home/me/packages/heks-emacs.spec")
              'rpm-spec-mode))
  ;; a Void template, in the place xbps-src reads one
  (should (eq (heks-ert--mode-for "/home/me/void-packages/srcpkgs/heks-emacs/template")
              'sh-mode))
  ;; an OBS service file
  (should (eq (heks-ert--mode-for "/home/me/home:me/heks-emacs/_service")
              'nxml-mode))
  ;; a file that only happens to be called `template' is not a shell script
  (should-not (eq (heks-ert--mode-for "/home/me/project/templates/heks/template")
                  'sh-mode)))

;;
;; ====== The project's own tasks: dev, test, fmt, repl ======
;;

(ert-deftest heks/project/root-is-the-project-or-nothing ()
  "A directory in no project has no root, rather than a guessed one."
  (let ((root (heks-ert--temp-directory)))
    (unwind-protect
        (progn
          (should-not (heks/project-root root))
          ;; The `project' API is what answers, and its answer is a directory.
          (cl-letf (((symbol-function 'project-current)
                     (lambda (&rest _) '(vc Git "/the/project/"))))
            (should (equal (heks/project-root root) "/the/project/"))))
      (delete-directory root t))))

(ert-deftest heks/project/a-task-runs-in-the-project-root ()
  "The project keys run the project's task there, as one quoted command."
  (let ((root (heks-ert--temp-directory))
        (ran nil))
    (unwind-protect
        (heks-ert--in root
          (cl-letf (((symbol-function 'heks/project-root) (lambda (&optional _) root))
                    ((symbol-function 'compile)
                     (lambda (command &optional comint)
                       (setq ran (list command comint default-directory)))))
            (heks/project-start-test)
            (should (equal (car ran) "maak test"))
            (should-not (cadr ran))
            (should (equal (file-name-as-directory (nth 2 ran))
                           (file-name-as-directory root)))
            ;; the REPL is the one that is typed at
            (heks/project-start-repl-process)
            (should (equal (car ran) "maak repl"))
            (should (cadr ran))))
      (delete-directory root t))))

(ert-deftest heks/project/a-task-that-is-running-is-shown-not-started-again ()
  "Pressing the key again on a live server puts point in its buffer."
  (let ((root (heks-ert--temp-directory))
        (buffer (get-buffer-create "test:the-project"))
        (started nil)
        (shown nil))
    (unwind-protect
        (heks-ert--in root
          (cl-letf (((symbol-function 'heks/project-root) (lambda (&optional _) root))
                    ((symbol-function 'compile) (lambda (&rest _) (setq started t)))
                    ((symbol-function 'get-buffer) (lambda (_) buffer))
                    ((symbol-function 'get-buffer-process) (lambda (_) 'a-process))
                    ((symbol-function 'pop-to-buffer) (lambda (b) (setq shown b))))
            (heks/project-start-dev)
            (should-not started)
            (should (eq shown buffer))))
      (kill-buffer buffer)
      (delete-directory root t))))

(ert-deftest heks/project/a-task-can-be-called-something-else ()
  "A project whose target is named differently says so, and keeps the keys."
  (let ((heks/project-task-names '((dev . "serve"))))
    (should (equal (heks/project-task 'dev) "serve"))
    (should (equal (heks/project-task 'fmt) "fmt"))))

;;
;; ====== Faces a palette may paint faintly, but not invisibly ======
;;

(ert-deftest heks/contrast/the-ratio-is-the-specification-s-arithmetic ()
  "White on black is the 21:1 the WCAG formula gives, and equal is 1:1."
  (should (equal (round (heks/contrast-ratio "#ffffff" "#000000")) 21))
  (should (equal (round (heks/contrast-ratio "#000000" "#000000")) 1))
  (should (equal (round (heks/contrast-ratio "#cccccc" "#111122")) 12))
  (should-not (heks/contrast-ratio "not-a-colour" "#000000")))

(ert-deftest heks/contrast/a-readable-face-is-left-exactly-as-the-palette-made-it ()
  "Only a face that is nearly invisible is repainted."
  (should (equal (heks/readable-color "#cccccc" "#111122" "#cccccc") "#cccccc")))

(ert-deftest heks/contrast/an-invisible-face-is-repainted-until-it-can-be-read ()
  "The palette's own body colour, dimmed as little as it can be."
  (let ((repainted (heks/readable-color "#111122" "#111122" "#cccccc")))
    (should-not (equal repainted "#111122"))
    (should (>= (heks/contrast-ratio repainted "#111122")
                heks/readable-target-ratio))
    ;; and it is dimmer than the body text, so a comment still reads as one
    (should (< (heks/contrast-ratio repainted "#111122")
               (heks/contrast-ratio "#cccccc" "#111122")))))

(ert-deftest heks/contrast/the-repainted-faces-are-the-ones-a-palette-breaks ()
  "The faces the check found invisible in a real palette are guarded."
  (dolist (face '(font-lock-comment-face mode-line-inactive shadow line-number))
    (should (memq face heks/readable-faces))))

(ert-deftest heks/tour/a-step-runs-the-key-it-names ()
  "The tour is executable: a step is the key it shows, not a description."
  (let ((ran nil))
    (cl-letf (((symbol-function 'key-binding) (lambda (_key) 'ignore))
              ((symbol-function 'call-interactively)
               (lambda (command &rest _) (setq ran command))))
      (heks/tour-run "C-c n c")
      (should (eq ran 'ignore)))))

(ert-deftest heks/tour/a-step-with-no-command-says-which-key-is-missing ()
  "A key nothing is bound to is said so, rather than run into a void."
  (cl-letf (((symbol-function 'key-binding) (lambda (_key) nil)))
    (should-error (heks/tour-run "C-c n c") :type 'user-error)))

;;
;; ====== The live preview of Org and Markdown ======
;;

(defun heks-ert--live-displays ()
  "Return the (BEG . DISPLAY) of every live overlay, in buffer order."
  (sort (delq nil (mapcar (lambda (o)
                            (and (overlay-get o 'heks-live)
                                 (overlay-get o 'display)
                                 (cons (overlay-start o) (overlay-get o 'display))))
                          (overlays-in (point-min) (point-max))))
        (lambda (a b) (< (car a) (car b)))))

(defconst heks-ert--live-table "| a | b |\n|---|:-:|\n| 1 | 2 |\n\nafter\n")

(ert-deftest heks/live/a-table-is-one-box-with-aligned-columns ()
  (let ((box (heks/live--render '("| a | bb |" "|---|--:|" "| 111 | 2 |") 80)))
    (should (equal (substring-no-properties box)
                   (string-join '("┌─────┬────┐"
                                  "│ a   │ bb │"
                                  "├─────┼────┤"
                                  "│ 111 │  2 │"
                                  "└─────┴────┘")
                                "\n")))))

(ert-deftest heks/live/a-long-cell-wraps-to-fit-the-width ()
  (let* ((box (substring-no-properties
               (heks/live--render
                '("| k | v |" "|---|---|" "| x | one two three four five six seven |") 24)))
         (lines (split-string box "\n")))
    (should (cl-every (lambda (l) (<= (string-width l) 24)) lines))
    (should (> (length lines) 5))))

(ert-deftest heks/live/markup-in-a-cell-becomes-a-face-not-text ()
  (let ((s (heks/live--plain "a `b` **c** [d](http://x) *e*")))
    (should (equal s "a b c d e"))
    (should (eq (get-text-property 2 'face s) 'heks/live-table-code))
    (should (eq (get-text-property 4 'face s) 'bold))
    (should (eq (get-text-property 6 'face s) 'link))
    (should (eq (get-text-property 8 'face s) 'italic))))

(ert-deftest heks/live/underscores-in-code-and-words-are-not-emphasis ()
  (should (equal (heks/live--plain "`AQA_CTMS_SMOKE_TESTS`") "AQA_CTMS_SMOKE_TESTS"))
  (should-not (text-property-any 0 20 'face 'italic
                                 (heks/live--plain "`AQA_CTMS_SMOKE_TESTS`")))
  (should-not (text-property-any 0 15 'face 'italic
                                 (heks/live--plain "snake_case_name x")))
  (should (eq (get-text-property 3 'face (heks/live--plain "an _emph_ word"))
              'italic)))

(ert-deftest heks/live/a-word-too-wide-is-split-after-its-hyphens-not-mid-word ()
  (should (equal (heks/live--wrap "see a-very-long-name now" 10)
                 '("see a-" "very-long-" "name now")))
  (should (equal (heks/live--wrap "abcdefghij" 4) '("abcd" "efgh" "ij"))))

(ert-deftest heks/live/a-word-that-fits-a-line-moves-down-whole ()
  (should (equal (heks/live--wrap "aa well-known" 10) '("aa" "well-known"))))

(ert-deftest heks/live/columns-shrink-to-their-longest-word-before-any-word-is-cut ()
  (should (equal (heks/live--widths '(4 40) 30 '(4 9)) '(4 26)))
  (should (equal (heks/live--widths '(20 20) 14 '(12 12)) '(7 7))))

(ert-deftest heks/live/a-table-away-from-point-is-drawn ()
  (with-temp-buffer
    (insert heks-ert--live-table)
    (heks/live-tables (point-min) (point-max))
    (let ((shown (heks-ert--live-displays)))
      (should (= 1 (length shown)))
      (should (string-prefix-p "┌" (cdar shown))))))

(ert-deftest heks/live/the-table-point-is-in-stays-raw ()
  (with-temp-buffer
    (insert heks-ert--live-table)
    (goto-char 3)
    (heks/live-tables (point-min) (point-max))
    (should-not (heks-ert--live-displays))))

(ert-deftest heks/live/leaving-a-table-draws-it-and-entering-shows-it ()
  (with-temp-buffer
    (insert heks-ert--live-table)
    (goto-char 3)
    (heks/live--follow)
    (should-not (heks-ert--live-displays))
    (goto-char (point-max))
    (heks/live--follow)
    (should (heks-ert--live-displays))
    (goto-char 3)
    (heks/live--follow)
    (should-not (heks-ert--live-displays))))

(ert-deftest heks/live/an-escaped-pipe-is-not-a-cell-border ()
  (should (equal (heks/live--cells "| a\\|b | c |") '("a\\|b" "c")))
  (should (equal (heks/live--plain "a\\|b `x`") "a|b x")))

(ert-deftest heks/live/a-table-without-leading-pipes-is-drawn ()
  (with-temp-buffer
    (insert "a | b\n--|--\n1 | 2\n\nafter\n")
    (heks/live-tables (point-min) (point-max))
    (let ((shown (heks-ert--live-displays)))
      (should (= 1 (length shown)))
      (should (string-match-p "│ 1 │ 2 │" (cdar shown))))))

(ert-deftest heks/live/a-table-may-end-the-buffer-without-a-newline ()
  (with-temp-buffer
    (insert "x\n\na | b\n--|--\n1 | 2")
    (goto-char 1)
    (with-timeout (5 (ert-fail "drawing a table at the end of the buffer hangs"))
      (heks/live-tables (point-min) (point-max)))
    (should (heks-ert--live-displays))))

(ert-deftest heks/live/a-line-with-a-pipe-is-not-a-table-without-a-rule ()
  (with-temp-buffer
    (insert "a | b\nplain\n\nx\n")
    (heks/live-tables (point-min) (point-max))
    (should-not (heks-ert--live-displays))))

(ert-deftest heks/live/a-markdown-image-that-cannot-be-shown-is-its-alt-text ()
  "On a terminal, or when the file is not there, the image is still a label."
  (should (equal (heks/live--decoration "![a diagram](a.png)" nil)
                 '(0 19 "▣ a diagram")))
  (should (equal (heks/live--decoration "![](https://x.y/b.png)" nil)
                 '(0 22 "▣ b.png"))))

(ert-deftest heks/live/inline-math-in-markdown-is-its-text ()
  (should (equal (heks/live--math-specs "energy $E = mc^2$ now") '((7 17 "E = mc²"))))
  (should-not (heks/live--math-specs "costs $5 and $6")))

(ert-deftest heks/live/a-latex-preview-is-cleared-at-point-and-drawn-again-after ()
  (with-temp-buffer
    (insert "a \\(x\\) b\n")
    (org-mode)
    (let ((overlay (make-overlay 3 8)) (drawn nil))
      (overlay-put overlay 'org-overlay-type 'org-latex-overlay)
      (cl-letf (((symbol-function 'heks/live--latex-preview)
                 (lambda (beg end) (setq drawn (list beg end)))))
        (goto-char 4)
        (heks/live--reveal-element)
        (should-not (overlay-buffer overlay))
        (should-not drawn)
        (goto-char 1)
        (heks/live--reveal-element)
        (should drawn)))))

(ert-deftest heks/live/a-link-preview-is-cleared-at-point-and-drawn-again-after ()
  (with-temp-buffer
    (insert "see [[file:a.png]] ok\n")
    (org-mode)
    (let ((overlay (make-overlay 5 19)) (drawn nil))
      (push overlay org-link-preview-overlays)
      (cl-letf (((symbol-function 'heks/live--link-preview)
                 (lambda (beg end) (setq drawn (list beg end)))))
        (goto-char 8)
        (heks/live--reveal-element)
        (should-not (overlay-buffer overlay))
        (goto-char 1)
        (heks/live--reveal-element)
        (should drawn)))))

(ert-deftest heks/live/a-table-in-an-org-source-block-is-left-alone ()
  (with-temp-buffer
    (insert "#+begin_src text\n| a |\n#+end_src\n\n| b |\n\nx\n")
    (org-mode)
    (goto-char (point-max))
    (heks/live-tables (point-min) (point-max))
    (should (equal (mapcar #'car (heks-ert--live-displays)) '(35)))))

(ert-deftest heks/live/org-bullets-and-checkboxes-are-glyphs ()
  (with-temp-buffer
    (insert "- plain\n- [X] done\n- [ ] todo\n")
    (org-mode)
    (heks/live-mode 1)
    (font-lock-ensure)
    (should (equal (get-text-property 1 'display) "•"))
    (should (equal (get-text-property 11 'display) "☑"))
    (should (equal (get-text-property 22 'display) "☐"))))

(ert-deftest heks/live/org-markers-show-for-the-element-at-point-only ()
  (with-temp-buffer
    (insert "a *b* c\nz\n")
    (org-mode)
    (setq-local org-hide-emphasis-markers t)
    (font-lock-ensure)
    (should (get-text-property 3 'invisible))
    (goto-char 4)
    (heks/live--reveal-element)
    (should-not (get-text-property 3 'invisible))
    (goto-char 1)
    (heks/live--reveal-element)
    (font-lock-ensure)
    (should (get-text-property 3 'invisible))))

(ert-deftest heks/live/a-markdown-image-is-a-local-readable-file-only ()
  (let* ((dir (make-temp-file "heks-live" t))
         (default-directory (file-name-as-directory dir)))
    (unwind-protect
        (progn
          (write-region "x" nil (expand-file-name "a.png" dir) nil 'silent)
          (should (equal (heks/live--image-file "a.png") (expand-file-name "a.png" dir)))
          (should-not (heks/live--image-file "missing.png"))
          (should-not (heks/live--image-file "https://x.y/a.png"))
          (should-not (heks/live--image-file nil)))
      (delete-directory dir t))))

(ert-deftest heks/live/a-nil-image-width-is-not-given-to-create-image ()
  "Org passes `:width nil' for an image shown at its own size.
The imagemagick backend rejects that as an invalid specification, so a
GIF on an Emacs built without libgif failed to preview and stopped the
note's major mode before its hooks ran."
  (let* ((seen nil)
         (fn (lambda (&rest args) (setq seen args) 'called)))
    (should (eq (heks/live--create-image-without-nil-width
                 fn "image.gif" nil nil :width nil :max-width 780 :scale 1)
                'called))
    (should (equal seen '("image.gif" nil nil :max-width 780 :scale 1)))
    (setq seen nil)
    (heks/live--create-image-without-nil-width
     fn "image.gif" nil nil :width 100 :max-width 780 :scale 1)
    (should (equal seen '("image.gif" nil nil :width 100 :max-width 780 :scale 1))))
  ;; And through the real function on a build that can draw an image.
  (when (image-type-available-p 'png)
    (let ((spec (create-image "image.png" nil nil :width nil :max-width 780 :scale 1)))
      (should spec)
      (should-not (plist-member (cdr spec) :width))
      (should (equal (image-property spec :max-width) 780)))))

(ert-deftest heks/live/a-line-is-decorated-by-what-it-says ()
  (should (equal (heks/live--decoration "#+begin_src python" t) '(0 18 "┌─ python")))
  (should (equal (heks/live--decoration "#+END_SRC" t) '(0 9 "└─")))
  (should (equal (heks/live--decoration "> quote" nil) '(0 2 "▎")))
  (should (equal (heks/live--decoration "> [!WARNING] careful" nil)
                 '(0 13 "⚠ Warning")))
  (should (equal (cadr (cdr (heks/live--decoration "---" nil t)))
                 (make-string 40 ?─)))
  (should-not (heks/live--decoration "---" nil nil))
  (should (heks/live--decoration "-----" t t))
  (should-not (heks/live--decoration "plain" nil t)))

(ert-deftest heks/live/the-line-at-point-shows-its-source-and-the-line-left-is-drawn ()
  (with-temp-buffer
    (insert "a\n\n> q\n\n---\n")
    (goto-char 1)
    (heks/live-decorate (point-min) (point-max))
    (should (equal (get-text-property 4 'display) "▎"))
    (should (equal (get-text-property 9 'display) (make-string 40 ?─)))
    (goto-char 4)
    (heks/live--follow-line)
    (should-not (get-text-property 4 'display))
    (goto-char 1)
    (heks/live--follow-line)
    (should (equal (get-text-property 4 'display) "▎"))))

;;
;; The HTTP tool: curl, environments, and a project's own specification.
;;

(ert-deftest heks/openapi/curl-reads-the-request-from-stdin-so-no-secret-is-in-argv ()
  (let* ((request (list :method "POST" :url "https://x.test/a?k=1"
                        :headers '(("Authorization" . "Bearer SECRET")
                                   ("X-Q" . "say \"hi\""))
                        :body "{\"a\":\n1}"))
         (config (heks/openapi--curl-config request)))
    (should (string-match-p "^url = \"https://x.test/a\\?k=1\"$" config))
    (should (string-match-p "^request = \"POST\"$" config))
    (should (string-match-p "^header = \"Authorization: Bearer SECRET\"$" config))
    (should (string-match-p "^header = \"X-Q: say \\\\\"hi\\\\\"\"$" config))
    ;; The body is one line of the config: a newline in it is written as \n.
    (should (string-match-p "^data-binary = \"{\\\\\"a\\\\\":\\\\n1}\"$" config))
    (should-not (string-match-p "SECRET" (string-join (heks/openapi--curl-arguments) " ")))))

(ert-deftest heks/openapi/an-interim-response-is-skipped ()
  (let ((response (heks/openapi--parse-response
                   (concat "HTTP/1.1 100 Continue\r\n\r\n"
                           "HTTP/1.1 201 Created\r\nX-Id: 7\r\n\r\nok"))))
    (should (= (plist-get response :status) 201))
    (should (equal (plist-get response :body) "ok"))))

(ert-deftest heks/openapi/an-environment-is-a-name-or-a-url ()
  (let* ((heks/openapi-environments '(("local" . "http://localhost:8080")
                                      ("tst" . "https://tst.example.com")))
         (spec (heks/openapi--parse-text
                "{\"servers\":[{\"url\":\"https://api.example.com/v1\"}]}" t))
         (choices (heks/openapi--environment-choices spec)))
    (should (equal (mapcar #'cdr choices)
                   '("http://localhost:8080" "https://tst.example.com"
                     "https://api.example.com/v1")))
    (should (equal (heks/openapi--environment-url "tst" choices)
                   "https://tst.example.com"))
    (should (equal (heks/openapi--environment-url "http://other:1" choices)
                   "http://other:1"))
    (should-error (heks/openapi--environment-url "nowhere" choices)
                  :type 'user-error)))

(ert-deftest heks/openapi/a-project-finds-its-own-specification ()
  (let ((root (file-name-as-directory (make-temp-file "heks-ert-proj" t))))
    (unwind-protect
        (progn
          (should-not (heks/openapi-project-spec root))
          (make-directory (expand-file-name "docs" root))
          (write-region "openapi: 3.0.0\n" nil (expand-file-name "docs/openapi.yml" root))
          (should (equal (heks/openapi-project-spec root)
                         (expand-file-name "docs/openapi.yml" root)))
          (write-region "openapi: 3.0.0\n" nil (expand-file-name "openapi.yaml" root))
          (should (equal (heks/openapi-project-spec root)
                         (expand-file-name "openapi.yaml" root))))
      (delete-directory root t))))

(ert-deftest heks/openapi/operations-are-offered-as-method-path-and-summary ()
  (let* ((spec (heks/openapi--parse-text
                (concat "{\"paths\":{\"/pets\":{\"get\":{\"summary\":\"List\","
                        "\"responses\":{}},\"post\":{\"responses\":{}}}}}")
                t))
         (choices (heks/openapi--operation-choices spec)))
    (should (equal (mapcar #'car choices) '("GET /pets — List" "POST /pets")))
    (should (equal (plist-get (cdr (car choices)) :method) "get"))))

;;
;; Databases: PostgreSQL and MongoDB, queried and read as grids and charts.
;;

(ert-deftest heks/db/csv-is-read-with-quotes-and-newlines ()
  (should (equal (heks/db-parse-csv "a,b\n1,\"x,\"\"y\"\"\nz\"\n2,\n")
                 '(("a" "b") ("1" "x,\"y\"\nz") ("2" ""))))
  (should (equal (heks/db-parse-csv "") nil)))

(ert-deftest heks/db/documents-become-a-grid-of-their-flattened-keys ()
  (let ((grid (heks/db-documents-grid
               (concat "[{\"a\":1,\"b\":{\"c\":2},\"d\":[1,2],\"t\":{\"$date\":\"x\"}},"
                       "{\"a\":2}]"))))
    (should (equal (car grid) '("a" "b.c" "d" "t")))
    (should (equal (cdr grid) '(("1" "2" "[1,2]" "x") ("2" "" "" "")))))
  (should (equal (heks/db-documents-grid "3") '(("value") ("3")))))

(ert-deftest heks/db/a-select-without-a-limit-gets-one ()
  (should (equal (heks/db-limited "select * from t;" 50)
                 "SELECT * FROM (select * from t) AS heks_q LIMIT 50"))
  (should (equal (heks/db-limited "with a as (select 1) select * from a" 5)
                 "SELECT * FROM (with a as (select 1) select * from a) AS heks_q LIMIT 5"))
  (should (equal (heks/db-limited "select 1 limit 3;" 50) "select 1 limit 3;"))
  (should (equal (heks/db-limited "update t set a = 1" 50) "update t set a = 1")))

(ert-deftest heks/db/a-statement-that-destroys-rows-is-dangerous ()
  (dolist (sql '("DELETE FROM t" "update t set a=1" "drop table x" "TRUNCATE t"
                 "-- hi\ndelete from t"))
    (should (heks/db-dangerous-p sql)))
  (dolist (sql '("select 1" "delete from t where id = 1" "update t set a=1 where b=2"))
    (should-not (heks/db-dangerous-p sql))))

(ert-deftest heks/db/the-statement-at-point-is-the-paragraph-around-it ()
  (with-temp-buffer
    (insert "select 1;\n\nselect 2\nfrom t;\n\nselect 3")
    (goto-char (point-min))
    (search-forward "from")
    (should (equal (heks/db-statement-at-point) "select 2\nfrom t;"))
    (let ((transient-mark-mode t))
      (set-mark (point-min)) (goto-char 9) (activate-mark)
      (should (equal (heks/db-statement-at-point) "select 1")))))

(ert-deftest heks/db/a-chart-is-drawn-in-proportion ()
  (let* ((text (heks/db-chart-text '("k" "n") '(("a" "10") ("b" "5") ("c" "x")) 0 1 20))
         (lines (split-string text "\n" t)))
    (should (= (length lines) 2))
    (should (string-match-p (concat "^a +│ " (make-string 20 ?█) " 10$") (car lines)))
    (should (string-match-p (concat "^b +│ " (make-string 10 ?█) " 5$") (cadr lines)))))

(ert-deftest heks/db/the-schema-offers-tables-and-their-columns ()
  (let ((cache (make-hash-table :test #'equal)))
    (puthash "users" '("id" "email") cache)
    (puthash "orders" '("id" "user_id") cache)
    (should (equal (heks/db--names cache) '("email" "id" "orders" "user_id" "users")))
    (should (equal (heks/db--columns-of "users" cache) '("id" "email")))
    (should-not (heks/db--columns-of "nowhere" cache))
    (should (equal (heks/db--alias-table "u" "select * from users u join orders o on o.user_id = u.id")
                   "users"))
    (should (equal (heks/db--alias-table "o" "select * from users u join orders AS o on 1")
                   "orders"))
    (should-not (heks/db--alias-table "x" "select * from users u"))))

(ert-deftest heks/db/a-diagram-draws-each-foreign-key-from-parent-to-child ()
  (should (equal (heks/db-er-mermaid '(("public.orders" "users" "orders_user_fk")))
                 "erDiagram\n    users ||--o{ public_orders : orders_user_fk\n")))

(ert-deftest heks/db/a-mongo-cursor-is-read-whole ()
  (should (equal (heks/db--mongo-script "db.a.find({x: 1});" 10) "db.a.find({x: 1}).limit(10).toArray()"))
  (should (equal (heks/db--mongo-script "db.a.find().limit(2)" 10) "db.a.find().limit(2).toArray()"))
  (should (equal (heks/db--mongo-script "db.a.aggregate([])" 10) "db.a.aggregate([]).toArray()"))
  (should (equal (heks/db--mongo-script "db.a.countDocuments()" 10) "db.a.countDocuments()"))
  (should (equal (heks/db--mongo-script "1 + 1" 10) "1 + 1")))

(ert-deftest heks/db/the-bars-of-a-svg-chart-are-in-proportion ()
  (require 'svg)
  (let* ((text (with-temp-buffer
                 (svg-print (heks/db-chart-svg '(("a" "10") ("b" "5") ("c" "7")) 0 1 "bar"))
                 (buffer-string)))
         (heights (mapcar #'string-to-number
                          (let ((found nil) (start 0))
                            (while (string-match "<rect[^>]*height=\"\\([0-9.]+\\)\"" text start)
                              (push (match-string 1 text) found)
                              (setq start (match-end 0)))
                            (nreverse found)))))
    (should (= (length heights) 3))
    (should (< (abs (- (nth 1 heights) (/ (nth 0 heights) 2))) 1))
    (should (< (abs (- (nth 2 heights) (* 0.7 (nth 0 heights)))) 1))))

(ert-deftest heks/db/a-grid-is-displayed-and-sorted-by-number ()
  (let ((buffer (heks/db--show "t" '("name" "n") '(("a" "10") ("b" "9") ("c" "100")) nil nil)))
    (with-current-buffer buffer
      (tabulated-list-sort 1)
      (should (equal (mapcar (lambda (entry) (aref (cadr entry) 0)) tabulated-list-entries)
                     '("b" "a" "c")))
      (should (string-match-p "3 rows" mode-name)))
    (kill-buffer buffer)))

(ert-deftest heks/db/a-process-gets-its-input-on-stdin-and-answers-asynchronously ()
  (let ((answer nil))
    (heks/db--spawn '("cat") nil "hello" (lambda (result) (setq answer result)))
    (let ((deadline (+ (float-time) 5)))
      (while (and (not answer) (< (float-time) deadline))
        (accept-process-output nil 0.1)))
    (should (equal (plist-get answer :output) "hello"))
    (should (= (plist-get answer :status) 0))))

(ert-deftest heks/db/no-secret-is-on-the-command-line ()
  (let ((conn '(:type postgres :uri "postgresql://me@db.test/app" :read-only t)))
    (should (equal (heks/db-psql-arguments conn)
                   '("psql" "--no-psqlrc" "--csv" "--pset=pager=off" "--pset=null=∅"
                     "--set=ON_ERROR_STOP=1" "--dbname=postgresql://me@db.test/app" "-f" "-")))
    (should (member "PGOPTIONS=-c default_transaction_read_only=on"
                    (heks/db--environment conn)))
    (should-not (member "PGOPTIONS=-c default_transaction_read_only=on"
                        (heks/db--environment '(:type postgres))))
    (let ((arguments (heks/db-mongo-arguments '(:type mongo :uri "mongodb://h/x") "db.a.find()")))
      (should (equal (seq-take arguments 4)
                     '("mongosh" "--quiet" "--json=relaxed" "mongodb://h/x")))
      (should (string-match-p "db\\.a\\.find()" (car (last arguments)))))))

;;
;; The HTTP playground: history, saved requests, response tools, chaining, smoke.
;;

(ert-deftest heks/http/a-request-file-is-read-into-its-requests ()
  (let* ((text (concat "@host = https://x.test\n\n"
                       "### list\n# @expect 2xx\nGET {{host}}/pets?a=1\nAccept: application/json\n\n"
                       "### create\n# @capture id = .id\nPOST {{host}}/pets\n"
                       "Content-Type: application/json\n\n{\"n\":\n1}\n"))
         (blocks (heks/http-parse text)))
    (should (equal (heks/http-file-variables text) '(("host" . "https://x.test"))))
    (should (= (length blocks) 2))
    (should (equal (plist-get (car blocks) :name) "list"))
    (should (equal (plist-get (car blocks) :method) "GET"))
    (should (equal (plist-get (car blocks) :url) "{{host}}/pets?a=1"))
    (should (equal (plist-get (car blocks) :headers) '(("Accept" . "application/json"))))
    (should (equal (plist-get (car blocks) :expect) "2xx"))
    (should (equal (plist-get (cadr blocks) :captures) '(("id" . ".id"))))
    (should (equal (plist-get (cadr blocks) :body) "{\"n\":\n1}"))
    ;; what is written is what is read back
    (should (equal (heks/http-parse (heks/http-serialize (cadr blocks))) (list (cadr blocks))))
    ;; a bare URL is a GET, and a block with no request is not one
    (should (equal (plist-get (car (heks/http-parse "https://a.test/x")) :method) "GET"))
    (should-not (heks/http-parse "### nothing\n# only a comment\n"))))

(ert-deftest heks/http/a-variable-is-given-a-value-or-named-in-the-error ()
  (let ((resolver (lambda (name) (cdr (assoc name '(("a" . "1") ("b" . "{{a}}2")))))))
    (should (equal (heks/http--substitute "x{{a}}y{{ a }}" resolver) "x1y1"))
    (should (equal (heks/http--substitute "{{b}}" resolver) "12"))
    (let ((err (should-error (heks/http--substitute "{{nope}}" resolver) :type 'user-error)))
      (should (string-match-p "nope" (cadr err))))))

(ert-deftest heks/http/a-path-selects-values-from-a-json-body ()
  (let ((data (json-parse-string
               "{\"a\":{\"b\":[{\"c\":1},{\"c\":2}]},\"k y\":3,\"n\":null}"
               :object-type 'alist :array-type 'array)))
    (should (equal (heks/http-path-values data ".a.b[1].c") '(2)))
    (should (equal (heks/http-path-values data ".a.b[].c") '(1 2)))
    (should (equal (heks/http-path-values data ".a.b[-1].c") '(2)))
    (should (equal (heks/http-path-values data ".[\"k y\"]") '(3)))
    (should (equal (heks/http-path-values data "n") '(:null)))
    (should-not (heks/http-path-values data ".a.nothing"))
    (should (equal (heks/http-path-values data ".") (list data)))
    (should-error (heks/http-path-values data ".a |") :type 'user-error)
    (should (equal (heks/http--leaves data)
                   '((".a.b[0].c" . "1") (".a.b[1].c" . "2") (".[\"k y\"]" . "3") (".n" . "null"))))))

(ert-deftest heks/http/a-status-is-expected-as-a-code-a-class-or-a-list ()
  (should (heks/http-status-matches-p 200 "200"))
  (should (heks/http-status-matches-p 204 "2xx"))
  (should (heks/http-status-matches-p 404 "200, 404"))
  (should-not (heks/http-status-matches-p 500 "2xx"))
  (should-not (heks/http-status-matches-p 201 "200")))

(ert-deftest heks/http/a-saved-request-keeps-no-secret-and-an-edited-one-gets-it-back ()
  (let* ((request (list :method "GET" :url "https://x.test/p?api_key=SECRET&q=1"
                        :shown-url "https://x.test/p?api_key=***&q=1"
                        :headers '(("Authorization" . "Bearer SECRET") ("Accept" . "text/plain"))
                        :secrets '("Authorization")))
         (saved (heks/http--saved-block request "p")))
    (should (equal (plist-get saved :url) "https://x.test/p?api_key={{API_KEY}}&q=1"))
    (should (equal (plist-get saved :headers)
                   '(("Authorization" . "{{AUTHORIZATION}}") ("Accept" . "text/plain"))))
    (should-not (string-match-p "SECRET" (heks/http-serialize saved)))
    (let* ((shown (heks/http--shown-block request "p"))
           (edited (list :method "GET" :url (plist-get shown :url)
                         :headers (plist-get shown :headers) :body nil))
           (restored (heks/http--unmask edited request)))
      (should (equal (plist-get shown :headers)
                     '(("Authorization" . "***") ("Accept" . "text/plain"))))
      (should (equal (plist-get restored :url) "https://x.test/p?api_key=SECRET&q=1"))
      (should (equal (cdr (assoc "Authorization" (plist-get restored :headers)))
                     "Bearer SECRET")))))

(ert-deftest heks/http/the-history-is-per-project-newest-first-and-bounded ()
  (let ((heks/http--history (make-hash-table :test #'equal))
        (heks/http-history-size 2)
        (default-directory "/tmp/heks-ert-history/"))
    (dotimes (index 3)
      (heks/http--record (format "r%d" index)
                         (list :method "GET" :url (format "http://x/%d?k=SECRET" index)
                               :shown-url (format "http://x/%d?k=***" index) :headers nil)
                         (list :status (+ 200 index) :elapsed 0.01 :body "{}")))
    (let ((entries (heks/http--entries)))
      (should (equal (mapcar (lambda (entry) (plist-get entry :title)) entries) '("r2" "r1")))
      (should-not (string-match-p "SECRET" (heks/http--history-label (car entries)))))
    (let ((default-directory "/tmp/heks-ert-other/"))
      (should-not (heks/http--entries)))))

(ert-deftest heks/http/a-captured-value-is-offered-to-the-next-request ()
  (let ((heks/http--captures nil) (default-directory "/tmp/heks-ert-cap/"))
    (heks/http--capture '(("id" . ".data.id") ("missing" . ".nope"))
                        (list :body "{\"data\":{\"id\":42}}"))
    (should (equal (heks/http-capture-value "id") "42"))
    (should-not (heks/http-capture-value "missing"))
    (should (equal (heks/http--substitute "/pets/{{id}}" (heks/http--resolver nil)) "/pets/42"))
    (let ((default-directory "/tmp/heks-ert-cap2/"))
      (should-not (heks/http-capture-value "id")))))

(ert-deftest heks/http/a-smoke-run-passes-what-the-document-documents ()
  (should (equal (heks/http--smoke-verdict 200 '("200")) "pass"))
  (should (equal (heks/http--smoke-verdict 201 '("200")) "fail"))
  (should (equal (heks/http--smoke-verdict 204 nil) "pass"))
  (should (equal (heks/http--smoke-verdict 500 nil) "fail"))
  (should (equal (heks/http--smoke-verdict nil '("200")) "error")))

(ert-deftest heks/http/a-request-in-a-file-is-sent-captured-and-remembered ()
  (let* ((server (make-network-process
                  :name "heks-ert-http3" :server t :host "127.0.0.1" :service t
                  :family 'ipv4 :noquery t
                  :filter (lambda (process _input)
                            (process-send-string
                             process (concat "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                                             "Content-Length: 11\r\nConnection: close\r\n\r\n{\"id\":\"a7\"}"))
                            (delete-process process))))
         (port (process-contact server :service))
         (heks/http--history (make-hash-table :test #'equal))
         (heks/http--captures nil)
         (default-directory temporary-file-directory))
    (unwind-protect
        (with-temp-buffer
          (insert (format "### one\n# @capture id = .id\n# @expect 200\nGET http://127.0.0.1:%d/x\nAuthorization: Bearer S\n"
                          port))
          (goto-char (point-min))
          (heks/http-send-at-point)
          (let ((deadline (+ (float-time) 5)))
            (while (and (not (heks/http--entries)) (< (float-time) deadline))
              (accept-process-output nil 0.1)))
          (should (= (plist-get (car (heks/http--entries)) :status) 200))
          (should (equal (heks/http-capture-value "id") "a7")))
      (delete-process server))))

(ert-deftest heks/http/a-smoke-run-tabulates-what-passed-failed-and-was-skipped ()
  (let* ((server (make-network-process
                  :name "heks-ert-http4" :server t :host "127.0.0.1" :service t
                  :family 'ipv4 :noquery t
                  :filter (lambda (process input)
                            (process-send-string
                             process (if (string-match-p "\\`GET /ok" input)
                                         "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
                                       "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"))
                            (delete-process process))))
         (port (process-contact server :service))
         (heks/http--history (make-hash-table :test #'equal))
         (default-directory temporary-file-directory)
         (spec (heks/openapi--parse-text
                (concat "{\"paths\":{"
                        "\"/ok\":{\"get\":{\"responses\":{\"200\":{\"description\":\"d\"}}}},"
                        "\"/gone\":{\"get\":{\"responses\":{\"200\":{\"description\":\"d\"}}}},"
                        "\"/pets/{id}\":{\"get\":{\"parameters\":[{\"name\":\"id\",\"in\":\"path\","
                        "\"required\":true,\"schema\":{\"type\":\"string\"}}],"
                        "\"responses\":{\"200\":{\"description\":\"d\"}}}}}}")
                t)))
    (unwind-protect
        (with-temp-buffer
          (heks/http--smoke-next (current-buffer) spec (format "http://127.0.0.1:%d" port)
                                 (heks/openapi-operations spec) nil nil)
          (let ((deadline (+ (float-time) 8)))
            (while (and (not (get-buffer "*HTTP smoke*")) (< (float-time) deadline))
              (accept-process-output nil 0.1)))
          (with-current-buffer "*HTTP smoke*"
            (let ((rows (mapcar (lambda (entry) (cadr entry)) tabulated-list-entries)))
              (should (equal (mapcar (lambda (row) (substring-no-properties (aref row 0))) rows)
                             '("✗" "✓" "–")))
              (should (equal (mapcar (lambda (row) (aref row 2)) rows) '("/gone" "/ok" "/pets/{id}")))
              (should (equal (aref (nth 0 rows) 3) "404"))
              (should (string-match-p "id" (aref (nth 2 rows) 5)))
              (should (string-match-p "1 ✓ 1 ✗ 1 skipped" mode-name)))))
      (delete-process server)
      (when (get-buffer "*HTTP smoke*") (kill-buffer "*HTTP smoke*")))))

(ert-deftest heks/db/the-history-remembers-a-statement-once-per-project-newest-first ()
  (let ((heks/db--history (make-hash-table :test #'equal))
        (heks/db-history-size 2)
        (default-directory temporary-file-directory)
        (local '(:name "local" :type postgres)))
    (heks/db--remember local "select 1")
    (heks/db--remember local "select 2")
    (heks/db--remember local "select 1")
    (should (equal (mapcar (lambda (entry) (plist-get entry :code)) (heks/db--entries))
                   '("select 1" "select 2")))
    (heks/db--remember local "select 3")
    (should (equal (mapcar (lambda (entry) (plist-get entry :code)) (heks/db--entries))
                   '("select 3" "select 1")))
    (let ((default-directory (file-name-as-directory (expand-file-name "elsewhere" temporary-file-directory))))
      (should-not (heks/db--entries)))))

(ert-deftest heks/db/a-grid-is-narrowed-by-a-regexp-over-the-whole-row ()
  (let ((rows '(("ann" "paris") ("bob" "oslo") ("cy" "Paris")))
        (entries '((1 ["ann" "paris"]) (2 ["bob" "oslo"]) (3 ["cy" "Paris"]))))
    (should (equal (mapcar #'car (heks/db--filter-entries entries rows "paris")) '(1 3)))
    (should (equal (mapcar #'car (heks/db--filter-entries entries rows "^bob")) '(2)))
    (should (equal (mapcar #'car (heks/db--filter-entries entries rows "")) '(1 2 3)))))

(ert-deftest heks/db/a-table-name-is-split-into-schema-and-table ()
  (should (equal (heks/db--split-name "users") '("public" . "users")))
  (should (equal (heks/db--split-name "sales.orders") '("sales" . "orders")))
  (should (equal (heks/db--split-name "\"My Schema\".\"T\"") '("My Schema" . "T"))))

(ert-deftest heks/menus/the-modules-do-not-load-transient ()
  "Reading a module must not load `transient', only a menu may need it.
Requiring it at read time loads Emacs' copy ahead of Elpaca's activation,
which Elpaca reports on every start."
  (should-not heks-ert--transient-loaded-by-modules))

(ert-deftest heks/noise/a-package-file-with-no-cookie-is-logged-and-not-shown ()
  "Emacs 32 warns whenever it loads a file with no `lexical-binding' cookie.
For a package's file there is nobody here to fix it, so the warning is
logged rather than shown at every start."
  (require 'warnings)
  (should (warning-suppress-p '(files missing-lexbind-cookie "/x/y.el")
                              warning-suppress-types)))

(ert-deftest heks/menus/the-transient-menus-are-defined ()
  (require 'transient)
  (dolist (menu '(heks/db-menu heks/http-response-menu heks/openapi-http-menu))
    (should (fboundp menu)))
  (should (string-match-p "no environment" (heks/openapi--menu-title))))

;;
;; Highlighting, SQLite, scripts, and curl in and out.
;;

(ert-deftest heks/db/a-cell-is-coloured-by-what-it-holds ()
  (should (eq (heks/db--cell-face "∅") 'shadow))
  (should (eq (heks/db--cell-face "t") 'font-lock-keyword-face))
  (should (eq (heks/db--cell-face "-12.5") 'font-lock-constant-face))
  (should (eq (heks/db--cell-face "2026-12-10 14:03:00+01") 'font-lock-type-face))
  (should (eq (heks/db--cell-face "123e4567-e89b-12d3-a456-426614174000") 'shadow))
  (should (eq (heks/db--cell-face "{\"a\":1}") 'font-lock-string-face))
  (should-not (heks/db--cell-face "plain"))
  (should (equal (get-text-property 0 'face (heks/db--display "∅")) 'shadow))
  (should-not (heks/db--numeric-column-p '(("∅") ("")) 0))
  (should (heks/db--numeric-column-p '(("1") ("∅") ("2")) 0))
  (should (equal (heks/db--csv-encode '("a") '(("∅") ("x,y"))) "a\n\n\"x,y\"\n")))

(ert-deftest heks/db/sqlite-is-run-by-its-own-program-and-a-connection-says-which ()
  (should (equal (heks/db-sqlite-arguments '(:type sqlite :file "/tmp/x.db" :read-only t))
                 '("sqlite3" "-bail" "-csv" "-header" "-nullvalue" "∅" "-readonly" "/tmp/x.db")))
  (should-error (heks/db-sqlite-arguments '(:type sqlite)) :type 'user-error)
  (let ((heks/db-connections '(("pg" :type postgres :uri "u")
                               ("lite" :type sqlite :file "/tmp/x.db")
                               ("m" :type mongo :uri "mongodb://h")))
        (heks/db--adhoc nil))
    (with-temp-buffer
      (sql-mode)
      (should (equal (plist-get (heks/db--connection) :name) "pg"))
      (setq heks/db--choice "lite")
      (should (eq (plist-get (heks/db--connection) :type) 'sqlite))
      (heks/db--open-sqlite "/tmp/y.db")
      (should (equal (plist-get (heks/db--connection) :file) "/tmp/y.db"))
      (should (eq (plist-get (heks/db--connection) :type) 'sqlite)))
    (with-temp-buffer
      (js-mode)
      (should (equal (plist-get (heks/db--connection) :name) "m")))))

(ert-deftest heks/db/sqlite-answers-a-grid-with-its-nulls-marked-and-has-a-schema ()
  (skip-unless (executable-find "sqlite3"))
  (let* ((file (make-temp-file "heks-ert-" nil ".db"))
         (connection (list :name "t" :type 'sqlite :file file))
         (ask (lambda (code)
                (let ((answer nil))
                  (heks/db--query connection code (lambda (&rest result) (setq answer (or result 'none))) t)
                  (let ((deadline (+ (float-time) 8)))
                    (while (and (not answer) (< (float-time) deadline))
                      (accept-process-output nil 0.1)))
                  answer))))
    (unwind-protect
        (progn
          (funcall ask "create table t(a integer primary key, b text); insert into t values (1,'x'),(2,NULL);")
          (should (equal (seq-take (funcall ask "select * from t order by a") 2)
                         '(("a" "b") (("1" "x") ("2" "∅")))))
          (should (equal (seq-take (funcall ask (heks/db--script 'sqlite "create table u(z); select * from t;")) 2)
                         '(("a" "b") (("1" "x") ("2" "∅")))))
          (should (equal (nth 1 (funcall ask (heks/db--sql-for connection 'tables)))
                         '(("main" "t" "table") ("main" "u" "table"))))
          (should (equal (car (nth 1 (funcall ask (heks/db--sql-for connection 'columns "main" "t"))))
                         '("0" "a" "INTEGER" "" "" "PK")))
          (should (member '("main" "t" "b") (nth 1 (funcall ask (heks/db--sql-for connection 'names)))))
          (should (string-match-p "SCAN" (mapconcat #'identity (mapcar #'car (nth 1 (funcall ask "explain query plan select * from t where b = 'x'"))) "\n"))))
      (delete-file file))))

(ert-deftest heks/db/a-script-shows-only-the-answer-of-its-last-statement ()
  (should (equal (heks/db--script 'sqlite "create table a(x); insert into a values(1); select * from a;")
                 ".output /dev/null\ncreate table a(x);\ninsert into a values(1);\n.output stdout\nselect * from a;\n"))
  (should (equal (heks/db--script 'postgres "begin; select 1")
                 "\\o /dev/null\nbegin;\n\\o\nselect 1;\n"))
  (should (equal (heks/db--script 'sqlite "select 1;") "select 1;"))
  (should (equal (heks/db--script 'mongo "a; b") "a; b")))

(ert-deftest heks/db/a-script-is-split-where-the-semicolons-are-statements ()
  (should (equal (heks/db--statements "select 1; select ';' as x;") '("select 1" "select ';' as x")))
  (should (equal (heks/db--statements "select 'it''s; ok', \"a;b\" from t") '("select 'it''s; ok', \"a;b\" from t")))
  (should (equal (heks/db--statements "select E'it\\'s; ok'; select 2") '("select E'it\\'s; ok'" "select 2")))
  (should (equal (heks/db--statements "create function f() returns int as $$ select 1; select 2 $$ language sql; select f()")
                 '("create function f() returns int as $$ select 1; select 2 $$ language sql" "select f()")))
  (should (equal (heks/db--statements "do $fn$ begin; end $fn$; select $1") '("do $fn$ begin; end $fn$" "select $1")))
  (should (equal (heks/db--statements "select 1 -- a;b\n; select 2 /* ; */ ;") '("select 1 -- a;b" "select 2 /* ; */")))
  (should (equal (heks/db--statements "select 1; -- done") '("select 1")))
  (should-not (heks/db--statements "  ;; -- nothing\n")))

(ert-deftest heks/db/a-script-keeps-a-semicolon-in-a-string-and-a-trailing-comment-out-of-the-way ()
  (should (equal (heks/db--script 'postgres "select 'a;b' as x") "select 'a;b' as x"))
  (should (equal (heks/db--script 'postgres "select 1 as a; select 2 as b; -- done")
                 "\\o /dev/null\nselect 1 as a;\n\\o\nselect 2 as b;\n"))
  (should (equal (heks/db--script 'postgres "select 1; select 2 -- last")
                 "\\o /dev/null\nselect 1;\n\\o\nselect 2 -- last\n;\n")))

(ert-deftest heks/db/a-select-is-limited-whatever-its-comments-and-kind ()
  (should (equal (heks/db-limited "-- list\nselect * from t" 5)
                 "SELECT * FROM (-- list\nselect * from t) AS heks_q LIMIT 5"))
  (should (equal (heks/db-limited "/* c */ select * from t" 5)
                 "SELECT * FROM (/* c */ select * from t) AS heks_q LIMIT 5"))
  (should (equal (heks/db-limited "select * from t -- c" 5)
                 "SELECT * FROM (select * from t -- c\n) AS heks_q LIMIT 5"))
  (should (equal (heks/db-limited "table t" 5) "SELECT * FROM (table t) AS heks_q LIMIT 5"))
  (should (equal (heks/db-limited "values (1)" 5) "SELECT * FROM (values (1)) AS heks_q LIMIT 5"))
  (should (equal (heks/db-limited "select ';'" 5) "SELECT * FROM (select ';') AS heks_q LIMIT 5"))
  (should (equal (heks/db-limited "select id into temp x from t" 5) "select id into temp x from t"))
  (should (equal (heks/db-limited "select 1; select 2" 5) "select 1; select 2")))

(ert-deftest heks/db/the-tag-psql-prints-after-returned-rows-is-not-a-row ()
  (should (equal (heks/db--split-tag '(("3" "z") ("INSERT 0 1")))
                 '((("3" "z")) "INSERT 0 1")))
  (should (equal (heks/db--split-tag '(("1") ("UPDATE 2"))) '((("1")) "UPDATE 2")))
  (should (equal (heks/db--split-tag nil) '(nil nil)))
  (should (equal (heks/db--split-tag '(("1") ("two"))) '((("1") ("two")) nil))))

(ert-deftest heks/db/an-error-is-said-by-its-own-line-without-psqls-prefix ()
  (should (equal (heks/db--error-summary "psql:<stdin>:1: ERROR:  relation \"x\" does not exist\nLINE 1: x\n  ^")
                 "ERROR:  relation \"x\" does not exist"))
  (should (equal (heks/db--error-summary
                  (concat "psql: error: connection to server at \"h\", port 1 failed: could not initiate GSSAPI security context\n"
                          "connection to server at \"h\", port 1 failed: FATAL:  database \"d\" does not exist"))
                 "FATAL:  database \"d\" does not exist"))
  (should (equal (heks/db--error-summary "Parse error near line 1: no such table: nope") "Parse error near line 1: no such table: nope"))
  (should-not (string-match-p "psql:<stdin>" (heks/db--clean-error "psql:<stdin>:3: ERROR:  x"))))

(ert-deftest heks/db/postgres-is-not-asked-for-kerberos-unless-the-user-says-so ()
  (should (member "PGGSSENCMODE=disable" (heks/db--environment '(:type postgres))))
  (should-not (heks/db--environment '(:type sqlite)))
  (should-not (heks/db--environment '(:type mongo)))
  (let ((process-environment (cons "PGGSSENCMODE=require" process-environment)))
    (should-not (member "PGGSSENCMODE=disable" (heks/db--environment '(:type postgres))))))

(ert-deftest heks/db/a-statement-is-called-by-its-comment-or-else-by-its-text ()
  (should (equal (heks/db--title "-- the one I want\nselect 1") "the one I want"))
  (should (equal (heks/db--title "/* top n */ select 1") "top n"))
  (should (equal (heks/db--title "--\nselect\n  1 +   2") "select 1 + 2"))
  (should (equal (heks/db--title "select\n  1 +   2") "select 1 + 2"))
  (should (<= (length (heks/db--title (make-string 100 ?x))) 40)))

(ert-deftest heks/db/a-name-is-quoted-when-sql-would-not-take-it-bare ()
  (should (equal (heks/db--sql-ident "orders") "orders"))
  (should (equal (heks/db--sql-ident "My Schema") "\"My Schema\""))
  (should (equal (heks/db--sql-ident "Select") "\"Select\""))
  (should (equal (heks/db--sql-ident "user") "\"user\""))
  (should (equal (heks/db--sql-ident "order") "\"order\""))
  (should (equal (heks/db--sql-ident "a\"b") "\"a\"\"b\"")))

(ert-deftest heks/db/a-schema-qualified-name-completes-whole ()
  (let* ((heks/db-connections '(("c" :type postgres :uri "u")))
         (cache (make-hash-table :test #'equal))
         (heks/db--caches (list (cons "c" cache))))
    (puthash "customers" '("id" "name") cache)
    (puthash "sales.orders" '("id" "customer_id") cache)
    (puthash "\"My Schema\".\"Weird Name\"" '("id") cache)
    (with-temp-buffer
      (sql-mode)
      (insert "select * from sales.o")
      (let ((result (heks/db-completion-at-point)))
        (should (= (nth 0 result) (1+ (string-match "sales" (buffer-string)))))
        (should (member "sales.orders" (nth 2 result))))
      (erase-buffer)
      (insert "select c.na from customers c")
      (goto-char (point-min)) (search-forward "c.na")
      (should (equal (nth 2 (heks/db-completion-at-point)) '("id" "name"))))))

(ert-deftest heks/db/a-mongosh-error-is-said-by-its-message-not-by-its-json ()
  (should (equal (heks/db--error-summary
                  (concat "{\n  \"errorLabelSet\": {},\n  \"errorResponse\": {\n    \"ok\": 0,\n"
                          "    \"errmsg\": \"Unrecognized pipeline stage name: '$noSuchStage'\",\n    \"code\": 40324\n  }\n}"))
                 "Unrecognized pipeline stage name: '$noSuchStage'"))
  (should (equal (heks/db--error-summary
                  "{\n  \"message\": \"foo is not defined\",\n  \"stack\": \"@(shell eval):242\\n ^\",\n  \"name\": \"ReferenceError\"\n}")
                 "ReferenceError: foo is not defined"))
  (should (equal (heks/db--error-summary "MongoNetworkError: connect ECONNREFUSED 127.0.0.1:1")
                 "MongoNetworkError: connect ECONNREFUSED 127.0.0.1:1")))

(ert-deftest heks/db/a-password-in-a-uri-is-not-on-the-command-line ()
  (let ((connection '(:type postgres :uri "postgresql://app:s%40ecret@db.test:5432/app?sslmode=require")))
    (should (member "--dbname=postgresql://app@db.test:5432/app?sslmode=require"
                    (heks/db-psql-arguments connection)))
    (should-not (string-match-p "ecret" (string-join (heks/db-psql-arguments connection) " ")))
    (should (member "PGPASSWORD=s@ecret" (heks/db--environment connection))))
  (should (member "--dbname=postgresql://me@h/db"
                  (heks/db-psql-arguments '(:type postgres :uri "postgresql://me@h/db"))))
  (should-not (seq-some (lambda (entry) (string-prefix-p "PGPASSWORD" entry))
                        (heks/db--environment '(:type postgres :uri "postgresql://me@h/db")))))

(ert-deftest heks/db/a-script-is-dangerous-if-any-of-its-statements-is ()
  (should (heks/db-dangerous-p "select 1; delete from t"))
  (should (heks/db-dangerous-p "select 1;\ndrop table x;"))
  (should-not (heks/db-dangerous-p "select 1; delete from t where a = 1;")))

(defun heks-ert--face-at (position)
  "Return the faces of the character at POSITION as a list."
  (ensure-list (get-text-property position 'face)))

(ert-deftest heks/db/sql-and-mongo-scripts-get-their-own-highlighting ()
  (with-temp-buffer
    (sql-mode)
    (heks/db-setup)
    (insert "select a::int, $1, data->>'k' from t returning x")
    (font-lock-mode 1)
    (font-lock-ensure)
    (goto-char (point-min))
    (search-forward "::")
    (should (memq 'font-lock-type-face (heks-ert--face-at (point))))
    (search-forward "$1")
    (should (memq 'font-lock-variable-name-face (heks-ert--face-at (1- (point)))))
    (search-forward "->>")
    (should (memq 'font-lock-builtin-face (heks-ert--face-at (1- (point))))))
  (with-temp-buffer
    (js-mode)
    (setq buffer-file-name "/tmp/heks-ert.mongo")
    (heks/db-mongo-setup)
    (insert "db.users.find({age: {$gt: ObjectId('x')}}); db.users.drop()")
    (font-lock-mode 1)
    (font-lock-ensure)
    (goto-char (point-min))
    (search-forward "$gt")
    (should (memq 'font-lock-builtin-face (heks-ert--face-at (- (point) 2))))
    (search-forward "ObjectId")
    (should (memq 'font-lock-type-face (heks-ert--face-at (- (point) 2))))
    (search-forward "drop")
    (should (memq 'warning (heks-ert--face-at (- (point) 2))))
    (set-buffer-modified-p nil)))

(ert-deftest heks/http/a-request-file-is-highlighted-method-url-secret-and-body ()
  (with-temp-buffer
    (heks/http-mode)
    (insert "### x\n# @expect 2xx\nPOST {{base}}/p?a=1\nAuthorization: Bearer T\n"
            "Content-Type: application/json\n\n{\"k\": 42, \"s\": \"v\", \"b\": true}\n")
    (font-lock-mode 1)
    (font-lock-ensure)
    (let ((at (lambda (text &optional offset)
                (goto-char (point-min))
                (search-forward text)
                (heks-ert--face-at (- (point) (or offset 1))))))
      (should (memq 'font-lock-function-name-face (funcall at "POST")))
      (should (memq 'font-lock-constant-face (funcall at "{{base}}")))
      (should (memq 'font-lock-variable-name-face (funcall at "a=" 2)))
      (should (memq 'warning (funcall at "Bearer")))
      (should (memq 'font-lock-type-face (funcall at "Content-Type")))
      (should (memq 'font-lock-property-name-face (funcall at "\"k\"" 2)))
      (should (memq 'font-lock-string-face (funcall at "\"v\"" 2)))
      (should (memq 'font-lock-constant-face (funcall at "42")))
      (should (memq 'font-lock-keyword-face (funcall at "true"))))))

(ert-deftest heks/http/a-curl-command-becomes-a-request ()
  (let ((block (heks/http-parse-curl
                (concat "curl -sS -X PUT 'https://x.test/a?b=1' \\\n"
                        "  -H 'Content-Type: application/json' -H \"X-Id: 7\" \\\n"
                        "  --data-raw '{\"a\": \"b c\"}'"))))
    (should (equal (plist-get block :method) "PUT"))
    (should (equal (plist-get block :url) "https://x.test/a?b=1"))
    (should (equal (plist-get block :headers)
                   '(("Content-Type" . "application/json") ("X-Id" . "7"))))
    (should (equal (plist-get block :body) "{\"a\": \"b c\"}")))
  ;; a body with no method is a POST, as curl has it, and -u is a Basic header
  (let ((block (heks/http-parse-curl "curl https://x.test/p -u me:pw -d a=1 -d b=2")))
    (should (equal (plist-get block :method) "POST"))
    (should (equal (plist-get block :body) "a=1&b=2"))
    (should (equal (cdr (assoc "Authorization" (plist-get block :headers))) "Basic bWU6cHc=")))
  (should (equal (plist-get (heks/http-parse-curl "curl https://x.test/") :method) "GET"))
  (should-error (heks/http-parse-curl "curl -s") :type 'user-error))

(ert-deftest heks/http/a-pasted-secret-works-this-session-and-is-not-saved ()
  (let* ((heks/http--session-secrets nil)
         (request (list :method "GET" :url "https://x.test" :shown-url "https://x.test"
                        :headers '(("Authorization" . "Bearer S")) :secrets '("Authorization"))))
    (heks/http--keep-secrets request)
    (should (equal (funcall (heks/http--resolver nil) "AUTHORIZATION") "Bearer S"))
    (should-not (string-match-p "Bearer S" (heks/http-serialize (heks/http--saved-block request "x"))))))

(ert-deftest heks/db/the-mongo-scripts-name-their-collection-and-destroy-nothing ()
  (should (equal (heks/db--for-collection "db.getCollection(NAME).x()" "a\"b")
                 "db.getCollection(\"a\\\"b\").x()"))
  (dolist (code (list heks/db--fields-code heks/db--indexes-code))
    (should-not (heks/db-dangerous-p (heks/db--for-collection code "c") 'mongo))
    (should (string-match-p "db\\.getCollection(\"c\")" (heks/db--for-collection code "c")))
    (should-not (let ((case-fold-search nil)) (string-match-p "NAME" (heks/db--for-collection code "c"))))))

(unless (getenv "HEKS_ERT_NO_RUN")
  (ert-run-tests-batch-and-exit))

;;; heks-emacs-ert.el ends here
