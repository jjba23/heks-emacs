;;; db.el --- PostgreSQL, SQLite and MongoDB: query, read as grids, chart  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:

;; `psql' and `mongosh' stay what they are -- `C-c d p' and `C-c d m' still
;; open them -- and this module is the other way in: put the cursor on a
;; statement, press `C-c d r', and read the answer as a grid.
;;
;;   * a connection is a name in `heks/db-connections' with a URI, and
;;     optionally `:read-only' (PostgreSQL refuses writes) or `:confirm'
;;     (ask before every run: the one called prod).  Set the alist per
;;     project in `.dir-locals.el';
;;   * the answer is a `tabulated-list' -- sortable columns, numbers aligned,
;;     long cells cut -- where `x' shows one row as a record, `c' charts two
;;     columns, `w' copies CSV and `W' an Org table;
;;   * the schema is browsable: tables with their size, their columns, keys
;;     and indexes; collections with the fields a sample of them has.  SQL
;;     completes table and column names from it, and `a.' completes the
;;     columns of whatever `a' aliases;
;;   * smart about what it runs: a SELECT with no LIMIT is given one (`C-u'
;;     runs it as written), a DELETE or UPDATE with no WHERE is asked about,
;;     and EXPLAIN is a command with the slow nodes marked.
;;
;; Nothing secret is on a command line: SQL and JavaScript go to the program
;; on its standard input or as a script, and a password belongs in
;; `~/.pgpass' or the environment, where psql looks for it.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'json)
(require 'tabulated-list)
(require 'svg)
(require 'project)

(defgroup heks/db nil
  "Querying PostgreSQL, SQLite and MongoDB."
  :group 'tools)

(defconst heks/db-null-text "∅"
  "What a grid shows for a NULL, so that it is not mistaken for an empty string.")

(defcustom heks/db-connections nil
  "Named connections, as an alist of NAME to a property list.

The properties are `:type' (`postgres', `sqlite' or `mongo'), `:uri',
`:file' (SQLite's database), `:read-only' and `:confirm'.  Without a
`:uri' the program's own environment is used: `PGHOST' and the others, or
`MONGODB_URI'."
  :type '(alist :key-type string :value-type plist)
  :group 'heks/db)

(defcustom heks/db-default-limit 1000
  "Rows a SELECT without a LIMIT is given, or nil to run it as written."
  :type '(choice (const nil) integer)
  :group 'heks/db)

(defcustom heks/db-column-width 40
  "Characters of a cell shown in a grid before it is cut."
  :type 'integer
  :group 'heks/db)

;;
;; ====== Reading what the programs print ======
;;

(defun heks/db-parse-csv (text)
  "Return TEXT, as `psql --csv' prints it, as a list of rows of strings."
  (let ((rows nil) (row nil) (field nil) (quoted nil) (i 0) (n (length text)))
    (while (< i n)
      (let ((c (aref text i)))
        (cond
         (quoted
          (cond ((and (eq c ?\") (< (1+ i) n) (eq (aref text (1+ i)) ?\"))
                 (push ?\" field)
                 (cl-incf i))
                ((eq c ?\") (setq quoted nil))
                (t (push c field))))
         ((eq c ?\") (setq quoted t))
         ((eq c ?,) (push (concat (nreverse field)) row) (setq field nil))
         ((eq c ?\n)
          (push (concat (nreverse field)) row)
          (push (nreverse row) rows)
          (setq row nil field nil))
         ((eq c ?\r))
         (t (push c field))))
      (cl-incf i))
    (when (or field row)
      (push (concat (nreverse field)) row)
      (push (nreverse row) rows))
    (nreverse rows)))

(defun heks/db--csv-encode (header rows)
  "Return HEADER and ROWS as CSV text."
  (mapconcat
   (lambda (row)
     (concat (mapconcat
              (lambda (cell)
                (let ((cell (if (equal cell heks/db-null-text) "" cell)))
                  (if (string-match-p "[\",\n\r]" cell)
                      (concat "\"" (string-replace "\"" "\"\"" cell) "\"")
                    cell)))
              row ",")
             "\n"))
   (cons header rows) ""))

(defun heks/db--unwrap (value)
  "Return VALUE with MongoDB's extended JSON wrappers (`{\"$date\": x}') removed."
  (if (and (consp value) (null (cdr value)) (consp (car value))
           (string-prefix-p "$" (symbol-name (caar value))))
      (heks/db--unwrap (cdar value))
    value))

(defun heks/db--cell (value)
  "Return the scalar or array VALUE as the text of a cell."
  (cond ((stringp value) value)
        ((numberp value) (number-to-string value))
        ((eq value t) "true")
        ((eq value :false) "false")
        ((eq value :null) "null")
        ((null value) "{}")
        ((vectorp value) (or (ignore-errors (json-serialize value)) "[…]"))
        (t (format "%s" value))))

(defun heks/db--flatten (value &optional prefix)
  "Return the (PATH . TEXT) pairs of VALUE, nested objects as `a.b' paths."
  (let ((value (heks/db--unwrap value)))
    (if (consp value)
        (apply #'append
               (mapcar (lambda (pair)
                         (heks/db--flatten
                          (cdr pair)
                          (if prefix (format "%s.%s" prefix (car pair))
                            (symbol-name (car pair)))))
                       value))
      (list (cons (or prefix "value") (heks/db--cell value))))))

(defun heks/db-documents-grid (text)
  "Return the JSON in TEXT, what `mongosh --json' printed, as (HEADER . ROWS).

Every document is a row, and the columns are the paths of all of them, in
the order they were first met.  What is not JSON is a column of lines."
  ;; shortcut: keys become symbols, so a collection with a million different
  ;; keys fills the obarray; sampled documents have a few dozen.
  (let ((value (condition-case nil
                   (json-parse-string text :object-type 'alist :array-type 'array)
                 (error :unreadable))))
    (if (eq value :unreadable)
        (cons '("output") (mapcar #'list (split-string (string-trim-right text) "\n")))
      (let* ((documents (if (vectorp value) (append value nil) (list value)))
             (flat (mapcar #'heks/db--flatten documents))
             (header (seq-uniq (apply #'append (mapcar (lambda (row) (mapcar #'car row)) flat))
                               #'equal)))
        (cons header
              (mapcar (lambda (row)
                        (mapcar (lambda (column) (or (cdr (assoc column row)) "")) header))
                      flat))))))

;;
;; ====== Looking at the SQL before it runs ======
;;

(defun heks/db-statement-at-point ()
  "Return the region, or else the blank-line separated block around point."
  (string-trim
   (if (use-region-p)
       (buffer-substring-no-properties (region-beginning) (region-end))
     (buffer-substring-no-properties
      (save-excursion (if (re-search-backward "^[ \t]*\n" nil t) (match-end 0) (point-min)))
      (save-excursion (if (re-search-forward "^[ \t]*$" nil t) (match-beginning 0) (point-max)))))))

(defun heks/db--skip-quoted (script start)
  "Return the index after the single-quoted string that begins at START in SCRIPT.

`''' is a quote inside it, and a backslash escapes in an `E'...'' string."
  (let ((n (length script))
        (escapes (and (> start 0) (memq (aref script (1- start)) '(?E ?e))))
        (i (1+ start))
        (done nil))
    (while (and (< i n) (not done))
      (let ((c (aref script i)))
        (cond ((and escapes (eq c ?\\)) (setq i (+ i 2)))
              ((and (eq c ?') (< (1+ i) n) (eq (aref script (1+ i)) ?')) (setq i (+ i 2)))
              ((eq c ?') (setq i (1+ i) done t))
              (t (setq i (1+ i))))))
    (min i n)))

(defun heks/db--blank-p (text)
  "Return whether TEXT holds nothing but whitespace and comments."
  (string-empty-p
   (string-trim (replace-regexp-in-string "--[^\n]*\\|/\\*\\(?:.\\|\n\\)*?\\*/" "" text))))

(defun heks/db--statements (script)
  "Return the statements of the SQL SCRIPT, trimmed, without their `;'.

A `;' ends a statement unless it is inside a string, a quoted identifier, a
dollar-quoted body (`$$ ... $$', `$tag$ ... $tag$') or a comment; what is
only a comment is not a statement."
  (let ((n (length script)) (statements nil) (start 0) (i 0))
    (cl-flet ((after (regexp from) (if (string-match regexp script from) (match-end 0) n)))
      (while (< i n)
        (let ((c (aref script i)) (next (and (< (1+ i) n) (aref script (1+ i)))))
          (cond
           ((and (eq c ?-) (eq next ?-)) (setq i (after "\n" i)))
           ((and (eq c ?/) (eq next ?*)) (setq i (after "\\*/" (+ i 2))))
           ((eq c ?\") (setq i (after "\"" (1+ i))))
           ((eq c ?') (setq i (heks/db--skip-quoted script i)))
           ((and (eq c ?$)
                 (string-match "\\$[A-Za-z_][A-Za-z0-9_]*\\$\\|\\$\\$" script i)
                 (= (match-beginning 0) i))
            (let* ((tag (match-string 0 script))
                   (close (string-search tag script (match-end 0))))
              (setq i (if close (+ close (length tag)) n))))
           ((eq c ?\;)
            (push (substring script start i) statements)
            (setq start (1+ i) i (1+ i)))
           (t (setq i (1+ i)))))))
    (push (substring script start) statements)
    (delq nil (mapcar (lambda (statement)
                        (and (not (heks/db--blank-p statement)) (string-trim statement)))
                      (nreverse statements)))))

(defun heks/db--strip-leading-comments (sql)
  "Return SQL without the comments and blank lines it begins with."
  (let ((text (string-trim-left sql)))
    (while (string-match "\\`\\(?:--[^\n]*\\(?:\n\\|\\'\\)\\|/\\*\\(?:.\\|\n\\)*?\\*/\\)[ \t\n]*" text)
      (setq text (substring text (match-end 0))))
    text))

(defun heks/db-limited (sql limit)
  "Return SQL, a SELECT that has no LIMIT, wrapped to return at most LIMIT rows.

Anything else -- a statement that writes, one with a LIMIT or an INTO,
several statements, or a nil LIMIT -- comes back as it was.  The query may
begin and end with comments."
  (let* ((case-fold-search t)
         (statements (heks/db--statements sql))
         (body (car statements)))
    (if (and limit body (null (cdr statements))
             (string-match-p "\\`\\(?:select\\|with\\|table\\|values\\)\\b"
                             (heks/db--strip-leading-comments body))
             (not (string-match-p "\\blimit\\b\\|\\bfetch[ \t\n]+first\\b\\|\\binto\\b" body)))
        ;; a `--' comment on the last line would swallow the closing paren
        (format "SELECT * FROM (%s%s) AS heks_q LIMIT %d"
                body (if (string-match-p "--[^\n]*\\'" body) "\n" "") limit)
      sql)))

(defun heks/db-dangerous-p (code &optional type)
  "Return whether CODE, SQL or for TYPE `mongo' JavaScript, destroys data unasked.

Every statement of an SQL script is looked at, and the meta commands a script
is wrapped in (`\\o', `.output') are not statements."
  (let* ((case-fold-search t)
         (bare (string-trim
                (replace-regexp-in-string
                 "/\\*\\(?:.\\|\n\\)*?\\*/" ""
                 (replace-regexp-in-string "--.*$" "" code))))
         (text (if (eq type 'mongo) bare (replace-regexp-in-string "^[\\\\.][^\n]*$" "" bare))))
    (and (if (eq type 'mongo)
             (string-match-p
              "\\.\\(?:drop\\|dropDatabase\\)(\\|\\.\\(?:deleteMany\\|remove\\|updateMany\\)([ \t\n]*{[ \t\n]*}" text)
           (seq-some (lambda (statement)
                       (let ((statement (string-trim statement)))
                         (or (string-match-p "\\`\\(?:drop\\|truncate\\)\\b" statement)
                             (and (string-match-p "\\`\\(?:delete\\|update\\)\\b" statement)
                                  (not (string-match-p "\\bwhere\\b" statement))))))
                     (heks/db--statements text)))
         t)))

(defun heks/db--sql-literal (text)
  "Return TEXT as an SQL string literal."
  (concat "'" (string-replace "'" "''" text) "'"))

(defconst heks/db--reserved-words
  '("all" "analyse" "and" "any" "array" "as" "asc" "both" "case" "cast" "check" "column"
    "constraint" "create" "current_user" "default" "desc" "distinct" "do" "else" "end"
    "except" "false" "fetch" "for" "foreign" "from" "grant" "group" "having" "in"
    "initially" "intersect" "into" "leading" "limit" "localtime" "new" "not" "null"
    "offset" "old" "on" "only" "or" "order" "placing" "primary" "references"
    "returning" "select" "session_user" "some" "symmetric" "table" "then" "to"
    "trailing" "true" "union" "unique" "user" "using" "variadic" "when" "where"
    "window" "with")
  "Words a name cannot be written as bare: PostgreSQL's reserved ones.")

(defun heks/db--sql-ident (name)
  "Return NAME quoted as an SQL identifier when it needs it."
  (if (and (let ((case-fold-search nil)) (string-match-p "\\`[a-z_][a-z0-9_]*\\'" name))
           (not (member name heks/db--reserved-words)))
      name
    (concat "\"" (string-replace "\"" "\"\"" name) "\"")))

;;
;; ====== Running the programs ======
;;

(defun heks/db--spawn (argv environment stdin callback)
  "Run ARGV with ENVIRONMENT added and STDIN on its input; CALLBACK gets the result.

The result is a plist of :output (standard output and error), :status and
:elapsed.  The caller is not blocked, and a missing program is a result
rather than a signal."
  (let ((started (float-time))
        (output (generate-new-buffer " *heks-db*"))
        (process-environment (append environment process-environment)))
    (condition-case nil
        (let ((process
               (make-process
                :name "heks-db" :buffer output :noquery t :command argv
                :coding 'utf-8 :connection-type 'pipe
                :sentinel
                (lambda (process _event)
                  (unless (process-live-p process)
                    (let ((text (with-current-buffer output (buffer-string))))
                      (kill-buffer output)
                      (funcall callback
                               (list :output text
                                     :status (process-exit-status process)
                                     :elapsed (- (float-time) started)))))))))
          (when stdin (process-send-string process stdin))
          (process-send-eof process))
      (file-missing
       (kill-buffer output)
       (funcall callback (list :output (format "%s is not installed" (car argv))
                               :status 127 :elapsed 0))))))

(defun heks/db--uri-password (uri)
  "Return the password written in the URI -- `scheme://user:PASSWORD@host' -- decoded, or nil."
  (when (and uri (string-match "\\`[a-z]+://[^:/@]*:\\([^@/]*\\)@" uri))
    (url-unhex-string (match-string 1 uri))))

(defun heks/db--uri-without-password (uri)
  "Return URI without the password it carries, which is `scheme://user@host'."
  (if (heks/db--uri-password uri)
      (replace-regexp-in-string "\\`\\([a-z]+://[^:/@]*\\):[^@/]*@" "\\1@" uri)
    uri))

(defun heks/db-psql-arguments (connection)
  "Return the command that runs SQL on CONNECTION: the SQL arrives on stdin.

A password in the URI is left out of it: it goes to psql as `PGPASSWORD', where
`ps' does not show it to every user of the machine (see `heks/db--environment')."
  (append (list "psql" "--no-psqlrc" "--csv" "--pset=pager=off"
                (concat "--pset=null=" heks/db-null-text)
                "--set=ON_ERROR_STOP=1")
          (and (plist-get connection :uri)
               (list (concat "--dbname=" (heks/db--uri-without-password (plist-get connection :uri)))))
          '("-f" "-")))

(defun heks/db-sqlite-arguments (connection)
  "Return the command that runs SQL on the SQLite file of CONNECTION: the SQL is on stdin."
  (append (list "sqlite3" "-bail" "-csv" "-header" "-nullvalue" heks/db-null-text)
          (and (plist-get connection :read-only) '("-readonly"))
          (list (expand-file-name
                 (or (plist-get connection :file) (plist-get connection :uri)
                     (user-error "A SQLite connection needs a :file"))))))

(defun heks/db--script (type script)
  "Return SCRIPT, for a database of TYPE, so that only its last statement answers.

The program is told to send what the statements before it print to
`/dev/null': a grid shows one answer, and the last is the one asked for.  A
script of one statement, or for MongoDB, comes back as it was."
  (let ((statements (heks/db--statements script)))
    (if (or (null (cdr statements)) (not (memq type '(postgres sqlite))))
        script
      (pcase-let ((`(,off ,on) (if (eq type 'sqlite)
                                   '(".output /dev/null" ".output stdout")
                                 '("\\o /dev/null" "\\o")))
                  (last (car (last statements))))
        (concat off "\n"
                (mapconcat (lambda (statement) (concat statement ";\n")) (butlast statements) "")
                on "\n"
                ;; a `--' comment at the end of the last statement would swallow its `;'
                last (if (string-match-p "--[^\n]*\\'" last) "\n;\n" ";\n"))))))

(defun heks/db--environment (connection)
  "Return the environment CONNECTION adds to its process.

PostgreSQL is not asked for Kerberos unless the user set `PGGSSENCMODE': libpq
tries it first, a machine with a realm configured waits for a KDC that has
nothing to do with the database, and the error that comes back is about that."
  (let ((postgres (eq (plist-get connection :type) 'postgres)))
    (append
     (and postgres (not (getenv "PGGSSENCMODE")) (list "PGGSSENCMODE=disable"))
     (and postgres (heks/db--uri-password (plist-get connection :uri))
          (list (concat "PGPASSWORD=" (heks/db--uri-password (plist-get connection :uri)))))
     (and postgres (plist-get connection :read-only)
          (list (concat "PGOPTIONS="
                        (string-trim
                         (concat (or (getenv "PGOPTIONS") "")
                                 " -c default_transaction_read_only=on"))))))))

(defun heks/db--mongo-script (code limit)
  "Return CODE, with a cursor at its end turned into the array it holds.

`mongosh' prints twenty documents of a cursor and `it' for the rest; a
grid wants them all, up to LIMIT for a `find'."
  (let* ((case-fold-search nil)
         (body (string-trim (replace-regexp-in-string ";[ \t\n]*\\'" "" (string-trim code)))))
    (cond
     ((string-match-p "\\.\\(?:toArray\\|count\\|countDocuments\\|explain\\|next\\|forEach\\|itcount\\)(" body)
      body)
     ((string-match-p "\\`db\\.[^\n;]*\\.find(" body)
      (concat body
              (if (and limit (not (string-match-p "\\.limit(" body)))
                  (format ".limit(%d)" limit) "")
              ".toArray()"))
     ((string-match-p "\\`db\\.[^\n;]*\\.aggregate(" body) (concat body ".toArray()"))
     (t code))))

(defun heks/db-mongo-arguments (connection code)
  "Return the command that runs CODE, JavaScript, on CONNECTION."
  (append '("mongosh" "--quiet" "--json=relaxed")
          (let ((uri (or (plist-get connection :uri) (getenv "MONGODB_URI"))))
            (and uri (not (string-empty-p uri)) (list uri)))
          (list "--eval" (heks/db--mongo-script code heks/db-default-limit))))

;;
;; ====== Connections ======
;;

(defvar-local heks/db--choice nil
  "The name of the connection this buffer runs on, or nil for the default.")

(defvar heks/db--adhoc nil
  "Connections opened by hand -- a SQLite file -- as an alist like `heks/db-connections'.")

(defun heks/db--all-connections ()
  "Return the configured connections and the ones opened by hand."
  (append heks/db-connections heks/db--adhoc))

(defun heks/db--mongo-buffer-p ()
  "Return whether the current buffer is a script for MongoDB."
  (and (derived-mode-p 'js-mode 'js-ts-mode 'js-json-mode) t))

(defun heks/db--connection ()
  "Return the connection to use: the one chosen here, or the first of the buffer's kind."
  (let* ((chosen (and heks/db--choice (assoc heks/db--choice (heks/db--all-connections))))
         (mongo (heks/db--mongo-buffer-p))
         (entry (or chosen
                    (seq-find (lambda (entry)
                                (let ((type (plist-get (cdr entry) :type)))
                                  (if mongo (eq type 'mongo) (memq type '(postgres sqlite)))))
                              (heks/db--all-connections)))))
    (append (list :name (or (car entry) (if mongo "mongo" "postgres")))
            (cdr entry)
            (unless (plist-get (cdr entry) :type) (list :type (if mongo 'mongo 'postgres))))))

(defun heks/db-connect ()
  "Choose the connection this buffer's statements run on."
  (interactive)
  (unless (heks/db--all-connections)
    (user-error "No connections: set `heks/db-connections', or open a SQLite file"))
  (setq heks/db--choice
        (completing-read "Connection: " (mapcar #'car (heks/db--all-connections)) nil t))
  (force-mode-line-update)
  (message "Statements here run on %s" heks/db--choice))

(defun heks/db--open-sqlite (file)
  "Make the SQLite FILE a connection, the one this buffer runs on, and return its name."
  (let* ((file (expand-file-name file))
         (name (file-name-nondirectory file)))
    (setf (alist-get name heks/db--adhoc nil nil #'equal) (list :type 'sqlite :file file))
    (setq heks/db--choice name)
    name))

(defun heks/db-open-sqlite (file)
  "Open the SQLite database FILE: statements in this buffer run on it, and its tables are listed."
  (interactive (list (read-file-name "SQLite database: " nil nil nil nil)))
  (heks/db--open-sqlite file)
  (heks/db-schema))

(defun heks/db--connection-label ()
  "Return the connection this buffer uses, and how careful it is, as text."
  (let ((connection (heks/db--connection)))
    (format "%s (%s%s%s)" (plist-get connection :name) (plist-get connection :type)
            (if (plist-get connection :read-only) ", read-only" "")
            (if (plist-get connection :confirm) ", asks first" ""))))

;;
;; ====== History ======
;;

(defcustom heks/db-history-size 100
  "How many statements a project's history keeps."
  :type 'integer
  :group 'heks/db)

(defvar heks/db--history (make-hash-table :test #'equal)
  "Project directory to the statements run from it, newest first.  In memory only.")

(defun heks/db--project ()
  "Return the project the current buffer belongs to, as a directory name."
  (expand-file-name
   (or (ignore-errors (when-let* ((project (project-current))) (project-root project)))
       default-directory)))

(defun heks/db--entries ()
  "Return the statements this project ran, newest first."
  (gethash (heks/db--project) heks/db--history))

(defun heks/db--remember (connection code)
  "Remember CODE, run on CONNECTION, once: running it again moves it to the front."
  (let ((key (heks/db--project)))
    (puthash key
             (seq-take
              (cons (list :code code :connection connection :time (float-time))
                    (seq-remove (lambda (entry)
                                  (and (equal (plist-get entry :code) code)
                                       (equal (plist-get (plist-get entry :connection) :name)
                                              (plist-get connection :name))))
                                (gethash key heks/db--history)))
              heks/db-history-size)
             heks/db--history)))

;;
;; ====== The grid ======
;;

(defvar-local heks/db-result--header nil "The column names of the grid shown.")
(defvar-local heks/db-result--rows nil "The rows of the grid shown, as lists of text.")
(defvar-local heks/db-result--again nil "A function that runs the query again.")
(defvar-local heks/db-result--connection nil "The connection the grid came from.")
(defvar-local heks/db-result--kind nil
  "What the grid lists: `tables' or `collections' make its rows something to open.")
(defvar-local heks/db-result--all-entries nil
  "Every row of the grid, so that narrowing it by `/' can be undone.")

(defun heks/db--filter-entries (entries rows regexp)
  "Return the ENTRIES whose row in ROWS matches REGEXP anywhere; all when it is empty."
  (if (string-empty-p regexp)
      entries
    (let ((case-fold-search t))
      (seq-filter (lambda (entry)
                    (string-match-p regexp (mapconcat #'identity (nth (1- (car entry)) rows) "\t")))
                  entries))))

(defun heks/db-result-filter (regexp)
  "Narrow the grid to the rows that match REGEXP; an empty one shows them all."
  (interactive (list (read-regexp "Rows matching (empty for all): " "")))
  (setq tabulated-list-entries
        (heks/db--filter-entries heks/db-result--all-entries heks/db-result--rows regexp))
  (tabulated-list-print)
  (setq mode-name (format "DB %d of %d rows" (length tabulated-list-entries)
                          (length heks/db-result--rows)))
  (force-mode-line-update))

(defun heks/db--numeric-p (text)
  "Return whether TEXT is a number."
  (and (string-match-p "\\`-?[0-9]+\\(?:\\.[0-9]+\\)?\\(?:[eE][-+]?[0-9]+\\)?\\'" text) t))

(defun heks/db--numeric-column-p (rows index)
  "Return whether every filled cell of column INDEX in ROWS is a number."
  (let ((cells (seq-remove (lambda (cell) (or (string-empty-p cell) (equal cell heks/db-null-text)))
                           (mapcar (lambda (row) (or (nth index row) "")) rows))))
    (and cells (seq-every-p #'heks/db--numeric-p cells))))

(defun heks/db--cell-face (text)
  "Return the face a cell holding TEXT is drawn in, or nil for plain text."
  (cond ((equal text heks/db-null-text) 'shadow)
        ((member (downcase text) '("t" "f" "true" "false")) 'font-lock-keyword-face)
        ((heks/db--numeric-p text) 'font-lock-constant-face)
        ((string-match-p "\\`[0-9]\\{4\\}-[0-9][0-9]-[0-9][0-9]\\(?:[ T][0-9:.+Zz-]*\\)?\\'" text)
         'font-lock-type-face)
        ((string-match-p (concat "\\`[0-9a-fA-F]\\{8\\}-[0-9a-fA-F]\\{4\\}-[0-9a-fA-F]\\{4\\}-"
                                 "[0-9a-fA-F]\\{4\\}-[0-9a-fA-F]\\{12\\}\\'")
                         text)
         'shadow)
        ((string-match-p "\\`[{[]" text) 'font-lock-string-face)))

(defun heks/db--display (text)
  "Return TEXT as one line, cut to `heks/db-column-width', in the face its kind has."
  (let ((line (truncate-string-to-width (string-replace "\n" "↵" text)
                                        heks/db-column-width nil nil "…"))
        (face (heks/db--cell-face text)))
    (if face (propertize line 'face face) line)))

(defvar heks/db-result-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'heks/db-result-open)
    (define-key map "x" #'heks/db-result-record)
    (define-key map "i" #'heks/db-result-indexes)
    (define-key map "r" #'heks/db-result-sample)
    (define-key map "f" #'heks/db-result-fields)
    (define-key map "c" #'heks/db-chart)
    (define-key map "/" #'heks/db-result-filter)
    (define-key map "w" #'heks/db-result-copy-csv)
    (define-key map "W" #'heks/db-result-copy-org)
    (define-key map "E" #'heks/db-result-export)
    (define-key map "g" #'heks/db-result-again)
    (define-key map "q" #'quit-window)
    map)
  "Keys of a result grid, on top of `tabulated-list-mode''s (`S' sorts).")

(define-derived-mode heks/db-result-mode tabulated-list-mode "DB"
  "The answer to a query, as a grid.

\\{heks/db-result-mode-map}"
  (setq tabulated-list-padding 1))

(defun heks/db--show (title header rows connection again &optional elapsed kind)
  "Show HEADER and ROWS as a grid called TITLE, and return its buffer.

AGAIN is what `g' runs and KIND what the rows are, when they can be opened."
  (let ((buffer (get-buffer-create (format "*DB: %s*" title)))
        (columns (length header)))
    (with-current-buffer buffer
      (heks/db-result-mode)
      (setq heks/db-result--header header
            heks/db-result--rows rows
            heks/db-result--again again
            heks/db-result--connection connection
            heks/db-result--kind kind
            mode-name (format "DB %s%d row%s%s"
                              (if (plist-get connection :name) (concat (plist-get connection :name) " ") "")
                              (length rows) (if (= (length rows) 1) "" "s")
                              (if elapsed (format ", %.0f ms" (* 1000 elapsed)) ""))
            tabulated-list-format
            (vconcat
             (cl-loop
              for name in header for index from 0
              collect
              (let ((width (min heks/db-column-width
                                (apply #'max (string-width name)
                                       (mapcar (lambda (row)
                                                 (string-width (heks/db--display (or (nth index row) ""))))
                                               rows)))))
                (list name (max width 1)
                      (let ((index index))
                        (lambda (a b)
                          (let ((x (aref (cadr a) index)) (y (aref (cadr b) index)))
                            (if (and (heks/db--numeric-p x) (heks/db--numeric-p y))
                                (< (string-to-number x) (string-to-number y))
                              (string< x y)))))
                      :right-align (heks/db--numeric-column-p rows index))))
             )
            tabulated-list-entries
            (cl-loop for row in rows for number from 1
                     collect (list number
                                   (vconcat
                                    (mapcar #'heks/db--display
                                            (append row (make-list (max 0 (- columns (length row))) "")))))))
      (tabulated-list-init-header)
      (setq heks/db-result--all-entries tabulated-list-entries)
      (tabulated-list-print))
    (pop-to-buffer buffer)
    buffer))

(defun heks/db--row-at-point ()
  "Return the row of the grid at point as a list of text."
  (or (nth (1- (or (tabulated-list-get-id) 0)) heks/db-result--rows)
      (user-error "Point is not on a row")))

(defun heks/db-result-record ()
  "Show the row at point as a record: one line to a column."
  (interactive)
  (let ((row (heks/db--row-at-point)) (header heks/db-result--header))
    (with-current-buffer (get-buffer-create "*DB record*")
      (let ((inhibit-read-only t) (width (apply #'max (mapcar #'string-width header))))
        (erase-buffer)
        (cl-loop for name in header for cell in row
                 do (insert (propertize (string-pad name width) 'face 'font-lock-keyword-face)
                            "  " cell "\n"))
        (goto-char (point-min))
        (special-mode)
        (pop-to-buffer (current-buffer))))))

(defun heks/db-result-again ()
  "Run the query this grid shows once more."
  (interactive)
  (if heks/db-result--again (funcall heks/db-result--again)
    (user-error "This grid has nothing to run again")))

(defun heks/db-result-copy-csv ()
  "Copy the grid as CSV."
  (interactive)
  (kill-new (heks/db--csv-encode heks/db-result--header heks/db-result--rows))
  (message "Copied %d rows as CSV" (length heks/db-result--rows)))

(defun heks/db--org-table (header rows)
  "Return HEADER and ROWS as an Org table."
  (let ((line (lambda (row)
                (concat "| " (mapconcat (lambda (cell)
                                          (string-replace "\n" " " (string-replace "|" "\\vert{}" cell)))
                                        row " | ")
                        " |\n"))))
    (concat (funcall line header)
            "|" (mapconcat (lambda (_) "---") header "+") "|\n"
            (mapconcat line rows ""))))

(defun heks/db-result-copy-org ()
  "Copy the grid as an Org table."
  (interactive)
  (kill-new (heks/db--org-table heks/db-result--header heks/db-result--rows))
  (message "Copied %d rows as an Org table" (length heks/db-result--rows)))

(defun heks/db-result-export (file)
  "Write the grid to FILE as CSV."
  (interactive "FExport CSV to: ")
  (write-region (heks/db--csv-encode heks/db-result--header heks/db-result--rows)
                nil file nil 'silent)
  (message "Wrote %s" file))

;;
;; ====== Charts ======
;;

(defun heks/db-chart-text (header rows label value &optional width)
  "Return a bar chart of ROWS as text: column LABEL against column VALUE.

HEADER is unused beyond naming; WIDTH is the length of the longest bar.
A row whose value is not a number is left out."
  (ignore header)
  (let* ((width (or width 40))
         (points (delq nil (mapcar (lambda (row)
                                     (let ((text (or (nth value row) "")))
                                       (and (heks/db--numeric-p text)
                                            (list (or (nth label row) "") (string-to-number text) text))))
                                   rows)))
         (label-width (min 24 (apply #'max 1 (mapcar (lambda (point) (string-width (car point))) points))))
         (top (apply #'max 0 (mapcar #'cadr points))))
    (mapconcat
     (lambda (point)
       (format "%s │ %s %s\n"
               (string-pad (truncate-string-to-width (car point) label-width) label-width)
               (make-string (if (> top 0) (round (* width (/ (max 0 (cadr point)) (float top)))) 0) ?█)
               (nth 2 point)))
     points "")))

(defun heks/db-chart-svg (rows label value kind &optional width height)
  "Return an SVG of ROWS, column LABEL against VALUE, as a `bar' or `line' KIND."
  (require 'svg)
  (let* ((width (or width 720)) (height (or height 360))
         (left 60) (bottom 70) (top-margin 20)
         (points (seq-take
                  (delq nil (mapcar (lambda (row)
                                      (let ((text (or (nth value row) "")))
                                        (and (heks/db--numeric-p text)
                                             (cons (or (nth label row) "") (string-to-number text)))))
                                    rows))
                  60))
         (top (float (max 1e-9 (apply #'max 0 (mapcar #'cdr points)))))
         (count (max 1 (length points)))
         (slot (/ (float (- width left 10)) count))
         (plot (- height bottom top-margin))
         (ink (or (let ((color (face-foreground 'default nil t))) (and (stringp color) color)) "#888888"))
         (accent "#4c8bf5")
         (svg (svg-create width height))
         (x (lambda (index) (+ left (* slot (+ index 0.5)))))
         (y (lambda (amount) (- (+ top-margin plot) (* plot (/ (max 0 amount) top))))))
    (svg-line svg left top-margin left (+ top-margin plot) :stroke-color ink)
    (svg-line svg left (+ top-margin plot) (- width 10) (+ top-margin plot) :stroke-color ink)
    (svg-text svg (number-to-string top) :x 4 :y (+ top-margin 10) :font-size 11 :fill ink)
    (svg-text svg "0" :x 44 :y (+ top-margin plot) :font-size 11 :fill ink)
    (if (equal kind "line")
        (progn
          (svg-polyline svg (cl-loop for point in points for index from 0
                                     collect (cons (funcall x index) (funcall y (cdr point))))
                        :stroke-color accent :fill "none" :stroke-width 2)
          (cl-loop for point in points for index from 0
                   do (svg-circle svg (funcall x index) (funcall y (cdr point)) 3 :fill accent)))
      (cl-loop for point in points for index from 0
               do (svg-rectangle svg (+ left (* slot index) (* slot 0.1)) (funcall y (cdr point))
                                 (* slot 0.8) (- (+ top-margin plot) (funcall y (cdr point)))
                                 :fill accent)))
    (cl-loop for point in points for index from 0
             do (svg-text svg (truncate-string-to-width (car point) 12 nil nil "…")
                          :x (funcall x index) :y (+ top-margin plot 14) :font-size 10 :fill ink
                          :transform (format "rotate(40 %f %f)" (funcall x index) (+ top-margin plot 14))))
    svg))

(defun heks/db-chart ()
  "Chart two columns of the grid: a label and a number, as bars or a line."
  (interactive)
  (let* ((header heks/db-result--header) (rows heks/db-result--rows)
         (numeric (seq-filter (lambda (index) (heks/db--numeric-column-p rows index))
                              (number-sequence 0 (1- (length header)))))
         (_ (unless numeric (user-error "No column of this grid holds numbers")))
         (label (cl-position
                 (completing-read "Label column: " header nil t
                                  (or (nth (or (seq-find (lambda (index) (not (memq index numeric)))
                                                         (number-sequence 0 (1- (length header))))
                                               0)
                                           header)))
                 header :test #'equal))
         (value (cl-position
                 (completing-read "Value column: " (mapcar (lambda (index) (nth index header)) numeric)
                                  nil t (nth (car numeric) header))
                 header :test #'equal))
         (kind (completing-read "Chart: " '("bar" "line") nil t nil nil "bar"))
         (title (format "%s by %s" (nth value header) (nth label header))))
    (with-current-buffer (get-buffer-create "*DB chart*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert title "\n\n")
        (if (display-graphic-p)
            (insert-image (svg-image (heks/db-chart-svg rows label value kind)))
          (insert (heks/db-chart-text header rows label value)))
        (goto-char (point-min))
        (special-mode))
      (pop-to-buffer (current-buffer)))))

;;
;; ====== Schema ======
;;

(defconst heks/db--tables-sql
  "SELECT n.nspname AS schema, c.relname AS name,
       CASE c.relkind WHEN 'r' THEN 'table' WHEN 'v' THEN 'view'
            WHEN 'm' THEN 'matview' WHEN 'p' THEN 'partitioned' END AS kind,
       CASE WHEN c.reltuples < 0 THEN NULL ELSE c.reltuples::bigint END AS est_rows,
       pg_size_pretty(pg_total_relation_size(c.oid)) AS size
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'v', 'm', 'p')
  AND n.nspname NOT IN ('pg_catalog', 'information_schema')
  AND n.nspname !~ '^pg_toast'
ORDER BY 1, 2"
  "The tables, views and their size.")

(defconst heks/db--foreign-keys-sql
  "SELECT conrelid::regclass::text AS child, confrelid::regclass::text AS parent, conname
FROM pg_constraint WHERE contype = 'f' ORDER BY 1, 2"
  "The foreign keys, for the diagram.")

(defconst heks/db--names-sql
  "SELECT table_schema, table_name, column_name FROM information_schema.columns
WHERE table_schema NOT IN ('pg_catalog', 'information_schema')
ORDER BY 1, 2, ordinal_position"
  "Every column, for completion.")

(defun heks/db--columns-sql (schema table)
  "Return the query for the columns of TABLE in SCHEMA, with their keys."
  (format "SELECT a.attnum AS \"#\", a.attname AS \"column\",
       format_type(a.atttypid, a.atttypmod) AS type,
       CASE WHEN a.attnotnull THEN 'NOT NULL' ELSE '' END AS nullable,
       coalesce(pg_get_expr(d.adbin, d.adrelid), '') AS \"default\",
       coalesce((SELECT string_agg(CASE con.contype WHEN 'p' THEN 'PK'
                    WHEN 'f' THEN 'FK -> ' || con.confrelid::regclass::text
                    WHEN 'u' THEN 'UNIQUE' END, ', ')
                 FROM pg_constraint con
                 WHERE con.conrelid = a.attrelid AND a.attnum = ANY (con.conkey)), '') AS keys
FROM pg_attribute a
LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
WHERE a.attrelid = %s::regclass AND a.attnum > 0 AND NOT a.attisdropped
ORDER BY a.attnum"
          (heks/db--sql-literal (format "%s.%s" (heks/db--sql-ident schema) (heks/db--sql-ident table)))))

(defun heks/db--indexes-sql (schema table)
  "Return the query for the indexes of TABLE in SCHEMA."
  (format "SELECT indexname AS index, indexdef AS definition FROM pg_indexes
WHERE schemaname = %s AND tablename = %s ORDER BY 1"
          (heks/db--sql-literal schema) (heks/db--sql-literal table)))

(defconst heks/db--sqlite-tables-sql
  "SELECT 'main' AS schema, name, type AS kind FROM sqlite_master
WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%' ORDER BY name"
  "SQLite's tables and views, in the shape the PostgreSQL query answers in.")

(defconst heks/db--sqlite-names-sql
  "SELECT 'main', m.name, p.name FROM sqlite_master m, pragma_table_info(m.name) p
WHERE m.type IN ('table', 'view') AND m.name NOT LIKE 'sqlite_%' ORDER BY m.name, p.cid"
  "Every column of SQLite, for completion.")

(defconst heks/db--sqlite-foreign-keys-sql
  "SELECT m.name AS child, p.\"table\" AS parent, 'fk_' || m.name || '_' || p.\"from\" AS name
FROM sqlite_master m, pragma_foreign_key_list(m.name) p WHERE m.type = 'table' ORDER BY 1, 2"
  "SQLite's foreign keys, for the diagram.")

(defun heks/db--sqlite-columns-sql (table)
  "Return the query for the columns of TABLE in SQLite."
  (format "SELECT cid AS \"#\", name AS \"column\", type,
       CASE WHEN \"notnull\" THEN 'NOT NULL' ELSE '' END AS nullable,
       coalesce(dflt_value, '') AS \"default\",
       CASE WHEN pk > 0 THEN 'PK' ELSE '' END AS keys
FROM pragma_table_info(%s) ORDER BY cid"
          (heks/db--sql-literal table)))

(defun heks/db--sqlite-indexes-sql (table)
  "Return the query for the indexes of TABLE in SQLite."
  (format "SELECT name AS \"index\", coalesce(sql, '(automatic)') AS definition FROM sqlite_master
WHERE type = 'index' AND tbl_name = %s ORDER BY 1"
          (heks/db--sql-literal table)))

(defun heks/db--sql-for (connection what &optional schema table)
  "Return the query that answers WHAT -- `tables', `columns', `indexes', `names'
or `foreign-keys' -- on CONNECTION, for TABLE of SCHEMA."
  (if (eq (plist-get connection :type) 'sqlite)
      (pcase what
        ('tables heks/db--sqlite-tables-sql)
        ('names heks/db--sqlite-names-sql)
        ('foreign-keys heks/db--sqlite-foreign-keys-sql)
        ('columns (heks/db--sqlite-columns-sql table))
        ('indexes (heks/db--sqlite-indexes-sql table)))
    (pcase what
      ('tables heks/db--tables-sql)
      ('names heks/db--names-sql)
      ('foreign-keys heks/db--foreign-keys-sql)
      ('columns (heks/db--columns-sql schema table))
      ('indexes (heks/db--indexes-sql schema table)))))

(defconst heks/db--collections-code
  "const out = []; for (const n of db.getCollectionNames()) out.push({collection: n, documents: db.getCollection(n).estimatedDocumentCount()}); out"
  "The collections and how many documents each has.")

(defun heks/db--collection (name)
  "Return the JavaScript that names the collection NAME."
  (format "db.getCollection(%s)" (json-encode name)))

(defvar heks/db--caches nil
  "Alist of connection name to a table of table name to its column names.")

(defun heks/db--cache (&optional connection)
  "Return the schema cache of CONNECTION, defaulting to this buffer's."
  (cdr (assoc (plist-get (or connection (heks/db--connection)) :name) heks/db--caches)))

(defun heks/db--names (cache)
  "Return every table and column name in CACHE, sorted, without repeats."
  (let ((names nil))
    (maphash (lambda (table columns) (push table names) (dolist (column columns) (push column names)))
             cache)
    (sort (delete-dups names) #'string<)))

(defun heks/db--columns-of (table cache)
  "Return the columns of TABLE in CACHE, in the order the table has them."
  (gethash table cache))

(defun heks/db--alias-table (alias statement)
  "Return the table ALIAS stands for in STATEMENT, or nil."
  (let ((case-fold-search t))
    (when (string-match
           (format "\\b\\(?:from\\|join\\)[ \t\n]+\\([A-Za-z0-9_.\"]+\\)\\(?:[ \t\n]+as\\)?[ \t\n]+%s\\b"
                   (regexp-quote alias))
           statement)
      (match-string 1 statement))))

(defun heks/db-refresh-schema ()
  "Read the table and column names of this buffer's database, for completion."
  (interactive)
  (let ((connection (heks/db--connection)))
    (when (eq (plist-get connection :type) 'mongo)
      (user-error "Completion reads a SQL schema"))
    (heks/db--query
     connection (heks/db--sql-for connection 'names)
     (lambda (header rows _elapsed)
       (ignore header)
       (let ((cache (make-hash-table :test #'equal)))
         (dolist (row rows)
           (let ((table (if (member (nth 0 row) '("public" "main"))
                            (heks/db--sql-ident (nth 1 row))
                          (format "%s.%s" (heks/db--sql-ident (nth 0 row))
                                  (heks/db--sql-ident (nth 1 row))))))
             (puthash table (append (gethash table cache) (list (heks/db--sql-ident (nth 2 row)))) cache)))
         (setf (alist-get (plist-get connection :name) heks/db--caches nil nil #'equal) cache)
         (message "Schema read: %d tables" (hash-table-count cache)))))))

(defun heks/db-completion-at-point ()
  "Complete table and column names, the columns after `alias.', and `schema.table'."
  (when-let* ((cache (heks/db--cache)))
    (let* ((end (point))
           (start (save-excursion (skip-chars-backward "[:alnum:]_") (point)))
           (qualifier-start nil)
           (qualifier (save-excursion
                        (goto-char start)
                        (when (eq (char-before) ?.)
                          (backward-char)
                          (let ((stop (point)))
                            (skip-chars-backward "[:alnum:]_")
                            (setq qualifier-start (point))
                            (buffer-substring-no-properties (point) stop)))))
           (table (and qualifier
                       (or (and (gethash qualifier cache) qualifier)
                           (heks/db--alias-table qualifier (heks/db-statement-at-point))))))
      (cond
       (table (list start end (heks/db--columns-of table cache) :exclusive 'no))
       ;; `sales.o': `sales' is no table and no alias, so it is a schema, and the
       ;; names to offer are the whole `sales.orders'.
       (qualifier (list qualifier-start end (heks/db--names cache) :exclusive 'no))
       (t (list start end (heks/db--names cache) :exclusive 'no))))))

(defconst heks/db--sql-font-lock
  '(("::\\([A-Za-z_][A-Za-z0-9_]*\\)" 1 font-lock-type-face t)
    ("\\$[0-9]+" 0 font-lock-variable-name-face t)
    ("->>?\\|#>>?\\|@>\\|<@" 0 font-lock-builtin-face t)
    ("\\_<\\(?:ilike\\|returning\\|lateral\\|on conflict\\|do nothing\\|do update\\|jsonb?\\|uuid\\|timestamptz\\|bigserial\\|serial\\|pragma\\|without rowid\\|autoincrement\\)\\_>"
     0 font-lock-keyword-face t))
  "What PostgreSQL and SQLite write that `sql-mode' does not colour: casts,
parameters, JSON operators and the keywords of their own.")

(defconst heks/db--mongo-font-lock
  '(("\\$[A-Za-z]+" 0 font-lock-builtin-face t)
    ("\\_<\\(?:ObjectId\\|ISODate\\|NumberLong\\|NumberInt\\|NumberDecimal\\|UUID\\|Timestamp\\|BinData\\|MinKey\\|MaxKey\\)\\_>"
     0 font-lock-type-face t)
    ("\\.\\(drop\\|dropDatabase\\|dropIndex\\|deleteMany\\|deleteOne\\|remove\\)(" 1 'warning t)
    ("\\.\\(find\\|findOne\\|aggregate\\|insertOne\\|insertMany\\|updateOne\\|updateMany\\|replaceOne\\|countDocuments\\|estimatedDocumentCount\\|distinct\\|createIndex\\|getIndexes\\|bulkWrite\\)("
     1 font-lock-function-name-face t)
    ("\\_<db\\_>" 0 font-lock-keyword-face t))
  "What a mongosh script has that JavaScript's mode does not colour: the
operators, the BSON constructors, the calls, and the ones that destroy.")

(defun heks/db-setup ()
  "Complete from the schema, and colour what PostgreSQL and SQLite add, in this SQL buffer."
  (add-hook 'completion-at-point-functions #'heks/db-completion-at-point nil t)
  (font-lock-add-keywords nil heks/db--sql-font-lock))

(defun heks/db-mongo-setup ()
  "Colour the mongosh script in this buffer, when its file is one."
  (when (and buffer-file-name (string-match-p "\\.mongo\\(?:sh\\)?\\'" buffer-file-name))
    (font-lock-add-keywords nil heks/db--mongo-font-lock)))

;;
;; ====== Running a statement ======
;;

(defun heks/db--title (code)
  "Return a line to call CODE by: the comment it begins with, else its own text.

`-- the one I want' above a statement names its grid and its history entry."
  (let* ((text (string-trim code))
         (named (and (string-match "\\`\\(?:--[ \t]*\\([^\n]*\\)\\|/\\*[ \t]*\\([^*]*?\\)[ \t]*\\*/\\)" text)
                     (string-trim (or (match-string 1 text) (match-string 2 text) "")))))
    (truncate-string-to-width
     (if (and named (not (string-empty-p named)))
         named
       (replace-regexp-in-string "[ \t\n]+" " " (heks/db--strip-leading-comments text)))
     40 nil nil "…")))

(defun heks/db--clean-error (output)
  "Return the error text OUTPUT without the `psql:<stdin>:N:' that prefixes each line."
  (string-trim (replace-regexp-in-string "^psql:[^\n]*?:[0-9]+: " "" output)))

(defun heks/db--json-field (text field)
  "Return the string the first `\"FIELD\": \"...\"' in TEXT holds, or nil."
  (when (string-match (format "\"%s\": *\"\\(\\(?:[^\"\\\\]\\|\\\\.\\)*\\)\"" field) text)
    (ignore-errors (json-parse-string (concat "\"" (match-string 1 text) "\"")))))

(defun heks/db--mongo-error (text)
  "Return the one line a mongosh error in TEXT says, or nil when TEXT is not one.

With `--json' mongosh prints an error as a large JSON object -- the cluster
time, the signature, the stack -- and what went wrong is `errmsg', or `message'."
  (and (string-prefix-p "{" text)
       (or (heks/db--json-field text "errmsg")
           (let ((message (heks/db--json-field text "message"))
                 (name (heks/db--json-field text "name")))
             (and message (if name (format "%s: %s" name message) message))))))

(defun heks/db--error-summary (output)
  "Return the line of OUTPUT that says what went wrong.

For PostgreSQL that is its ERROR or FATAL, for mongosh its message, else the first line."
  (let* ((clean (heks/db--clean-error output))
         (lines (split-string clean "\n" t))
         (case-fold-search nil))
    (string-trim
     (or (heks/db--mongo-error clean)
         (seq-some (lambda (line)
                     (and (string-match "\\(?:ERROR\\|FATAL\\):.*" line) (match-string 0 line)))
                   lines)
         (car lines) ""))))

(defun heks/db--show-error (output)
  "Show OUTPUT, what a program said when it failed, and its summary in the echo area."
  (with-current-buffer (get-buffer-create "*DB error*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (let ((clean (heks/db--clean-error output))
            (summary (heks/db--error-summary output)))
        ;; the line that says it first, when the text is a page of JSON
        (unless (string-prefix-p summary clean) (insert summary "\n\n"))
        (insert clean "\n"))
      (goto-char (point-min))
      (special-mode))
    (display-buffer (current-buffer)))
  (message "%s" (heks/db--error-summary output)))

(defun heks/db--split-tag (rows)
  "Return ROWS without the command tag psql prints after returned rows, and that tag.

`INSERT ... RETURNING *' answers its rows and then `INSERT 0 1'; the tag is
not data."
  (let ((last (car (last rows))))
    (if (and last (null (cdr last))
             (string-match-p "\\`\\(?:INSERT 0\\|UPDATE\\|DELETE\\|MERGE\\|COPY\\|SELECT\\) [0-9]+\\'"
                             (car last)))
        (list (butlast rows) (car last))
      (list rows nil))))

(defun heks/db--query (connection code callback &optional unlimited)
  "Run CODE on CONNECTION and call CALLBACK with HEADER, ROWS and ELAPSED.

A SELECT is wrapped to return at most `heks/db-default-limit' rows.  When the
wrapped statement fails it is run again as written, so that the error says what
was typed and a statement the wrapper does not suit still runs.  An error is shown
in a buffer and CALLBACK is not called."
  (let* ((type (plist-get connection :type))
         (limited (and (memq type '(postgres sqlite))
                       (heks/db-limited code (and (not unlimited) heks/db-default-limit))))
         (argv (pcase type
                 ('mongo (heks/db-mongo-arguments connection code))
                 ('sqlite (heks/db-sqlite-arguments connection))
                 (_ (heks/db-psql-arguments connection))))
         (environment (heks/db--environment connection)))
    (when (and (plist-get connection :confirm)
               (not (y-or-n-p (format "Run on %s? " (plist-get connection :name)))))
      (user-error "Not run"))
    (when (and (heks/db-dangerous-p code type)
               (not (yes-or-no-p "This destroys data without a condition.  Run it? ")))
      (user-error "Not run"))
    (cl-labels
        ((run (input wrapped)
           (heks/db--spawn
            argv environment input
            (lambda (result)
              (let ((output (plist-get result :output)))
                (cond
                 ((not (zerop (plist-get result :status)))
                  (if wrapped (run code nil) (heks/db--show-error output)))
                 ((eq type 'mongo)
                  (let ((grid (heks/db-documents-grid output)))
                    (funcall callback (car grid) (cdr grid) (plist-get result :elapsed))))
                 (t
                  (let* ((rows (heks/db-parse-csv output))
                         (split (heks/db--split-tag (cdr rows))))
                    (when (cadr split) (message "%s" (cadr split)))
                    (funcall callback (car rows) (car split) (plist-get result :elapsed))))))))))
      (run limited (and limited (not (equal limited code)))))))

(defun heks/db--run-and-show (connection code title &optional kind unlimited)
  "Run CODE on CONNECTION and show the answer as a grid called TITLE."
  (let ((again (lambda () (heks/db--run-and-show connection code title kind unlimited))))
    (heks/db--query
     connection code
     (lambda (header rows elapsed)
       (cond
        ;; a statement that answers nothing: sqlite3 prints no header for it
        ((and (null rows) (null header))
         (message "%s  (%.0f ms)"
                  (if (string-match-p "\\`[ \t\n]*\\(?:select\\|with\\|pragma\\)\\b" (downcase code))
                      "No rows" "Done")
                  (* 1000 elapsed))
         (when (string-match-p "\\`[ \t\n]*\\(?:create\\|alter\\|drop\\)\\b" (downcase code))
           (heks/db-refresh-schema)))
        ((and (null rows) (eq (plist-get connection :type) 'postgres)
              (= (length header) 1) (string-match-p "\\`[A-Z][A-Z ]*[0-9 ]*\\'" (car header)))
         (message "%s  (%.0f ms)" (car header) (* 1000 elapsed))
         (when (string-match-p "\\`\\(?:CREATE\\|ALTER\\|DROP\\)" (car header))
           (heks/db-refresh-schema)))
        (t (heks/db--show title header rows connection again elapsed kind))))
     unlimited)))

(defun heks/db-run (&optional unlimited)
  "Run the statement at point -- or the region -- and show the answer as a grid.

With a prefix argument UNLIMITED a SELECT is run without the row limit."
  (interactive "P")
  (let ((code (heks/db-statement-at-point))
        (connection (heks/db--connection)))
    (when (string-empty-p code) (user-error "There is nothing to run here"))
    (heks/db--remember connection code)
    (heks/db--run-and-show connection (heks/db--script (plist-get connection :type) code)
                           (heks/db--title code) nil (and unlimited t))))

(defun heks/db-history (&optional insert)
  "Run a statement of this project's history again; with INSERT, put it in the buffer."
  (interactive "P")
  (let* ((entries (or (heks/db--entries) (user-error "Nothing has been run from this project yet")))
         (labels (mapcar (lambda (entry)
                           (cons (format "%s  %-8s %s" (format-time-string "%H:%M:%S" (plist-get entry :time))
                                         (plist-get (plist-get entry :connection) :name)
                                         (heks/db--title (plist-get entry :code)))
                                 entry))
                         entries))
         (choice (completing-read
                  "Statement: "
                  (lambda (string predicate action)
                    (if (eq action 'metadata)
                        '(metadata (display-sort-function . identity))
                      (complete-with-action action (mapcar #'car labels) string predicate)))
                  nil t))
         (entry (cdr (assoc choice labels))))
    (if insert
        (insert (plist-get entry :code) "\n")
      (heks/db--run-and-show (plist-get entry :connection) (plist-get entry :code)
                             (heks/db--title (plist-get entry :code))))))

(defun heks/db--split-name (name &optional default-schema)
  "Return NAME, `table' or `schema.table', as (SCHEMA . TABLE).

A name alone is in DEFAULT-SCHEMA, which is `public'."
  (let ((parts (mapcar (lambda (part) (string-trim part "\"" "\""))
                       (split-string name "\\." t))))
    (if (cdr parts) (cons (car parts) (cadr parts)) (cons (or default-schema "public") (car parts)))))

(defun heks/db--identifier-at-point ()
  "Return the table name written at point, with its schema when it has one."
  (buffer-substring-no-properties
   (save-excursion (skip-chars-backward "[:alnum:]_.\"") (point))
   (save-excursion (skip-chars-forward "[:alnum:]_.\"") (point))))

(defconst heks/db--fields-code
  "const docs = db.getCollection(NAME).aggregate([{$sample: {size: 200}}]).toArray();
const stats = {};
const kind = (v) => v === null ? 'null' : Array.isArray(v) ? 'array' : v instanceof Date ? 'date' : (v && v._bsontype) ? String(v._bsontype).toLowerCase() : typeof v;
const plain = (v) => v !== null && typeof v === 'object' && !Array.isArray(v) && !v._bsontype && !(v instanceof Date);
const walk = (o, p) => { for (const k of Object.keys(o)) { const v = o[k]; const path = p ? p + '.' + k : k;
  if (plain(v)) { walk(v, path); } else { const s = stats[path] || (stats[path] = {n: 0, types: [], example: ''});
    s.n++; const t = kind(v); if (s.types.indexOf(t) < 0) s.types.push(t);
    if (s.example === '') s.example = (Array.isArray(v) || (typeof v === 'object' && v !== null && v._bsontype === undefined)) ? JSON.stringify(v).slice(0, 60) : String(v).slice(0, 60); } } };
for (const d of docs) walk(d, '');
Object.keys(stats).map((f) => ({field: f, present: Math.round(100 * stats[f].n / docs.length) + '%', types: stats[f].types.join('|'), example: stats[f].example}))"
  "The mongosh script that surveys a sample of a collection: each field, in how many
documents it is, of what types, and one value.  NAME is replaced by the collection.")

(defconst heks/db--indexes-code
  "db.getCollection(NAME).getIndexes().map(i => ({name: i.name, keys: JSON.stringify(i.key), unique: !!i.unique, sparse: !!i.sparse, ttl_seconds: i.expireAfterSeconds}))"
  "The mongosh script that lists a collection's indexes as one tidy row each.")

(defun heks/db--for-collection (code collection)
  "Return the script CODE with NAME replaced by the collection called COLLECTION."
  (string-replace "NAME" (json-encode collection) code))

(defun heks/db--show-fields (connection collection)
  "Show the fields a sample of COLLECTION has on CONNECTION: how often, of what type."
  (heks/db--query
   connection (heks/db--for-collection heks/db--fields-code collection)
   (lambda (header rows elapsed)
     (if (null rows)
         (message "%s has no documents to survey" collection)
       (heks/db--show (format "%s fields" collection) header rows connection nil elapsed)))))

(defun heks/db-describe (name)
  "Show the columns of the table NAME -- the one at point -- or the fields of a collection."
  (interactive
   (list (let ((at (heks/db--identifier-at-point)))
           (read-string "Describe: " (and (not (string-empty-p at)) at)))))
  (let ((connection (heks/db--connection)))
    (if (eq (plist-get connection :type) 'mongo)
        (heks/db--show-fields connection name)
      (let ((target (heks/db--split-name
                     name (if (eq (plist-get connection :type) 'sqlite) "main" "public"))))
        (heks/db--run-and-show connection (heks/db--sql-for connection 'columns (car target) (cdr target))
                               name nil t)))))

(defun heks/db-schema ()
  "List the tables of the database, or the collections: open one with RET."
  (interactive)
  (let ((connection (heks/db--connection)))
    (if (eq (plist-get connection :type) 'mongo)
        (heks/db--run-and-show connection heks/db--collections-code "collections" 'collections)
      (heks/db--run-and-show connection (heks/db--sql-for connection 'tables) "tables" 'tables t))))

(defun heks/db--target ()
  "Return the schema and name, or the collection, of the row at point."
  (let ((row (heks/db--row-at-point)))
    (pcase heks/db-result--kind
      ('tables (cons (nth 0 row) (nth 1 row)))
      ('collections (cons nil (nth 0 row)))
      (_ (user-error "This grid does not list tables or collections")))))

(defun heks/db-result-open ()
  "Open the table at point as its columns, a collection as a sample, or a row as a record."
  (interactive)
  (if (null heks/db-result--kind)
      (heks/db-result-record)
    (let ((target (heks/db--target)) (connection heks/db-result--connection))
      (if (eq heks/db-result--kind 'tables)
          (heks/db--run-and-show connection (heks/db--sql-for connection 'columns (car target) (cdr target))
                                 (format "%s.%s" (car target) (cdr target)) nil t)
        (heks/db-result-sample)))))

(defun heks/db-result-sample ()
  "Show a hundred rows, or documents, of the table or collection at point."
  (interactive)
  (let ((target (heks/db--target)) (connection heks/db-result--connection))
    (if (eq heks/db-result--kind 'tables)
        (heks/db--run-and-show
         connection (format "SELECT * FROM %s.%s LIMIT 100" (heks/db--sql-ident (car target))
                            (heks/db--sql-ident (cdr target)))
         (format "%s rows" (cdr target)) nil t)
      (heks/db--run-and-show connection (format "%s.find().limit(100)" (heks/db--collection (cdr target)))
                             (format "%s documents" (cdr target)) nil t))))

(defun heks/db-result-indexes ()
  "Show the indexes of the table or collection at point."
  (interactive)
  (let ((target (heks/db--target)) (connection heks/db-result--connection))
    (if (eq heks/db-result--kind 'tables)
        (heks/db--run-and-show connection (heks/db--sql-for connection 'indexes (car target) (cdr target))
                               (format "%s indexes" (cdr target)) nil t)
      (heks/db--run-and-show connection (heks/db--for-collection heks/db--indexes-code (cdr target))
                             (format "%s indexes" (cdr target)) nil t))))

(defun heks/db-result-fields ()
  "Show the fields a sample of the collection at point has, and how often."
  (interactive)
  (unless (eq heks/db-result--kind 'collections)
    (user-error "Fields are read from a collection"))
  (let* ((target (heks/db--target)) (connection heks/db-result--connection))
    (heks/db--show-fields connection (cdr target))))

(defun heks/db-er-mermaid (rows)
  "Return an entity-relationship diagram in Mermaid for ROWS of child, parent, name."
  (let ((entity (lambda (name) (replace-regexp-in-string "[^A-Za-z0-9_]" "_" name))))
    (concat "erDiagram\n"
            (mapconcat (lambda (row)
                         (format "    %s ||--o{ %s : %s\n" (funcall entity (nth 1 row))
                                 (funcall entity (nth 0 row)) (funcall entity (nth 2 row))))
                       rows ""))))

(defun heks/db-er-diagram ()
  "Draw the foreign keys of the database as a Mermaid diagram."
  (interactive)
  (let ((connection (heks/db--connection)))
    (when (eq (plist-get connection :type) 'mongo)
      (user-error "Relations are read from a SQL schema"))
    (heks/db--query
     connection (heks/db--sql-for connection 'foreign-keys)
     (lambda (_header rows _elapsed)
       (with-current-buffer (get-buffer-create "*DB relations*")
         (erase-buffer)
         (insert (heks/db-er-mermaid rows))
         (when (fboundp 'mermaid-mode) (mermaid-mode))
         (goto-char (point-min))
         (pop-to-buffer (current-buffer)))) t)))

(defun heks/db-table-select ()
  "Insert a SELECT of a table the database has, chosen by completion."
  (interactive)
  (let ((cache (or (heks/db--cache)
                   (progn (heks/db-refresh-schema)
                          (user-error "Reading the schema; try again in a moment")))))
    (insert (format "SELECT * FROM %s LIMIT 100;"
                    (completing-read "Table: " (hash-table-keys cache) nil t)))))

;;
;; ====== EXPLAIN ======
;;

(defvar heks/db-plan-mode-map (make-sparse-keymap) "Keys of a query plan.")

(define-derived-mode heks/db-plan-mode special-mode "DB-Plan"
  "A query plan, with what costs time marked."
  (font-lock-add-keywords
   nil '(("Seq Scan" 0 'warning prepend)
         ("Rows Removed by Filter: [0-9]+" 0 'warning prepend)
         ("\\(?:Index\\(?: Only\\)? Scan\\|Bitmap Heap Scan\\)" 0 'success prepend)
         ("actual time=[0-9.]+\\.\\.\\([0-9.]+\\)" 1 'bold prepend)
         ("\\(?:Planning\\|Execution\\) Time: [0-9.]+ ms" 0 'bold prepend)
         ;; SQLite's: a SCAN reads the whole table, a SEARCH uses an index.
         ("\\_<SCAN\\_>\\|USE TEMP B-TREE" 0 'warning prepend)
         ("\\_<SEARCH\\_>" 0 'success prepend)
         ("USING \\(?:COVERING \\)?\\(?:INTEGER PRIMARY KEY\\|INDEX [^ ]+\\)" 0 'bold prepend))))

(defun heks/db-explain ()
  "Show the plan of the statement at point; a PostgreSQL SELECT is run for real timings."
  (interactive)
  (let* ((code (string-trim-right (heks/db-statement-at-point) ";"))
         (connection (heks/db--connection))
         (type (plist-get connection :type))
         (select (string-match-p "\\`\\(?:select\\|with\\)\\b" (downcase code))))
    (when (eq type 'mongo)
      (user-error "Add .explain() to the query, and run it"))
    (heks/db--query
     connection
     (cond ((eq type 'sqlite) (concat "EXPLAIN QUERY PLAN " code))
           (select (concat "EXPLAIN (ANALYZE, BUFFERS) " code))
           (t (concat "EXPLAIN " code)))
     (lambda (header rows elapsed)
       (with-current-buffer (get-buffer-create "*DB plan*")
         (let ((inhibit-read-only t))
           (erase-buffer)
           (heks/db-plan-mode)
           ;; SQLite prints its plan as a tree of text, one line to a row.
           (insert (mapconcat (lambda (row) (mapconcat #'identity row ","))
                              (if (eq type 'sqlite) (cons header rows) rows) "\n")
                   "\n")
           (goto-char (point-min))
           (font-lock-ensure))
         (pop-to-buffer (current-buffer))
         (message "Plan read in %.0f ms" (* 1000 elapsed))))
     t)))

(defun heks/db-run-script (&optional unlimited)
  "Run the region, or the whole buffer, as one script; the grid answers for its last statement.

With a prefix argument UNLIMITED a lone SELECT is run without the row limit."
  (interactive "P")
  (let* ((connection (heks/db--connection))
         (text (string-trim (if (use-region-p)
                                (buffer-substring-no-properties (region-beginning) (region-end))
                              (buffer-substring-no-properties (point-min) (point-max))))))
    (when (string-empty-p text) (user-error "There is nothing to run here"))
    (heks/db--remember connection text)
    (heks/db--run-and-show connection (heks/db--script (plist-get connection :type) text)
                           (concat "script " (heks/db--title text)) nil (and unlimited t))))

(defun heks/db-sqlite-shell ()
  "Open `sqlite3' on this buffer's SQLite database, or on a file chosen."
  (interactive)
  (let* ((connection (heks/db--connection))
         (file (if (eq (plist-get connection :type) 'sqlite)
                   (plist-get connection :file)
                 (read-file-name "SQLite database: "))))
    (unless (executable-find "sqlite3")
      (user-error "Cannot find the `sqlite3' executable in `exec-path'"))
    (heks/run-in-terminal "sqlite3" "sqlite3" (expand-file-name file))))

;;
;; ====== Keys ======
;;

(add-hook 'sql-mode-hook #'heks/db-setup)
(add-hook 'js-mode-hook #'heks/db-mongo-setup)

;; The menu is what makes the commands discoverable: one key, and every
;; other one is on the screen with its name.  It is defined once transient
;; is there, as the Kubernetes one is.
;; `transient-define-prefix' is a macro the byte-compiler needs `transient'
;; for; the interpreter expands it when `transient' loads.  `eval-when-compile'
;; is `progn' in interpreted code, which is how the modules are read, so
;; requiring it there loaded Emacs' own copy ahead of Elpaca's activation
;; ("transient loaded before Elpaca activation").
(when (bound-and-true-p byte-compile-current-file)
  (require 'transient nil t))
(with-eval-after-load 'transient
  (transient-define-prefix heks/db-menu ()
    "Query PostgreSQL, SQLite and MongoDB from the buffer."
    [:description (lambda () (format "Database — %s" (heks/db--connection-label)))
     ["Query"
      ("r" "Run the statement at point" heks/db-run)
      ("b" "Run the buffer or region as a script" heks/db-run-script)
      ("e" "Explain it" heks/db-explain)
      ("h" "History" heks/db-history)]
     ["Connection"
      ("c" "Choose one" heks/db-connect)
      ("o" "Open a SQLite file" heks/db-open-sqlite)]
     ["Schema"
      ("s" "Tables or collections" heks/db-schema)
      ("d" "Describe the table at point" heks/db-describe)
      ("t" "SELECT from a table" heks/db-table-select)
      ("E" "Relations as a diagram" heks/db-er-diagram)
      ("R" "Read the schema again" heks/db-refresh-schema)]
     ["Shell"
      ("p" "psql" heks/sql-postgres)
      ("l" "sqlite3" heks/db-sqlite-shell)
      ("m" "mongosh" heks/mongosh)]]))

(defun heks/db-menu-open ()
  "Open the database menu."
  (interactive)
  (require 'transient)
  (heks/db-menu))

(use-package emacs
  :ensure nil
  :bind (("C-c d d" . heks/db-menu-open)
         ("C-c d h" . heks/db-history)
         ("C-c d r" . heks/db-run)
         ("C-c d c" . heks/db-connect)
         ("C-c d s" . heks/db-schema)
         ("C-c d e" . heks/db-explain)
         ("C-c d t" . heks/db-table-select)
         ("C-c d R" . heks/db-refresh-schema)
         ("C-c d E" . heks/db-er-diagram)))

(provide 'heks/db)

;;; db.el ends here
