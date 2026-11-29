;;; dev-docstring.el --- Javadoc, KDoc, Rust and Scheme docstrings, rendered in place -*- lexical-binding: t -*-

;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:

;; A docstring is written in one syntax and read in another.  A Javadoc or
;; KDoc comment is HTML and at-tags around prose; a Scheme docstring is a
;; string literal whose prose is often Texinfo.  Read as source, both are
;; harder than the documentation they carry.
;;
;; This module renders them in the buffer they are written in, the way
;; `live.el' renders a table: an overlay with a `display' string replaces
;; the comment or the string while point is elsewhere, and the source comes
;; back the moment point enters it, so editing never sees the rendering and
;; saving never writes it.  What is shown is the documentation as a reader
;; wants it -- prose in the sans-serif family and in italic, signatures and
;; code in the monospace one with the language's own colours, headings and
;; links in the palette's colours -- and the syntax around it is read rather
;; than shown:
;; a Javadoc/KDoc comment loses its `/**', ` * ' gutter and `*/', its HTML
;; and `{@code x}'/`@link Target label}' tags are read as prose and code, and
;; its `@param'/`@return'/`@throws' blocks become the sections an IDE puts
;; around them; a Scheme docstring loses its quotes and its Texinfo
;; `@deffn'/`@itemize'/`@example'/`@code' commands become signatures, lists,
;; code blocks and inline markup; and a Rust doc comment loses its `///' or
;; `//!', the `# ' scaffolding of the examples rustdoc compiles without
;; showing, and the link definitions rustdoc keeps to itself, leaving the
;; Markdown it is written in.

;; The prose is italic in every language.  A docstring is a quotation of the
;; code it documents, and the slope is what says so at a glance; the code,
;; the signatures and the headings stay upright, and emphasis is heavier than
;; the prose around it.
;;
;; The rendering is a pure function of the docstring's text, cached by that
;; text, so a comment that has not changed is laid out once however often
;; jit-lock asks about it.  Only the docstrings in the region being
;; fontified are looked at, a docstring larger than
;; `heks/docstring-max-size' is left as source, and a rendering that fails
;; leaves the source alone rather than half a document.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defgroup heks/docstring nil
  "Javadoc, KDoc, Rust and Scheme docstrings and comments, rendered in place."
  :group 'heks)

(defcustom heks/docstring-max-size 20000
  "Largest docstring, in characters, that is rendered.
A larger one is left as source: a documentation comment is not a place
where a layout pass should be allowed to take a noticeable amount of time."
  :type 'natnum
  :group 'heks/docstring)

(defcustom heks/docstring-cache-size 128
  "How many rendered docstrings are kept.
The cache is by text, so the entries are whole rendered documents; a
project that changes its comments often would otherwise keep every version
of every comment read this session."
  :type 'natnum
  :group 'heks/docstring)

(defcustom heks/docstring-languages '(jvm scheme rust elisp)
  "The docstring syntaxes this renders.
`jvm' is Java and Kotlin, `scheme' is Scheme and Guile, `rust' is Rust,
`elisp' is Emacs Lisp.  A language left out is left as source, with its
comments still read when `heks/docstring-comments' says so."
  :type '(set (const jvm) (const scheme) (const rust) (const elisp))
  :group 'heks/docstring)

(defcustom heks/docstring-comments t
  "Render ordinary comments as well as docstrings.
A comment that is not documentation -- a `//' run, a `/* ... */' block,
a Scheme `;' run -- is shown as the Markdown it is written in, with the
same faces and the same readers: prose in italic, `code' and fenced
examples in the monospace face, lists and headings laid out.  A comment
that follows code on its line is left alone, and so is a documentation
comment, which the docstring readers draw."
  :type 'boolean
  :group 'heks/docstring)

