;;; openapi.el --- OpenAPI specifications: check, render and call  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:

;; An OpenAPI file is a document that is read twice: once by the machine
;; that serves it and once by the person writing it.  This module is about
;; the second reading.
;;
;;   * it recognises a specification, so that opening one is enough --
;;     there is no minor mode to remember to turn on (`C-c a' exists for
;;     the actions, not for the mode);
;;   * it checks the things a reader notices and a generator does not:
;;     an operation with no responses, an identifier used twice, a path
;;     parameter that the operation never declares, a `$ref' that points
;;     at nothing.  The problems are Flymake diagnostics, so they appear in
;;     the margin as the file is edited;
;;   * it renders the specification the way Swagger UI does -- operations
;;     grouped by tag, with the method, the parameters, the body and the
;;     responses -- in the preview buffer, and can hand the document to the
;;     browser instead;
;;   * it turns the specification into a request.  `swagg' does the work of
;;     building the URL and the body; what was missing was the connection
;;     between the file being edited and the definition `swagg' asks for.
;;
;; The rendering and the document it lives in come from `modules/render.el'.
;;
;; One thing is worth knowing before reading the code below: the two
;; parsers do not agree on what a scalar is.  JSON has strings wherever a
;; specification means text, while YAML reads what the scalar looks like --
;; a bare key comes back as a symbol, `200' as a number, `true' as the
;; symbol `t' -- and it does that even for a quoted `"200"'.  A key is
;; always text in a specification, so every mapping is read once through
;; `heks/openapi--key-text' when the document is parsed, and every
;; value that is shown or searched for goes through
;; `heks/openapi-text'.  Without that, a YAML specification reads as
;; an empty document (every lookup of `paths' misses) and its response
;; codes crash the page instead of appearing in it.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'json)
(require 'flymake)

;; JSON's reader is Emacs' own; the YAML half of a specification needs this
;; one, which is why it is declared here rather than required where it is
;; used: a package the configuration asks for is one Elpaca installs and
;; the lock pins, and `heks/openapi-parse' is not the only reader.
(use-package yaml
  :ensure t)

(defgroup heks/openapi nil
  "Checking and reading OpenAPI specifications."
  :group 'tools)

(defconst heks/openapi-methods
  '("get" "put" "post" "delete" "options" "head" "patch" "trace")
  "The HTTP methods an operation can be written under.")

(defconst heks/openapi-path-item-keys
  '("$ref" "summary" "description" "servers" "parameters")
  "The keys of a path item that are not operations.")

(defconst heks/openapi-file-regexp
  "\\(?:\\`openapi\\|\\`swagger\\|[-_.]openapi\\|[-_.]swagger\\)"
  "Regexp matching the file names a specification is usually given.")

;;
;; ====== Recognising and reading one ======
;;

;; These predicates answer yes or no: `string-match-p' answers with a
;; position and `memq' with the rest of a list, and a predicate whose
;; answer depends on where a pattern matched is one no caller can trust.

(defun heks/openapi-json-p (&optional buffer)
  "Return whether BUFFER, defaulting to the current one, holds JSON."
  (with-current-buffer (or buffer (current-buffer))
    (and (or (memq major-mode '(json-mode js-json-mode json-ts-mode))
             (and buffer-file-name (string-match-p "\\.json\\'" buffer-file-name)))
         t)))

(defun heks/openapi-data-mode-p (&optional buffer)
  "Return whether BUFFER holds one of the two languages a spec is written in."
  (with-current-buffer (or buffer (current-buffer))
    (and (or (heks/openapi-json-p)
             (memq major-mode '(yaml-mode yaml-ts-mode conf-mode))
             (and buffer-file-name (string-match-p "\\.ya?ml\\'" buffer-file-name)))
         t)))

(defun heks/openapi-version-key-p (&optional buffer)
  "Return whether BUFFER opens with a specification version key.

That key -- `openapi:' or `swagger:' -- is what makes a YAML file a
specification and a JSON file a configuration."
  (with-current-buffer (or buffer (current-buffer))
    (and (save-excursion
           (goto-char (point-min))
           (re-search-forward "[\"']?\\(?:openapi\\|swagger\\)[\"']?[ \t]*:"
                              (min (point-max) 4000) t))
         t)))

(defun heks/openapi-spec-p (&optional buffer)
  "Return whether BUFFER, defaulting to the current one, is a specification."
  (with-current-buffer (or buffer (current-buffer))
    (and (heks/openapi-data-mode-p)
         (or (and buffer-file-name
                  (string-match-p heks/openapi-file-regexp
                                  (file-name-nondirectory buffer-file-name)))
             (heks/openapi-version-key-p))
         t)))

(defun heks/openapi-get (mapping key &optional default)
  "Return the value of KEY in MAPPING, or DEFAULT.

Both parsers are in play here: `json-parse-buffer' gives hash tables keyed
by string, and an alist is accepted too, so that a structure that came
from somewhere else can be read with the same functions."
  (cond ((hash-table-p mapping)
         (gethash key mapping default))
        ((consp mapping)
         (or (cdr (assoc key mapping))
             (let ((symbol (intern key)))
               (or (cdr (assq symbol mapping))
                   (cdr (assq (intern (concat ":" key)) mapping))
                   default))))
        (t default)))

(defun heks/openapi-seq (value)
  "Return VALUE as a list, whether it is a list or a vector or neither."
  (cond ((null value) nil)
        ((listp value) value)
        ((vectorp value) (append value nil))
        (t nil)))

(defun heks/openapi-text (value)
  "Return VALUE as the text a document says, or nil when it says nothing.

A scalar is whatever the parser made of it: a string in JSON, but a
symbol, a number or nil in YAML, where `200' is a number and `true' is a
symbol.  A specification means text by all of them -- a response code is
`200' whether or not the document quoted it -- so everything that is
displayed, compared against a pattern or searched for in the buffer is
read through here first."
  (cond ((null value) nil)
        ((stringp value) value)
        ((eq value t) "true")
        ((numberp value) (number-to-string value))
        ((symbolp value)
         (if (eq value :false) "false"
           (string-remove-prefix ":" (symbol-name value))))
        (t nil)))

(defun heks/openapi-yes-p (value)
  "Return whether VALUE is a document's yes rather than its no.

Both parsers are asked for the symbol `:false' where a document says
`false', because `nil' is what a document says nothing with; the symbol is
a true value in Elisp, so a `required: false' read on its own would answer
yes to every question asked about it."
  (and value (not (eq value :false)) (not (eq value 'false)) t))

(defun heks/openapi--key-text (key)
  "Return KEY as the text a mapping writes it with."
  (or (heks/openapi-text key) ""))

(defun heks/openapi--string-keys (value)
  "Return VALUE with every mapping key turned into the text it is written as.

This is what makes a YAML document and a JSON one the same thing to every
function below: `paths' is `paths' rather than the symbol `paths', and a
response is keyed by "200" rather than by the number 200."
  (cond
   ((hash-table-p value)
    (let ((table (make-hash-table :test #'equal)))
      (maphash (lambda (key item)
                 (puthash (heks/openapi--key-text key)
                          (heks/openapi--string-keys item)
                          table))
               value)
      table))
   ((consp value) (mapcar #'heks/openapi--string-keys value))
   (t value)))

(defun heks/openapi--sorted-keys (mapping)
  "Return the keys of MAPPING, sorted, so that reading it is reproducible.

A mapping has no order of its own, and the one a hash table iterates in
is not the document's, so anything that is shown -- or compared with a
file, as the golden renderings are -- is read in a defined order."
  (sort (if (hash-table-p mapping) (hash-table-keys mapping) nil) #'string<))

(defun heks/openapi--parse-text (text json)
  "Return TEXT, a document in JSON or else YAML, as a table keyed by string."
  (heks/openapi--string-keys
   (if json
       (with-temp-buffer
         (insert text)
         (goto-char (point-min))
         (json-parse-buffer :object-type 'hash-table
                            :array-type 'list
                            :null-object nil
                            :false-object :false))
     (require 'yaml)
     ;; `object-key-type' is a string rather than the default symbol
     ;; for two reasons: a key is text, and a symbol would be
     ;; interned -- a specification would fill the obarray with the
     ;; names of its paths.
     (yaml-parse-string text
                        :object-type 'hash-table
                        :object-key-type 'string
                        :sequence-type 'list
                        :null-object nil
                        :false-object :false))))

(defun heks/openapi-parse (&optional buffer)
  "Return BUFFER's specification as a table, or nil when it cannot be read.

The table is keyed by string, and holds lists where the document writes
sequences, whichever of the two languages it is written in.  A `$ref' to
another file is followed when the buffer has a file to be relative to:
see `heks/openapi--bundle'."
  (with-current-buffer (or buffer (current-buffer))
    (condition-case err
        (let ((spec (heks/openapi--parse-text (buffer-string) (heks/openapi-json-p))))
          (if (and buffer-file-name (heks/openapi--external-refs-p spec))
              (heks/openapi--bundle spec buffer-file-name)
            spec))
      (error
       (message "This is not readable as %s: %s"
                (if (heks/openapi-json-p) "JSON" "YAML")
                (error-message-string err))
       nil))))

;;;
;;; References to other files
;;;

;; A large API is written as many files: `$ref: schemas/pet.yaml' or
;; `$ref: common.yaml#/components/schemas/Error'.  Everything below reads
;; one document, so the files are bundled into it first, the way `redocly
;; bundle' does: what a reference to `#/components/<section>/<name>' of
;; another file points at is moved into this document's own components --
;; keeping its name, so it is still a link in the outline and a name in a
;; table -- and any other reference is replaced by what it points at.
;; What was loaded is never written anywhere, and a reference that is a URL,
;; an absolute path or not a JSON or YAML file is left alone: a document
;; does not get to choose what this reads.

(defun heks/openapi--external-ref-p (reference)
  "Return whether REFERENCE names another file, which this may read."
  (and (stringp reference)
       (not (string-prefix-p "#" reference))
       (not (string-match-p "\\`[A-Za-z][A-Za-z0-9+.-]*:" reference))
       (not (file-name-absolute-p reference))
       (not (string-prefix-p "~" reference))
       (string-match-p "\\.\\(?:json\\|ya?ml\\)\\(?:#\\|\\'\\)" reference)))

(defun heks/openapi--external-refs-p (value)
  "Return whether VALUE holds a `$ref' to another file."
  (cond ((hash-table-p value)
         (or (heks/openapi--external-ref-p (gethash "$ref" value))
             (seq-some #'heks/openapi--external-refs-p (hash-table-values value))))
        ((consp value) (seq-some #'heks/openapi--external-refs-p value))))

(defun heks/openapi--read-document (file)
  "Return the document in FILE as a table, or nil when it cannot be read."
  (when (file-regular-p file)
    (condition-case err
        (heks/openapi--parse-text
         (with-temp-buffer (insert-file-contents file) (buffer-string))
         (string-match-p "\\.json\\'" file))
      (error (message "Cannot read %s: %s" file (error-message-string err)) nil))))

(defun heks/openapi--bundle (spec file)
  "Return SPEC, read from FILE, with the references to other files followed."
  (let* ((documents (make-hash-table :test #'equal))
         (moved (make-hash-table :test #'equal))
         (inlined (make-hash-table :test #'equal))
         (main (file-truename file))
         (components (or (gethash "components" spec)
                         (puthash "components" (make-hash-table :test #'equal) spec))))
    (puthash main spec documents)
    (cl-labels
        ((document (path)
           (or (gethash path documents)
               (puthash path (or (heks/openapi--read-document path) :unreadable) documents)))
         (pointer-key (path pointer) (concat path (or pointer "")))
         (unique-name (section name)
           (let ((table (or (gethash section components)
                            (puthash section (make-hash-table :test #'equal) components)))
                 (candidate name) (n 1))
             (while (gethash candidate table)
               (setq n (1+ n) candidate (format "%s-%d" name n)))
             candidate))
         (follow (reference root-path depth)
           ;; The new value of a reference met in the document at ROOT-PATH,
           ;; or nil to leave it as it is.
           (let* ((split (string-match "#" reference))
                  (name (if split (substring reference 0 split) reference))
                  (pointer (and split (substring reference split)))
                  (path (if (string-empty-p name)
                            root-path
                          (file-truename
                           (expand-file-name name (file-name-directory root-path)))))
                  (doc (and (or (string-empty-p name) (heks/openapi--external-ref-p name))
                            (document path))))
             (cond
              ((or (null doc) (eq doc :unreadable) (> depth 20)) nil)
              ((eq doc spec) (and pointer
                                  (let ((table (make-hash-table :test #'equal)))
                                    (puthash "$ref" pointer table) table)))
              (t
               (let* ((key (pointer-key path pointer))
                      (target (if pointer (heks/openapi--ref-get doc pointer) doc)))
                 (or (gethash key moved)
                     (gethash key inlined)
                     (when target
                       (if (and pointer
                                (string-match "\\`#/components/\\([^/]+\\)/\\([^/]+\\)\\'" pointer))
                           (let* ((section (match-string 1 pointer))
                                  (base (match-string 2 pointer))
                                  (chosen (unique-name section base))
                                  (reference-table (make-hash-table :test #'equal)))
                             (puthash "$ref" (format "#/components/%s/%s" section chosen)
                                      reference-table)
                             (puthash key reference-table moved)
                             (let ((table (gethash section components)))
                               (puthash chosen target table)
                               (puthash chosen (walk target path (1+ depth)) table))
                             reference-table)
                         (let ((value (walk target path (1+ depth))))
                           (puthash key value inlined)
                           value)))))))))
         (walk (value path depth)
           (cond
            ((hash-table-p value)
             (let ((reference (gethash "$ref" value)))
               (or (and (stringp reference)
                        (or (heks/openapi--external-ref-p reference)
                            (not (equal path main)))
                        (not (string-match-p "\\`[A-Za-z][A-Za-z0-9+.-]*:" reference))
                        (follow reference path depth))
                   (progn
                     (dolist (key (hash-table-keys value))
                       (puthash key (walk (gethash key value) path depth) value))
                     value))))
            ((consp value) (mapcar (lambda (item) (walk item path depth)) value))
            (t value))))
      (walk spec main 0)
      spec)))

(defun heks/openapi--ref-get (spec reference)
  "Return what the JSON REFERENCE (`#/components/schemas/Name') points at."
  (when (and (stringp reference) (string-prefix-p "#/" reference))
    (let ((parts (mapcar (lambda (part)
                           (replace-regexp-in-string
                            "~1" "/" (replace-regexp-in-string "~0" "~" part)))
                         (split-string (substring reference 2) "/")))
          (value spec)
          (found t))
      (while (and found parts)
        (let ((key (pop parts)))
          (if (hash-table-p value)
              (if (gethash key value) (setq value (gethash key value)) (setq found nil))
            (setq value (heks/openapi-get value key :missing))
            (when (eq value :missing) (setq found nil)))))
      (when found value))))

(defun heks/openapi--resolve (spec object)
  "Return OBJECT, following it through a leading `$ref' when it has one."
  (let ((seen 0))
    (while (and (heks/openapi-get object "$ref") (< seen 10))
      (setq object (heks/openapi--ref-get spec (heks/openapi-get object "$ref")))
      (setq seen (1+ seen)))
    object))

;;
;; ====== The operations ======
;;;

(defun heks/openapi-operations (spec &optional section)
  "Return the operations of SPEC, under SECTION: `paths' unless `webhooks'.

Each one is a plist: :path, :method, :operation, :item (the path item it
was written under) and :tags.  For a webhook :path is its name."
  (let ((operations nil))
    (maphash
     (lambda (path item)
       (let ((item (heks/openapi--resolve spec item)))
         (when (hash-table-p item)
           (maphash
            (lambda (key value)
              (when (member key heks/openapi-methods)
                (push (list :path path :method key :operation value :item item
                            :tags (heks/openapi-seq
                                   (heks/openapi-get value "tags")))
                      operations)))
            item))))
     (or (heks/openapi-get spec (or section "paths")) (make-hash-table :test #'equal)))
    ;; A mapping has no order, so the document's own is imposed here: by
    ;; path, and by the order the methods are written above.  The page and
    ;; the menu are then the same on every run, which is what lets their
    ;; rendering be compared with a file.
    (sort (nreverse operations)
          (lambda (a b)
            (let ((path-a (plist-get a :path))
                  (path-b (plist-get b :path)))
              (if (equal path-a path-b)
                  (< (seq-position heks/openapi-methods (plist-get a :method))
                     (seq-position heks/openapi-methods (plist-get b :method)))
                (string< path-a path-b)))))))

(defun heks/openapi--template-parameters (path)
  "Return the names of the variables written in the PATH template."
  (let ((path (or (heks/openapi-text path) ""))
        (names nil) (start 0))
    (while (string-match "{\\([^}/]+\\)}" path start)
      (push (match-string 1 path) names)
      (setq start (match-end 0)))
    (nreverse names)))

(defun heks/openapi--declared-parameters (spec operation item)
  "Return the parameters declared for OPERATION and its ITEM, resolved."
  (let ((from-item (heks/openapi-seq (heks/openapi-get item "parameters")))
        (from-operation (heks/openapi-seq (heks/openapi-get operation "parameters"))))
    (mapcar (lambda (parameter) (heks/openapi--resolve spec parameter))
            (append from-item from-operation))))

;;;
;;; What is wrong with it
;;;

;; A problem is (SEVERITY NEEDLE MESSAGE): what Flymake paints, the text to
;; look for in the buffer so that the diagnostic sits on the line that has
;; the problem, and what to say about it.
;;
;; The list being checked is kept in a variable rather than threaded through
;; every call: this is a walk over a document, and a checker that has to
;; return its findings through five levels of `mapcar' is a checker nobody
;; will add a rule to.

(defvar heks/openapi--problems nil
  "The problems found by the current run of `heks/openapi-problems'.")

(defvar heks/openapi--refs nil
  "Every `$ref' in the document being checked.")

(defvar heks/openapi--identifiers nil
  "The `operationId's seen so far, so that a repeated one is caught.")

(defun heks/openapi--problem (severity needle message)
  "Record a problem: what a reader should see, and where."
  (push (list severity needle message) heks/openapi--problems))

(defun heks/openapi--collect-refs (value)
  "Record every `$ref' in VALUE, so that a dangling one is found.

A `$ref' that is not a reference at all is recorded as a problem of its
own: it is what an editor leaves behind when a schema is deleted, and
nothing else would report it."
  (cond
   ((hash-table-p value)
    (dolist (key (heks/openapi--sorted-keys value))
      (let ((item (gethash key value)))
        (if (equal key "$ref")
            (if (stringp item)
                (push item heks/openapi--refs)
              (heks/openapi--problem
               :error nil "`$ref' has to name a reference such as `#/components/schemas/Name'"))
          (heks/openapi--collect-refs item)))))
   ((consp value)
    (mapc #'heks/openapi--collect-refs value))))

(defun heks/openapi--check-content (spec content operation)
  "Report bodies of OPERATION in SPEC that do not say what shape they have.

A schema with no type, no `$ref' and no properties is the most common way
a specification stops being useful: a generator can only guess, and so can
a reader."
  (dolist (media-type (heks/openapi--sorted-keys content))
    (let ((schema (heks/openapi--resolve
                   spec (heks/openapi-get (gethash media-type content) "schema"))))
      (when (and (hash-table-p schema)
                 (not (heks/openapi-get schema "type"))
                 (not (heks/openapi-get schema "$ref"))
                 (not (heks/openapi-get schema "properties")))
        (heks/openapi--problem
         :warning (heks/openapi-text (heks/openapi-get operation "operationId"))
         (format "the schema of %s is untyped, so a generator can only guess"
                 media-type))))))

(defun heks/openapi--check-responses (method path responses)
  "Report the problems of the RESPONSES of METHOD on PATH."
  (if (not (hash-table-p responses))
      (heks/openapi--problem
       :error nil (format "%s %s has no responses" method path))
    (maphash
     (lambda (code response)
       (setq code (or (heks/openapi-text code) ""))
       (unless (or (string-match-p "\\`[1-5][0-9][0-9]\\'" code)
                   (string-match-p "\\`[1-5]XX\\'" code)
                   (equal code "default"))
         (heks/openapi--problem :warning code
                                      (format "`%s' is not a response code" code)))
       (when (and (hash-table-p response)
                  (not (heks/openapi-get response "description")))
         (heks/openapi--problem
          :warning code
          (format "the %s response of %s %s has no description"
                  code method path))))
     responses)))

(defun heks/openapi--check-parameters (spec path item operation)
  "Report the parameters of OPERATION that do not agree with PATH.

A variable written in the path and never declared is a request the server
will reject; one declared and not written in the path is a parameter no
request can ever give a value to."
  (let* ((declared (heks/openapi--declared-parameters spec operation item))
         (names (delq nil (mapcar (lambda (parameter)
                                    (heks/openapi-text
                                     (heks/openapi-get parameter "name")))
                                  declared)))
         (template (heks/openapi--template-parameters path)))
    (dolist (variable template)
      (unless (member variable names)
        (heks/openapi--problem
         :error path
         (format "`%s' in the path is never declared as a parameter" variable))))
    (dolist (parameter declared)
      (when (and (equal "path" (heks/openapi-text
                                (heks/openapi-get parameter "in")))
                 (not (member (heks/openapi-text
                               (heks/openapi-get parameter "name"))
                              template)))
        (heks/openapi--problem
         :warning (heks/openapi-text (heks/openapi-get parameter "name"))
         (format "`%s' is declared as a path parameter but is not in `%s'"
                 (heks/openapi-text (heks/openapi-get parameter "name"))
                 path))))))

(defun heks/openapi--check-operation (spec path method item operation)
  "Report the problems of one OPERATION of PATH in SPEC."
  (let ((identifier (heks/openapi-text
                     (heks/openapi-get operation "operationId"))))
    (when identifier
      (if (gethash identifier heks/openapi--identifiers)
          (heks/openapi--problem
           :error identifier
           (format "`%s' is already the identifier of another operation" identifier))
        (puthash identifier t heks/openapi--identifiers))))
  (heks/openapi--check-parameters spec path item operation)
  (heks/openapi--check-responses method path
                                       (heks/openapi-get operation "responses"))
  (let ((body (heks/openapi--resolve
               spec (heks/openapi-get operation "requestBody"))))
    (when (hash-table-p body)
      (heks/openapi--check-content spec
                                         (heks/openapi-get body "content")
                                         operation))))

(defun heks/openapi--check-paths (spec)
  "Report the problems of the paths of SPEC."
  (let ((paths (heks/openapi-get spec "paths")))
    (cond ((null paths)
           (heks/openapi--problem
            :warning nil "there are no `paths', so this describes no endpoints"))
          ((not (hash-table-p paths))
           (heks/openapi--problem
            :error "paths" "`paths' has to be a mapping of paths")))
    (when (hash-table-p paths)
      (maphash
       (lambda (path item)
         (unless (string-prefix-p "/" path)
           (heks/openapi--problem
            :error path (format "`%s' is not a path: it has to start with '/'" path)))
         (let ((item (heks/openapi--resolve spec item)))
           (when (hash-table-p item)
             (maphash
              (lambda (key value)
                (cond
                 ((member key heks/openapi-methods)
                  ;; A `parameters' array belongs to the whole path item, so
                  ;; it is checked once per operation rather than here.
                  (heks/openapi--check-operation
                   spec path (upcase key) item value))
                 ((not (member key heks/openapi-path-item-keys))
                  (heks/openapi--problem
                   :warning key
                   (format "`%s' under `%s' is not an operation; the methods are %s"
                           key path (string-join heks/openapi-methods "/"))))))
              item))))
       paths))))

(defun heks/openapi-problems (spec)
  "Return the problems of SPEC as a list of (SEVERITY NEEDLE MESSAGE)."
  (let ((heks/openapi--problems nil)
        (heks/openapi--refs nil)
        (heks/openapi--identifiers (make-hash-table :test #'equal)))
    (unless (or (heks/openapi-get spec "openapi")
                (heks/openapi-get spec "swagger"))
      (heks/openapi--problem
       :error nil "no `openapi' version, so this is not a specification"))
    (let ((info (heks/openapi-get spec "info")))
      (if (not (hash-table-p info))
          (heks/openapi--problem
           :error "info" "`info' is required and describes the API")
        (dolist (key '("title" "version"))
          (unless (heks/openapi-get info key)
            (heks/openapi--problem
             :error key (format "`info.%s' is required" key))))))
    (heks/openapi--check-paths spec)
    (heks/openapi--collect-refs spec)
    (dolist (reference heks/openapi--refs)
      (unless (heks/openapi--ref-get spec reference)
        (heks/openapi--problem
         :error reference
         (format "`%s' points at nothing in this document" reference))))
    (dolist (server (heks/openapi-seq (heks/openapi-get spec "servers")))
      (unless (and (hash-table-p server) (heks/openapi-get server "url"))
        (heks/openapi--problem :warning "servers" "a server needs a `url'")))
    (nreverse heks/openapi--problems)))

(defun heks/openapi--position (needle)
  "Return the buffer position of NEEDLE, or the start of the buffer."
  (save-excursion
    (goto-char (point-min))
    (if (and (stringp needle) (search-forward needle (point-max) t))
        (match-beginning 0)
      (point-min))))

(defun heks/openapi--diagnostic (severity position message)
  "Return a diagnostic on the line holding POSITION.

The text is the (origin code message) list Emacs builds what the user
reads out of: a diagnostic with no origin renders with a gap in front of
it, so the checker always names itself."
  (flymake-make-diagnostic (current-buffer) position
                           (save-excursion (goto-char position) (line-end-position))
                           severity (list "OpenAPI" nil message)))

(defun heks/openapi-diagnostics (&optional buffer)
  "Return the specification problems in BUFFER as Flymake diagnostics.

A document that cannot be read at all -- a YAML file with a stray tab,
most often -- is itself the problem, and it is reported as one rather
than as a checker that found nothing."
  (with-current-buffer (or buffer (current-buffer))
    (let ((spec (heks/openapi-parse)))
      (if (not spec)
          (list (heks/openapi--diagnostic
                 :error (point-min)
                 (if (heks/openapi-json-p)
                     "This is not valid JSON, so it cannot be checked"
                   "This is not valid YAML, so it cannot be checked")))
        (mapcar (lambda (problem)
                  (heks/openapi--diagnostic
                   (nth 0 problem)
                   (heks/openapi--position (nth 1 problem))
                   (nth 2 problem)))
                (heks/openapi-problems spec))))))

(defun heks/openapi-flymake (report-fn &rest _)
  "Report the problems of the specification in the current buffer.

This is a Flymake backend, so Flymake calls it; a buffer that is not a
specification reports nothing rather than complaining."
  (funcall report-fn
           (when (heks/openapi-spec-p)
             (heks/openapi-diagnostics))))

(defun heks/openapi-check ()
  "Check the specification in this buffer and show what is wrong."
  (interactive)
  (unless (heks/openapi-spec-p)
    (user-error "This buffer is not an OpenAPI specification"))
  (let ((diagnostics (heks/openapi-diagnostics)))
    (if (null diagnostics)
        (message "The specification has no problems this checks for")
      (flymake-show-buffer-diagnostics)
      (message "%d problem%s" (length diagnostics)
               (if (= (length diagnostics) 1) "" "s")))))

;;
;; ====== Folding the operations into the menu ======
;;;

(defun heks/openapi-imenu ()
  "Return the operations of this buffer for `imenu'."
  (when-let* ((spec (heks/openapi-parse))
              (operations (heks/openapi-operations spec)))
    (let ((by-tag nil))
      (dolist (operation operations)
        (let* ((tags (or (plist-get operation :tags) '("untagged")))
               (name (format "%-6s %s" (upcase (plist-get operation :method))
                             (plist-get operation :path))))
          (dolist (tag tags)
            (let ((entry (assoc tag by-tag)))
              (unless entry
                (setq entry (cons tag nil))
                (push entry by-tag))
              (setcdr entry (append (cdr entry)
                                    (list (cons name (heks/openapi--position
                                                      (plist-get operation :path))))))))))
      (nreverse by-tag))))

;;
;; ====== Reading it: the Swagger page ======
;;;

(defconst heks/openapi-method-colors
  '(("get" . "#1f8b4c") ("post" . "#1f6feb") ("put" . "#b7791f")
    ("patch" . "#8957e5") ("delete" . "#c4342a") ("head" . "#57606a")
    ("options" . "#57606a") ("trace" . "#57606a"))
  "What each method is painted with in the rendered page.")

(defun heks/openapi--html-text (value)
  "Return VALUE as text escaped for the page, or the empty string.

Everything the page says about a specification comes through here, so
that a scalar YAML made of a number, a symbol or nothing at all is shown
as the text the document means rather than stopping the rendering."
  (heks/render--escape (or (heks/openapi-text value) "")))

(defun heks/openapi--badge (text color)
  "Return a filled label saying TEXT in COLOR."
  (format "<span style=\"background:%s;color:#fff;font-weight:700;font-size:0.78em;\
padding:0.2em 0.55em;border-radius:5px;letter-spacing:0.04em\">%s</span>"
          color (heks/openapi--html-text text)))

(defun heks/openapi--media-entries (spec content)
  "Return the media types of the CONTENT of a body, paired with their schema.

A body is written one way most of the time, but a document that offers
JSON and one other serialisation has to show both, in a defined order."
  (mapcar (lambda (media-type)
            (list media-type
                  (heks/openapi--schema-html
                   spec (heks/openapi-get (gethash media-type content) "schema"))
                  (mapconcat
                   (lambda (example)
                     (concat (if (car example)
                                 (format "<p class=\"headline\">Example %s</p>"
                                         (heks/openapi--html-text (car example)))
                               "")
                             (heks/openapi--example-html (cdr example))))
                   (heks/openapi--media-examples spec (gethash media-type content))
                   "")))
          (heks/openapi--sorted-keys content)))

(defun heks/openapi--schema-html (spec schema &optional depth)
  "Return a short description of SCHEMA, resolved through SPEC.

DEPTH stops a schema that describes itself from describing itself
forever.  What it says is what a reader of a specification asks first --
which shape it is (`object', `array of', one of several) -- and then the
three things that decide how a value of it is written: the values it may
take, the one it takes when none is given, and the one the document shows
as an example."
  (let ((depth (or depth 0)))
    (if (> depth 4)
        "<code>…</code>"
      (let* ((reference (and (hash-table-p schema) (heks/openapi-get schema "$ref")))
             (resolved (if reference
                           (heks/openapi--resolve spec schema)
                         schema))
             (get (lambda (key)
                    (and (hash-table-p resolved) (heks/openapi-get resolved key))))
             (type (funcall get "type"))
             (schema-format (funcall get "format"))
             (items (funcall get "items"))
             (properties (funcall get "properties"))
             (enum (heks/openapi-seq (funcall get "enum")))
             (alternatives (or (heks/openapi-seq (funcall get "oneOf"))
                               (heks/openapi-seq (funcall get "anyOf"))))
             (all-of (heks/openapi-seq (funcall get "allOf")))
             (default (funcall get "default"))
             (example (funcall get "example")))
        (concat
         (cond
          (reference
           (format "<code>%s</code>" (heks/openapi--html-text
                                      (car (last (split-string (heks/openapi--key-text
                                                                reference)
                                                               "/"))))))
          (alternatives
           (format "<code>%s</code> %s"
                   (if (funcall get "oneOf") "one of" "any of")
                   (string-join
                    (mapcar (lambda (alternative)
                              (heks/openapi--schema-html spec alternative (1+ depth)))
                            alternatives)
                    ", ")))
          (all-of
           (format "<code>all of</code> %s"
                   (string-join
                    (mapcar (lambda (part)
                              (heks/openapi--schema-html spec part (1+ depth)))
                            all-of)
                    " and ")))
          ((equal type "array")
           (format "<code>array</code> of %s" (heks/openapi--schema-html
                                               spec items (1+ depth))))
          (properties
           (format "<code>object</code> with %s"
                   (string-join
                    (mapcar (lambda (name)
                              (format "<code>%s</code>" (heks/openapi--html-text name)))
                            (heks/openapi--sorted-keys properties))
                    ", ")))
          ((hash-table-p (funcall get "additionalProperties"))
           (format "<code>map</code> of %s"
                   (heks/openapi--schema-html
                    spec (funcall get "additionalProperties") (1+ depth))))
          (type (format "<code>%s</code>%s" (heks/openapi--html-text type)
                        (if schema-format
                            (format " (%s)" (heks/openapi--html-text schema-format))
                          "")))
          (t "<code>any</code>"))
         (if enum
             (format " — one of %s"
                     (string-join (mapcar (lambda (value)
                                            (format "<code>%s</code>"
                                                    (heks/openapi--html-text value)))
                                          enum)
                                  ", "))
           "")
         (if (null default) ""
           (format " (default: <code>%s</code>)"
                   (heks/openapi--html-text default)))
         (if (null example) ""
           (format " (example: <code>%s</code>)" (heks/openapi--html-text example)))
         (heks/openapi--schema-notes get #'heks/openapi--html-code))))))

(defun heks/openapi--html-code (value)
  "Return VALUE as escaped inline code."
  (format "<code>%s</code>" (heks/openapi--html-text value)))

(defun heks/openapi--required-names (schema)
  "Return the properties SCHEMA says are required, as text."
  (mapcar (lambda (name) (heks/openapi--key-text name))
          (heks/openapi-seq
           (and (hash-table-p schema) (heks/openapi-get schema "required")))))

(defun heks/openapi--properties-html (spec schema &optional depth)
  "Return a table of the properties SCHEMA describes, or the empty string.

A reader who is shown `object with a, b, c' asks what `a' is; this is the
answer, one row per property, with its type, whether the document requires
it, and what it is for.  DEPTH stops an object that holds itself from
holding itself forever."
  (let ((rows (heks/openapi--schema-rows spec schema)))
    (if (null rows)
        ""
      (concat
       "<table class=\"properties\"><thead><tr><th>Property</th><th>Type</th>"
       "<th>Required</th><th>What it is</th></tr></thead><tbody>\n"
       (mapconcat
        (lambda (row)
          (let ((property (heks/openapi--resolve spec (nth 1 row))))
            (format "<tr><td><code>%s</code></td><td>%s</td><td>%s</td><td>%s</td></tr>"
                    (heks/openapi--html-text (nth 0 row))
                    (heks/openapi--schema-html spec (nth 1 row) (1+ (or depth 0)))
                    (if (nth 2 row) "yes" "")
                    (heks/openapi--html-text
                     (and (hash-table-p property)
                          (heks/openapi-get property "description"))))))
        rows "\n")
       "\n</tbody></table>"))))

(defun heks/openapi--json (value &optional indent)
  "Return VALUE as the JSON text of it, with INDENT spaces in front.

The keys of a mapping are written in the order this configuration reads
them in -- sorted -- rather than in the order a hash table happens to
iterate: a specification written in YAML and the same one written in JSON
are the same document, and an example that came out of one of them in a
different order would make them two."
  (let* ((indent (or indent 0))
         (pad (make-string indent ?\s)))
    (cond
     ((hash-table-p value)
      (if (zerop (hash-table-count value))
          "{}"
        (format "{\n%s\n%s}"
                (mapconcat
                 (lambda (key)
                   (format "%s  %s: %s"
                           pad (json-encode key)
                           (heks/openapi--json (gethash key value) (+ indent 2))))
                 (heks/openapi--sorted-keys value)
                 ",\n")
                pad)))
     ((or (and (listp value) value) (vectorp value))
      (let ((items (append value nil)))
        (if (null items)
            "[]"
          (format "[\n%s\n%s]"
                  (mapconcat (lambda (item)
                               (format "%s  %s" pad
                                       (heks/openapi--json item (+ indent 2))))
                             items ",\n")
                  pad))))
     ((eq value :error) "null")
     ((eq value :false) "false")
     ((null value) "null")
     ((numberp value) (number-to-string value))
     ((stringp value) (json-encode value))
     (t (json-encode (heks/openapi-text value))))))

(defun heks/openapi--example-html (value)
  "Return VALUE, an example in a document, as the block a reader expects.

An example is what a call returns, and it is written as the JSON it is:
the shape of the thing, because an example that has to be read as
`#<hash-table ...>' is an example nobody reads."
  (cond
   ((null value) "")
   ((or (hash-table-p value) (and (listp value) value) (vectorp value))
    (format "<pre class=\"example\">%s</pre>"
            (heks/render--escape (heks/openapi--json value))))
   ((stringp value)
    (format "<pre class=\"example\">%s</pre>"
            (heks/render--escape value)))
   (t (format "<code>%s</code>" (heks/openapi--html-text value)))))

(defun heks/openapi--content-example (spec media)
  "Return the example the MEDIA entry of a body or a response shows."
  (heks/openapi--example-html (heks/openapi--example-value spec media)))

(defun heks/openapi--example-value (spec media)
  "Return the example value the MEDIA entry of a body or a response holds."
  (let* ((media (heks/openapi--resolve spec media))
         (example (and (hash-table-p media) (heks/openapi-get media "example")))
         (examples (and (hash-table-p media) (heks/openapi-get media "examples")))
         (schema (and (hash-table-p media) (heks/openapi-get media "schema")))
         (value (or example
                    (and (hash-table-p examples) (heks/openapi-get examples "default"))
                    (and (hash-table-p schema) (heks/openapi-get schema "example")))))
    (when (hash-table-p value)
      ;; An `examples' entry is an object with a value of its own.
      (setq value (or (heks/openapi-get value "value") value)))
    value))

(defun heks/openapi--parameters-html (spec parameters)
  "Return a table of the PARAMETERS of an operation of SPEC."
  (let ((parameters (delq nil parameters)))
    (if (null parameters)
        ""
      (concat
       "<table><thead><tr><th>Name</th><th>In</th><th>Type</th><th>Required</th><th></th></tr></thead><tbody>"
       (apply #'concat
              (mapcar
               (lambda (parameter)
                 (format "<tr><td><code>%s</code></td><td>%s</td><td>%s</td><td>%s</td><td>%s</td></tr>"
                         (heks/openapi--html-text
                          (or (heks/openapi-get parameter "name") "?"))
                         (heks/openapi--html-text
                          (heks/openapi-get parameter "in"))
                         (heks/openapi--schema-html
                          spec (heks/openapi-get parameter "schema"))
                         (if (heks/openapi-yes-p
                              (heks/openapi-get parameter "required"))
                             "yes" "")
                         (heks/openapi--html-text
                          (heks/openapi-get parameter "description"))))
               parameters))
       "</tbody></table>"))))

(defun heks/openapi--responses-html (spec responses)
  "Return a table of the RESPONSES of an operation of SPEC."
  (if (not (hash-table-p responses))
      ""
    (concat
     "<table><thead><tr><th>Code</th><th>What it returns</th><th></th></tr></thead><tbody>"
     (apply #'concat
            (mapcar
             (lambda (code)
               (let* ((response (heks/openapi--resolve spec (gethash code responses)))
                      (content (and (hash-table-p response)
                                    (heks/openapi-get response "content"))))
                 (format "<tr><td><code>%s</code></td><td>%s</td><td>%s</td></tr>"
                         (heks/openapi--html-text code)
                         (heks/openapi--html-text
                          (and (hash-table-p response)
                               (heks/openapi-get response "description")))
                         (string-join
                          (append
                           (mapcar (lambda (entry)
                                     (concat
                                      (format "%s → %s"
                                              (heks/openapi--html-text (nth 0 entry))
                                              (nth 1 entry))
                                      (nth 2 entry)))
                                   (heks/openapi--media-entries spec content))
                           (heks/openapi--response-extras-html spec response))
                          "<br>"))))
             (heks/openapi--sorted-keys responses)))
     "</tbody></table>")))

(defun heks/openapi--response-extras-html (spec response)
  "Return what RESPONSE of SPEC says beyond its body: its headers and links."
  (let ((headers (and (hash-table-p response) (heks/openapi-get response "headers")))
        (links (and (hash-table-p response) (heks/openapi-get response "links"))))
    (append
     (and (hash-table-p headers)
          (mapcar (lambda (name)
                    (let ((header (heks/openapi--resolve spec (gethash name headers))))
                      (format "Header <code>%s</code>: %s %s" (heks/openapi--html-text name)
                              (heks/openapi--schema-html
                               spec (and (hash-table-p header) (heks/openapi-get header "schema")))
                              (heks/openapi--html-text
                               (and (hash-table-p header) (heks/openapi-get header "description"))))))
                  (heks/openapi--sorted-keys headers)))
     (and (hash-table-p links)
          (mapcar (lambda (name)
                    (let ((link (heks/openapi--resolve spec (gethash name links))))
                      (format "Link <code>%s</code> → <code>%s</code>" (heks/openapi--html-text name)
                              (heks/openapi--html-text
                               (and (hash-table-p link)
                                    (or (heks/openapi-get link "operationId")
                                        (heks/openapi-get link "operationRef")))))))
                  (heks/openapi--sorted-keys links))))))

(defun heks/openapi--body-schema (spec body)
  "Return the schema of the first media type of BODY, resolved through SPEC."
  (let* ((body (heks/openapi--resolve spec body))
         (content (and (hash-table-p body) (heks/openapi-get body "content"))))
    (when (hash-table-p content)
      (let ((media-type (car (heks/openapi--sorted-keys content))))
        (heks/openapi-get (gethash media-type content) "schema")))))

(defun heks/openapi--body-html (spec body)
  "Return the request body of an operation of SPEC."
  (let ((body (heks/openapi--resolve spec body)))
    (if (not (hash-table-p body))
        ""
      (let ((content (heks/openapi-get body "content"))
            (description (heks/openapi-get body "description"))
            (required (heks/openapi-yes-p
                       (heks/openapi-get body "required"))))
        (concat
         (when description
           (format "<p>%s</p>" (heks/openapi--html-text description)))
         (when (hash-table-p content)
           (concat (format "<p class=\"headline\">Request body%s</p><ul>"
                           (if required " (required)" ""))
                   (string-join
                    (mapcar (lambda (entry)
                              (format "<li><code>%s</code> — %s%s</li>"
                                      (heks/openapi--html-text (nth 0 entry))
                                      (nth 1 entry)
                                      (nth 2 entry)))
                            (heks/openapi--media-entries spec content))
                    "")
                   "</ul>"))
         (heks/openapi--properties-html
          spec (heks/openapi--body-schema spec body)))))))

(defun heks/openapi--operation-html (spec operation)
  "Return the rendered OPERATION of SPEC."
  (let* ((method (heks/openapi--key-text (plist-get operation :method)))
         (path (heks/openapi--key-text (plist-get operation :path)))
         (operation-value (plist-get operation :operation))
         (item (plist-get operation :item))
         (summary (heks/openapi-text
                   (heks/openapi-get operation-value "summary")))
         (description (heks/openapi-text
                       (heks/openapi-get operation-value "description")))
         (identifier (heks/openapi-text
                      (heks/openapi-get operation-value "operationId")))
         (parameters (heks/openapi--declared-parameters spec operation-value item))
         (deprecated (heks/openapi-yes-p
                      (heks/openapi-get operation-value "deprecated"))))
    (concat
     (format "<h3 id=\"%s\">%s <code>%s</code>%s</h3>\n"
             (heks/render--escape (format "%s-%s" method path) t)
             (heks/openapi--badge (upcase method)
                                        (or (cdr (assoc method heks/openapi-method-colors))
                                            "#57606a"))
             (heks/render--escape path)
             (if deprecated " <em>(deprecated)</em>" ""))
     (when summary (format "<p><strong>%s</strong></p>\n" (heks/render--escape summary)))
     (when description (format "<p>%s</p>\n" (heks/render--escape description)))
     (when identifier
       (format "<p class=\"headline\">operationId: %s</p>\n" (heks/render--escape identifier)))
     (let ((security (heks/openapi-get operation-value "security" :missing)))
       (unless (eq security :missing)
         (format "<p class=\"headline\">Security: %s</p>\n"
                 (heks/openapi--security-text security #'heks/openapi--html-code))))
     (let ((servers (heks/openapi--operation-servers operation)))
       (when servers
         (format "<p class=\"headline\">Servers: %s</p>\n"
                 (string-join (mapcar #'heks/openapi--html-code servers) ", "))))
     (when parameters
       (concat "<p class=\"headline\">Parameters</p>" (heks/openapi--parameters-html spec parameters)))
     (heks/openapi--body-html spec (heks/openapi-get operation-value "requestBody"))
     (concat "<p class=\"headline\">Responses</p>"
             (heks/openapi--responses-html spec (heks/openapi-get operation-value "responses")))
     (heks/openapi--callbacks-html spec (heks/openapi-get operation-value "callbacks")))))

(defun heks/openapi--callbacks-html (spec callbacks)
  "Return the CALLBACKS of an operation of SPEC: what the API sends, and to where."
  (if (not (hash-table-p callbacks))
      ""
    (concat
     "<p class=\"headline\">Callbacks</p><ul>"
     (mapconcat
      (lambda (name)
        (let ((callback (heks/openapi--resolve spec (gethash name callbacks))))
          (mapconcat
           (lambda (expression)
             (let ((item (heks/openapi--resolve spec (gethash expression callback))))
               (mapconcat
                (lambda (method)
                  (let* ((value (gethash method item))
                         (body (and (hash-table-p value)
                                    (heks/openapi--resolve
                                     spec (heks/openapi-get value "requestBody")))))
                    (format "<li><strong>%s</strong>: %s <code>%s</code> — %s</li>"
                            (heks/openapi--html-text name) (upcase method)
                            (heks/openapi--html-text expression)
                            (mapconcat (lambda (entry) (concat (nth 1 entry) (nth 2 entry)))
                                       (heks/openapi--media-entries
                                        spec (and (hash-table-p body)
                                                  (heks/openapi-get body "content")))
                                       ""))))
                (seq-filter (lambda (key) (and (member key heks/openapi-methods)
                                               (hash-table-p (gethash key item))))
                            (heks/openapi--sorted-keys item))
                "")))
           (and (hash-table-p callback) (heks/openapi--sorted-keys callback)) "")))
      (heks/openapi--sorted-keys callbacks) "")
     "</ul>")))

(defun heks/openapi--schemas-html (spec)
  "Return the schemas SPEC defines, as a section."
  (let ((components (heks/openapi-get spec "components")))
    (if (not (hash-table-p components))
        ""
      (let ((schemas (heks/openapi-get components "schemas")))
        (if (not (hash-table-p schemas))
            ""
          (concat
           "<h2>Schemas</h2>\n"
           (apply #'concat
                  (mapcar
                   (lambda (name)
                     (let ((schema (heks/openapi--resolve spec (gethash name schemas))))
                       (concat
                        (format "<h3><code>%s</code></h3>\n" (heks/openapi--html-text name))
                        (when (and (hash-table-p schema)
                                   (heks/openapi-get schema "description"))
                          (format "<p>%s</p>\n"
                                  (heks/openapi--html-text
                                   (heks/openapi-get schema "description"))))
                        (format "<p>%s</p>\n"
                                (heks/openapi--schema-html spec schema))
                        (heks/openapi--properties-html spec schema))))
                   (heks/openapi--sorted-keys schemas)))))))))

(defun heks/openapi--security-html (spec)
  "Return the ways a caller can be allowed in, as a section.

Swagger puts an `Authorize' button at the top of the page; what it opens
is this -- the schemes the document declares, what kind of credential each
one takes, and where it goes."
  (let* ((components (heks/openapi-get spec "components"))
         (schemes (and (hash-table-p components)
                       (heks/openapi-get components "securitySchemes"))))
    (if (not (hash-table-p schemes))
        ""
      (concat
       "<h2>Authentication</h2>\n"
       "<table class=\"security\"><thead><tr><th>Name</th><th>Kind</th>"
       "<th>Where</th><th>What it says</th></tr></thead><tbody>\n"
       (mapconcat
        (lambda (name)
          (let* ((scheme (heks/openapi--resolve spec (gethash name schemes)))
                 (type (and (hash-table-p scheme) (heks/openapi-get scheme "type")))
                 (detail (and (hash-table-p scheme)
                              (or (heks/openapi-get scheme "scheme")
                                  (heks/openapi-get scheme "bearerFormat")
                                  (heks/openapi-get scheme "flow"))))
                 (where (and (hash-table-p scheme)
                             (or (heks/openapi-get scheme "in")
                                 (heks/openapi-get scheme "name")))))
            (format "<tr><td><code>%s</code></td><td>%s%s</td><td>%s</td><td>%s</td></tr>"
                    (heks/openapi--html-text name)
                    (heks/openapi--html-text type)
                    (if detail
                        (format " (%s)" (heks/openapi--html-text detail))
                      "")
                    (heks/openapi--html-text where)
                    (heks/openapi--html-text
                     (and (hash-table-p scheme)
                          (heks/openapi-get scheme "description"))))))
        (heks/openapi--sorted-keys schemes)
        "\n")
       "\n</tbody></table>\n"))))

(defun heks/openapi--tag-description (spec tag)
  "Return the description SPEC gives TAG, or nil."
  (let ((tags (heks/openapi-seq (heks/openapi-get spec "tags"))))
    (seq-some (lambda (entry)
                (when (and (hash-table-p entry)
                           (equal (heks/openapi-text
                                   (heks/openapi-get entry "name"))
                                  tag))
                  (heks/openapi-text (heks/openapi-get entry "description"))))
              tags)))

(defun heks/openapi--tag-documentation (spec tag)
  "Return TAG's own documentation -- its description and its links.

It is written under the tag's heading, because what a tag is for is the
first thing a reader of a page full of operations wants to know, and
`externalDocs' is where a document keeps the guide it does not hold."
  (let* ((tags (heks/openapi-seq (heks/openapi-get spec "tags")))
         (entry (seq-some (lambda (candidate)
                            (when (and (hash-table-p candidate)
                                       (equal (heks/openapi-text
                                               (heks/openapi-get candidate "name"))
                                              tag))
                              candidate))
                          tags))
         (docs (and (hash-table-p entry) (heks/openapi-get entry "externalDocs")))
         (url (and (hash-table-p docs) (heks/openapi-get docs "url"))))
    (concat
     (if (heks/openapi--tag-description spec tag)
         (format "<p class=\"tag-description\">%s</p>\n"
                 (heks/openapi--html-text
                  (heks/openapi--tag-description spec tag)))
       "")
     (if url
         (format "<p class=\"tag-docs\"><a href=\"%s\">%s</a></p>\n"
                 (heks/render--escape (heks/openapi-text url) t)
                 (heks/openapi--html-text
                  (or (and (hash-table-p docs) (heks/openapi-get docs "description"))
                      "Further documentation")))
       ""))))

(defun heks/openapi--summary-html (spec operations tags)
  "Return the line that says how much there is to read, before reading it.

A page of fifty operations is a page to search; one of five is a page to
read, and the count is what says which one you have opened."
  (format "<p class=\"headline\">%d operation%s · %d tag%s%s</p>\n"
          (length operations) (if (= (length operations) 1) "" "s")
          (length tags) (if (= (length tags) 1) "" "s")
          (let ((docs (heks/openapi-get spec "externalDocs")))
            (if (and (hash-table-p docs) (heks/openapi-get docs "url"))
                (format " · <a href=\"%s\">%s</a>"
                        (heks/render--escape
                         (heks/openapi-text (heks/openapi-get docs "url")) t)
                        (heks/openapi--html-text
                         (or (heks/openapi-get docs "description") "Documentation")))
              ""))))

(defun heks/openapi-html (&optional buffer)
  "Return the specification in BUFFER rendered as a page of HTML.

The shape is the one Swagger UI has made familiar -- operations grouped
by tag, each with its method, its parameters, its body and its responses
-- because that is the shape a reader already knows how to read.  What a
reader of a specification asks before that is answered at the top as well:
how many operations there are, what the servers are, and how a caller is
let in."
  (with-current-buffer (or buffer (current-buffer))
    (let* ((spec (heks/openapi-parse))
           (info (and spec (heks/openapi-get spec "info")))
           (title (or (and (hash-table-p info)
                           (heks/openapi-text (heks/openapi-get info "title")))
                      (heks/render-title)))
           (version (and (hash-table-p info) (heks/openapi-get info "version")))
           (description (and (hash-table-p info) (heks/openapi-get info "description")))
           (operations (and spec (heks/openapi-operations spec)))
           (tags nil))
      (cond
       ((not spec)
        (format "<pre class=\"plain\">%s</pre>"
                (heks/render--escape (buffer-string))))
       (t
        ;; Operations come out grouped by their first tag, in the order the
        ;; specification's `tags' list declares them.
        (setq tags (heks/openapi--org-tags
                    operations (heks/openapi--declared-tag-names spec)))
        (concat
         (format "<h1>%s %s</h1>\n" (heks/openapi--html-text title)
                 (if version
                     (heks/openapi--badge (format "v%s" version) "#57606a")
                   ""))
         (when description
           (format "<p>%s</p>\n" (heks/openapi--html-text description)))
         (heks/openapi--summary-html spec operations tags)
         (let ((servers (heks/openapi-seq (heks/openapi-get spec "servers"))))
           (if servers
               (concat "<p class=\"headline\">Servers</p><ul>"
                       (string-join
                        (mapcar (lambda (server)
                                  (let ((text (heks/openapi-text
                                               (heks/openapi-get server "description"))))
                                    (format "<li><code>%s</code>%s</li>"
                                            (heks/openapi--html-text
                                             (heks/openapi-get server "url"))
                                            (if text
                                                (format " — %s"
                                                        (heks/openapi--html-text text))
                                              ""))))
                                servers)
                        "")
                       "</ul>")
             ""))
         (heks/openapi--security-html spec)
         (if (heks/openapi-get spec "security")
             (format "<p class=\"headline\">Security: %s</p>\n"
                     (heks/openapi--security-text (heks/openapi-get spec "security")
                                                  #'heks/openapi--html-code))
           "")
         (apply #'concat
                (mapcar (lambda (entry)
                          (concat
                           (format "<h2>%s</h2>\n"
                                   (heks/openapi--html-text (car entry)))
                           (heks/openapi--tag-documentation spec (car entry))
                           (apply #'concat
                                  (mapcar (lambda (operation)
                                            (heks/openapi--operation-html spec operation))
                                          (cdr entry)))))
                        tags))
         (let ((hooks (heks/openapi-operations spec "webhooks")))
           (if hooks
               (concat "<h2>Webhooks</h2>\n"
                       (mapconcat (lambda (operation)
                                    (heks/openapi--operation-html spec operation))
                                  hooks ""))
             ""))
         (heks/openapi--schemas-html spec)))))))

(defun heks/openapi--declared-tag-names (spec)
  "Return the names of the tags SPEC declares, in its order."
  (delq nil (mapcar (lambda (entry)
                      (and (hash-table-p entry)
                           (heks/openapi-text (heks/openapi-get entry "name"))))
                    (heks/openapi-seq (heks/openapi-get spec "tags")))))

;;
;; ====== Reading it: the Org outline ======
;;;

;; The HTML page above is what `C-c r p' and the browser show.  The view
;; below is for reading inside Emacs, and it is Org rather than HTML for
;; the reasons one reads a specification at all: it is long, so it has to
;; fold; it is looked through, so it has to be navigable by heading, by
;; imenu and by search; and its descriptions are Markdown, which Org already
;; has a converter for.  One buffer per specification, so two can be read
;; side by side.

(declare-function heks/markdown-fragment-to-org "heks/import" (text))
(declare-function org-set-regexps-and-options "org" (&optional tags-only))
(declare-function org-content "org" (&optional arg))
(declare-function org-entry-get "org" (epom property &optional inherit literal-nil))
(declare-function org-find-property "org" (property &optional value))
(declare-function org-reveal "org" (&optional siblings))
(declare-function org-cycle-hide-drawers "org-cycle" (state))
(declare-function org-fold-show-all "org-fold" (&optional types))

(defun heks/openapi--org-markdown (value)
  "Return VALUE, a Markdown description, as Org paragraphs, or \"\".

A heading in a description would become a heading of the outline and take
the structure with it, so it is written as a bold line instead."
  (let ((text (heks/openapi-text value)))
    (if (or (null text) (string-blank-p text))
        ""
      (let ((org (if (fboundp 'heks/markdown-fragment-to-org)
                     (heks/markdown-fragment-to-org text)
                   text)))
        (concat
         (string-join
          (named-let walk ((lines (split-string org "\n")) (in-block nil) (out nil))
            (if (null lines)
                (nreverse out)
              (let ((line (car lines)))
                (walk (cdr lines)
                      (cond ((string-match-p "\\`[ \t]*#\\+begin" line) t)
                            ((string-match-p "\\`[ \t]*#\\+end" line) nil)
                            (t in-block))
                      (cons (if (and (not in-block)
                                     (string-match "\\`\\*+ +\\(.*\\)" line))
                                (format "*%s*" (match-string 1 line))
                              line)
                            out)))))
          "\n")
         "\n\n")))))

(defun heks/openapi--org-inline (value)
  "Return VALUE, a Markdown description, as Org text on a single line."
  (string-join (split-string (string-trim (heks/openapi--org-markdown value)) "[\n\r]+" t)
               " "))

(defun heks/openapi--org-code (value)
  "Return VALUE as Org verbatim text, or \"\" when it says nothing."
  (let ((text (string-trim (replace-regexp-in-string
                            "[\n\t ]+" " " (or (heks/openapi-text value) "")))))
    (if (string-empty-p text) "" (format "=%s=" text))))

(defun heks/openapi--org-cell (text)
  "Return TEXT as one cell of an Org table."
  (replace-regexp-in-string
   "|" "\\\\vert{}" (replace-regexp-in-string "[\n\r]+" " " (or text ""))))

(defun heks/openapi--org-table (header rows)
  "Return an Org table with the HEADER and ROWS, each a list of text, or \"\"."
  (if (null rows)
      ""
    (concat "| " (string-join header " | ") " |\n|-\n"
            (mapconcat (lambda (row)
                         (concat "| "
                                 (string-join (mapcar #'heks/openapi--org-cell row) " | ")
                                 " |"))
                       rows "\n")
            "\n\n")))

(defun heks/openapi--org-block (text &optional lang)
  "Return TEXT as a code block in LANG, or as an example block without one."
  (let ((text (replace-regexp-in-string
               "^\\([ \t]*\\)\\(\\*\\|,\\*\\|#\\+\\|,#\\+\\)" "\\1,\\2" text)))
    (if lang
        (format "#+begin_src %s\n%s\n#+end_src\n\n" lang text)
      (format "#+begin_example\n%s\n#+end_example\n\n" text))))

(defun heks/openapi--org-heading (level text &rest properties)
  "Return a heading of LEVEL saying TEXT, with PROPERTIES (NAME VALUE ...) hidden."
  (concat (make-string level ?*) " "
          (replace-regexp-in-string "[\n\r]+" " " text) "\n"
          (if (cl-loop for (_name value) on properties by #'cddr thereis value)
              (concat ":PROPERTIES:\n"
                      (cl-loop for (name value) on properties by #'cddr
                               when value concat (format ":%s: %s\n" name value))
                      ":END:\n")
            "")))

(defun heks/openapi--org-id (prefix name)
  "Return the CUSTOM_ID of NAME under PREFIX, with nothing a link cannot hold."
  (concat prefix "-" (replace-regexp-in-string "[^A-Za-z0-9_.-]" "-" name)))

(defun heks/openapi--schema-sample (spec schema &optional depth)
  "Return a value that SCHEMA, resolved through SPEC, describes, or nil.

What the document gives as an example, a default or an enum is used; the
rest is the plainest value of the type, so that every body and response
has something to show.  DEPTH stops a schema that holds itself."
  (let ((schema (heks/openapi--resolve spec schema))
        (depth (or depth 0)))
    (when (and (hash-table-p schema) (< depth 4))
      (let ((type (heks/openapi-text (heks/openapi-get schema "type")))
            (properties (heks/openapi-get schema "properties"))
            (choices (or (heks/openapi-seq (heks/openapi-get schema "oneOf"))
                         (heks/openapi-seq (heks/openapi-get schema "anyOf"))))
            (parts (heks/openapi-seq (heks/openapi-get schema "allOf")))
            (sample (lambda (part) (heks/openapi--schema-sample spec part (1+ depth)))))
        (cond
         ((heks/openapi-get schema "example"))
         ((heks/openapi-get schema "default"))
         ((heks/openapi-seq (heks/openapi-get schema "enum"))
          (car (heks/openapi-seq (heks/openapi-get schema "enum"))))
         (choices (funcall sample (car choices)))
         (parts
          (let ((merged (make-hash-table :test #'equal)))
            (dolist (part parts merged)
              (let ((value (funcall sample part)))
                (when (hash-table-p value)
                  (maphash (lambda (key item) (puthash key item merged)) value))))))
         ((equal type "array")
          (delq nil (list (funcall sample (heks/openapi-get schema "items")))))
         ((or (hash-table-p properties) (equal type "object"))
          (let ((object (make-hash-table :test #'equal)))
            (when (hash-table-p properties)
              (dolist (name (heks/openapi--sorted-keys properties) object)
                (puthash name (funcall sample (gethash name properties)) object)))
            object))
         ((equal type "string")
          (pcase (heks/openapi-text (heks/openapi-get schema "format"))
            ("date" "2024-01-01")
            ("date-time" "2024-01-01T00:00:00Z")
            (_ "string")))
         ((member type '("integer" "number")) 0)
         ((equal type "boolean") :false))))))

(defun heks/openapi--schema-notes (get &optional code)
  "Return what the schema read by GET says beyond its type, as ` (a, b)'.

GET is a function of a key and CODE the one that writes a value as code,
which is Org's by default.  It is what a caller of the API has to know
to send a value that is accepted: it may be null, the server writes it,
and the limits it has to stay within."
  (let* ((code (or code #'heks/openapi--org-code))
         (notes
         (append
          (delq nil
                (list
                 (and (heks/openapi-yes-p (funcall get "nullable")) "nullable")
                 (and (heks/openapi-yes-p (funcall get "readOnly")) "read only")
                 (and (heks/openapi-yes-p (funcall get "writeOnly")) "write only")
                 (and (heks/openapi-yes-p (funcall get "deprecated")) "deprecated")))
          (delq nil
                (mapcar (lambda (entry)
                          (when-let* ((value (funcall get (car entry))))
                            (format "%s %s" (cdr entry) (funcall code value))))
                        '(("minimum" . "min") ("maximum" . "max")
                          ("minLength" . "min length") ("maxLength" . "max length")
                          ("pattern" . "pattern")))))))
    (if notes (format " (%s)" (string-join notes ", ")) "")))

(defun heks/openapi--schema-org (spec schema &optional depth)
  "Return a short description of SCHEMA, resolved through SPEC, as Org.

It says what `heks/openapi--schema-html' says; a named schema is a link to
the section that describes it."
  (let ((depth (or depth 0)))
    (if (> depth 4)
        "=…="
      (let* ((reference (and (hash-table-p schema) (heks/openapi-get schema "$ref")))
             (resolved (if reference (heks/openapi--resolve spec schema) schema))
             (get (lambda (key)
                    (and (hash-table-p resolved) (heks/openapi-get resolved key))))
             (type (funcall get "type"))
             (alternatives (or (heks/openapi-seq (funcall get "oneOf"))
                               (heks/openapi-seq (funcall get "anyOf"))))
             (all-of (heks/openapi-seq (funcall get "allOf")))
             (properties (funcall get "properties"))
             (enum (heks/openapi-seq (funcall get "enum")))
             (default (funcall get "default"))
             (example (funcall get "example"))
             (sub (lambda (part) (heks/openapi--schema-org spec part (1+ depth)))))
        (concat
         (cond
          (reference
           (let ((name (car (last (split-string (heks/openapi--key-text reference) "/")))))
             (format "[[#%s][%s]]" (heks/openapi--org-id "schema" name) name)))
          (alternatives
           (format "%s %s" (if (funcall get "oneOf") "one of" "any of")
                   (string-join (mapcar sub alternatives) ", ")))
          (all-of (format "all of %s" (string-join (mapcar sub all-of) " and ")))
          ((equal type "array")
           (format "array of %s" (funcall sub (funcall get "items"))))
          (properties
           (format "object with %s"
                   (string-join (mapcar #'heks/openapi--org-code
                                        (heks/openapi--sorted-keys properties))
                                ", ")))
          ((hash-table-p (funcall get "additionalProperties"))
           (format "map of %s" (funcall sub (funcall get "additionalProperties"))))
          (type (concat (heks/openapi--org-code type)
                        (let ((schema-format (funcall get "format")))
                          (if schema-format (format " (%s)" (heks/openapi-text schema-format)) ""))))
          (t "=any="))
         (heks/openapi--schema-notes get)
         (if enum
             (format " — one of %s" (string-join (mapcar #'heks/openapi--org-code enum) ", "))
           "")
         (if default (format " (default: %s)" (heks/openapi--org-code default)) "")
         (if example (format " (example: %s)" (heks/openapi--org-code example)) ""))))))

(defconst heks/openapi-nested-depth 3
  "How many levels of an object inside an object a table of properties opens.")

(defun heks/openapi--schema-rows (spec schema &optional prefix depth seen)
  "Return the properties of SCHEMA, resolved through SPEC, as a list of rows.

A row is (NAME SCHEMA REQUIRED).  An object inside the object is opened in
the rows after it, named by the path to it -- `address.city', or
`items[].id' for the objects of an array -- so that a body is one table
rather than a table to follow through links.  What an `allOf' composes is
included at the same level.  PREFIX is that path so far, DEPTH how deep it
is and SEEN the references on the way down, which is what stops a schema
that holds itself at the first repeat."
  (let* ((depth (or depth 0))
         (reference (and (hash-table-p schema) (heks/openapi-get schema "$ref")))
         (resolved (heks/openapi--resolve spec schema)))
    (if (or (not (hash-table-p resolved))
            (> depth heks/openapi-nested-depth)
            (and reference (member reference seen)))
        nil
      (let* ((seen (if reference (cons reference seen) seen))
             (own (heks/openapi-get resolved "properties"))
             (required (heks/openapi--required-names resolved))
             (items (heks/openapi-get resolved "items")))
        (append
         (apply #'append
                (mapcar (lambda (part) (heks/openapi--schema-rows spec part prefix depth seen))
                        (heks/openapi-seq (heks/openapi-get resolved "allOf"))))
         (and (hash-table-p own)
              (apply #'append
                     (mapcar
                      (lambda (name)
                        (let* ((property (gethash name own))
                               (target (heks/openapi--resolve spec property))
                               (array (and (hash-table-p target)
                                           (equal (heks/openapi-text (heks/openapi-get target "type"))
                                                  "array")))
                               (path (concat (or prefix "") name)))
                          (cons (list path property (and (member name required) t))
                                (heks/openapi--schema-rows
                                 spec (if array (heks/openapi-get target "items") property)
                                 (concat path (if array "[]." "."))
                                 (1+ depth) seen))))
                      (heks/openapi--sorted-keys own))))
         ;; The body of an operation that takes a list of objects.
         (and (null prefix) (hash-table-p items)
              (heks/openapi--schema-rows spec items "[]." (1+ depth) seen)))))))

(defun heks/openapi--properties-org (spec schema)
  "Return a table of the properties SCHEMA describes, or \"\"."
  (heks/openapi--org-table
   '("Property" "Type" "Required" "Description")
   (mapcar (lambda (row)
             (let ((property (heks/openapi--resolve spec (nth 1 row))))
               (list (heks/openapi--org-code (nth 0 row))
                     (heks/openapi--schema-org spec (nth 1 row) 1)
                     (if (nth 2 row) "yes" "")
                     (heks/openapi--org-inline
                      (and (hash-table-p property)
                           (heks/openapi-get property "description"))))))
           (heks/openapi--schema-rows spec schema))))

(defun heks/openapi--example-block (media-type value)
  "Return VALUE, an example of MEDIA-TYPE, as a code block, or \"\"."
  (cond
   ((null value) "")
   ((or (hash-table-p value) (consp value) (vectorp value))
    (heks/openapi--org-block (heks/openapi--json value) "json"))
   ((stringp value)
    (heks/openapi--org-block
     value (cond ((string-match-p "json" media-type) "json")
                 ((string-match-p "xml" media-type) "xml"))))
   ((or (numberp value) (eq value :false))
    (heks/openapi--org-block (heks/openapi--json value) "json"))
   (t (heks/openapi--org-block (or (heks/openapi-text value) "")))))

(defun heks/openapi--media-examples (spec media)
  "Return the examples MEDIA gives as a list of (LABEL . VALUE).

A document may name several -- `examples' -- and each is shown, as a
caller wants to see the small request and the large one; with none, one
is made from the schema, and its LABEL is nil."
  (let* ((media (heks/openapi--resolve spec media))
         (named (and (hash-table-p media) (heks/openapi-get media "examples")))
         (entries
          (and (hash-table-p named)
               (delq nil
                     (mapcar
                      (lambda (name)
                        (let* ((entry (heks/openapi--resolve spec (gethash name named)))
                               (summary (and (hash-table-p entry)
                                             (heks/openapi-text
                                              (heks/openapi-get entry "summary"))))
                               (value (if (hash-table-p entry)
                                          (or (heks/openapi-get entry "value") entry)
                                        entry)))
                          (and value
                               (cons (if summary (format "%s — %s" name summary) name)
                                     value))))
                      (heks/openapi--sorted-keys named))))))
    (cond
     (entries entries)
     ((heks/openapi--example-value spec media)
      (list (cons nil (heks/openapi--example-value spec media))))
     (t (when-let* ((sample (heks/openapi--schema-sample
                             spec (and (hash-table-p media)
                                       (heks/openapi-get media "schema")))))
          (list (cons nil sample)))))))

(defun heks/openapi--media-value (spec media)
  "Return the first example MEDIA gives, or one made from its schema."
  (cdr (car (heks/openapi--media-examples spec media))))

(defun heks/openapi--media-org (spec content)
  "Return the media types of CONTENT, each with its schema and examples."
  (if (not (hash-table-p content))
      ""
    (mapconcat
     (lambda (media-type)
       (let ((media (gethash media-type content)))
         (concat (format "%s — %s\n\n" (heks/openapi--org-code media-type)
                         (heks/openapi--schema-org
                          spec (and (hash-table-p media) (heks/openapi-get media "schema"))))
                 (mapconcat
                  (lambda (example)
                    (concat (if (car example) (format "Example %s:\n\n" (car example)) "")
                            (heks/openapi--example-block media-type (cdr example))))
                  (heks/openapi--media-examples spec media) ""))))
     (heks/openapi--sorted-keys content) "")))

(defun heks/openapi--parameters-org (spec parameters)
  "Return the PARAMETERS of an operation of SPEC as a section."
  (let ((parameters (delq nil parameters)))
    (if (null parameters)
        ""
      (concat
       (heks/openapi--org-heading 3 "Parameters")
       (heks/openapi--org-table
        '("Name" "In" "Type" "Required" "Description")
        (mapcar (lambda (parameter)
                  (list (heks/openapi--org-code (or (heks/openapi-get parameter "name") "?"))
                        (heks/openapi-text (heks/openapi-get parameter "in"))
                        (heks/openapi--schema-org spec (heks/openapi-get parameter "schema"))
                        (if (heks/openapi-yes-p (heks/openapi-get parameter "required")) "yes" "")
                        (heks/openapi--org-inline (heks/openapi-get parameter "description"))))
                parameters))))))

(defun heks/openapi--body-org (spec body)
  "Return the request BODY of an operation of SPEC as a section."
  (let ((body (heks/openapi--resolve spec body)))
    (if (not (hash-table-p body))
        ""
      (concat
       (heks/openapi--org-heading
        3 (if (heks/openapi-yes-p (heks/openapi-get body "required"))
              "Request body (required)" "Request body"))
       (heks/openapi--org-markdown (heks/openapi-get body "description"))
       (heks/openapi--media-org spec (heks/openapi-get body "content"))
       (heks/openapi--properties-org spec (heks/openapi--body-schema spec body))))))

(defun heks/openapi--responses-org (spec responses)
  "Return the RESPONSES of an operation of SPEC, a heading for each."
  (if (not (hash-table-p responses))
      ""
    (concat
     (heks/openapi--org-heading 3 "Responses")
     (mapconcat
      (lambda (code)
        (let* ((response (heks/openapi--resolve spec (gethash code responses)))
               (description (and (hash-table-p response)
                                 (heks/openapi--org-inline
                                  (heks/openapi-get response "description")))))
          (concat
           (heks/openapi--org-heading
            4 (if (string-empty-p (or description ""))
                  code
                (format "%s — %s" code description)))
           (and (hash-table-p response)
                (heks/openapi--headers-org spec (heks/openapi-get response "headers")))
           (and (hash-table-p response)
                (heks/openapi--media-org spec (heks/openapi-get response "content")))
           (and (hash-table-p response)
                (heks/openapi--links-org spec (heks/openapi-get response "links"))))))
      (heks/openapi--sorted-keys responses) ""))))

(defun heks/openapi--links-org (spec links)
  "Return the response LINKS of SPEC as a table: what can be called next."
  (if (not (hash-table-p links))
      ""
    (concat
     "Links:\n\n"
     (heks/openapi--org-table
      '("Link" "Operation" "Description")
      (mapcar (lambda (name)
                (let ((link (heks/openapi--resolve spec (gethash name links))))
                  (list (heks/openapi--org-code name)
                        (heks/openapi--org-code
                         (and (hash-table-p link)
                              (or (heks/openapi-get link "operationId")
                                  (heks/openapi-get link "operationRef"))))
                        (heks/openapi--org-inline
                         (and (hash-table-p link) (heks/openapi-get link "description"))))))
              (heks/openapi--sorted-keys links))))))

(defun heks/openapi--headers-org (spec headers)
  "Return the response HEADERS of SPEC as a table, or \"\"."
  (if (not (hash-table-p headers))
      ""
    (heks/openapi--org-table
     '("Header" "Type" "Description")
     (mapcar (lambda (name)
               (let ((header (heks/openapi--resolve spec (gethash name headers))))
                 (list (heks/openapi--org-code name)
                       (heks/openapi--schema-org
                        spec (and (hash-table-p header) (heks/openapi-get header "schema")))
                       (heks/openapi--org-inline
                        (and (hash-table-p header) (heks/openapi-get header "description"))))))
             (heks/openapi--sorted-keys headers)))))

(defun heks/openapi--security-text (requirements &optional code)
  "Return REQUIREMENTS, a list of security requirements, as text.

CODE writes a name as code, as Org does by default.  Alternatives are
joined with `or'; the schemes of one requirement are all needed, which is
`and'.  An empty requirement is what a document writes for `no credential
is needed'."
  (let ((code (or code #'heks/openapi--org-code)))
    (if (null requirements)
        "none"
      (mapconcat
       (lambda (requirement)
         (if (or (not (hash-table-p requirement)) (zerop (hash-table-count requirement)))
             "none"
           (mapconcat
            (lambda (name)
              (let ((scopes (mapcar #'heks/openapi-text
                                    (heks/openapi-seq (gethash name requirement)))))
                (concat (funcall code name)
                        (if scopes (format " (%s)" (string-join scopes ", ")) ""))))
            (heks/openapi--sorted-keys requirement) " and ")))
       requirements " or "))))

(defun heks/openapi--curl-org (spec base method path body)
  "Return the request of METHOD on PATH as a shell block, with BODY's example."
  (let* ((body (heks/openapi--resolve spec body))
         (content (and (hash-table-p body) (heks/openapi-get body "content")))
         (media-type (and (hash-table-p content) (car (heks/openapi--sorted-keys content))))
         (value (and media-type
                     (heks/openapi--media-value spec (gethash media-type content))))
         (text (cond ((null value) nil)
                     ((stringp value) value)
                     (t (heks/openapi--json value)))))
    (concat
     (heks/openapi--org-heading 3 "Example request")
     (heks/openapi--org-block
      (concat (format "curl -X %s '%s'" (upcase method)
                      (string-replace "'" "'\\''" (concat base path)))
              (if text
                  (format " \\\n  -H 'Content-Type: %s' \\\n  -d '%s'"
                          media-type (string-replace "'" "'\\''" text))
                ""))
      "sh"))))

(defvar heks/openapi--server-chosen nil
  "Whether the server of the outline being written was chosen by the reader.

A server written on an operation is where it lives, but the one the reader
chose is where the reader wants it called, and wins.")

(defun heks/openapi--operation-org (spec operation base &optional webhook)
  "Return the OPERATION of SPEC as a heading and what is under it.

A WEBHOOK is an operation the API calls rather than serves: it has a name
where a path would be, and no example request, as there is no server to
send one to."
  (let* ((method (heks/openapi--key-text (plist-get operation :method)))
         (path (heks/openapi--key-text (plist-get operation :path)))
         (value (plist-get operation :operation))
         (summary (heks/openapi--org-inline (heks/openapi-get value "summary")))
         (identifier (heks/openapi-text (heks/openapi-get value "operationId")))
         (servers (heks/openapi--operation-servers operation))
         (base (if (and servers (not heks/openapi--server-chosen))
                   (string-trim-right (car servers) "/")
                 base)))
    (concat
     (heks/openapi--org-heading
      2 (concat (upcase method) " " path
                (if (string-empty-p summary) "" (concat " — " summary))
                (if (heks/openapi-yes-p (heks/openapi-get value "deprecated"))
                    "  :deprecated:" ""))
      "CUSTOM_ID" (heks/openapi--org-id (if webhook "hook" "op") (concat method path))
      "METHOD" method "PATH" path "WEBHOOK" (and webhook "t"))
     (heks/openapi--org-markdown (heks/openapi-get value "description"))
     (if identifier (format "operationId: %s\n\n" (heks/openapi--org-code identifier)) "")
     (let ((security (heks/openapi-get value "security" :missing)))
       (if (eq security :missing)
           ""
         (format "Security: %s\n\n" (heks/openapi--security-text security))))
     (if servers
         (format "Servers: %s\n\n" (string-join (mapcar #'heks/openapi--org-code servers) ", "))
       "")
     (heks/openapi--parameters-org
      spec (heks/openapi--declared-parameters spec value (plist-get operation :item)))
     (heks/openapi--body-org spec (heks/openapi-get value "requestBody"))
     (heks/openapi--responses-org spec (heks/openapi-get value "responses"))
     (heks/openapi--callbacks-org spec (heks/openapi-get value "callbacks"))
     (if webhook
         ""
       (heks/openapi--curl-org spec base method path (heks/openapi-get value "requestBody"))))))

(defun heks/openapi--operation-servers (operation)
  "Return the servers written on OPERATION or else on its path item."
  (or (heks/openapi--servers (plist-get operation :operation))
      (heks/openapi--servers (plist-get operation :item))))

(defun heks/openapi--callbacks-org (spec callbacks)
  "Return the CALLBACKS of an operation of SPEC, a heading for each.

A callback is a request the API makes to an address the caller gave it, so
what is shown is what it sends and what it expects back."
  (if (not (hash-table-p callbacks))
      ""
    (concat
     (heks/openapi--org-heading 3 "Callbacks")
     (mapconcat
      (lambda (name)
        (let ((callback (heks/openapi--resolve spec (gethash name callbacks))))
          (if (not (hash-table-p callback))
              ""
            (mapconcat
             (lambda (expression)
               (let ((item (heks/openapi--resolve spec (gethash expression callback))))
                 (mapconcat
                  (lambda (method)
                    (let ((value (and (hash-table-p item) (gethash method item))))
                      (if (not (hash-table-p value))
                          ""
                        (concat
                         (heks/openapi--org-heading
                          4 (format "%s: %s %s" name (upcase method) expression))
                         (heks/openapi--org-markdown (heks/openapi-get value "description"))
                         (let ((body (heks/openapi--resolve
                                      spec (heks/openapi-get value "requestBody"))))
                           (and (hash-table-p body)
                                (concat
                                 (heks/openapi--media-org spec (heks/openapi-get body "content"))
                                 (heks/openapi--properties-org
                                  spec (heks/openapi--body-schema spec body)))))
                         (let ((responses (heks/openapi-get value "responses")))
                           (if (hash-table-p responses)
                               (concat
                                (mapconcat
                                 (lambda (code)
                                   (let ((response (heks/openapi--resolve spec (gethash code responses))))
                                     (format "- %s :: %s\n" (heks/openapi--org-code code)
                                             (heks/openapi--org-inline
                                              (and (hash-table-p response)
                                                   (heks/openapi-get response "description"))))))
                                 (heks/openapi--sorted-keys responses) "")
                                "\n")
                             ""))))))
                  (seq-filter (lambda (key) (member key heks/openapi-methods))
                              (and (hash-table-p item) (heks/openapi--sorted-keys item)))
                  "")))
             (heks/openapi--sorted-keys callback) ""))))
      (heks/openapi--sorted-keys callbacks) ""))))

(defun heks/openapi--webhooks-org (spec base)
  "Return the webhooks of SPEC as a section, or \"\"."
  (let ((operations (heks/openapi-operations spec "webhooks")))
    (if (null operations)
        ""
      (concat
       (heks/openapi--org-heading 1 "Webhooks")
       (mapconcat (lambda (operation) (heks/openapi--operation-org spec operation base t))
                  operations "")))))

(defun heks/openapi--security-org (spec)
  "Return the security schemes of SPEC as a section, or \"\"."
  (let* ((components (heks/openapi-get spec "components"))
         (schemes (and (hash-table-p components) (heks/openapi-get components "securitySchemes"))))
    (if (not (hash-table-p schemes))
        ""
      (concat
       (heks/openapi--org-heading 1 "Authentication")
       (heks/openapi--org-table
        '("Name" "Kind" "Where" "Description")
        (mapcar (lambda (name)
                  (let* ((scheme (heks/openapi--resolve spec (gethash name schemes)))
                         (get (lambda (key) (and (hash-table-p scheme) (heks/openapi-get scheme key))))
                         (detail (or (funcall get "scheme") (funcall get "bearerFormat")
                                     (funcall get "flow"))))
                    (list (heks/openapi--org-code name)
                          (concat (or (heks/openapi-text (funcall get "type")) "")
                                  (if detail (format " (%s)" (heks/openapi-text detail)) ""))
                          (or (heks/openapi-text (or (funcall get "in") (funcall get "name"))) "")
                          (heks/openapi--org-inline (funcall get "description")))))
                (heks/openapi--sorted-keys schemes)))))))

(defun heks/openapi--schemas-org (spec)
  "Return the schemas SPEC defines as a section, a heading for each."
  (let* ((components (heks/openapi-get spec "components"))
         (schemas (and (hash-table-p components) (heks/openapi-get components "schemas"))))
    (if (not (hash-table-p schemas))
        ""
      (concat
       (heks/openapi--org-heading 1 "Schemas")
       (mapconcat
        (lambda (name)
          (let* ((schema (heks/openapi--resolve spec (gethash name schemas)))
                 (sample (heks/openapi--schema-sample spec schema)))
            (concat
             (heks/openapi--org-heading
              2 name "CUSTOM_ID" (heks/openapi--org-id "schema" name) "SCHEMA" name)
             (and (hash-table-p schema)
                  (heks/openapi--org-markdown (heks/openapi-get schema "description")))
             (heks/openapi--schema-org spec schema) "\n\n"
             (heks/openapi--properties-org spec schema)
             (if sample
                 (concat (heks/openapi--org-heading 3 "Example")
                         (heks/openapi--example-block "application/json" sample))
               ""))))
        (heks/openapi--sorted-keys schemas) "")))))

(defun heks/openapi--org-tags (operations &optional declared)
  "Return OPERATIONS grouped by their first tag.

The tags the document DECLARES come in its order, which is the order its
author wants them read in; the others follow as they are met."
  (let* ((first-tag (lambda (operation)
                      (or (heks/openapi-text (car (plist-get operation :tags))) "untagged")))
         (used (delete-dups (mapcar first-tag operations)))
         (ordered (append (seq-filter (lambda (tag) (member tag used)) declared)
                          used)))
    (mapcar (lambda (tag)
              (cons tag (seq-filter (lambda (operation) (equal tag (funcall first-tag operation)))
                                    operations)))
            (delete-dups ordered))))

(defun heks/openapi--tag-docs-org (spec tag)
  "Return what SPEC says about TAG, as paragraphs."
  (let* ((entry (seq-find (lambda (candidate)
                            (and (hash-table-p candidate)
                                 (equal (heks/openapi-text (heks/openapi-get candidate "name")) tag)))
                          (heks/openapi-seq (heks/openapi-get spec "tags"))))
         (docs (and entry (heks/openapi-get entry "externalDocs")))
         (url (and (hash-table-p docs) (heks/openapi-text (heks/openapi-get docs "url")))))
    (concat (heks/openapi--org-markdown (and entry (heks/openapi-get entry "description")))
            (if url
                (format "[[%s][%s]]\n\n" url
                        (or (heks/openapi-text (heks/openapi-get docs "description")) url))
              ""))))

(defun heks/openapi--overview-org (spec operations tags)
  "Return the overview of SPEC: what it is, where it lives, how much there is."
  (let* ((info (heks/openapi-get spec "info"))
         (get (lambda (key) (and (hash-table-p info) (heks/openapi-get info key))))
         (docs (heks/openapi-get spec "externalDocs"))
         (url (and (hash-table-p docs) (heks/openapi-text (heks/openapi-get docs "url")))))
    (concat
     (heks/openapi--org-heading 1 "Overview")
     (heks/openapi--org-markdown (funcall get "description"))
     (format "- Version :: %s\n" (heks/openapi--org-code (funcall get "version")))
     (format "- Operations :: %d in %d tag%s\n" (length operations) (length tags)
             (if (= (length tags) 1) "" "s"))
     (let ((hooks (heks/openapi-operations spec "webhooks")))
       (if hooks (format "- Webhooks :: %d\n" (length hooks)) ""))
     (if url (format "- Documentation :: [[%s][%s]]\n" url
                     (or (heks/openapi-text (heks/openapi-get docs "description")) url))
       "")
     (if (heks/openapi-get spec "security")
         (format "- Security :: %s\n"
                 (heks/openapi--security-text (heks/openapi-get spec "security")))
       "")
     (mapconcat (lambda (server)
                  (let ((text (heks/openapi-text (heks/openapi-get server "description"))))
                    (format "- Server :: %s%s\n"
                            (heks/openapi--org-code (heks/openapi-get server "url"))
                            (if text (concat " — " (heks/openapi--org-inline text)) ""))))
                (heks/openapi-seq (heks/openapi-get spec "servers")) "")
     "\n")))

(defun heks/openapi-org (spec &optional base)
  "Return the specification SPEC as an Org outline.

Tags are the top headings, operations are under them, and the parts of an
operation under those, so that folding to a level is the way to see as much
or as little of it as one wants.  BASE is the server the example requests
are addressed to."
  (let* ((info (heks/openapi-get spec "info"))
         (title (or (and (hash-table-p info) (heks/openapi-text (heks/openapi-get info "title")))
                    "OpenAPI"))
         (operations (heks/openapi-operations spec))
         (tags (heks/openapi--org-tags
                operations (heks/openapi--declared-tag-names spec)))
         (base (string-trim-right (or base "http://localhost") "/")))
    (concat
     (format "#+TITLE: %s\n\n" title)
     (heks/openapi--overview-org spec operations tags)
     (heks/openapi--security-org spec)
     (mapconcat
      (lambda (entry)
        (concat
         (heks/openapi--org-heading 1 (car entry)
                                    "CUSTOM_ID" (heks/openapi--org-id "tag" (car entry)))
         (heks/openapi--tag-docs-org spec (car entry))
         (mapconcat (lambda (operation) (heks/openapi--operation-org spec operation base))
                    (cdr entry) "")))
      tags "")
     (heks/openapi--webhooks-org spec base)
     (heks/openapi--schemas-org spec))))

;;;
;;; The buffer it is read in
;;;

(defvar-local heks/openapi-preview--source nil
  "The specification buffer that this preview shows.")

(defun heks/openapi--key-position (key &optional from)
  "Return where KEY is written as a key after FROM, or nil.

The search is case sensitive: `Address' the schema is not `address' the
property."
  (save-excursion
    (goto-char (or from (point-min)))
    (let ((case-fold-search nil))
      (when (re-search-forward
             (format "\\(?:^\\|[{,]\\)[ \t]*[\"']?%s[\"']?[ \t]*:" (regexp-quote key))
             nil t)
        (match-beginning 0)))))

(defun heks/openapi-preview-goto-source ()
  "Go to where the operation or schema at point is written."
  (interactive)
  (let ((source heks/openapi-preview--source)
        (path (org-entry-get nil "PATH" t))
        (method (org-entry-get nil "METHOD" t))
        (schema (org-entry-get nil "SCHEMA" t))
        (webhook (org-entry-get nil "WEBHOOK" t)))
    (unless (buffer-live-p source)
      (user-error "The specification this shows is no longer open"))
    (unless (or path schema)
      (user-error "Point is not on an operation or a schema"))
    (pop-to-buffer source)
    (goto-char
     (if path
         (let ((start (or (heks/openapi--key-position
                           path (and webhook (heks/openapi--key-position "webhooks")))
                          (heks/openapi--position path))))
           (or (heks/openapi--key-position method start) start))
       (or (heks/openapi--key-position
            schema (or (heks/openapi--key-position "schemas") (point-min)))
           (heks/openapi--position schema))))
    (recenter)))

(defun heks/openapi-preview-request ()
  "Call an operation of the specification this shows."
  (interactive)
  (unless (buffer-live-p heks/openapi-preview--source)
    (user-error "The specification this shows is no longer open"))
  (with-current-buffer heks/openapi-preview--source
    (heks/openapi-request)))

(defun heks/openapi-preview-levels (level)
  "Fold the outline down to LEVEL headings; 0 shows everything."
  (interactive "p")
  (if (zerop level)
      (org-fold-show-all)
    (org-content level)
    (org-cycle-hide-drawers 'all)))

(defvar-local heks/openapi-preview--server nil
  "The server the requests of this preview are sent to, or nil for the first.")

(defvar-local heks/openapi-preview--credentials nil
  "Alist of security scheme name to credential, kept in memory only.")

(defvar-local heks/openapi-preview--expiries nil
  "Alist of security scheme name to the time its token stops working, or nil.")

(defvar-local heks/openapi-preview--values nil
  "Alist of what was last asked for each operation, so that it is offered again.")

(defvar heks/openapi-preview-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map "g" #'heks/openapi-preview-refresh)
    (define-key map "q" #'quit-window)
    (define-key map "?" #'describe-mode)
    (define-key map "e" #'heks/openapi-preview-goto-source)
    (define-key map "r" #'heks/openapi-preview-request)
    (define-key map "x" #'heks/openapi-preview-execute)
    (define-key map "w" #'heks/openapi-preview-copy-curl)
    (define-key map "S" #'heks/openapi-preview-server)
    (define-key map "a" #'heks/openapi-preview-authorize)
    (define-key map "n" #'org-next-visible-heading)
    (define-key map "p" #'org-previous-visible-heading)
    (define-key map "u" #'outline-up-heading)
    (define-key map "/" #'org-occur)
    (dolist (level '(0 1 2 3 4))
      (define-key map (number-to-string level)
                  (lambda () (interactive) (heks/openapi-preview-levels level))))
    map)
  "Keys of an OpenAPI preview, over Org's own: TAB and S-TAB fold.")

(define-derived-mode heks/openapi-preview-mode org-mode "OpenAPI"
  "Read an OpenAPI specification as a folding Org outline.

\\{heks/openapi-preview-mode-map}"
  ;; The method is the heading's keyword, which is what gives it a colour.
  (setq-local org-todo-keywords
              `((sequence ,@(mapcar #'upcase heks/openapi-methods) "|")))
  (setq-local org-todo-keyword-faces
              (mapcar (lambda (entry)
                        (cons (upcase (car entry)) `(:foreground ,(cdr entry) :weight bold)))
                      heks/openapi-method-colors))
  (setq-local org-return-follows-link t
              org-hide-emphasis-markers t
              org-src-fontify-natively t)
  ;; `json-mode' is not always there; the built-in one colours the same text.
  (unless (fboundp 'json-mode)
    (setq-local org-src-lang-modes (cons '("json" . js-json) org-src-lang-modes)))
  (org-set-regexps-and-options)
  (org-indent-mode 1)
  ;; A response is read by its colour first: green for what worked, red
  ;; for what did not.
  (font-lock-add-keywords
   nil '(("^\\*\\*\\*\\* \\(2[0-9X][0-9X]\\)" 1 'success prepend)
         ("^\\*\\*\\*\\* \\(3[0-9X][0-9X]\\)" 1 'warning prepend)
         ("^\\*\\*\\*\\* \\([45][0-9X][0-9X]\\)" 1 'error prepend)))
  (setq header-line-format '(:eval (heks/openapi-preview--status-line))))

(defun heks/openapi-preview--status-line ()
  "Return what the header of a preview says: where requests go, and as whom."
  (format " %s  │  %s  │  ? keys"
          (or heks/openapi-preview--server "server: the first one (S)")
          (if heks/openapi-preview--credentials
              (format "authorized: %s"
                      (mapconcat #'car heks/openapi-preview--credentials ", "))
            "not authorized (a)")))

(defconst heks/openapi-preview--call-label "▶ Call"
  "What the button at the end of an operation's heading says.")

(defun heks/openapi-preview-call (position)
  "Call the operation whose heading's button is at POSITION.

The button is what a mouse is aimed at where `x' is what a keyboard is aimed
at: both end up running the operation at point."
  (interactive "d")
  (goto-char (if (markerp position) (marker-position position) position))
  (heks/openapi-preview-execute))

(defun heks/openapi-preview--buttons ()
  "Put a Call button at the end of every operation heading in this preview.

A webhook is not one: the API calls it, so there is nowhere to send it.  The
button is text with the properties of a button, so `mouse-1', `RET' and `TAB'
reach it exactly as they reach any other button in Emacs."
  (save-excursion
    ;; No scope: the preview is a buffer of its own and visits no file, which
    ;; is what the `file' scope asks for, so the buffer itself is the scope.
    (org-map-entries
     (lambda ()
       (when (and (org-entry-get nil "PATH")
                  (not (org-entry-get nil "WEBHOOK")))
         (end-of-line)
         (insert " " (buttonize heks/openapi-preview--call-label
                                #'heks/openapi-preview-call nil
                                "Call this operation (x)")))))))

(defun heks/openapi-preview--fill (text)
  "Replace what the current preview says by TEXT, keeping its place in it."
  (let ((here (ignore-errors (org-entry-get nil "CUSTOM_ID" t)))
        (inhibit-read-only t))
    (erase-buffer)
    (insert text)
    (heks/openapi-preview--buttons)
    (goto-char (point-min))
    (org-content 2)
    (org-cycle-hide-drawers 'all)
    (when (outline-next-heading)
      (org-fold-show-subtree))
    (goto-char (or (and here (org-find-property "CUSTOM_ID" here)) (point-min)))
    (org-reveal)
    (set-buffer-modified-p nil)
    (setq buffer-read-only t)))

(defun heks/openapi-preview--for (source)
  "Return the preview of the SOURCE buffer, or nil when it has none."
  (seq-find (lambda (buffer)
              (and (eq (buffer-local-value 'major-mode buffer) 'heks/openapi-preview-mode)
                   (eq (buffer-local-value 'heks/openapi-preview--source buffer) source)))
            (buffer-list)))

(defun heks/openapi-preview-name (source spec)
  "Return the name of the preview of SOURCE, a buffer holding SPEC.

The title says which API it is and the file says which copy of it, so two
specifications -- or two checkouts of one -- are two buffers."
  (let* ((info (heks/openapi-get spec "info"))
         (title (and (hash-table-p info) (heks/openapi-text (heks/openapi-get info "title"))))
         (file (buffer-local-value 'buffer-file-name source))
         (where (if file
                    (concat (file-name-nondirectory
                             (directory-file-name (file-name-directory file)))
                            "/" (file-name-nondirectory file))
                  (buffer-name source))))
    (if title
        (format "*OpenAPI: %s (%s)*" title where)
      (format "*OpenAPI: %s*" where))))

(defun heks/openapi-preview--update (source &optional preview)
  "Show SOURCE in PREVIEW, which is made when there is none, and return it.

Nil when SOURCE cannot be read: a specification being typed is
unreadable between two keystrokes, and what was shown stays."
  (when-let* ((spec (heks/openapi-parse source)))
    (let* ((preview (or preview (heks/openapi-preview--for source)
                        (generate-new-buffer "*OpenAPI*")))
           (heks/openapi--server-chosen
            (and (buffer-local-value 'heks/openapi-preview--server preview) t))
           (text (heks/openapi-org
                  spec (or (buffer-local-value 'heks/openapi-preview--server preview)
                           (heks/openapi-server-url source)))))
      (with-current-buffer preview
        (unless (derived-mode-p 'heks/openapi-preview-mode)
          (heks/openapi-preview-mode))
        (setq heks/openapi-preview--source source)
        (rename-buffer (heks/openapi-preview-name source spec) t)
        (heks/openapi-preview--fill text))
      preview)))

(defun heks/openapi-preview-refresh ()
  "Read the specification again and show what it says now."
  (interactive)
  (unless (buffer-live-p heks/openapi-preview--source)
    (user-error "The specification this shows is no longer open"))
  (unless (heks/openapi-preview--update heks/openapi-preview--source (current-buffer))
    (user-error "The specification cannot be read, so the preview is as it was")))

(defun heks/openapi-preview--follow ()
  "Bring the preview of this buffer up to date, when it has one."
  (when-let* (((bound-and-true-p heks/preview-follow-on-save))
              (preview (heks/openapi-preview--for (current-buffer))))
    (heks/openapi-preview--update (current-buffer) preview)))

(defun heks/openapi-view ()
  "Read this specification as a folding outline, in a buffer of its own."
  (interactive)
  (unless (heks/openapi-spec-p)
    (user-error "This buffer is not an OpenAPI specification"))
  (pop-to-buffer
   (or (heks/openapi-preview--update (current-buffer))
       (user-error "This specification cannot be read, so there is nothing to show"))))

;;
;; ====== Trying it out ======
;;;

;; Swagger UI's `Try it out' is the reason people keep it open: fill in the
;; parameters, press Execute, read the answer.  The same here, in three
;; steps that are separate so that each can be tested without a server:
;; `heks/openapi-build-request' turns an operation and the values given for
;; it into a request, `heks/openapi--send' sends it, and
;; `heks/openapi--parse-response' reads what came back.  Credentials live in
;; memory, in the preview buffer, or come from the environment as
;; `OPENAPI_<SCHEME>'; they are never written to a file, and they are masked
;; in everything that is shown.

(require 'url)
(require 'url-util)

(defun heks/openapi--servers (spec)
  "Return the server URLs of SPEC, with each variable at its default."
  (delq nil
        (mapcar
         (lambda (server)
           (when-let* (((hash-table-p server))
                       (url (heks/openapi-text (heks/openapi-get server "url"))))
             (let ((variables (heks/openapi-get server "variables")))
               (if (not (hash-table-p variables))
                   url
                 (replace-regexp-in-string
                  "{\\([^}]+\\)}"
                  (lambda (match)
                    (let ((variable (gethash (match-string 1 match) variables)))
                      (or (and (hash-table-p variable)
                               (heks/openapi-text (heks/openapi-get variable "default")))
                          match)))
                  url t t)))))
         (heks/openapi-seq (heks/openapi-get spec "servers")))))

(defcustom heks/openapi-environments nil
  "Named servers a request can be sent to, as an alist of NAME to URL.

Set it in a project's `.dir-locals.el' to give that project its
`local', `tst' and `acc'; the servers the specification lists are offered
beside them."
  :type '(alist :key-type string :value-type string)
  :safe (lambda (value)
          (and (listp value)
               (seq-every-p (lambda (entry) (and (stringp (car-safe entry))
                                                 (stringp (cdr-safe entry))))
                            value)))
  :group 'heks/openapi)

(defun heks/openapi--environment-choices (spec)
  "Return the (NAME . URL) pairs a request on SPEC can be sent to."
  (append (copy-sequence heks/openapi-environments)
          (mapcar (lambda (url) (cons url url)) (heks/openapi--servers spec))))

(defun heks/openapi--environment-url (choice choices)
  "Return the URL CHOICE names in CHOICES, or CHOICE itself when it is a URL."
  (cond ((cdr (assoc choice choices)))
        ((string-match-p "\\`https?://" choice) choice)
        (t (user-error "`%s' is neither an environment nor a URL" choice))))

(defun heks/openapi--operation-choices (spec)
  "Return the operations of SPEC as (\"METHOD /path — summary\" . OPERATION)."
  (mapcar (lambda (operation)
            (let ((summary (heks/openapi-text
                            (heks/openapi-get (plist-get operation :operation) "summary"))))
              (cons (format "%s %s%s" (upcase (plist-get operation :method))
                            (plist-get operation :path)
                            (if summary (concat " — " summary) ""))
                    operation)))
          (heks/openapi-operations spec)))

(defun heks/openapi--find-operation (spec path method)
  "Return the operation of SPEC on PATH with METHOD, or nil."
  (seq-find (lambda (operation)
              (and (equal (plist-get operation :path) path)
                   (equal (plist-get operation :method) method)))
            (heks/openapi-operations spec)))

(defun heks/openapi--effective-security (spec operation)
  "Return the security requirements that apply to OPERATION of SPEC.

An operation's own `security' replaces the document's, and `[]' replaces
it with nothing, which is why a missing key and an empty one are asked
apart."
  (heks/openapi-get (plist-get operation :operation) "security"
                    (heks/openapi-get spec "security")))

(defun heks/openapi--credential-applied (spec scheme-name credential)
  "Return what CREDENTIAL of SCHEME-NAME adds to a request of SPEC.

The result is (:header (NAME . VALUE)), (:query (NAME . VALUE)) or
(:cookie (NAME . VALUE)), or nil for a scheme this does not know."
  (let* ((components (heks/openapi-get spec "components"))
         (schemes (and (hash-table-p components)
                       (heks/openapi-get components "securitySchemes")))
         (scheme (heks/openapi--resolve
                  spec (and (hash-table-p schemes) (gethash scheme-name schemes))))
         (type (and (hash-table-p scheme)
                    (heks/openapi-text (heks/openapi-get scheme "type")))))
    (cond
     ((equal type "apiKey")
      (list (pcase (heks/openapi-text (heks/openapi-get scheme "in"))
              ("query" :query) ("cookie" :cookie) (_ :header))
            (cons (or (heks/openapi-text (heks/openapi-get scheme "name")) "X-API-Key")
                  credential)))
     ((and (equal type "http")
           (equal (downcase (or (heks/openapi-text (heks/openapi-get scheme "scheme")) ""))
                  "basic"))
      (list :header
            (cons "Authorization"
                  (concat "Basic " (base64-encode-string
                                    (encode-coding-string credential 'utf-8) t)))))
     ((member type '("http" "oauth2" "openIdConnect"))
      (list :header (cons "Authorization" (concat "Bearer " credential)))))))

(defun heks/openapi--param-default (spec parameter)
  "Return the value to offer for PARAMETER: its example, default or first choice."
  (let* ((schema (heks/openapi--resolve spec (heks/openapi-get parameter "schema")))
         (get (lambda (key) (and (hash-table-p schema) (heks/openapi-get schema key)))))
    (or (heks/openapi-text (heks/openapi-get parameter "example"))
        (heks/openapi-text (funcall get "example"))
        (heks/openapi-text (funcall get "default"))
        (heks/openapi-text (car (heks/openapi-seq (funcall get "enum"))))
        "")))

(defun heks/openapi--parameter-value (spec parameter text)
  "Return TEXT read as the kind of value PARAMETER's schema says it is.

The result is (array . ITEMS), (object . ALIST of name to text) or
(scalar . TEXT).  An array is typed as items separated by commas and an
object as JSON or as `name=value' pairs separated by commas."
  (let* ((schema (heks/openapi--resolve spec (heks/openapi-get parameter "schema")))
         (type (and (hash-table-p schema)
                    (heks/openapi-text (heks/openapi-get schema "type")))))
    (cond
     ((equal type "array")
      (cons 'array (mapcar #'string-trim (split-string text "," t))))
     ((equal type "object")
      (cons 'object
            (if (string-prefix-p "{" (string-trim text))
                (mapcar (lambda (entry)
                          (cons (symbol-name (car entry))
                                (let ((value (cdr entry)))
                                  (cond ((stringp value) value)
                                        ((eq value :false) "false")
                                        ((eq value t) "true")
                                        ((numberp value) (number-to-string value))
                                        (t (json-encode value))))))
                        (json-parse-string text :object-type 'alist))
              (delq nil
                    (mapcar (lambda (pair)
                              (when (string-match "\\`\\([^=]+\\)=\\(.*\\)\\'" pair)
                                (cons (string-trim (match-string 1 pair))
                                      (string-trim (match-string 2 pair)))))
                            (split-string text "," t))))))
     (t (cons 'scalar text)))))

(defun heks/openapi--style (parameter)
  "Return the serialisation style of PARAMETER, as the document says or by default."
  (or (heks/openapi-text (heks/openapi-get parameter "style"))
      (if (member (heks/openapi-text (heks/openapi-get parameter "in")) '("query" "cookie"))
          "form"
        "simple")))

(defun heks/openapi--explode-p (parameter style)
  "Return whether PARAMETER written in STYLE spells each item out.

The default is yes for the `form' style and no for the others, and what a
document writes wins."
  (let ((explicit (heks/openapi-get parameter "explode" :missing)))
    (if (eq explicit :missing)
        (equal style "form")
      (heks/openapi-yes-p explicit))))

(defun heks/openapi--value-items (value explode escape)
  "Return VALUE, as read by `heks/openapi--parameter-value', as a list of text.

An object is a list of `name=value' when EXPLODE and of alternating names
and values when not.  ESCAPE is applied to every piece."
  (pcase (car value)
    ('array (mapcar escape (cdr value)))
    ('object (if explode
                 (mapcar (lambda (pair)
                           (format "%s=%s" (funcall escape (car pair)) (funcall escape (cdr pair))))
                         (cdr value))
               (mapcan (lambda (pair) (list (funcall escape (car pair)) (funcall escape (cdr pair))))
                       (cdr value))))
    (_ (list (funcall escape (cdr value))))))

(defun heks/openapi--path-text (spec parameter text)
  "Return TEXT, the value of path PARAMETER, as it is written in the URL.

The three styles of a path are `simple' (`a,b'), `label' (`.a.b') and
`matrix' (`;name=a;name=b'), each escaped."
  (let* ((style (heks/openapi--style parameter))
         (explode (heks/openapi--explode-p parameter style))
         (name (heks/openapi-text (heks/openapi-get parameter "name")))
         (value (heks/openapi--parameter-value spec parameter text))
         (items (heks/openapi--value-items value explode #'url-hexify-string)))
    (pcase style
      ("label" (concat "." (string-join items (if explode "." ","))))
      ("matrix"
       (cond ((and explode (eq (car value) 'object))
              (mapconcat (lambda (item) (concat ";" item)) items ""))
             ((and explode (eq (car value) 'array))
              (mapconcat (lambda (item) (format ";%s=%s" name item)) items ""))
             (t (format ";%s=%s" name (string-join items ",")))))
      (_ (string-join items ",")))))

(defun heks/openapi--header-text (spec parameter text)
  "Return TEXT, the value of header or cookie PARAMETER, as it is sent."
  (string-join
   (heks/openapi--value-items
    (heks/openapi--parameter-value spec parameter text)
    (heks/openapi--explode-p parameter (heks/openapi--style parameter))
    #'identity)
   ","))

(defun heks/openapi--query-pairs (spec parameter text)
  "Return the (NAME . TEXT) pairs that TEXT, the value of query PARAMETER, becomes.

What the style says: `form' (the default) spells an array out as one pair
per item when it explodes, which it does unless the document says not,
and joins it with commas when not; `spaceDelimited' and `pipeDelimited'
join with a space and a bar; `deepObject' names an object's members
`name[member]'."
  (let* ((name (heks/openapi-text (heks/openapi-get parameter "name")))
         (style (heks/openapi--style parameter))
         (explode (heks/openapi--explode-p parameter style))
         (value (heks/openapi--parameter-value spec parameter text)))
    (pcase (car value)
      ('array
       (if (and (equal style "form") explode)
           (mapcar (lambda (item) (cons name item)) (cdr value))
         (list (cons name (string-join
                           (cdr value)
                           (pcase style ("spaceDelimited" " ") ("pipeDelimited" "|") (_ ",")))))))
      ('object
       (cond ((equal style "deepObject")
              (mapcar (lambda (pair) (cons (format "%s[%s]" name (car pair)) (cdr pair)))
                      (cdr value)))
             ((and (equal style "form") explode) (cdr value))
             (t (list (cons name (string-join
                                  (heks/openapi--value-items value nil #'identity) ","))))))
      (_ (list (cons name (cdr value)))))))

(cl-defun heks/openapi-build-request
    (spec operation &key base values body media-type credentials)
  "Return the request that OPERATION of SPEC becomes, as a plist.

BASE is the server, VALUES an alist of ((IN . NAME) . TEXT) for the
parameters, BODY the text sent as MEDIA-TYPE and CREDENTIALS an alist of
scheme name to credential.  The plist holds :method, :url, :headers and
:body for sending, and :shown-url and :secrets -- the names of what must
not be displayed -- for showing.  A path parameter with no value is an
error: the request it would make is for another path."
  (let* ((value (plist-get operation :operation))
         (parameters (heks/openapi--declared-parameters
                      spec value (plist-get operation :item)))
         (lookup (lambda (in name) (cdr (assoc (cons in name) values))))
         (in-of (lambda (in)
                  (seq-filter (lambda (parameter)
                                (equal (heks/openapi-text (heks/openapi-get parameter "in")) in))
                              parameters)))
         (path (replace-regexp-in-string
                "{\\([^}/]+\\)}"
                (lambda (match)
                  (let* ((name (match-string 1 match))
                         (text (funcall lookup "path" name))
                         (parameter (seq-find
                                     (lambda (candidate)
                                       (equal (heks/openapi-text (heks/openapi-get candidate "name"))
                                              name))
                                     (funcall in-of "path"))))
                    (cond ((or (null text) (string-empty-p text))
                           (user-error "The path parameter %s needs a value" name))
                          (parameter (heks/openapi--path-text spec parameter text))
                          (t (url-hexify-string text)))))
                (plist-get operation :path) t t))
         (applied (delq nil
                        (mapcar (lambda (requirement)
                                  (heks/openapi--credential-applied
                                   spec (car requirement) (cdr requirement)))
                                (heks/openapi--credentials-to-use
                                 (heks/openapi--effective-security spec operation)
                                 credentials))))
         (secret-query (mapcar #'car (mapcar #'cadr (seq-filter (lambda (entry) (eq (car entry) :query))
                                                                 applied))))
         (query (append
                 (apply #'append
                        (mapcar (lambda (parameter)
                                  (let ((text (funcall lookup "query"
                                                       (heks/openapi-text
                                                        (heks/openapi-get parameter "name")))))
                                    (and text (not (string-empty-p text))
                                         (heks/openapi--query-pairs spec parameter text))))
                                (funcall in-of "query")))
                 (mapcar #'cadr (seq-filter (lambda (entry) (eq (car entry) :query)) applied))))
         (cookies (append
                   (delq nil (mapcar (lambda (parameter)
                                       (let* ((name (heks/openapi-text (heks/openapi-get parameter "name")))
                                              (text (funcall lookup "cookie" name)))
                                         (and text (not (string-empty-p text))
                                              (cons name (heks/openapi--header-text spec parameter text)))))
                                     (funcall in-of "cookie")))
                   (mapcar #'cadr (seq-filter (lambda (entry) (eq (car entry) :cookie)) applied))))
         (headers (append
                   (delq nil (mapcar (lambda (parameter)
                                       (let* ((name (heks/openapi-text (heks/openapi-get parameter "name")))
                                              (text (funcall lookup "header" name)))
                                         (and text (not (string-empty-p text))
                                              (cons name (heks/openapi--header-text spec parameter text)))))
                                     (funcall in-of "header")))
                   (mapcar #'cadr (seq-filter (lambda (entry) (eq (car entry) :header)) applied))
                   (and cookies
                        (list (cons "Cookie" (mapconcat (lambda (cookie) (format "%s=%s" (car cookie) (cdr cookie)))
                                                        cookies "; "))))
                   (and body media-type (list (cons "Content-Type" media-type)))))
         (secrets (append (mapcar #'car (mapcar #'cadr (seq-filter (lambda (entry) (eq (car entry) :header)) applied)))
                          (and (seq-some (lambda (entry) (eq (car entry) :cookie)) applied) '("Cookie"))))
         (url-for (lambda (mask)
                    (concat (string-trim-right (or base "") "/") path
                            (if query
                                (concat "?" (mapconcat
                                             (lambda (pair)
                                               (format "%s=%s" (url-hexify-string (car pair))
                                                       (if (and mask (member (car pair) secret-query))
                                                           "***"
                                                         (url-hexify-string (cdr pair)))))
                                             query "&"))
                              "")))))
    (list :method (upcase (plist-get operation :method))
          :url (funcall url-for nil)
          :shown-url (funcall url-for t)
          :headers headers
          :body (and body (not (string-empty-p body)) body)
          :secrets secrets)))

(defun heks/openapi--credentials-to-use (requirements credentials)
  "Return the (SCHEME . CREDENTIAL) pairs of the first of REQUIREMENTS CREDENTIALS cover."
  (seq-some (lambda (requirement)
              (when (hash-table-p requirement)
                (let ((pairs (mapcar (lambda (name) (cons name (cdr (assoc name credentials))))
                                     (heks/openapi--sorted-keys requirement))))
                  (and pairs (seq-every-p #'cdr pairs) pairs))))
            requirements))

(defun heks/openapi--curl-of (request)
  "Return REQUEST, as built, as a curl command with its secrets masked."
  (let ((secrets (plist-get request :secrets)))
    (concat
     (format "curl -X %s '%s'" (plist-get request :method)
             (string-replace "'" "'\\''" (plist-get request :shown-url)))
     (mapconcat (lambda (header)
                  (format " \\\n  -H '%s: %s'" (car header)
                          (string-replace "'" "'\\''"
                                          (if (member (car header) secrets) "***" (cdr header)))))
                (plist-get request :headers) "")
     (if (plist-get request :body)
         (format " \\\n  -d '%s'" (string-replace "'" "'\\''" (plist-get request :body)))
       ""))))

(defun heks/openapi--parse-response (raw)
  "Return the response in RAW, the text a server answered with, as a plist.

The plist holds :status, :reason, :headers (an alist, in the order sent)
and :body.  Nil when RAW is not an HTTP response.  Interim `1xx' answers
(`100 Continue' before a large body) are skipped: the answer is the one after."
  (while (string-match "\\`HTTP/[0-9.]+ +1[0-9][0-9][^\r\n]*\r?\n\\(?:.*\r?\n\\)*?\r?\n" raw)
    (setq raw (substring raw (match-end 0))))
  (when (string-match "\\`HTTP/[0-9.]+ +\\([0-9]+\\) *\\([^\r\n]*\\)\r?\n" raw)
    (let* ((status (string-to-number (match-string 1 raw)))
           (reason (match-string 2 raw))
           (start (match-end 0))
           (split (string-match "\r?\n\r?\n" raw start))
           (head (substring raw start (or split (length raw))))
           (body (if split (substring raw (match-end 0)) "")))
      (list :status status :reason reason :body body
            :headers (delq nil
                           (mapcar (lambda (line)
                                     (when (string-match "\\`\\([^:]+\\):[ \t]*\\(.*?\\)\r?\\'" line)
                                       (cons (match-string 1 line) (match-string 2 line))))
                                   (split-string head "\n" t)))))))

(defcustom heks/openapi-curl-timeout 60
  "Seconds curl waits for a whole request before giving up."
  :type 'integer
  :group 'heks/openapi)

(defun heks/openapi--curl-quote (text)
  "Return TEXT as a quoted value of curl's config file, on one line."
  (concat "\""
          (replace-regexp-in-string
           "[\\\"\n\r\t]"
           (lambda (match)
             (pcase match ("\n" "\\n") ("\r" "\\r") ("\t" "\\t") (_ (concat "\\" match))))
           text t t)
          "\""))

(defun heks/openapi--curl-config (request)
  "Return REQUEST as the config file curl reads from its standard input.

Everything that can hold a credential -- the URL, the headers, the body --
goes through stdin rather than the command line, where `ps' would show it."
  (concat
   (format "url = %s\n" (heks/openapi--curl-quote (plist-get request :url)))
   (format "request = %s\n" (heks/openapi--curl-quote (plist-get request :method)))
   (mapconcat (lambda (header)
                ;; A header is one line: a newline in a value is how one
                ;; header becomes two.
                (format "header = %s\n"
                        (heks/openapi--curl-quote
                         (replace-regexp-in-string
                          "[\r\n]+" " " (format "%s: %s" (car header) (cdr header))))))
              (plist-get request :headers) "")
   (if (plist-get request :body)
       (format "data-binary = %s\n" (heks/openapi--curl-quote (plist-get request :body)))
     "")))

(defun heks/openapi--curl-arguments ()
  "Return the argument list curl is started with: no secret is among them."
  (list "curl" "--silent" "--show-error" "--include"
        "--max-time" (number-to-string heks/openapi-curl-timeout)
        "--config" "-"))

(defun heks/openapi--send (request callback)
  "Send REQUEST with curl and call CALLBACK with the response plist, or (:error TEXT)."
  (let ((started (float-time))
        (origin (current-buffer))
        (output (generate-new-buffer " *openapi-curl*")))
    (condition-case err
        (let ((process (make-process
                        :name "openapi-curl" :buffer output :noquery t
                        :command (heks/openapi--curl-arguments)
                        :coding 'utf-8 :connection-type 'pipe
                        :sentinel
                        (lambda (process _event)
                          (unless (process-live-p process)
                            (let ((raw (with-current-buffer output (buffer-string)))
                                  (code (process-exit-status process)))
                              (kill-buffer output)
                              ;; The answer is shown from the buffer that asked, so
                              ;; the buffer it opens is in that buffer's directory.
                              (with-current-buffer (if (buffer-live-p origin) origin (current-buffer))
                                (funcall callback
                                         (append
                                          (or (and (zerop code) (heks/openapi--parse-response raw))
                                              (list :error (if (string-empty-p (string-trim raw))
                                                               (format "curl exited with %d" code)
                                                             (string-trim raw))))
                                          (list :elapsed (- (float-time) started)))))))))))
          (process-send-string process (heks/openapi--curl-config request))
          (process-send-eof process))
      (file-missing
       (kill-buffer output)
       (funcall callback (list :error (if (executable-find "curl")
                                          (error-message-string err)
                                        "curl is not installed")
                               :elapsed 0))))))

;;;
;;; Asking for what the request needs
;;;

(defun heks/openapi--ask-parameters (spec parameters previous)
  "Ask for the value of each of PARAMETERS, offering what PREVIOUS held.

The answer is an alist of ((IN . NAME) . TEXT).  A choice the schema
enumerates is completed rather than typed."
  (mapcar
   (lambda (parameter)
     (let* ((in (heks/openapi-text (heks/openapi-get parameter "in")))
            (name (heks/openapi-text (heks/openapi-get parameter "name")))
            (schema (heks/openapi--resolve spec (heks/openapi-get parameter "schema")))
            (choices (mapcar #'heks/openapi-text
                             (heks/openapi-seq (and (hash-table-p schema)
                                                    (heks/openapi-get schema "enum")))))
            (default (or (cdr (assoc (cons in name) previous))
                         (and heks/openapi-capture-function
                              (funcall heks/openapi-capture-function name))
                         (heks/openapi--param-default spec parameter)))
            (prompt (format "%s (%s%s): " name in
                            (if (heks/openapi-yes-p (heks/openapi-get parameter "required"))
                                ", required" ""))))
       (cons (cons in name)
             (if choices
                 (completing-read prompt choices nil nil default)
               (read-string prompt default)))))
   parameters))

(defvar-local heks/openapi-body--callback nil
  "What the body editor calls with the text, when it is sent.")

(defvar heks/openapi-body-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'heks/openapi-body-send)
    (define-key map (kbd "C-c C-k") #'heks/openapi-body-cancel)
    map)
  "Keys of the request body editor.")

(define-minor-mode heks/openapi-body-mode
  "Edit a request body, then send it with \\[heks/openapi-body-send]."
  :lighter " Body"
  :keymap heks/openapi-body-mode-map
  (setq header-line-format
        (and heks/openapi-body-mode "Request body:  C-c C-c send  ·  C-c C-k cancel")))

(defun heks/openapi-body-send ()
  "Send the request with the body as it is in this buffer."
  (interactive)
  (let ((callback heks/openapi-body--callback)
        (text (buffer-substring-no-properties (point-min) (point-max))))
    (quit-window t)
    (funcall callback text)))

(defun heks/openapi-body-cancel ()
  "Throw the request away."
  (interactive)
  (quit-window t)
  (message "Request cancelled"))

(defun heks/openapi--ask-body (spec operation previous callback)
  "Ask for the body of OPERATION of SPEC, and call CALLBACK with its type and text.

PREVIOUS is what was sent last.  An operation without a body calls CALLBACK
at once with nils; the rest opens an editor that holds the example."
  (let* ((body (heks/openapi--resolve
                spec (heks/openapi-get (plist-get operation :operation) "requestBody")))
         (content (and (hash-table-p body) (heks/openapi-get body "content")))
         (types (and (hash-table-p content) (heks/openapi--sorted-keys content))))
    (if (null types)
        (funcall callback nil nil)
      (let* ((media-type (if (cdr types)
                             (completing-read "Body as: " types nil t (car types))
                           (car types)))
             (example (heks/openapi--media-value spec (gethash media-type content)))
             (initial (or previous
                          (cond ((null example) "")
                                ((stringp example) example)
                                (t (heks/openapi--json example)))))
             (editor (generate-new-buffer "*OpenAPI body*")))
        (with-current-buffer editor
          (insert initial)
          (if (string-match-p "json" media-type) (js-json-mode) (text-mode))
          (heks/openapi-body-mode 1)
          (setq heks/openapi-body--callback
                (lambda (text) (funcall callback media-type text)))
          (goto-char (point-min)))
        (pop-to-buffer editor)))))

(defun heks/openapi-preview--base ()
  "Return the server this preview sends to, asking when the document names none."
  (let ((base (or heks/openapi-preview--server
                  (heks/openapi-server-url heks/openapi-preview--source))))
    (if (and base (string-match-p "\\`https?://" base))
        base
      (setq heks/openapi-preview--server
            (read-string "Server URL (the document has no absolute one): "
                         (or base "http://localhost:8080"))))))

(defun heks/openapi--credential-for (scheme-name)
  "Return the credential for SCHEME-NAME: remembered, from the environment, or asked."
  (when-let* ((expiry (cdr (assoc scheme-name heks/openapi-preview--expiries)))
              ((< expiry (float-time))))
    (setq heks/openapi-preview--credentials
          (assoc-delete-all scheme-name heks/openapi-preview--credentials #'equal))
    (message "The token of %s has expired" scheme-name))
  (or (cdr (assoc scheme-name heks/openapi-preview--credentials))
      (let ((variable (getenv (concat "OPENAPI_"
                                      (upcase (replace-regexp-in-string
                                               "[^A-Za-z0-9]" "_" scheme-name))))))
        (and variable (not (string-empty-p variable)) variable))
      (let ((text (read-passwd (format "Credential for %s (empty to go without): " scheme-name))))
        (unless (string-empty-p text)
          (push (cons scheme-name text) heks/openapi-preview--credentials)
          text))))

(defun heks/openapi-preview--credentials-for (spec operation)
  "Return the credentials OPERATION of SPEC needs, asking for the missing ones."
  (let ((first (seq-find #'hash-table-p (heks/openapi--effective-security spec operation))))
    (and first
         (delq nil (mapcar (lambda (name)
                             (when-let* ((credential (heks/openapi--credential-for name)))
                               (cons name credential)))
                           (heks/openapi--sorted-keys first))))))

;;;
;;; Showing the answer
;;;

(defvar-local heks/openapi-response--again nil
  "A function that sends the request this buffer shows once more.")

(defvar-local heks/openapi-response--curl nil
  "The request this buffer shows, as a curl command.")

(defun heks/openapi-response-copy-curl ()
  "Copy the request as a curl command, without its credentials."
  (interactive)
  (kill-new heks/openapi-response--curl)
  (message "Copied the curl command"))

(defun heks/openapi-response-again ()
  "Send the same request again."
  (interactive)
  (funcall heks/openapi-response--again))

(defvar heks/openapi-response-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map "q" #'quit-window)
    (define-key map "g" #'heks/openapi-response-again)
    (define-key map "w" #'heks/openapi-response-copy-curl)
    (define-key map "?" #'describe-mode)
    map)
  "Keys of an OpenAPI response.")

(define-derived-mode heks/openapi-response-mode org-mode "OpenAPI-Response"
  "The answer to a request made from an OpenAPI preview, as an outline.

\\{heks/openapi-response-mode-map}"
  (setq-local org-hide-emphasis-markers t org-src-fontify-natively t)
  (unless (fboundp 'json-mode)
    (setq-local org-src-lang-modes (cons '("json" . js-json) org-src-lang-modes)))
  (font-lock-add-keywords
   nil '(("^\\* \\(2[0-9][0-9] .*\\)$" 1 'success prepend)
         ("^\\* \\(3[0-9][0-9] .*\\)$" 1 'warning prepend)
         ("^\\* \\([45][0-9][0-9] .*\\)$" 1 'error prepend)
         ("^\\* \\(No response.*\\)$" 1 'error prepend))))

(defconst heks/openapi-response-limit 200000
  "How many characters of a body are shown; the rest is not worth an outline.")

(defun heks/openapi--pretty-body (body content-type)
  "Return BODY as the block that shows it, pretty-printed when it is JSON."
  (let* ((json (string-match-p "json" (or content-type "")))
         (text (if (> (length body) heks/openapi-response-limit)
                   (concat (substring body 0 heks/openapi-response-limit)
                           "\n… cut at " (number-to-string heks/openapi-response-limit)
                           " characters")
                 body))
         (pretty (if json
                     (or (ignore-errors
                           (with-temp-buffer
                             (insert text)
                             (json-pretty-print-buffer)
                             (buffer-string)))
                         text)
                   text)))
    (cond ((string-empty-p body) "No body.\n\n")
          (json (heks/openapi--org-block (string-trim-right pretty) "json"))
          ((string-match-p "xml\\|html" (or content-type ""))
           (heks/openapi--org-block (string-trim-right pretty) "xml"))
          (t (heks/openapi--org-block (string-trim-right pretty))))))

(defun heks/openapi--response-org (title request response)
  "Return the RESPONSE to REQUEST as an Org outline called TITLE."
  (let* ((error-text (plist-get response :error))
         (headers (plist-get response :headers))
         (content-type (cdr (assoc-string "content-type" headers t))))
    (concat
     (format "#+TITLE: %s\n\n" title)
     (if error-text
         (format "* No response — %s\n" error-text)
       (format "* %d %s  (%.0f ms)\n" (plist-get response :status)
               (plist-get response :reason)
               (* 1000 (or (plist-get response :elapsed) 0))))
     (format "%s =%s=\n\n" (plist-get request :method) (plist-get request :shown-url))
     (if error-text
         ""
       (concat
        "** Body\n"
        (heks/openapi--pretty-body (plist-get response :body) content-type)
        "** Headers\n"
        (heks/openapi--org-table '("Header" "Value")
                                 (mapcar (lambda (header)
                                           (list (car header) (heks/openapi--org-code (cdr header))))
                                         headers))))
     "** Request\n"
     (heks/openapi--org-block (heks/openapi--curl-of request) "sh"))))

(defvar heks/openapi-response-hook nil
  "Functions called with TITLE, REQUEST and RESPONSE in a fresh response buffer.")

(defvar heks/openapi-capture-function nil
  "A function of a parameter's name that returns a value captured earlier, or nil.")

(defun heks/openapi--show-response (title request response again)
  "Show RESPONSE to REQUEST in a buffer called TITLE; AGAIN sends it once more."
  (let ((buffer (get-buffer-create (format "*OpenAPI response: %s*" title))))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (unless (derived-mode-p 'heks/openapi-response-mode)
          (heks/openapi-response-mode))
        (erase-buffer)
        (insert (heks/openapi--response-org title request response))
        (goto-char (point-min))
        (org-content 2)
        (org-cycle-hide-drawers 'all)
        (goto-char (point-min))
        (setq heks/openapi-response--again again
              heks/openapi-response--curl (heks/openapi--curl-of request)
              buffer-read-only t)
        (set-buffer-modified-p nil)
        (run-hook-with-args 'heks/openapi-response-hook title request response)))
    (pop-to-buffer buffer)))

;;;
;;; OAuth: getting a token
;;;

;; A credential for an `oauth2' scheme is a token, and Swagger UI's Authorize
;; button is how one gets it.  Three of the flows are here: client
;; credentials and password, which are one request, and authorization code,
;; which is the browser: the reader approves in it and the provider sends the
;; browser back to a port this opens on 127.0.0.1 for as long as it takes.
;; That one carries a PKCE challenge and a `state' that is checked, and the
;; secret of the flow never leaves this machine except to the token URL.

(defun heks/openapi--random-text (bytes)
  "Return BYTES of the system's randomness, as URL-safe text.

There is no fallback: a verifier or a state from `random' is guessable,
and the flow is better refused than weakened."
  (unless (file-readable-p "/dev/urandom")
    (user-error "No secure source of randomness on this system"))
  (let ((raw (with-temp-buffer
               (set-buffer-multibyte nil)
               (insert-file-contents-literally "/dev/urandom" nil nil bytes)
               (buffer-string))))
    (unless (= (length raw) bytes)
      (user-error "The system gave too little randomness"))
    (base64url-encode-string raw t)))

(defun heks/openapi--pkce-challenge (verifier)
  "Return the S256 code challenge of VERIFIER."
  (base64url-encode-string (secure-hash 'sha256 verifier nil nil t) t))

(defun heks/openapi--oauth-flows (spec scheme-name)
  "Return the flows of SCHEME-NAME in SPEC this can run, as (KIND . FLOW)."
  (let* ((components (heks/openapi-get spec "components"))
         (schemes (and (hash-table-p components) (heks/openapi-get components "securitySchemes")))
         (scheme (heks/openapi--resolve spec (and (hash-table-p schemes) (gethash scheme-name schemes))))
         (flows (and (hash-table-p scheme) (heks/openapi-get scheme "flows"))))
    (and (hash-table-p flows)
         (delq nil (mapcar (lambda (kind)
                             (let ((flow (gethash kind flows)))
                               (and (hash-table-p flow) (cons kind flow))))
                           '("authorizationCode" "clientCredentials" "password"))))))

(defun heks/openapi--token-request (url params client-id client-secret)
  "Return the request that asks the token endpoint URL for a token.

PARAMS is a list of (NAME VALUE).  A client with a secret authenticates
with HTTP basic, which every provider accepts; one without sends its id in
the form, which is what a public client does."
  (list :method "POST" :url url :shown-url url :secrets '("Authorization")
        :headers (append
                  '(("Content-Type" . "application/x-www-form-urlencoded")
                    ("Accept" . "application/json"))
                  (and client-secret (not (string-empty-p client-secret))
                       (list (cons "Authorization"
                                   (concat "Basic "
                                           (base64-encode-string
                                            (encode-coding-string
                                             (format "%s:%s" client-id client-secret) 'utf-8)
                                            t))))))
        :body (url-build-query-string
               (append params
                       (and (or (null client-secret) (string-empty-p client-secret))
                            (list (list "client_id" client-id)))))))

(defun heks/openapi--token-of (response)
  "Return (TOKEN . SECONDS-VALID) from the token endpoint's RESPONSE, or signal why not."
  (let* ((body (plist-get response :body))
         (data (condition-case nil
                   (json-parse-string (or body "") :object-type 'alist)
                 (error nil)))
         (token (alist-get 'access_token data)))
    (cond
     ((plist-get response :error)
      (user-error "The token endpoint did not answer: %s" (plist-get response :error)))
     ((stringp token) (cons token (alist-get 'expires_in data)))
     (t (user-error "No token: %s"
                    (or (alist-get 'error_description data) (alist-get 'error data)
                        (format "HTTP %s" (plist-get response :status))))))))

(defun heks/openapi--fetch-token (url params client-id client-secret callback)
  "Ask URL for a token and call CALLBACK with (TOKEN . SECONDS) or (:error . TEXT)."
  (heks/openapi--send
   (heks/openapi--token-request url params client-id client-secret)
   (lambda (response)
     (funcall callback
              (condition-case err
                  (heks/openapi--token-of response)
                (user-error (cons :error (error-message-string err))))))))

(defun heks/openapi--authorization-code
    (flow client-id client-secret scopes callback &optional timeout)
  "Run the authorization code FLOW in the browser, then CALLBACK with the token.

A listener on 127.0.0.1 waits up to TIMEOUT seconds (300) for the provider
to send the browser back with a code; the `state' it carries has to be the
one sent, or the answer is refused.  CALLBACK gets (TOKEN . SECONDS) or
\(:error . TEXT)."
  (let* ((verifier (heks/openapi--random-text 48))
         (state (heks/openapi--random-text 16))
         (token-url (heks/openapi-text (heks/openapi-get flow "tokenUrl")))
         (finished nil) (timer nil) (seen "")
         (listener nil)
         (finish (lambda (result)
                   (unless finished
                     (setq finished t)
                     (when timer (cancel-timer timer))
                     (when (process-live-p listener) (delete-process listener))
                     (funcall callback result)))))
    (setq listener
          (make-network-process
           :name "heks-openapi-oauth" :server t :host "127.0.0.1" :service t
           :family 'ipv4 :noquery t
           :filter
           (lambda (process input)
             (setq seen (concat seen input))
             (when (string-match "\\`GET \\([^ ]+\\) HTTP" seen)
               (let* ((target (url-generic-parse-url (concat "http://x" (match-string 1 seen))))
                      (query (url-parse-query-string (or (cdr (url-path-and-query target)) "")))
                      (code (cadr (assoc "code" query)))
                      (given-state (cadr (assoc "state" query)))
                      (ok (and code (equal given-state state))))
                 (process-send-string
                  process
                  (concat "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\n"
                          "Connection: close\r\n\r\n"
                          (if ok "Authorized. You can close this tab and return to Emacs."
                            "Not authorized. Return to Emacs.")))
                 (delete-process process)
                 (if (not ok)
                     (funcall finish (cons :error "The provider answered without a code, or with a state that is not ours"))
                   (heks/openapi--fetch-token
                    token-url
                    `(("grant_type" "authorization_code") ("code" ,code)
                      ("redirect_uri" ,(format "http://127.0.0.1:%d/callback"
                                               (process-contact listener :service)))
                      ("code_verifier" ,verifier))
                    client-id client-secret finish)))))))
    (setq timer (run-at-time (or timeout 300) nil
                             (lambda () (funcall finish (cons :error "Timed out waiting for the browser")))))
    (let ((url (concat (heks/openapi-text (heks/openapi-get flow "authorizationUrl"))
                       (if (string-match-p "\\?" (heks/openapi-text (heks/openapi-get flow "authorizationUrl")))
                           "&" "?")
                       (url-build-query-string
                        `(("response_type" "code") ("client_id" ,client-id)
                          ("redirect_uri" ,(format "http://127.0.0.1:%d/callback"
                                                   (process-contact listener :service)))
                          ("scope" ,(string-join scopes " ")) ("state" ,state)
                          ("code_challenge" ,(heks/openapi--pkce-challenge verifier))
                          ("code_challenge_method" "S256"))))))
      (kill-new url)
      (message "Approve in the browser; the link is also on the kill ring")
      (browse-url url))
    listener))

(defun heks/openapi-preview--store-token (scheme-name result)
  "Keep RESULT, what a flow ended with, as the credential of SCHEME-NAME."
  (if (eq (car result) :error)
      (message "Authorization failed: %s" (cdr result))
    (setf (alist-get scheme-name heks/openapi-preview--credentials nil nil #'equal)
          (car result))
    (setf (alist-get scheme-name heks/openapi-preview--expiries nil nil #'equal)
          (and (numberp (cdr result)) (+ (float-time) (cdr result))))
    (force-mode-line-update)
    (message "Authorized %s%s" scheme-name
             (if (numberp (cdr result)) (format " for %d s" (cdr result)) ""))))

(defun heks/openapi--oauth-secret (scheme-name suffix prompt &optional secret)
  "Return the client id or secret of SCHEME-NAME: from `OPENAPI_<SCHEME>_SUFFIX' or asked."
  (let ((variable (getenv (format "OPENAPI_%s_%s"
                                  (upcase (replace-regexp-in-string "[^A-Za-z0-9]" "_" scheme-name))
                                  suffix))))
    (cond ((and variable (not (string-empty-p variable))) variable)
          (secret (read-passwd prompt))
          (t (read-string prompt)))))

(defun heks/openapi-preview--run-oauth (spec scheme-name flows)
  "Run one of FLOWS of SCHEME-NAME in SPEC, in the current preview."
  (let* ((preview (current-buffer))
         (kind (if (cdr flows)
                   (completing-read "Flow: " (mapcar #'car flows) nil t)
                 (caar flows)))
         (flow (cdr (assoc kind flows)))
         (base (heks/openapi-preview--base))
         (token-url (url-expand-file-name
                     (or (heks/openapi-text (heks/openapi-get flow "tokenUrl")) "") base))
         (scopes-known (and (hash-table-p (heks/openapi-get flow "scopes"))
                            (heks/openapi--sorted-keys (heks/openapi-get flow "scopes"))))
         (scopes (if scopes-known
                     (completing-read-multiple "Scopes: " scopes-known)
                   (split-string (read-string "Scopes (space separated): ") " " t)))
         (client-id (heks/openapi--oauth-secret scheme-name "CLIENT_ID" "Client id: "))
         (client-secret (heks/openapi--oauth-secret scheme-name "CLIENT_SECRET"
                                                    "Client secret (empty for a public client): " t))
         (done (lambda (result)
                 (with-current-buffer preview
                   (heks/openapi-preview--store-token scheme-name result)))))
    (pcase kind
      ("clientCredentials"
       (heks/openapi--fetch-token
        token-url `(("grant_type" "client_credentials") ("scope" ,(string-join scopes " ")))
        client-id client-secret done))
      ("password"
       (heks/openapi--fetch-token
        token-url `(("grant_type" "password") ("scope" ,(string-join scopes " "))
                    ("username" ,(read-string "Username: "))
                    ("password" ,(read-passwd "Password: ")))
        client-id client-secret done))
      (_
       (let ((flow (copy-hash-table flow)))
         (puthash "tokenUrl" token-url flow)
         (heks/openapi--authorization-code flow client-id client-secret scopes done))))))

;;;
;;; The commands
;;;

(defun heks/openapi-preview--operation-at-point (spec)
  "Return the operation of SPEC the heading at point belongs to."
  (let ((path (org-entry-get nil "PATH" t))
        (method (org-entry-get nil "METHOD" t)))
    (unless (and path method)
      (user-error "Point is not on an operation"))
    (when (org-entry-get nil "WEBHOOK" t)
      (user-error "A webhook is called by the API, not to it"))
    (or (heks/openapi--find-operation spec path method)
        (user-error "%s %s is no longer in the specification" (upcase method) path))))

(defun heks/openapi-preview-execute ()
  "Call the operation at point: ask for its values, send it, show the answer."
  (interactive)
  (unless (buffer-live-p heks/openapi-preview--source)
    (user-error "The specification this shows is no longer open"))
  (let ((spec (or (heks/openapi-parse heks/openapi-preview--source)
                  (user-error "The specification cannot be read"))))
    (heks/openapi--execute spec (heks/openapi-preview--operation-at-point spec))))

(defun heks/openapi--execute (spec operation)
  "Call OPERATION of SPEC from this preview buffer: ask, send, show the answer."
  (let* ((preview (current-buffer))
         (key (format "%s %s" (plist-get operation :method) (plist-get operation :path)))
         (values (heks/openapi--ask-parameters
                  spec
                  (heks/openapi--declared-parameters
                   spec (plist-get operation :operation) (plist-get operation :item))
                  (cdr (assoc key heks/openapi-preview--values))))
         (base (let ((own (car (heks/openapi--operation-servers operation))))
                 (if (and own (not heks/openapi-preview--server)
                          (string-match-p "\\`https?://" own))
                     own
                   (heks/openapi-preview--base))))
         (credentials (heks/openapi-preview--credentials-for spec operation)))
    (setf (alist-get key heks/openapi-preview--values nil nil #'equal) values)
    (heks/openapi--ask-body
     spec operation (cdr (assoc (concat "body " key) heks/openapi-preview--values))
     (lambda (media-type body)
       (with-current-buffer preview
         (when body
           (setf (alist-get (concat "body " key) heks/openapi-preview--values nil nil #'equal)
                 body))
         (let* ((request (heks/openapi-build-request
                          spec operation :base base :values values :body body
                          :media-type media-type :credentials credentials))
                (title (format "%s %s" (upcase (plist-get operation :method))
                               (plist-get operation :path)))
                (send nil))
           (setq send (lambda ()
                        (message "Sending %s…" title)
                        (heks/openapi--send
                         request
                         (lambda (response)
                           (heks/openapi--show-response title request response send)))))
           (funcall send)))))))

(defun heks/openapi-preview-copy-curl ()
  "Copy the example request of the operation at point as a curl command."
  (interactive)
  (save-excursion
    (let ((start (progn (org-back-to-heading t)
                        (while (> (org-current-level) 2) (org-up-heading-safe))
                        (point)))
          (end (save-excursion (org-end-of-subtree t t) (point))))
      (if (re-search-forward "^#\\+begin_src sh\n\\(\\(?:.*\n\\)*?\\)#\\+end_src" end t)
          (progn (kill-new (string-trim-right (match-string-no-properties 1)))
                 (message "Copied the curl command"))
        (goto-char start)
        (user-error "There is no example request here")))))

(defun heks/openapi-preview-server ()
  "Choose the environment the examples and the requests of this preview use.

An environment is one of `heks/openapi-environments' or a server the
document lists; what is typed is accepted too, so that a service running on
this machine is one answer away."
  (interactive)
  (let* ((spec (or (heks/openapi-parse heks/openapi-preview--source)
                   (user-error "The specification cannot be read")))
         (choices (heks/openapi--environment-choices spec))
         (choice (let ((completion-extra-properties
                        (list :annotation-function
                              (lambda (name)
                                (let ((url (cdr (assoc name choices))))
                                  (and url (not (equal url name)) (concat "  " url)))))))
                   (completing-read
                    "Environment or server: "
                    (or (mapcar #'car choices)
                        (list (or (heks/openapi-server-url heks/openapi-preview--source) "")))
                    nil nil nil nil heks/openapi-preview--server))))
    (setq heks/openapi-preview--server
          (and (not (string-empty-p choice))
               (heks/openapi--environment-url choice choices)))
    (heks/openapi-preview-refresh)))

(defun heks/openapi-preview-authorize ()
  "Give the credential of one of the security schemes, for this preview only."
  (interactive)
  (let* ((spec (or (heks/openapi-parse heks/openapi-preview--source)
                   (user-error "The specification cannot be read")))
         (components (heks/openapi-get spec "components"))
         (schemes (and (hash-table-p components)
                       (heks/openapi-get components "securitySchemes")))
         (names (and (hash-table-p schemes) (heks/openapi--sorted-keys schemes))))
    (unless names
      (user-error "The specification declares no security schemes"))
    (let* ((name (completing-read "Authorize scheme (or `forget'): "
                                  (append names '("forget")) nil t))
           (flows (and (not (equal name "forget"))
                       (heks/openapi--oauth-flows spec name))))
      (cond
       ((equal name "forget")
        (setq heks/openapi-preview--credentials nil
              heks/openapi-preview--expiries nil))
       ;; An OAuth scheme is asked of its provider; one that has no flow this
       ;; runs, or a scheme of another kind, is given the credential.
       (flows (heks/openapi-preview--run-oauth spec name flows))
       (t (setf (alist-get name heks/openapi-preview--credentials nil nil #'equal)
                (read-passwd (format "Credential for %s: " name)))))
      (force-mode-line-update))))

;;
;; ====== Calling it ======
;;;

(defun heks/openapi-server-url (&optional buffer)
  "Return the first server URL of BUFFER's specification."
  (with-current-buffer (or buffer (current-buffer))
    (when-let* ((spec (heks/openapi-parse)))
      (or (let ((servers (heks/openapi-seq (heks/openapi-get spec "servers"))))
            (and servers (heks/openapi-text
                          (heks/openapi-get (car servers) "url"))))
          ;; OpenAPI 2.0 says the same thing in three keys.
          (let ((host (heks/openapi-text (heks/openapi-get spec "host")))
                (base (or (heks/openapi-text
                           (heks/openapi-get spec "basePath"))
                          "/"))
                (schemes (heks/openapi-seq (heks/openapi-get spec "schemes"))))
            (when host
              (format "%s://%s%s"
                      (or (heks/openapi-text (car schemes)) "https") host base)))))))

(defun heks/openapi-definition (&optional buffer)
  "Return the `swagg' definition for BUFFER's specification.

`swagg' wants a name, a base URL and the file it should read the
definition from; the one thing it cannot know is which file is being
edited, which is what this adds."
  (with-current-buffer (or buffer (current-buffer))
    (unless buffer-file-name
      (user-error "Save the specification first: a definition names a file"))
    (let ((base (heks/openapi-server-url)))
      (unless base
        (user-error "This specification declares no server to call"))
      (list :name (file-name-nondirectory buffer-file-name)
            :base (replace-regexp-in-string "/+\\'" "" (heks/openapi-text base))
            (if (heks/openapi-json-p) :json :yaml)
            (buffer-file-name)))))

(defun heks/openapi-request ()
  "Call one of the operations of this specification, from the file itself.

The path parameters are asked for, the URL is built from the operation
and the answer is shown in its own buffer."
  (interactive)
  (require 'swagg)
  (swagg-request (heks/openapi-definition)))

(defun heks/openapi-rest-block ()
  "Write one of the operations of this specification as a request block.

The block goes to the `swagg' buffer, where a rest client can send it,
which is what one wants for a request with a body or one worth keeping."
  (interactive)
  (require 'swagg)
  (swagg-request-with-rest-block (heks/openapi-definition)))

;;
;; ====== The HTTP tool: a project's API, on any environment ======
;;;

(require 'project)

(defconst heks/openapi-project-spec-names
  '("openapi.yml" "openapi.yaml" "openapi.json" "swagger.yml" "swagger.yaml" "swagger.json")
  "The file names a project's specification is looked for under.")

(defconst heks/openapi-project-spec-directories
  '("" "docs" "doc" "api" "openapi" "spec" "src/main/resources" "src/main/resources/static")
  "The directories of a project, in order, that its specification is looked for in.")

(defun heks/openapi-project-spec (&optional root)
  "Return the specification file of the project at ROOT, or nil.

ROOT defaults to the current project, or `default-directory' outside one."
  (let ((root (or root (if-let* ((project (project-current))) (project-root project)
                         default-directory))))
    (seq-some (lambda (directory)
                (seq-some (lambda (name)
                            (let ((file (expand-file-name name (expand-file-name directory root))))
                              (and (file-regular-p file) file)))
                          heks/openapi-project-spec-names))
              heks/openapi-project-spec-directories)))

(defun heks/openapi-project-preview ()
  "Return the preview buffer this project's HTTP tool works in, making it when needed.

It is the current buffer when that is a preview, the preview of the
current buffer when that is a specification, and otherwise the preview of
the specification the project holds.  The state of a session -- the
environment, the credentials, the last values -- lives in that buffer."
  (cond ((derived-mode-p 'heks/openapi-preview-mode) (current-buffer))
        ((heks/openapi-spec-p)
         (or (heks/openapi-preview--update (current-buffer))
             (user-error "This specification cannot be read")))
        (t (let ((file (or (heks/openapi-project-spec)
                           (user-error "No openapi or swagger file found in this project"))))
             (or (heks/openapi-preview--update (find-file-noselect file))
                 (user-error "%s cannot be read" file))))))

(defun heks/openapi-call ()
  "Call an operation of this project's API: pick it, then fill in its values.

The first call of a session also asks for the environment; \\[heks/openapi-environment]
changes it later.  The answer is shown pretty-printed with the curl
command that made the request."
  (interactive)
  (with-current-buffer (heks/openapi-project-preview)
    (let* ((spec (or (heks/openapi-parse heks/openapi-preview--source)
                     (user-error "The specification cannot be read")))
           (choices (or (heks/openapi--operation-choices spec)
                        (user-error "The specification describes no operations"))))
      (unless heks/openapi-preview--server
        (heks/openapi-preview-server))
      (heks/openapi--execute
       spec (cdr (assoc (completing-read "Call: " (mapcar #'car choices) nil t) choices))))))

(defun heks/openapi-environment ()
  "Choose the environment this project's requests are sent to."
  (interactive)
  (with-current-buffer (heks/openapi-project-preview)
    (heks/openapi-preview-server)))

(defun heks/openapi-authorize ()
  "Give the credential of one of this project's security schemes."
  (interactive)
  (with-current-buffer (heks/openapi-project-preview)
    (heks/openapi-preview-authorize)))

(defun heks/openapi-view-project ()
  "Read this project's specification as an outline."
  (interactive)
  (pop-to-buffer (heks/openapi-project-preview)))

;; Defined once transient is there, as the Kubernetes one is: requiring it
;; while this loads would load it ahead of Elpaca's activation.
(defun heks/openapi--preview-value (variable)
  "Return the first non-nil VARIABLE of a preview buffer, or nil.

The state of a session -- the environment, the credentials -- is the
preview's own, because that is the buffer a request is made from; the menu
is opened from anywhere in the project, so it reads them from there."
  (seq-some (lambda (buffer)
              (and (eq (buffer-local-value 'major-mode buffer) 'heks/openapi-preview-mode)
                   (buffer-local-value variable buffer)))
            (buffer-list)))

(defun heks/openapi--menu-title ()
  "Return the title of the HTTP menu: where a request goes and as whom."
  (let ((credentials (heks/openapi--preview-value 'heks/openapi-preview--credentials)))
    (format "HTTP — %s%s"
            (or (heks/openapi--preview-value 'heks/openapi-preview--server)
                "no environment chosen yet (e)")
            (if credentials
                (format "  │  authorized: %s"
                        (mapconcat #'car credentials ", "))
              ""))))
;; `transient-define-prefix' is a macro the byte-compiler needs `transient'
;; for; the interpreter expands it when `transient' loads.  `eval-when-compile'
;; is `progn' in interpreted code, which is how the modules are read, so
;; requiring it there loaded Emacs' own copy ahead of Elpaca's activation
;; ("transient loaded before Elpaca activation").
(when (bound-and-true-p byte-compile-current-file)
  (require 'transient nil t))
(with-eval-after-load 'transient
  (transient-define-prefix heks/openapi-http-menu ()
    "Call the HTTP API this project describes, and everything around the call."
    [:description heks/openapi--menu-title
     ["Send"
      ("c" "Call an operation" heks/openapi-call)
      ("f" "This project's requests, listed" heks/http-requests)
      ("n" "Request file" heks/http-open-file)
      ("h" "History: send one again" heks/http-history)
      ("p" "Paste a curl command" heks/http-paste-curl)
      ("w" "Copy this .http request as curl" heks/http-copy-curl)]
     ["Where, and as whom"
      ("e" "Environment" heks/openapi-environment)
      ("a" "Authorize" heks/openapi-authorize)
      ("s" "Smoke run (every GET)" heks/http-smoke)]
     ["Postman"
      ("i" "Import a collection or an environment" heks/http-postman-import)
      ("x" "Export this project as a collection" heks/http-postman-export)]
     ["The specification"
      ("v" "Read it as an outline" heks/openapi-view-project)
      ("l" "Its problems, listed" heks/openapi-check)]]))

(defun heks/openapi-http ()
  "Open the HTTP menu of this project's API."
  (interactive)
  (require 'transient)
  (heks/openapi-http-menu))

;;
;; ====== Turning it on where it belongs ======
;;;

(defun heks/openapi-imenu-setup ()
  "Make `imenu' list the operations of this buffer."
  (setq-local imenu-create-index-function #'heks/openapi-imenu))

(defun heks/openapi-check-setup ()
  "Check this buffer's specification with every Flymake run."
  (add-hook 'flymake-diagnostic-functions #'heks/openapi-flymake nil t)
  (flymake-mode 1))

(define-minor-mode heks/openapi-mode
  "Check and navigate the OpenAPI specification in this buffer.

It is turned on by the hooks below whenever a buffer turns out to hold a
specification, so there is nothing to remember to enable.  What it adds is
a Flymake backend -- the problems of the document appear in the margin --
and an `imenu' that lists the operations by tag."
  :lighter " OpenAPI"
  (if heks/openapi-mode
      (progn (heks/openapi-check-setup)
             (heks/openapi-imenu-setup)
             (add-hook 'after-save-hook #'heks/openapi-preview--follow nil t))
    (remove-hook 'after-save-hook #'heks/openapi-preview--follow t)
    (remove-hook 'flymake-diagnostic-functions #'heks/openapi-flymake t)))

(defun heks/openapi--maybe-enable ()
  "Turn `heks/openapi-mode' on when the buffer is a specification."
  (when (heks/openapi-spec-p)
    (heks/openapi-mode 1)))

;; JSON and YAML are where a specification lives; the check above decides
;; whether this particular file is one.
(dolist (hook '(json-mode-hook js-json-mode-hook json-ts-mode-hook
                yaml-mode-hook yaml-ts-mode-hook))
  (add-hook hook #'heks/openapi--maybe-enable))

(use-package emacs
  :ensure nil
  :bind (("C-c a v" . heks/openapi-view)
         ("C-c a l" . heks/openapi-check)
         ("C-c a r" . heks/openapi-request)
         ("C-c a b" . heks/openapi-rest-block)
         ("C-c a h" . heks/openapi-http)
         ;; Postman is the other end of the same file, so its two directions
         ;; are keys of their own under the topic rather than only letters
         ;; of the menu: `i' inserts, `w' writes.
         ("C-c a f" . heks/http-requests)
         ("C-c a i" . heks/http-postman-import)
         ("C-c a w" . heks/http-postman-export)
         ;; The mode is turned on by the hooks above; the key is there for
         ;; the buffer the hooks do not reach -- a specification with an
         ;; extension nobody expects, or one being written from scratch.
         ("C-c a m" . heks/openapi-mode)))

(provide 'heks/openapi)

;;; openapi.el ends here