(defcustom heks/docstring-comment-languages '(jvm scheme rust elisp)
  "The languages whose ordinary comments are rendered.
Only read when `heks/docstring-comments' is non-nil; a language left out
keeps its comments as source."
  :type '(set (const jvm) (const scheme) (const rust) (const elisp))
  :group 'heks/docstring)

(defconst heks/docstring-signature-width 80
  "Width at which a long signature in a rendered docstring is broken.")

;;
;; ====== The faces a rendered docstring reads with ======
;;
;; Each face inherits one the palette already paints -- the prose family,
;; the monospace one, a heading's colour, a link -- so a rendered docstring
;; changes with the theme like the text around it, and nothing here is a
;; colour of its own.

(defface heks/docstring-prose '((t :inherit (variable-pitch italic)))
  "Face of the prose of a rendered docstring.

The prose is italic in every language this reads, and the code, the
signatures and the headings are not: a quotation of the documentation,
set apart from the code it documents.")

(defface heks/docstring-code '((t :inherit fixed-pitch))
  "Face of the code and signatures of a rendered docstring.")

(defface heks/docstring-heading
  '((t :inherit (variable-pitch font-lock-function-name-face) :weight bold))
  "Face of a heading in a rendered docstring.")

(defface heks/docstring-strong '((t :inherit (variable-pitch bold) :slant normal))
  "Face of strong text in a rendered docstring.

Upright, because the prose around it is already italic.")

(defface heks/docstring-emphasis '((t :inherit (variable-pitch italic bold)))
  "Face of emphasised text in a rendered docstring.

Bold, because the prose around it is already italic.")

(defface heks/docstring-link '((t :inherit (variable-pitch link)))
  "Face of a link in a rendered docstring.")

;;
;; ====== HTML entities ======
;;

(defconst heks/docstring--entities
  '(("&nbsp;" . " ") ("&lt;" . "<") ("&gt;" . ">") ("&quot;" . "\"")
    ("&apos;" . "'") ("&hellip;" . "…") ("&ndash;" . "–")
    ("&mdash;" . "—") ("&lsquo;" . "‘") ("&rsquo;" . "’")
    ("&ldquo;" . "“") ("&rdquo;" . "”") ("&times;" . "×")
    ("&middot;" . "·") ("&copy;" . "©") ("&reg;" . "®")
    ("&amp;" . "&"))
  "The HTML entities Javadoc writes that have a plain character.

`&amp;' is last on purpose: unescaping it first would turn `&amp;lt;' into
`&lt;' and then into a `<', which is not what the documentation said.")

(defun heks/docstring--unescape-entities (text)
  "Return TEXT with the HTML entities documentation uses turned into characters."
  (let ((text (heks/docstring--replace
               "&#x\\([0-9a-fA-F]+\\);\\|&#\\([0-9]+\\);"
               (lambda (match)
                 (let ((hex (match-string 1 match)))
                   (let ((code (string-to-number (or hex (match-string 2 match))
                                                 (if hex 16 10))))
                     (if (and (> code 0) (< code #x110000))
                         (char-to-string code)
                       match))))
               text)))
    (dolist (entity heks/docstring--entities)
      (setq text (string-replace (car entity) (cdr entity) text)))
    text))

(defun heks/docstring--one-line (text)
  "Return TEXT with its runs of whitespace, newlines included, as one space."
  (replace-regexp-in-string "[ \t\n]+" " " (string-trim text)))

(defun heks/docstring--replace (regexp rep text)
  "Return TEXT with REGEXP replaced by REP, inserted as what it is.

REP is a function of the whole match, and what it returns is inserted as
written.  `replace-regexp-in-string' reads a backslash in a replacement
-- including one that a replacement function returns -- as the start of
an escape, and the documentation read here is full of backslashes.

A match that is empty takes one character with it, so that the loop ends."
  (let ((out '()) (start 0) (limit (length text)))
    (while (and (< start limit) (string-match regexp text start))
      (let ((beg (match-beginning 0))
            (end (match-end 0)))
        (push (substring text start beg) out)
        ;; The callback reads its groups with `match-string', whose positions
        ;; are those of the match in TEXT; matching the matched text again
        ;; puts them where the callback's own string has them.
        (let ((matched (match-string 0 text)))
          (string-match regexp matched)
          (push (funcall rep matched) out))
        (if (= beg end)
            (progn (push (substring text beg (min limit (1+ beg))) out)
                   (setq start (min limit (1+ beg))))
          (setq start end))))
    (push (substring text start) out)
    (apply #'concat (nreverse out))))

;;
;; ====== Texinfo becomes Markdown ======
;;

(defconst heks/docstring--texinfo-commands
  '("code" "var" "samp" "example" "lisp" "smallexample" "smalllisp" "verbatim"
    "deffn" "deffnx" "defun" "defmac" "defspec" "defvar" "defopt" "defvr" "deftp"
    "deftypefn" "deftypefun" "deftypevr" "deftypemethod" "deftypevar"
    "deftypeop" "emph" "dfn" "cite" "strong" "b" "i" "t" "r" "w" "sc"
    "math" "acronym" "file" "command" "option" "env" "kbd" "key" "xref"
    "ref" "pxref" "uref" "url" "indicateurl" "dots" "result" "print"
    "error" "expansion" "point" "table" "itemize" "enumerate" "item"
    "itemx" "heading" "subheading"
    ;; Scribble, the Texinfo-like syntax Racket docstrings are written in.
    "racket" "tt" "italic" "bold" "tech" "secref" "hash-lang" "literal"
    "litchar")
  "The commands that mark a docstring as Texinfo or Scribble.")

(defconst heks/docstring--texinfo-re
  (concat "\\(?:\\`\\|[^[:alnum:]_{@-]\\)@\\(?:"
          (regexp-opt heks/docstring--texinfo-commands) "\\)\\b")
  "Texinfo and Scribble commands that mark a docstring as written in them.

The character before the at-sign must not be a letter, a digit, `{', `@'
or a hyphen: `{@code x}' is Javadoc's inline tag, not Texinfo's
`@code{x}', and `bug-libtool@example.com' is an address, not an
`@example'.")

(defconst heks/docstring--javadoc-re
  (concat "\\(?:{@\\(?:code\\|link\\|linkplain\\|literal\\|value\\|inheritDoc"
          "\\|docRoot\\|snippet\\)"
          "\\|</?\\(?:p\\|br\\|code\\|pre\\|b\\|i\\|em\\|strong\\|ul\\|ol"
          "\\|li\\|a\\|h[1-6]\\)\\b"
          "\\|^[ \t]*@\\(?:param\\|return\\|returns\\|throws\\|exception\\|see"
          "\\|since\\|author\\|version\\|deprecated\\|sample\\|receiver"
          "\\|property\\|constructor\\)\\b\\)")
  "Javadoc and KDoc syntax that is not Markdown.")

(defun heks/docstring--texinfo-p (text)
  "Return non-nil when TEXT is a Texinfo docstring."
  (let ((case-fold-search nil))
    (and (string-match-p heks/docstring--texinfo-re text) t)))

(defun heks/docstring--javadoc-p (text)
  "Return non-nil when TEXT is written as Javadoc or KDoc.

The test is case-sensitive on purpose: `<B>' in a Java signature is a type
parameter, and reading it as the HTML bold tag would eat it."
  (and (not (heks/docstring--texinfo-p text))
       (string-match-p heks/docstring--javadoc-re text)
       t))

(defconst heks/docstring--texinfo-definitions
  '("deffn" "deffnx" "defun" "defmac" "defspec" "defvar" "defopt" "defvr"
    "deftp" "deftypefn" "deftypefun" "deftypevr" "deftypemethod"
    "deftypevar" "deftypeop")
  "The Texinfo commands that begin a definition line.")

(defun heks/docstring--texinfo-definition-arguments (string)
  "Split STRING, the arguments of a Texinfo definition, into its parts.

Return (QUALIFIERS NAME ARGS): QUALIFIERS are the leading brace groups --
the category of a `@deffn', the type of a `@deftypefun' -- NAME is the
first token that is not one, and ARGS is what is left of the line."
  (let ((qualifiers '())
        (rest (string-trim string)))
    (while (string-match "\\`{\\([^}]*\\)}[ \t]*" rest)
      (push (match-string 1 rest) qualifiers)
      (setq rest (substring rest (match-end 0))))
    (when (string-match "\\`\\(\\S-+\\)[ \t]*\\(.*\\)\\'" rest)
      (list (nreverse qualifiers) (match-string 1 rest) (match-string 2 rest)))))

(defconst heks/docstring--texinfo-inline-commands
  '(("code" . "`") ("samp" . "`") ("command" . "`") ("file" . "`")
    ("option" . "`") ("env" . "`") ("kbd" . "`") ("key" . "`")
    ("t" . "`") ("var" . "*") ("emph" . "*") ("dfn" . "*") ("cite" . "*")
    ("i" . "*") ("strong" . "**") ("b" . "**")
    ;; Texinfo commands whose text is all there is to show.
    ("r" . "") ("w" . "") ("sc" . "") ("math" . "")
    ;; Scribble's own names for the same two kinds.
    ("racket" . "`") ("tt" . "`") ("literal" . "`") ("litchar" . "`")
    ("italic" . "*") ("tech" . "*") ("secref" . "`") ("bold" . "**")
    ("hash-lang" . "") ("smaller" . "") ("larger" . ""))
  "The inline commands of Texinfo and Scribble, and what each stands for.")

(defconst heks/docstring--texinfo-argument-commands
  (append (mapcar #'car heks/docstring--texinfo-inline-commands)
          '("acronym" "ref" "xref" "pxref" "uref" "url" "indicateurl"))
  "The Texinfo and Scribble commands that hold their text in one argument.

`@dots{}' and its neighbours stand for a character rather than for the
text in their braces, so they are not here: unwrapping them would leave
nothing to show.")

(defconst heks/docstring--texinfo-symbols
  '(("@dots{}" . "…") ("@result{}" . "⇒") ("@print{}" . "⊣")
    ("@error{}" . "error→") ("@expansion{}" . "↦") ("@point{}" . "∗")
    ("@equiv{}" . "≡") ("@minus{}" . "−") ("@leq{}" . "≤")
    ("@geq{}" . "≥") ("@nbsp{}" . " ") ("@tie{}" . " "))
  "The Texinfo commands that stand for a character rather than for markup.

`@result{}' is in every Guile transcript, inside an `@example' as well as
outside it, so this is applied to a code block as well as to prose.")

(defun heks/docstring--texinfo-symbols-in (text)
  "Return TEXT with the Texinfo commands that stand for a character replaced."
  (dolist (pair heks/docstring--texinfo-symbols text)
    (setq text (string-replace (car pair) (cdr pair) text))))

(defun heks/docstring--texinfo-quotes (text)
  "Return TEXT with Texinfo's ``double'' and `single' quotes read as quotes.

Guix writes the code inside them, so the quotes are read before the
commands: ``it'' is a quotation and `@code{x}' a quotation of code, not
a stray backtick left in the prose."
  (let ((case-fold-search nil))
    (setq text (heks/docstring--replace
                "``\\([^']*\\)''"
                (lambda (match) (format "\u201c%s\u201d" (match-string 1 match)))
                text))
    (heks/docstring--replace
     "`\\([^`']*\\)'"
     (lambda (match) (format "\u201c%s\u201d" (match-string 1 match)))
     text)))

(defun heks/docstring--texinfo-balanced (text)
  "Return TEXT with the inline commands whose argument nests braces read.

`@code{#{...}#}' and `@code{{\"ok\":false,...}}' hold the braces of the
text they mark, which the simple passes cannot count; the argument is
taken to its matching brace and the braces stay in the code.  A command
whose argument holds none is left to those passes, which read nested
commands inside out."
  (let ((case-fold-search nil)
        (position 0)
        (out '()))
    (while (string-match "@\\([a-zA-Z-]+\\){" text position)
      (let* ((name (match-string 1 text))
             (open (match-end 0))
             (pair (assoc-string name heks/docstring--texinfo-inline-commands))
             (depth 0)
             (index open)
             (end nil))
        (if (not pair)
            (progn (push (substring text position open) out)
                   (setq position open))
          (while (and (< index (length text)) (null end))
            (pcase (aref text index)
              (?{ (cl-incf depth))
              (?} (if (zerop depth) (setq end index) (cl-decf depth))))
            (cl-incf index))
          (if (or (null end) (not (string-match-p "[{}]" (substring text open end))))
              (progn (push (substring text position open) out)
                     (setq position open))
            (push (substring text position (match-beginning 0)) out)
            (push (concat (cdr pair) (substring text open end) (cdr pair)) out)
            (setq position (1+ end))))))
    (push (substring text position) out)
    (apply #'concat (nreverse out))))

(defun heks/docstring--texinfo-inline (text)
  "Turn the inline Texinfo and Scribble commands of TEXT into Markdown.

Both the braces Texinfo writes and the brackets Scribble writes are read,
which is why `@code{x}' and `@racket[x]' both become code.  The pass is
repeated, so `@code{@var{x}}' is turned inside out instead of left half
done, and a command whose brace is never closed is closed at the end of
the line rather than left as `@code{' in the prose."
  (let ((case-fold-search nil) (passes 0) (before nil))
    ;; The quotes are read before the commands they hold, and the commands
    ;; whose argument nests braces before the passes that cannot count them.
    (setq text (heks/docstring--texinfo-balanced text))
    (setq text (heks/docstring--texinfo-quotes text))
    (while (and (not (equal text before)) (< passes 4))
      (setq before text
            passes (1+ passes))
      (dolist (pair heks/docstring--texinfo-inline-commands)
        (dolist (argument '("{\\([^{}]*\\)}" "\\[\\([^][{}]*\\)\\]"))
          (setq text (heks/docstring--replace
                      (concat "@" (car pair) argument)
                      (lambda (match)
                        (concat (cdr pair) (match-string 1 match) (cdr pair)))
                      text)))))
    (setq text (heks/docstring--replace
                "@acronym{\\([^,}]*\\)[^}]*}"
                (lambda (match) (match-string 1 match)) text))
    (setq text (heks/docstring--replace
                "@\\(p?x?ref\\){\\([^},]*\\)[^}]*}"
                (lambda (match)
                  (let ((name (string-trim (match-string 2 match))))
                    (pcase (match-string 1 match)
                      ("pxref" (format "see “%s”" name))
                      ("xref" (format "See “%s”" name))
                      (_ (format "“%s”" name)))))
                text))
    (setq text (heks/docstring--replace
                "@uref{\\([^},]*\\)[ \t]*,[ \t]*\\([^}]*\\)}"
                (lambda (match)
                  (format "[%s](%s)" (match-string 2 match) (match-string 1 match)))
                text))
    (setq text (heks/docstring--replace
                "@uref{\\([^}]*\\)}"
                (lambda (match) (format "<%s>" (match-string 1 match)))
                text))
    (setq text (heks/docstring--replace
                "@\\(?:url\\|indicateurl\\){\\([^}]*\\)}"
                (lambda (match) (format "<%s>" (match-string 1 match))) text))
    (setq text (heks/docstring--texinfo-symbols-in text))
    (setq text (heks/docstring--replace "@\\([{}@]\\)"
                                        (lambda (match) (match-string 1 match))
                                        text))
    ;; A command left open at the end of its line is closed there: the
    ;; docstring said where it began, and one forgotten brace is no reason
    ;; to show `@code{' to the reader.
    (heks/docstring--replace
     "@\\([a-zA-Z-]+\\)[{\\[]\\([^][{}]*\\)\\'"
     (lambda (match)
       (let ((pair (assoc-string (match-string 1 match)
                                 heks/docstring--texinfo-inline-commands)))
         (if pair
             (concat (cdr pair) (match-string 2 match) (cdr pair))
           (match-string 0 match))))
     text)))

(defun heks/docstring--texinfo-plain (text)
  "Return TEXT, a line of a code block, with its inline commands unwrapped.

Markdown cannot show emphasis inside a fenced block, so `@var{x}' is the
name it marks and `@code{y}' the code: the command goes and its text
stays, which is what the Texinfo manual itself shows."
  (let ((case-fold-search nil))
    (setq text (heks/docstring--replace
                "@\\([a-zA-Z-]+\\)[{\\[]\\([^][{}]*\\)\\(?:}\\|\\]\\)"
                (lambda (match)
                  (let ((pair (assoc-string (match-string 1 match)
                                            heks/docstring--texinfo-argument-commands)))
                    (if pair (match-string 2 match) (match-string 0 match))))
                text))
    (heks/docstring--texinfo-symbols-in text)))

(defun heks/docstring--texinfo-join-commands (text)
  "Join the lines of TEXT that a wrapped inline command splits.

A docstring wrapped by hand may close `@code{...}' on the next line, and
read line by line the command would be left half converted.  A line that
ends in an inline command with no closing brace takes the line that
follows it."
  (let ((lines (split-string text "\n"))
        (out '()))
    (while lines
      (let ((line (pop lines)))
        (while (and lines
                    (let ((case-fold-search nil))
                      (and (string-match
                            "@\\([a-zA-Z-]+\\)[{\\[]\\([^][{}]*\\)\\'" line)
                           (assoc-string (match-string 1 line)
                                         heks/docstring--texinfo-argument-commands))))
          (setq line (concat line " " (string-trim (pop lines)))))
        (push line out)))
    (string-join (nreverse out) "\n")))

(defun heks/docstring--texinfo-definition (line)
  "Return LINE, a Texinfo `@def...' line, as a Markdown signature."
  (if (string-match (format "\\`[ \t]*@\\(%s\\)\\(?:[ \t]+\\(.*\\)\\)?[ \t]*\\'"
                            (regexp-opt heks/docstring--texinfo-definitions))
                    line)
      (let* ((parts (heks/docstring--texinfo-definition-arguments
                     (or (match-string 2 line) "")))
             (qualifiers (nth 0 parts))
             (name (or (nth 1 parts) ""))
             (args (or (nth 2 parts) "")))
        (string-trim
         (concat (and qualifiers
                      (concat "*" (mapconcat #'identity qualifiers " ") "* "))
                 (format "**`%s`**" (heks/docstring--texinfo-inline name))
                 (and (not (string-empty-p args))
                      (concat " " (heks/docstring--texinfo-inline args))))))
    line))

(defun heks/docstring--texinfo-to-markdown (text)
  "Turn the Texinfo in TEXT into Markdown, which `gfm-view-mode' can show.

A definition becomes a signature, `@itemize' and `@table' become lists,
`@example' becomes a fenced block of Scheme, and the inline commands
become the emphasis and code they mark.  An item of a list may carry its
text under a bare `@item', as Guile writes it.  A command this does not
know is left as it is written, which is kinder than deleting what it
guessed wrong."
  (let ((in-code nil) (list-kind nil) (number 0) (item nil) (out '()))
    ;; `@end enumerate' may be wrapped between the command and its name, and
    ;; read line by line it would leave the item it ends open.
    (setq text (heks/docstring--replace
                "[ \t]*@end[ \t]*\n[ \t]*"
                (lambda (_match) "\n@end ")
                text))
    ;; And it may end the last line of the block it closes, as Guix writes
    ;; `@result{} "V" @end example', which read line by line never closes.
    (setq text (heks/docstring--replace
                "[ \t]+\\(@end[ \t]+\\(?:example\\|lisp\\|smallexample\\|smalllisp\\|verbatim\\|itemize\\|enumerate\\|table\\)\\)"
                (lambda (match) (concat "\n" (match-string 1 match)))
                text))
    (cl-labels
        ((flush-item ()
           (when item
             (let ((body (heks/docstring--texinfo-inline
                          (string-trim (string-join (nreverse item) " ")))))
               (push (pcase list-kind
                       ('number (cl-incf number) (format "%d. %s" number body))
                       ('code (format "- `%s`" body))
                       (_ (format "- %s" body)))
                     out))
             (setq item nil))))
      (dolist (line (split-string (heks/docstring--texinfo-join-commands
                                   (substring-no-properties text))
                                  "\n"))
        (cond
         ((string-match "\\`[ \t]*@\\(example\\|lisp\\|smallexample\\|smalllisp\\|verbatim\\)[ \t]*\\'" line)
          (flush-item)
          (setq in-code t)
          (push "```scheme" out))
         ((and in-code
               (string-match "\\`[ \t]*@end \\(?:example\\|lisp\\|smallexample\\|smalllisp\\|verbatim\\)[ \t]*\\'" line))
          (setq in-code nil)
          (push "```" out))
         (in-code (push (heks/docstring--texinfo-plain line) out))
         ((string-match "\\`[ \t]*@\\(itemize\\|enumerate\\|table\\)\\(?:[ \t]+\\(.*\\)\\)?[ \t]*\\'" line)
          (flush-item)
          (let ((argument (match-string 2 line)))
            (setq list-kind (pcase (match-string 1 line)
                              ("enumerate" 'number)
                              ("table" (if (and argument
                                                (string-match-p "@code" argument))
                                           'code 'bullet))
                              (_ 'bullet))
                  ;; `@enumerate 0' begins at zero, and the counter is
                  ;; incremented before the first item is written.
                  number (if (and argument
                                  (string-match "\\`[ \t]*\\([0-9]+\\)" argument))
                             (1- (string-to-number (match-string 1 argument)))
                           0))))
         ((string-match "\\`[ \t]*@end \\(?:itemize\\|enumerate\\|table\\)[ \t]*\\'" line)
          (flush-item)
          (setq list-kind nil))
         ((string-match "\\`[ \t]*@itemx?\\(?:[ \t]+\\(.*\\)\\)?[ \t]*\\'" line)
          (flush-item)
          (setq item (list (or (match-string 1 line) ""))))
         ((and item
               (not (string-empty-p (string-trim line)))
               (not (string-match-p "\\`[ \t]*@" line)))
          ;; The text under a bare `@item' belongs to the item above it.
          (push line item))
         ((string-match "\\`[ \t]*@def[a-z]+\\(?:[ \t].*\\)?\\'" line)
          (flush-item)
          (push (heks/docstring--texinfo-definition line) out))
         ((string-match "\\`[ \t]*@\\(sub\\)?heading\\(?:[ \t]+\\(.*\\)\\)?[ \t]*\\'" line)
          (flush-item)
          (push (concat (if (match-string 1 line) "### " "## ")
                        (heks/docstring--texinfo-inline
                         (string-trim (or (match-string 2 line) ""))))
                out))
         ((string-match "\\`[ \t]*@\\(?:c\\|comment\\)\\b.*\\'" line)
          (flush-item))
         ;; A line that is only a block command -- `@quotation', `@group',
         ;; `@end quotation', Scribble's `@;' -- says nothing to show.
         ((string-match "\\`[ \t]*@\\(?:end [a-z]+\\|[a-zA-Z-]+\\)[ \t]*\\'" line) nil)
         (t (flush-item) (push (heks/docstring--texinfo-inline line) out))))
      (flush-item))
    (heks/docstring--squeeze-blank-lines
     (string-trim (string-join (nreverse out) "\n")))))

;;
;; ====== Javadoc and KDoc become Markdown ======
;;

(defconst heks/docstring--javadoc-section-titles
  '((see . "See also")
    (since . "Since")
    (author . "Author")
    (version . "Version")
    (deprecated . "Deprecated")
    (sample . "Sample")
    (receiver . "Receiver")
    (property . "Properties")
    (constructor . "Constructor")
    (suppress . "Suppress warnings")
    (serial . "Serial")
    (serialfield . "Serial field")
    (apinote . "API Note")
    (implspec . "Implementation Requirements")
    (implnote . "Implementation Note"))
  "The section a Javadoc or KDoc block tag becomes, by tag keyword.

The parameters, the return value and the exceptions are not here: they
are the sections `heks/docstring--javadoc-section-order' puts first.")

(defconst heks/docstring--javadoc-hidden-tags '(hidden)
  "The block tags that tell the documentation tool to show nothing.")

(defun heks/docstring--javadoc-title (keyword)
  "Return the section title of the Javadoc block tag KEYWORD, or nil."
  (unless (memq keyword heks/docstring--javadoc-hidden-tags)
    (or (alist-get keyword heks/docstring--javadoc-section-titles)
        (capitalize (symbol-name keyword)))))

(defun heks/docstring--javadoc-pre (text)
  "Turn the `<pre>' blocks of TEXT into fenced code blocks, as an IDE shows them.

The tags are read in lower case: Javadoc writes them that way, and a
case-insensitive `<B>' would be a type parameter and not a bold tag."
  (setq text (replace-regexp-in-string
              "<pre[^>]*>[ \t\n]*{@\\(?:code\\|literal\\)[ \t\n]*"
              "\n```\n" text t))
  (setq text (replace-regexp-in-string
              "[ \t\n]*}[ \t\n]*</pre>" "\n```\n" text t))
  (setq text (replace-regexp-in-string "<pre[^>]*>" "\n```\n" text t))
  (replace-regexp-in-string "</pre>" "\n```\n" text t))

(defun heks/docstring--html-tags (line)
  "Return LINE with the HTML Javadoc writes turned into Markdown.

The tags are read in lower case, as Javadoc writes them: matching `<B>'
here would turn a Java type parameter into bold and eat the name, and a
link's target may hold a backslash, which a replacement string would
read as an escape -- hence the lambdas."
  (let ((case-fold-search nil))
    ;; A table is a table: its rows and cells are read into the Markdown
    ;; that reads as one.
    (setq line (heks/docstring--replace
                "<table[^>]*>\\([^z-a]*?\\)</table>"
                #'heks/docstring--html-table line))
    ;; A link keeps its label, and its target when it has one.
    (setq line (replace-regexp-in-string
                "<a[^>]*href[ \t\n]*=[ \t\n]*\"\\([^\"]+\\)\"[^>]*>\\([^<]*\\)</a>"
                (lambda (match)
                  (let ((target (string-trim (match-string 1 match)))
                        (label (string-trim (match-string 2 match))))
                    (format "[%s](%s)" label target)))
                line t))
    (setq line (replace-regexp-in-string
                "<a[^>]*>\\([^<]*\\)</a>"
                (lambda (match) (match-string 1 match)) line t))
    (setq line (replace-regexp-in-string
                "<h\\([1-6]\\)[^>]*>\\(.*?\\)</h\\1>"
                (lambda (match) (match-string 2 match)) line t))
    (dolist (pair '(("<p\\(?:\\s-+[^>]*\\)?>" . "\n\n") ("</p>" . "\n\n")
                    ("<br[^>]*>" . "\n")
                    ("<li[^>]*>" . "- ")
                    ("<[ou]l[^>]*>" . "\n") ("</[ou]l>" . "\n")
                    ("<blockquote[^>]*>" . "\n") ("</blockquote>" . "\n")
                    ("<code[^>]*>" . "`") ("</code>" . "`")
                    ("<tt[^>]*>" . "`") ("</tt>" . "`")
                    ("<kbd[^>]*>" . "`") ("</kbd>" . "`")
                    ("<var[^>]*>" . "`") ("</var>" . "`")
                    ("<b\\(?:\\s-+[^>]*\\)?>" . "**") ("</b>" . "**")
                    ("<strong[^>]*>" . "**") ("</strong>" . "**")
                    ("<i\\(?:\\s-+[^>]*\\)?>" . "*") ("</i>" . "*")
                    ("<em[^>]*>" . "*") ("</em>" . "*")
                    ("<cite[^>]*>" . "*") ("</cite>" . "*")
                    ("<hr[^>]*>" . "\n---\n")
                    ("<img[^>]*>" . "")))
      (setq line (replace-regexp-in-string (car pair) (cdr pair) line t)))
    ;; Anything left whose name is HTML goes; `<T>', a generic written
    ;; literally, is not HTML and stays.
    (replace-regexp-in-string
     (concat "<\\/?\\(?:a\\|abbr\\|acronym\\|address\\|article\\|aside\\|b\\|big"
             "\\|blockquote\\|br\\|caption\\|center\\|cite\\|code\\|col\\|dd"
             "\\|del\\|details\\|dfn\\|div\\|dl\\|dt\\|em\\|figcaption\\|figure"
             "\\|font\\|footer\\|h[1-6]\\|head\\|header\\|hr\\|html\\|i\\|iframe"
             "\\|img\\|ins\\|kbd\\|li\\|main\\|mark\\|nav\\|ol\\|p\\|pre\\|q\\|s"
             "\\|samp\\|section\\|small\\|span\\|strike\\|strong\\|sub\\|summary"
             "\\|sup\\|table\\|tbody\\|td\\|tfoot\\|th\\|thead\\|tr\\|tt\\|u\\|ul"
             "\\|var\\|wbr\\)\\(?:\\s-+[^>]*\\)?>")
     "" line t t)))

(defun heks/docstring--html-table-row (row)
  "Return ROW, the inside of an HTML `<tr>', as the text of its cells."
  (let ((start 0) (cells '()))
    (while (string-match "<t[dh][^>]*>\\([^z-a]*?\\)</t[dh]>" row start)
      (let ((cell (string-trim
                   (replace-regexp-in-string
                    "[ \t\n]+" " "
                    (heks/docstring--html-tags (match-string 1 row)))))
            (end (match-end 0)))
        (push cell cells)
        (setq start end)))
    (nreverse cells)))

(defun heks/docstring--html-table (html)
  "Return HTML, a `<table>' element, as the Markdown table it is."
  (let ((caption (when (string-match "<caption[^>]*>\\([^z-a]*?\\)</caption>" html)
                   (string-trim
                    (replace-regexp-in-string
                     "[ \t\n]+" " "
                     (heks/docstring--html-tags (match-string 1 html))))))
        (start 0)
        (rows '()))
    (while (string-match "<tr[^>]*>\\([^z-a]*?\\)</tr>" html start)
      (let ((row (substring (match-string 1 html)))
            (end (match-end 0)))
        (let ((cells (heks/docstring--html-table-row row)))
          (when cells (push cells rows)))
        (setq start end)))
    (setq rows (nreverse rows))
    (when (and rows (car rows))
      (let* ((width (apply #'max (mapcar #'length rows)))
             (pad (lambda (cells)
                    (append cells (make-list (- width (length cells)) ""))))
             (line (lambda (cells)
                     (concat "| " (string-join (funcall pad cells) " | ") " |"))))
        (concat (and caption (concat caption "\n\n"))
                (funcall line (car rows))
                "\n| " (string-join (make-list width "---") " | ") " |"
                (mapconcat (lambda (cells) (concat "\n" (funcall line cells)))
                           (cdr rows) ""))))))

(defun heks/docstring--javadoc-inline (line)
  "Turn the inline Javadoc and KDoc tags of LINE into Markdown.

A tag may wrap over two lines -- `{@code
Foo}', as a hand-wrapped comment writes it -- and what it holds is one
piece of code or one phrase, so its whitespace is collapsed rather than
shown."
  (let ((case-fold-search nil))
    ;; `{@code x}' is code and `{@literal x}' is what it says.
    (setq line (heks/docstring--replace
                "{@\\(?:code\\|snippet\\)[ \t\n]*\\([^}]*\\)}"
                (lambda (match)
                  ;; `save-match-data': `one-line' runs a regexp, and the
                  ;; match data is still the caller's.
                  (save-match-data
                    (let ((code (heks/docstring--one-line (match-string 1 match))))
                      (if (string-empty-p code) "" (format "`%s`" code)))))
                line))
    (setq line (heks/docstring--replace
                "{@literal[ \t\n]*\\([^}]*\\)}"
                (lambda (match)
                  (save-match-data
                    (heks/docstring--one-line (match-string 1 match))))
                line))
    ;; `{@link Target label}' keeps the label, `{@link Target}' the target.
    (setq line (heks/docstring--replace
                "{@\\(?:link\\|linkplain\\)[ \t\n]*\\([^}]*\\)}"
                (lambda (match)
                  (save-match-data
                    (let ((body (heks/docstring--one-line (match-string 1 match))))
                      (if (string-match "\\`\\(\\S-+\\)[ \t]+\\(.+\\)\\'" body)
                          (format "`%s`" (match-string 2 body))
                        (format "`%s`" body)))))
                line))
    ;; The documentation tool fills this one in from the parent comment.
    (setq line (replace-regexp-in-string
                "{@inheritDoc}" "inherited documentation" line t))
    ;; A tag that is only a note to the documentation tool goes.
    (setq line (replace-regexp-in-string
                "{@\\(?:value\\|docRoot\\|index\\|systemProperty\\)[^}]*}"
                "" line t))
    ;; KDoc: `[Label][Target]' and `[Target]' name code.
    (setq line (heks/docstring--replace
                "\\[\\([^]]+\\)\\]\\[\\([^]]+\\)\\]"
                (lambda (match) (format "`%s`" (match-string 1 match))) line))
    (heks/docstring--replace
     "\\[\\([A-Za-z_][A-Za-z0-9_.$#<>]*\\)\\]\\(.?\\)"
     (lambda (match)
       (let ((after (match-string 2 match)))
         ;; `after' is "" when the bracket ends the line, and `aref' on ""
         ;; is an error, not a character to look at.
         (if (and after (not (string-empty-p after))
                  (memq (aref after 0) '(?\( ?: ?\[)))
             (match-string 0 match)
           (concat (format "`%s`" (match-string 1 match)) (or after "")))))
     line)))

(defun heks/docstring--javadoc-tag (line)
  "Return (KEYWORD . REST) when LINE begins a Javadoc block tag, or nil."
  (when (string-match "\\`[ \t]*@\\([a-zA-Z]+\\)\\(?:[ \t]+\\(.*\\)\\)?[ \t]*\\'" line)
    (cons (intern (downcase (match-string 1 line)))
          (string-trim (or (match-string 2 line) "")))))

(defun heks/docstring--javadoc-markup (text)
  "Turn the HTML and inline tags of TEXT into Markdown, fence by fence.

The prose is read as a whole between the fences: a link or an inline tag
wrapped over two lines is still one tag, which reading line by line
could not see."
  (let ((in-code nil) (prose '()) (out '()))
    (cl-labels
        ((flush ()
           (when prose
             (push (heks/docstring--javadoc-inline
                    (heks/docstring--html-tags
                     (string-join (nreverse prose) "\n")))
                   out)
             (setq prose nil))))
      (dolist (line (split-string text "\n"))
        (cond
         ((string-match-p "\\`[ \\t]*```" line)
          (flush)
          (setq in-code (not in-code))
          (push line out))
         (in-code (push line out))
         (t (push line prose))))
      (flush))
    (string-join (nreverse out) "\n")))

(defconst heks/docstring--javadoc-section-order
  '((param . "Parameters") (return . "Returns") (throws . "Throws"))
  "The sections an IDE puts first, in the order it puts them.")

(defun heks/docstring--javadoc-tag-entry (line)
  "Return LINE as (KEYWORD NAME DESCRIPTION) when it begins a block tag.

NAME is the parameter or the exception the tag is about, and nil for a
tag that has none.  `@exception' is read as `@throws' and `@returns' as
`@return', which is how the two spellings of the same tag meet."
  (when-let* ((tag (heks/docstring--javadoc-tag line)))
    (let ((keyword (car tag))
          (rest (cdr tag))
          (name nil))
      (when (memq keyword '(param property receiver))
        (when (string-match "\\`\\(<[^>]+>\\|[^ \t]+\\)[ \t]*\\(.*\\)\\'" rest)
          (setq name (match-string 1 rest)
                rest (match-string 2 rest))))
      (when (memq keyword '(throws exception))
        (setq keyword 'throws)
        (when (string-match "\\`\\([^ \t]+\\)[ \t]*\\(.*\\)\\'" rest)
          (setq name (match-string 1 rest)
                rest (match-string 2 rest))))
      (when (eq keyword 'returns)
        (setq keyword 'return))
      (list keyword name (string-trim rest)))))

(defun heks/docstring--javadoc-item (entry)
  "Return ENTRY, a (KEYWORD NAME DESCRIPTION), as the line a section shows."
  (let ((name (nth 1 entry))
        (description (string-trim (or (nth 2 entry) ""))))
    (cond
     ((null name) description)
     ((string-empty-p description) (format "- `%s`" name))
     (t (format "- `%s` — %s" name description)))))

(defun heks/docstring--squeeze-blank-lines (text)
  "Return TEXT without a run of more than one blank line outside a fence.

Javadoc's `<p>' and its parentheses on a line of their own leave a
paragraph break and a blank line where one break was meant; a code block
is left as it was written, because its blank lines are the code."
  (let ((in-code nil) (blank nil) (out '()))
    (dolist (line (split-string text "\n"))
      (cond
       ((string-match-p "\\`[ \t]*\\(?:```\\|~~~\\)" line)
        (setq in-code (not in-code)
              blank nil)
        (push line out))
       (in-code (push line out))
       ((string-empty-p (string-trim line))
        (unless blank (push "" out))
        (setq blank t))
       (t (setq blank nil)
          (push line out))))
    (string-trim (string-join (nreverse out) "\n"))))

(defun heks/docstring--javadoc-sections (text)
  "Turn the block tags of TEXT into the sections an IDE shows.

The prose comes first, then the parameters, the return value and the
exceptions, then the remaining tags in the order they were written.  A
tag this does not know still gets a section, so that no `@tag' is left
standing in the prose, and each section is headed once however many of
its tags the docstring spreads over a blank line."
  (let ((in-code nil) (current nil) (entries '()) (body '()))
    (cl-labels
        ((flush ()
           (when current
             (push current entries)
             (setq current nil))))
      (dolist (line (split-string text "\n"))
        (cond
         ((string-match-p "\\`[ \t]*```" line)
          (flush)
          (setq in-code (not in-code))
          (push line body))
         (in-code (push line body))
         (t
          (let ((entry (heks/docstring--javadoc-tag-entry line)))
            (cond
             (entry
              (flush)
              (setq current entry))
             ((and current (not (string-empty-p (string-trim line))))
              ;; A description that wrapped onto the next line belongs to
              ;; the tag above it, not to the prose.
              (setcar (cddr current)
                      (string-trim (concat (nth 2 current) " " (string-trim line)))))
             (t
              (flush)
              (push line body)))))))
      (flush))
    (let* ((entries (nreverse entries))
           (paragraph (string-trim (string-join (nreverse body) "\n")))
           (groups
            (append
             (delq nil
                   (mapcar (lambda (pair)
                             (let ((items (cl-remove-if-not
                                           (lambda (entry) (eq (car entry) (car pair)))
                                           entries)))
                               (and items (cons (cdr pair) items))))
                           heks/docstring--javadoc-section-order))
             ;; Everything else, each keyword under its heading once.
             (delq nil
                   (mapcar (lambda (keyword)
                             (unless (memq keyword
                                           (mapcar #'car heks/docstring--javadoc-section-order))
                               (when-let* ((title (heks/docstring--javadoc-title keyword)))
                                 (cons title
                                       (cl-remove-if-not
                                        (lambda (entry) (eq (car entry) keyword))
                                        entries)))))
                           (delete-dups (mapcar #'car entries)))))))
      (string-join
       (delq nil
             (cons (unless (string-empty-p paragraph) paragraph)
                   (mapcar (lambda (group)
                             (concat (format "### %s\n" (car group))
                                     (string-join
                                      (delq nil (mapcar #'heks/docstring--javadoc-item
                                                        (cdr group)))
                                      "\n")))
                           groups)))
       "\n\n"))))

(defun heks/docstring--javadoc-to-markdown (text)
  "Turn the Javadoc or KDoc in TEXT into the Markdown the renderer reads."
  (let* ((markdown (heks/docstring--squeeze-blank-lines
                    (heks/docstring--javadoc-sections
                     (heks/docstring--javadoc-markup
                      (heks/docstring--javadoc-pre text)))))
         ;; A converted `<pre>' arrives with a blank line on each side of
         ;; its fence; an IDE shows the code right under the signature.
         (after-open (replace-regexp-in-string
                      "\\(```[^\n]*\\)\n\n+" "\\1\n" markdown))
         (before-close (replace-regexp-in-string
                        "\n\n+\\(```\\)" "\n\\1" after-open)))
    (string-trim before-close)))

;;
;; ====== Comments that are not documentation ======
;;
;; A comment is read with the reader its language writes: a `//' or `/* */'
;; comment in Java, Kotlin or Rust is Markdown already (and a Javadoc or
;; rustdoc tag in it still means what it means), and a Scheme `;' comment is
;; plain prose, where `@' is a character and not a Texinfo command.  The
;; semicolons a Scheme file puts at the start of a line are a section
;; heading, which is how Guix and Emacs Lisp write one.

(defconst heks/docstring--comment-syntax
  '((jvm :line "//" :open "/*" :close "*/")
    (rust :line "//" :open "/*" :close "*/")
    (scheme :line ";" :open "#|" :close "|#")
    (elisp :line ";"))
  "How each language begins and ends a comment.")

(defun heks/docstring--documentation-comment-p (start marker)
  "Return non-nil when the comment at START is documentation.
MARKER is the delimiter it begins with: `//' begins one when what follows
is another slash (but not a fourth, which is a plain comment) or a bang,
and `/*' when what follows is a star or a bang."
  (let ((next (char-after (+ start (length marker)))))
    (pcase marker
      ("//" (if (eq next ?/)
                (not (eq (char-after (+ start 3)) ?/))
              (eq next ?!)))
      ("/*" (memq next '(?* ?!)))
      (_ nil))))

(defun heks/docstring--comment-marks (line language)
  "Return the semicolons that begin LINE, a Scheme or Emacs Lisp comment, or zero."
  (if (not (memq language '(scheme elisp)))
      0
    (let ((text (string-trim-left line)))
      (if (string-match "\\`\\(;+\\)" text) (length (match-string 1 text)) 0))))

(defun heks/docstring--comment-body (line language)
  "Return LINE, a line of a comment, without the marks that begin it."
  (let ((text (string-trim-left line)))
    (if (memq language '(scheme elisp))
        (if (string-match "\\`;+[ \t]*\\(.*\\)\\'" text)
            (match-string 1 text)
          text)
      (if (string-prefix-p "//" text)
          (string-remove-prefix " " (substring text 2))
        text))))

(defun heks/docstring--heading-line-p (line)
  "Return non-nil when LINE is a Markdown heading."
  (string-match-p "\\`#\\{1,6\\} " line))

(defun heks/docstring--comment-text (beg end)
  "Return the text of the ordinary comment BEG..END, without its marks."
  (let* ((language (heks/docstring--language))
         (syntax (alist-get language heks/docstring--comment-syntax))
         (line (plist-get syntax :line))
         (raw (buffer-substring-no-properties beg end)))
    (if (string-prefix-p line raw)
        (let* ((lines (split-string raw "\n"))
               (levels (mapcar (lambda (one)
                                 (heks/docstring--comment-marks one language))
                               lines))
               ;; A Guix file writes its whole header with `;;;', and a
               ;; section heading with it too.  The heading is the first line
               ;; of a run only when the run goes on with prose: `;;;' alone
               ;; is the title of a block, and `;;;' on every line is a header.
               (headings (and (memq language '(scheme elisp))
                              (>= (car levels) 3)
                              (or (= 1 (length lines))
                                  (cl-some (lambda (n) (< n 3)) (cdr levels)))))
               (out '())
               (index 0))
          (dolist (one lines)
            (let* ((text (heks/docstring--comment-body one language))
                   (heading (and headings (= index 0))))
              (when heading
                (setq text (concat (make-string (max 3 (min 4 (car levels))) ?#)
                                   " " text))
                ;; A heading needs a blank line before it when prose precedes.
                (when out (push "" out)))
              (push text out))
            (cl-incf index))
          (string-join (nreverse out) "\n"))
      (let* ((open (plist-get syntax :open))
             (close (plist-get syntax :close))
             (body (string-remove-suffix close (string-remove-prefix open raw))))
        (string-trim
         (string-join
          (mapcar (lambda (one)
                    (if (and (not (memq language '(scheme elisp)))
                             (string-match "\\`[ \t]*\\*[ \t]?" one))
                        (substring one (match-end 0))
                      one))
                  (split-string body "\n"))
          "\n"))))))

(defun heks/docstring--comment-reader (language)
  "Return the reader for an ordinary comment in LANGUAGE.
A JVM or Rust comment is read the way that language's documentation is,
and a Scheme one as plain prose, where Texinfo's `@' is an ordinary
character."
  (if (memq language '(scheme elisp)) 'comment language))

(defun heks/docstring--comment-cookie-p (start)
  "Return non-nil when the comment that starts at START is a `;;;###' cookie.
`;;;###autoload' tells the byte-compiler to copy the form that follows, and
`;;;###if' and its neighbours guard one; they are directives, not prose."
  (string-prefix-p ";;;###" (buffer-substring-no-properties
                            start (min (point-max) (+ start 7)))))

(defun heks/docstring--comment-ranges (beg end)
  "Return the ordinary comment runs between BEG and END, one range each.

A run is a line comment, or the line comments written one after another
at the start of their lines: replacing them one by one would lose the
paragraph they make together.  A comment that follows code, and a
documentation comment, are not runs here."
  (let* ((language (heks/docstring--language))
         (syntax (alist-get language heks/docstring--comment-syntax)))
    (when (and syntax heks/docstring-comments
               (memq language heks/docstring-comment-languages))
      (save-excursion
        (goto-char (max (point-min)
                        (save-excursion (goto-char beg) (line-beginning-position))))
        (let* ((line (plist-get syntax :line))
               (pattern (concat "^[ \t]*\\(" (regexp-quote line)
                                (if (plist-get syntax :open)
                                    (concat "\\|" (regexp-quote (plist-get syntax :open)))
                                  "")
                                "\\)"))
               (ranges '())
               (run-start nil)
               (run-end nil))
          (while (re-search-forward pattern end t)
            (let* ((start (match-beginning 1))
                   (marker (match-string 1))
                   (finish (save-excursion
                             (goto-char start)
                             (when (forward-comment 1)
                               (skip-chars-backward " \t\n")
                               (point)))))
              (when (and finish (heks/docstring--comment-cookie-p start))
                ;; A cookie ends the run it sits in, and is not drawn.
                (when run-start (push (cons run-start run-end) ranges))
                (setq run-start nil)
                (goto-char finish))
              (when (and finish
                         (not (heks/docstring--comment-cookie-p start))
                         ;; A comment mark inside a string, or inside a
                         ;; block comment already being read, is neither.
                         ;; `syntax-ppss' runs `syntax-propertize', which
                         ;; moves point: the checks must not leave it moved,
                         ;; or the loop reads the same comment forever.
                         (save-excursion (not (nth 3 (syntax-ppss start))))
                         (save-excursion
                           (let ((inside (nth 8 (syntax-ppss start))))
                             (or (null inside) (= inside start))))
                         (heks/docstring--starts-line-p start)
                         (heks/docstring--ends-line-p finish)
                         (not (heks/docstring--documentation-comment-p start marker)))
                (cond
                 ((equal marker line)
                  (if (and run-start
                           (= (save-excursion (goto-char run-end)
                                              (forward-line 1)
                                              (skip-chars-forward " \t")
                                              (point))
                              start))
                      (setq run-end finish)
                    (when run-start (push (cons run-start run-end) ranges))
                    (setq run-start start
                          run-end finish)))
                 (t
                  (when run-start (push (cons run-start run-end) ranges))
                  (setq run-start nil)
                  (push (cons start finish) ranges)))
                (goto-char finish))))
          (when run-start (push (cons run-start run-end) ranges))
          (nreverse ranges))))))

;;
;; ====== Emacs Lisp docstrings ======
;;
;; An Emacs Lisp docstring is a string in a definition, and what it says is
;; read by `substitute-command-keys': `\\[next-line]' is the key it is bound
;; to, not those characters.  The symbol quoting Emacs writes -- `foo' with
;; a backquote and an apostrophe, or the curly quotes a newer file uses -- is
;; code in Markdown.

(defconst heks/docstring--elisp-forms
  '(("defun" 4) ("defmacro" 4) ("defsubst" 4)
    ("cl-defun" 4) ("cl-defmacro" 4) ("cl-defmethod" 4)
    ("defvar" 3 4) ("defvar-local" 3 4) ("defconst" 3 4)
    ("defvaralias" 4)
    ("defcustom" 4) ("defface" 4) ("defgroup" 4)
    ("defalias" 4)
    ("define-minor-mode" 3) ("define-derived-mode" 4)
    ("define-globalized-minor-mode" 5)
    ("ert-deftest" 3))
  "The forms that hold a docstring, and at which element it is.
An element is counted from the head of the form, so a `defun''s docstring
is its fourth.  A form listed with two numbers may write its value or
leave it out, as `defvar' does.")

(defun heks/docstring--elisp-element (start index)
  "Return the (BEG . END) of element INDEX of the list that starts at START.
INDEX counts the head as one; nil when the list is too short."
  (save-excursion
    (goto-char start)
    (condition-case nil
        (progn
          (down-list 1)
          (forward-sexp (1- index))
          (skip-chars-forward " \t\n")
          (cons (point) (progn (forward-sexp 1) (point))))
      (error nil))))

(defun heks/docstring--elisp-name (form)
  "Return the symbol that heads the list at FORM, or nil."
  (save-excursion
    (goto-char form)
    (when (eq (char-after) ?\()
      (forward-char 1)
      (skip-chars-forward " \t\n")
      (let ((beg (point)))
        (condition-case nil
            (progn (forward-sexp 1)
                   (buffer-substring-no-properties beg (point)))
          (error nil))))))

(defun heks/docstring--elisp-ranges (beg end)
  "Return the (BEG . END) of the Emacs Lisp docstrings in BEG..END.
Only a top-level definition has one, and it is the string that opens the
body of the form: `defun', `defmacro', `defvar', `defcustom', `defface',
`define-minor-mode' and the forms beside them."
  (let ((start (max (point-min)
                    (save-excursion (goto-char beg) (line-beginning-position))))
        (ranges '()))
    (save-excursion
      (goto-char start)
      (while (re-search-forward "^(" end t)
        (let ((form (match-beginning 0))
              (after (match-end 0))
              (name nil))
          ;; `syntax-ppss' runs `syntax-propertize', which moves point.
          (setq name (save-excursion (heks/docstring--elisp-name form)))
          (when (and name
                     (save-excursion (null (nth 8 (syntax-ppss form)))))
            (let ((indices (cdr (assoc-string name heks/docstring--elisp-forms))))
              (when indices
                (let ((range (cl-some
                              (lambda (index)
                                (let ((one (heks/docstring--elisp-element
                                            form index)))
                                  (and one
                                       (eq (char-after (car one)) ?\")
                                       one)))
                              indices)))
                  (when range (push range ranges))))))
          (goto-char (max (point) after)))))
    (nreverse ranges)))

(defun heks/docstring--elisp-text (beg end)
  "Return the Emacs Lisp docstring at BEG..END, as its reader shows it.
`substitute-command-keys' is what turns `\\[foo]' into the key that runs
`foo' and `\\{map}' into the keys the map holds; a docstring that names a
keymap that does not exist here is left as it was read."
  (let* ((raw (buffer-substring-no-properties beg end))
         (text (condition-case nil
                   (read raw)
                 (error (substring raw 1 -1)))))
    (condition-case nil
        (substitute-command-keys text)
      (error text))))

(defun heks/docstring--elisp-to-markdown (text)
  "Return TEXT, an Emacs Lisp docstring, as the Markdown to render.
The symbol quoting of an Emacs docstring is code in Markdown: `foo' with
a backquote and an apostrophe, and the curly quotes a file written by a
newer Emacs uses, both become `foo`."
  (let ((case-fold-search nil))
    (setq text (heks/docstring--replace
                "`\\([^'`\n]+\\)'"
                (lambda (match) (format "`%s`" (match-string 1 match)))
                text))
    (heks/docstring--replace
     "\u2018\\([^\u2019`\n]*[^\u2019`\n]\\)\u2019"
     (lambda (match) (format "`%s`" (match-string 1 match)))
     text)))

(defun heks/docstring--normalize (text &optional language)
  "Return TEXT as the Markdown a rendered docstring reads.

LANGUAGE, `jvm', `scheme' or `rust', is the syntax the buffer writes
docstrings in (see `heks/docstring--language').  With it, a Javadoc or
KDoc comment is read as one however little syntax it uses -- a KDoc of
nothing but Markdown still has its `[references]' read as code -- a
Scheme docstring is read as Texinfo only when it is written as Texinfo,
and a Rust one is read as Markdown, with the lines rustdoc compiles
without showing and the links it resolves read the way it reads them.
With no LANGUAGE the text itself decides, and anything else passes
through.  The entities a server escaped are turned back into characters
last, after the markup around them has been read, so that `&lt;T&gt;' is
a type and not a tag."
  (let* ((text (substring-no-properties text))
         (texinfo (and (not (memq language '(jvm rust comment elisp)))
                       (heks/docstring--texinfo-p text)))
         (javadoc (if language (eq language 'jvm)
                    (heks/docstring--javadoc-p text)))
         (markdown (cond (texinfo (heks/docstring--texinfo-to-markdown text))
                         (javadoc (heks/docstring--javadoc-to-markdown text))
                         ((eq language 'rust) (heks/docstring--rust-to-markdown text))
                         ((eq language 'elisp) (heks/docstring--elisp-to-markdown text))
                         (t text))))
    (let ((out (heks/docstring--unescape-entities
                (if (and (not (memq language '(rust comment elisp)))
                         (or texinfo javadoc (string-match-p "^[ \t]*```" text)))
                    (heks/docstring--break-code markdown)
                  markdown))))
      ;; A `;' comment is prose, and its blank lines are the paragraph
      ;; breaks of the file: one blank line is the paragraph, not three.
      (if (eq language 'comment)
          (heks/docstring--squeeze-blank-lines out)
        out))))

(defun heks/docstring--break-signature (line)
  "Break LINE, a long signature, after its top-level parameter commas."
  (if (or (<= (length line) heks/docstring-signature-width)
          (not (string-match-p "(" line)))
      line
    (let ((depth 0) (out '()) (start 0) (i 0) (n (length line)) (opened nil))
      (while (< i n)
        (let ((c (aref line i)))
          (cond
           ((memq c '(?\( ?\[ ?\{))
            (when (and (= depth 0) (not opened) (eq c ?\())
              (setq opened t)
              (push (substring line start (1+ i)) out)
              (setq start (1+ i)))
            (cl-incf depth))
           ((and (eq c ?<) (> depth 0)) (cl-incf depth))
           ((and (eq c ?>) (> depth 1) (not (eq (and (> i 0) (aref line (1- i))) ?-)))
            (cl-decf depth))
           ((memq c '(?\) ?\] ?\}))
            (cl-decf depth)
            (when (and (= depth 0) (eq opened t) (eq c ?\)))
              (push (substring line start i) out)
              (setq start i opened 'done)))
           ((and (eq c ?,) (= depth 1) (eq opened t))
            (push (substring line start (1+ i)) out)
            (setq start (1+ i)))))
        (cl-incf i))
      (push (substring line start) out)
      (let ((parts (nreverse out)))
        (if (< (length parts) 3)
            line
          (concat (car parts) "\n"
                  (mapconcat (lambda (p) (concat "    " (string-trim p)))
                             (butlast (cdr parts)) "\n")
                  "\n" (car (last parts))))))))

(defun heks/docstring--break-code (text)
  "Break the long signature lines of the fenced code blocks in TEXT."
  (let ((in nil))
    (mapconcat
     (lambda (line)
       (cond ((string-match-p "\\`[ \t]*```" line) (setq in (not in)) line)
             (in (heks/docstring--break-signature line))
             (t line)))
     (split-string text "\n") "\n")))

;;
;; ====== Extracting the documentation from the source ======
;;

(defun heks/docstring--language ()
  "Return the docstring syntax of this buffer: `jvm', `scheme', `rust',
`elisp', or nil."
  (cond ((derived-mode-p 'java-mode 'java-ts-mode 'kotlin-mode 'kotlin-ts-mode)
         'jvm)
        ((derived-mode-p 'scheme-mode 'scheme-ts-mode)
         'scheme)
        ((derived-mode-p 'rust-mode 'rust-ts-mode 'rustic-mode)
         'rust)
        ((derived-mode-p 'emacs-lisp-mode 'lisp-interaction-mode
                         'emacs-lisp-ts-mode)
         'elisp)))

(defun heks/docstring--starts-line-p (position)
  "Return non-nil when POSITION is the first non-blank thing on its line."
  (save-excursion
    (goto-char position)
    (skip-chars-backward " \t")
    (= (point) (line-beginning-position))))

(defun heks/docstring--ends-line-p (position)
  "Return non-nil when only whitespace follows POSITION on its line."
  (save-excursion
    (goto-char position)
    (skip-chars-forward " \t")
    (eolp)))

(defun heks/docstring--jvm-text (beg end)
  "Return the documentation of the JVM comment BEG..END, without its gutter."
  (let* ((raw (string-trim (buffer-substring-no-properties beg end)))
         (body (if (string= raw "/**/")
                   ""
                 (string-remove-suffix "*/" (string-remove-prefix "/**" raw)))))
    (string-trim
     (string-join
      (mapcar (lambda (line)
                (if (string-match "\\`[ \t]*\\*[ \t]?" line)
                    (substring line (match-end 0))
                  line))
              (split-string body "\n"))
      "\n"))))

(defun heks/docstring--dedent (text)
  "Return TEXT with the indentation its lines share taken off.
A multi-line string is written inside a form, so its lines carry the
form's indentation; a line meant to be code keeps what it has beyond the
shortest indentation of the string."
  (let* ((lines (split-string text "\n"))
         (rest (cdr lines))
         (indents (delq nil
                        (mapcar (lambda (line)
                                  (unless (string-empty-p (string-trim line))
                                    (if (string-match "\\`[ \t]*" line)
                                        (match-end 0)
                                      0)))
                                rest)))
         (common (if indents (apply #'min indents) 0)))
    (if (zerop common)
        text
      (string-join
       (cons (car lines)
             (mapcar (lambda (line)
                       (if (>= (length line) common)
                           (substring line common)
                         line))
                     rest))
       "\n"))))

(defun heks/docstring--scheme-text (beg end)
  "Return the documentation of the Scheme string BEG..END, without its quotes."
  (let ((text (replace-regexp-in-string
               ;; A backslash before a newline continues the line.
               "\\\\\n[ \t]*" ""
               (buffer-substring-no-properties (1+ beg) (1- end))))
        (out '())
        (position 0))
    (while (string-match "\\\\\\(?:x\\([0-9a-fA-F]+\\);\\([ \t\n]*\\)\\|\\(.\\)\\)"
                         text position)
      (push (substring text position (match-beginning 0)) out)
      (push (if (match-string 1 text)
                (let ((code (string-to-number (match-string 1 text) 16)))
                  (if (and (> code 0) (< code #x110000))
                      (char-to-string code)
                    (match-string 0 text)))
              (pcase (match-string 3 text)
                ("n" "\n") ("t" "\t") ("r" "\r") ("a" "\a") ("b" "\b")
                ("f" "\f") ("v" "\v") ("0" "\0") ("\"" "\"") ("\\" "\\")
                ;; An escape Scheme does not have is left as written.
                (other (concat "\\" other))))
            out)
      (setq position (match-end 0)))
    (push (substring text position) out)
    (heks/docstring--dedent (apply #'concat (nreverse out)))))

;;
;; ====== Rust doc comments ======
;;

(defun heks/docstring--rust-hidden-line (line)
  "Return LINE, a line of a Rust example, as rustdoc shows it.

A line that starts with `# ' is compiled but not shown, and a line that
starts with `##' is shown with one hash, which is how an example that
needs a `use' or a `main' is written."
  (cond
   ((string-match "\\`[ \t]*# \\(.*\\)\\'" line) (match-string 1 line))
   ((string-match "\\`[ \t]*##\\(.*\\)\\'" line)
    (concat "#" (match-string 1 line)))
   (t line)))

(defun heks/docstring--rust-links (line)
  "Return LINE with rustdoc's intra-doc links as the code they name.

``[`Vec`]'' is a link to the type `Vec'; its brackets are rustdoc's, not
the reader's.  A Markdown link to the web is already a link, and is left
alone."
  (let ((case-fold-search nil))
    ;; A target written in a second bracket, or in parentheses, is where the
    ;; link goes, not what it says; the label is what the reader wants --
    ;; unless the link goes to the web, where the address is the link.
    (setq line (heks/docstring--replace
                "\\[`\\([^`]+\\)`\\]\\[[^]]*\\]"
                (lambda (match) (format "`%s`" (match-string 1 match)))
                line))
    (setq line (heks/docstring--replace
                "\\[`\\([^`]+\\)`\\]\\(([^)]*)\\)"
                (lambda (match)
                  (if (string-match-p "\\`(https?://" (match-string 2 match))
                      (match-string 0 match)
                    (format "`%s`" (match-string 1 match))))
                line))
    (heks/docstring--replace
     "\\[`\\([^`]+\\)`\\]\\(.?\\)"
     (lambda (match)
       (let ((after (match-string 2 match)))
         ;; `after' is "" when the link ends the line, and `aref' on "" is
         ;; an error, not a character to look at.
         (if (and after (not (string-empty-p after))
                  (eq (aref after 0) ?\())
             (match-string 0 match)
           (concat (format "`%s`" (match-string 1 match)) (or after "")))))
     line)))

(defun heks/docstring--rust-to-markdown (text)
  "Turn the Rust doc comment TEXT into Markdown, as rustdoc shows it.

The info string of an example carries its attributes -- `rust,no_run',
`text,ignore' -- which are not the code, and a line of a Rust example
that starts with `#' is the scaffolding rustdoc compiles without
showing.  A line that is only a link definition, ``[`Foo`]: target'',
is rustdoc's bookkeeping and is not shown either."
  (let ((in-code nil) (rust nil) (out '()))
    (dolist (line (split-string (substring-no-properties text) "\n"))
      (cond
       ((string-match "\\`[ \\t]*\\(```+\\)\\(.*\\)\\'" line)
        (setq in-code (not in-code))
        ;; The pieces of the match are read before `string-trim' moves the
        ;; match data, which would make the next `match-string' nil.
        (let ((fence (match-string 1 line))
              (info (string-trim (match-string 2 line))))
          (when in-code
            (setq rust (or (string-empty-p info)
                           (string= "rust" (car (split-string info ","))))))
          (push (if in-code
                    (concat fence (if (string-empty-p info)
                                      ""
                                    (car (split-string info ","))))
                  line)
                out)))
       (in-code (push (if rust (heks/docstring--rust-hidden-line line) line) out))
       ;; A link definition is left as Markdown writes it: the reference in
       ;; the prose may still point at it, and Markdown knows to hide it.
       ((string-match "\\`[ \\t]*\\[.*\\]:[ \\t]*\\S-" line)
        (push line out))
       (t (push (heks/docstring--rust-links
                 (heks/docstring--html-tags line))
                out))))
    (string-trim (string-join (nreverse out) "\n"))))

(defun heks/docstring--rust-text (beg end)
  "Return the documentation of the Rust doc comment BEG..END.

A line comment loses its `///' or `//!', a block one its `/**' or
`/*!', its ` * ' gutter and its `*/'."
  (let ((raw (buffer-substring-no-properties beg end)))
    (if (string-match "\\`[ \t]*//" raw)
        (string-trim
         (string-join
          (mapcar (lambda (line)
                    (if (string-match "\\`[ \t]*//[/!]" line)
                        (string-remove-prefix " "
                                              (substring line (match-end 0)))
                      line))
                  (split-string raw "\n"))
          "\n"))
      (let* ((body (string-trim raw))
             (body (if (string-match "\\`/\\(?:\\*\\*\\|\\*!\\)" body)
                       (substring body (match-end 0))
                     body))
             (body (string-remove-suffix "*/" body)))
        (string-trim
         (string-join
          (mapcar (lambda (line)
                    (if (string-match "\\`[ \t]*\\*[ \t]?" line)
                        (substring line (match-end 0))
                      line))
                  (split-string body "\n"))
          "\n"))))))

;;
;; ====== Finding the docstrings in a region ======
;;

(defun heks/docstring--jvm-comment-end (open nested)
  "Return the position after the comment that starts at OPEN, or nil.

NESTED says a `/*' inside the comment opens another one, as it does in
Kotlin: a KDoc may hold a commented-out block and still be one comment.
In Java the first `*/' closes it, so this costs one search."
  (save-excursion
    (goto-char open)
    (if (not nested)
        (search-forward "*/" nil t)
      (let ((depth 0) end)
        ;; The opening `/*' is the first match, and the one that makes the
        ;; count 1: a `*/' at depth 0 is the end.
        (while (and (not end) (re-search-forward "/\\*\\|\\*/" nil t))
          (setq depth (if (string= (match-string 0) "/*")
                          (1+ depth)
                        (1- depth)))
          (when (<= depth 0)
            (setq end (point))))
        end))))

(defun heks/docstring--jvm-ranges (beg end)
  "Return the JVM doc comments overlapping BEG..END as (BEG . END) pairs."
  (let ((start (save-excursion
                 (let ((state (syntax-ppss beg)))
                   (if (nth 4 state) (nth 8 state) beg))))
        (nested (and (derived-mode-p 'kotlin-mode 'kotlin-ts-mode) t))
        ranges)
    (save-excursion
      (goto-char start)
      (while (re-search-forward "/\\*\\*" end t)
        (let ((open (match-beginning 0)))
          (when (save-excursion
                  (let ((state (syntax-ppss (+ open 2))))
                    (and (nth 4 state) (= (nth 8 state) open))))
            (let ((close (heks/docstring--jvm-comment-end open nested)))
              (when close
                (push (cons open close) ranges)
                (goto-char close)))))))
    (nreverse ranges)))

(defconst heks/docstring--scheme-definition-heads
  '(define define* define-public define-syntax define-syntax-rule lambda)
  "The Scheme forms whose body begins with a docstring.")

(defun heks/docstring--scheme-head (list-start)
  "Return the symbol after the open paren at LIST-START, or nil."
  (save-excursion
    (goto-char (1+ list-start))
    (forward-comment (point-max))
    (skip-chars-forward " \t\n")
    (when (looking-at "[^][() \t\n;\"']+")
      (intern (match-string-no-properties 0)))))

(defun heks/docstring--scheme-docstring-p (start)
  "Return non-nil when the string at START is a Scheme docstring.

A docstring is the first expression of a body: it follows the argument
list of a `define', a `lambda' or a `define-syntax', with only whitespace
and comments between them.  A string that is a value -- `(define x
\"value\")', the argument of a call -- is not one."
  (let* ((state (save-excursion (syntax-ppss start)))
         (list-start (car (last (nth 9 state))))
         (head (and list-start (heks/docstring--scheme-head list-start))))
    (and (memq head heks/docstring--scheme-definition-heads)
         (condition-case nil
             (save-excursion
               (goto-char (1+ list-start))
               (forward-comment (point-max))
               (skip-chars-forward " \t\n")
               (forward-sexp 1)          ; the head symbol
               (forward-comment (point-max))
               (skip-chars-forward " \t\n")
               ;; The argument list: a list, or for `lambda' also a symbol.
               (cond ((eq (char-after) ?\()
                      (forward-sexp 1))
                     ((eq head 'lambda)
                      (forward-sexp 1))
                     (t (signal 'scan-error nil)))
               (forward-comment (point-max))
               (skip-chars-forward " \t\n")
               (= (point) start))
           (error nil)))))

(defun heks/docstring--scheme-ranges (beg end)
  "Return the Scheme docstrings overlapping BEG..END as (BEG . END) pairs."
  (let ((state (save-excursion (syntax-ppss beg)))
        ranges)
    (when (or (nth 3 state)
              (save-excursion (goto-char beg) (search-forward "\"" end t)))
      (save-excursion
        (goto-char (if (nth 3 state) (nth 8 state) beg))
        (while (< (point) end)
          (let ((state (syntax-ppss)))
            (cond
             ((nth 3 state)
              (let* ((start (nth 8 state))
                     (stop (condition-case nil (scan-sexps start 1) (error nil))))
                (when (and stop (heks/docstring--scheme-docstring-p start))
                  (push (cons start stop) ranges))
                (goto-char (min (or stop end) end))))
             ((nth 4 state)
              (let ((start (nth 8 state)))
                (goto-char start)
                (forward-comment 1)
                ;; A comment the syntax table reports but `forward-comment'
                ;; does not move over would otherwise be visited forever.
                (when (<= (point) start) (forward-char 1))))
             (t
              ;; The text between strings is skipped in one go: only a
              ;; quote can begin the docstring this is looking for, and a
              ;; file is much longer than the docstrings in it.
              (skip-chars-forward "^\"" end)
              (when (< (point) end) (forward-char 1))))))))
    (nreverse ranges)))

(defun heks/docstring--rust-ranges (beg end)
  "Return the Rust doc comments overlapping BEG..END as (BEG . END) pairs.

A run of `///' comments documents the item that follows it, a run of
`//!' the module they are written in, and either run is one docstring:
`////' is a plain comment that happens to begin with three slashes, and
is not one.  `/** ... */' and `/*! ... */' are found the way a block
comment is."
  (let (ranges)
    (save-excursion
      (goto-char beg)
      (beginning-of-line)
      (while (re-search-forward "^[ \t]*\\(///\\|//!\\)" end t)
        (let ((start (match-beginning 1))
              (marker (match-string 1)))
          ;; A fourth slash, on this line or before the three, makes it a
          ;; plain comment: Emacs' regexp engine has no lookahead to say so.
          (when (and (not (eq (char-before start) ?/))
                     (if (string= marker "///")
                         (not (eq (char-after (match-end 1)) ?/))
                       t))
            (let ((stop (line-end-position)))
              ;; The lines that follow it, while they are the same kind of
              ;; doc comment and touch it, are the same docstring.
              (while (and (< stop (point-max))
                          (save-excursion
                            (goto-char (1+ stop))
                            (looking-at "[ \t]*")
                            (let ((at (+ (match-end 0) (length marker))))
                              (and (<= at (line-end-position))
                                   (string= (buffer-substring-no-properties
                                             (match-end 0) at)
                                            marker)
                                   (if (string= marker "///")
                                       (not (eq (char-after at) ?/))
                                     t)))))
                (forward-line 1)
                (setq stop (line-end-position)))
              (push (cons start stop) ranges)
              (goto-char stop))))))
    (save-excursion
      (goto-char beg)
      (beginning-of-line)
      (while (re-search-forward "/\\*\\(?:\\*\\|!\\)" end t)
        (let ((open (match-beginning 0)))
          (when (and (heks/docstring--starts-line-p open)
                     (save-excursion
                       (let ((state (syntax-ppss (+ open 2))))
                         (and (nth 4 state) (= (nth 8 state) open)))))
            (let ((close (save-excursion
                           (goto-char open)
                           (search-forward "*/" nil t))))
              (when close
                (push (cons open close) ranges)
                (goto-char close)))))))
    (sort ranges (lambda (a b) (< (car a) (car b))))))

;;
;; ====== Rendering one docstring ======
;;

(defconst heks/docstring--code-faces
  '(markdown-code-face markdown-inline-code-face markdown-pre-face
    markdown-table-face markdown-language-keyword-face
    markdown-language-info-face)
  "The Markdown faces whose text is code.")

(defconst heks/docstring--heading-faces
  '(markdown-header-face markdown-header-face-1 markdown-header-face-2
    markdown-header-face-3 markdown-header-face-4 markdown-header-face-5
    markdown-header-face-6 markdown-ts-heading-1 markdown-ts-heading-2
    markdown-ts-heading-3 markdown-ts-heading-4 markdown-ts-heading-5
    markdown-ts-heading-6 markdown-ts-setext-heading)
  "The Markdown faces whose text is a heading.")

(defun heks/docstring--face-for (face)
  "Return the face a Markdown run with FACE should be displayed in."
  (let ((faces (if (listp face) face (list face))))
    (cond
     ((cl-some (lambda (candidate) (memq candidate heks/docstring--heading-faces))
               faces)
      'heks/docstring-heading)
     ((cl-some (lambda (candidate) (memq candidate heks/docstring--code-faces))
               faces)
      (cons 'heks/docstring-code
            (cl-remove-if (lambda (candidate)
                            (memq candidate heks/docstring--code-faces))
                          faces)))
     ((memq 'markdown-bold-face faces) 'heks/docstring-strong)
     ((memq 'markdown-italic-face faces) 'heks/docstring-emphasis)
     ((memq 'markdown-blockquote-face faces) 'heks/docstring-emphasis)
     ((memq 'markdown-link-face faces) 'heks/docstring-link)
     ((null face) 'heks/docstring-prose)
     ;; A Markdown face with none of its own -- the bullet of a list, a
     ;; footnote mark -- is prose: left as it is, it would be the one run in
     ;; the fixed-pitch family, and in upright text, in the whole docstring.
     ((cl-every (lambda (candidate)
                  (and (symbolp candidate)
                       (string-prefix-p "markdown-" (symbol-name candidate))))
                faces)
      'heks/docstring-prose)
     (t face))))

(defun heks/docstring--restyle ()
  "Give the Markdown runs of the current buffer the docstring faces."
  (let ((inhibit-read-only t)
        (position (point-min))
        (limit (point-max)))
    (while (< position limit)
      (let ((next (next-single-property-change position 'face nil limit)))
        (put-text-property position next 'face
                           (heks/docstring--face-for
                            (get-text-property position 'face)))
        (setq position next)))))

(defun heks/docstring--only-faces (string)
  "Return STRING with its text and faces, and none of the bookkeeping.

A `display' string found on a run replaces the run, which is how a
Markdown list gets the bullet the Markdown mode draws."
  (let ((pieces '()) (position 0) (size (length string)))
    (while (< position size)
      (let* ((next (or (next-property-change position string size) size))
             (text (substring string position next))
             (display (get-text-property position 'display string))
             (face (get-text-property position 'face string))
             (piece (if (and display (stringp display))
                        display
                      (substring-no-properties text))))
        (when face
          (put-text-property 0 (length piece) 'face face piece))
        (push piece pieces)
        (setq position next)))
    (apply #'concat (nreverse pieces))))

(defun heks/docstring--render-string (text language)
  "Return TEXT, written in LANGUAGE, rendered as a propertized string.

Return nil when there is no renderer or nothing to show."
  (require 'markdown-mode nil t)
  (when (fboundp 'gfm-view-mode)
    (with-temp-buffer
      (insert (heks/docstring--normalize text language))
      (delay-mode-hooks (gfm-view-mode))
      (font-lock-ensure)
      (heks/docstring--restyle)
      (let ((visible (filter-buffer-substring (point-min) (point-max))))
        (unless (string-empty-p visible)
          (heks/docstring--only-faces visible))))))

(defvar heks/docstring--cache (make-hash-table :test #'equal)
  "Rendered docstrings, by the language and the text they were made from.")

(defun heks/docstring--display (text &optional language)
  "Return the display string for TEXT, rendering and caching it once.

LANGUAGE is part of the key: the same text read as KDoc and as Scheme is
two renderings, not one."
  (let ((key (cons (or language 'any) text)))
    (or (gethash key heks/docstring--cache)
        (let ((rendered (ignore-errors (heks/docstring--render-string text language))))
          (when rendered
            (when (>= (hash-table-count heks/docstring--cache)
                      heks/docstring-cache-size)
              (clrhash heks/docstring--cache))
            (puthash key rendered heks/docstring--cache))
          rendered))))


;;
;; ====== Drawing and clearing the overlays ======
;;

(defun heks/docstring--clear (beg end)
  "Remove the rendered docstring overlays between BEG and END."
  (dolist (overlay (overlays-in beg end))
    (when (overlay-get overlay 'heks-docstring)
      (delete-overlay overlay))))

(defun heks/docstring--indent (string indent)
  "Prefix each line of STRING but the first with INDENT spaces."
  (if (zerop indent)
      string
    (string-replace "\n" (concat "\n" (make-string indent ?\s)) string)))

(defun heks/docstring--draw (beg end &optional comment)
  "Draw the docstring BEG..END in place, unless point is inside it.
With COMMENT, BEG..END is an ordinary comment, read with the reader
`heks/docstring--comment-reader' gives its language."
  (unless (or (<= beg (point) end)
              (> (- end beg) heks/docstring-max-size)
              (not (heks/docstring--starts-line-p beg))
              (not (heks/docstring--ends-line-p end)))
    (heks/docstring--clear beg end)
    (let* ((language (heks/docstring--language))
           (reader (if comment (heks/docstring--comment-reader language) language))
           (text (if comment
                     (let ((text (heks/docstring--comment-text beg end)))
                       ;; An Emacs comment quotes a symbol the way its
                       ;; docstrings do.
                       (if (eq language 'elisp)
                           (heks/docstring--elisp-to-markdown text)
                         text))
                   (pcase language
                     ('jvm (heks/docstring--jvm-text beg end))
                     ('scheme (heks/docstring--scheme-text beg end))
                     ('rust (heks/docstring--rust-text beg end))
                     ('elisp (heks/docstring--elisp-text beg end))))))
      (when (and text (not (string-empty-p (string-trim text))))
        (let ((display (heks/docstring--display text reader)))
          (when (and display (not (string-empty-p display)))
            (let ((overlay (make-overlay beg end nil t nil))
                  (indent (save-excursion (goto-char beg) (current-column))))
              (overlay-put overlay 'heks-docstring t)
              (overlay-put overlay 'evaporate t)
              (overlay-put overlay 'display
                           (heks/docstring--indent display indent)))))))))

(defun heks/docstring--fontify (beg end)
  "Draw the docstrings that overlap BEG..END, and remove those that are gone."
  (let ((language (heks/docstring--language)))
    (when language
      (with-silent-modifications
        ;; A comment edited back to `/*', or a string edited out of the body
        ;; of a definition, is no docstring any more: its rendering goes
        ;; before the ones that are left are drawn.
        (heks/docstring--clear beg end)
        (when (memq language heks/docstring-languages)
          (dolist (range (pcase language
                           ('jvm (heks/docstring--jvm-ranges beg end))
                           ('scheme (heks/docstring--scheme-ranges beg end))
                           ('rust (heks/docstring--rust-ranges beg end))
                           ('elisp (heks/docstring--elisp-ranges beg end))))
            (heks/docstring--draw (car range) (cdr range))))
        (dolist (range (heks/docstring--comment-ranges beg end))
          (heks/docstring--draw (car range) (cdr range) t))))))


;;
;; ====== Following point ======
;;

(defvar-local heks/docstring--open nil
  "The (BEG . END) markers of the docstring whose source is showing, or nil.")

(defun heks/docstring--overlay-at-point ()
  "Return the rendered docstring overlay at point, or nil."
  (cl-find-if (lambda (overlay) (overlay-get overlay 'heks-docstring))
              (overlays-at (point))))

(defun heks/docstring--range-at-point ()
  "Return the (BEG . END) of the docstring point is in, or nil."
  (or (and heks/docstring--open
           (<= (car heks/docstring--open) (point))
           (<= (point) (cdr heks/docstring--open))
           heks/docstring--open)
      (when-let* ((overlay (heks/docstring--overlay-at-point)))
        (cons (overlay-start overlay) (overlay-end overlay)))))

(defun heks/docstring--follow ()
  "Show the source of the docstring point is in, and draw the one it left."
  (let ((range (heks/docstring--range-at-point)))
    (unless (and range heks/docstring--open
                 (= (car range) (car heks/docstring--open))
                 (= (cdr range) (cdr heks/docstring--open)))
      (when heks/docstring--open
        (heks/docstring--draw (car heks/docstring--open)
                              (cdr heks/docstring--open)))
      (when range
        (heks/docstring--clear (car range) (cdr range)))
      (setq heks/docstring--open
            (and range (cons (copy-marker (car range))
                             (copy-marker (cdr range) t)))))))

;;
;; ====== The mode ======
;;

;;;###autoload
(define-minor-mode heks/docstring-mode
  "Render the docstrings of this buffer where they are written.

A Javadoc or KDoc comment is shown as the documentation it is: prose in
the sans-serif family and in italic, code and signatures in the monospace
one, headings and links in the palette's colours, with the comment's own
delimiters and gutter out of the way.  A Scheme docstring is read the same
way, with its Texinfo commands turned into the markup they stand for, and
a Rust one keeps the Markdown it is written in, without the `///' and the
scaffolding rustdoc hides.

An ordinary comment is read with the same reader: the `//', `/* */' and
`;' marks go, its Markdown, lists, `code' and headings are laid out, and a
Scheme line of three semicolons is the section heading it writes.  What is
read is `heks/docstring-languages' and, for comments, `heks/docstring-comments'
and `heks/docstring-comment-languages'; the faces are the
`heks/docstring-*' ones, and the size and cache are the two customizations
above.  What point is on shows its source, so editing never sees the
rendering."
  :lighter nil
  (if heks/docstring-mode
      (progn
        (jit-lock-register #'heks/docstring--fontify)
        (add-hook 'post-command-hook #'heks/docstring--follow nil t)
        (font-lock-flush))
    (jit-lock-unregister #'heks/docstring--fontify)
    (remove-hook 'post-command-hook #'heks/docstring--follow t)
    (heks/docstring--clear (point-min) (point-max))
    (setq heks/docstring--open nil)))

(defun heks/docstring--enable ()
  "Turn on `heks/docstring-mode' in this buffer."
  (heks/docstring-mode 1))

(dolist (hook '(java-mode-hook java-ts-mode-hook kotlin-mode-hook
                kotlin-ts-mode-hook scheme-mode-hook scheme-ts-mode-hook
                rust-mode-hook rust-ts-mode-hook emacs-lisp-mode-hook
                lisp-interaction-mode-hook emacs-lisp-ts-mode-hook))
  (add-hook hook #'heks/docstring--enable))

(provide 'heks/dev-docstring)

;;; dev-docstring.el ends here
