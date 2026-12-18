;;; http.el --- The HTTP playground: history, requests in files, chaining, smoke  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:

;; `modules/openapi.el' calls the operations a specification describes.  This
;; is everything around that call, for the requests it does not describe too:
;;
;;   * a history of what was sent, per project, in memory only, shown with
;;     the credentials masked and sent again -- or edited and sent -- with
;;     `C-c a h h';
;;   * requests in a plain `.http' file of the project (the format of the
;;     JetBrains and VS Code clients: `###' between requests, `{{name}}'
;;     for a value, `@name = value' for a file's own), sent from the buffer
;;     with `C-c C-c' or chosen from all of them with `C-c a h f';
;;   * tools on a response: a path or `jq' filter on the body, the path of a
;;     value copied, a diff against the answer before it, an expected status;
;;   * chaining: `# @capture id = .id' in a request keeps what came back for
;;     the next one as `{{id}}', and an operation's parameter of that name is
;;     offered it;
;;   * a smoke run that calls every GET of the specification on the chosen
;;     environment and says which passed.
;;
;; A value in a request that is a secret is never written down: a saved
;; request holds `{{AUTHORIZATION}}', which is the environment variable of
;; that name when the request is sent.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'json)
(require 'project)
(require 'tabulated-list)

(defgroup heks/http nil
  "The HTTP playground."
  :group 'tools)

(defcustom heks/http-history-size 50
  "How many requests a project's history keeps."
  :type 'integer
  :group 'heks/http)

(defcustom heks/http-secret-headers
  '("Authorization" "Proxy-Authorization" "Cookie" "X-Api-Key" "X-Auth-Token"
    "X-Access-Token")
  "Headers whose value is masked when shown and left out of a saved request."
  :type '(repeat string)
  :group 'heks/http)

(defcustom heks/http-variables nil
  "Values for `{{name}}' in every request, as an alist of NAME to text.

Set it in a project's `.dir-locals.el'.  Not for secrets: those are read
from the environment variable of the same name."
  :type '(alist :key-type string :value-type string)
  :group 'heks/http)

(defvar heks/http--history (make-hash-table :test #'equal)
  "Project key to its history, newest first.  Never written anywhere.")

(defvar heks/http--captures nil
  "Alist of project key to an alist of captured name to text.")

(defvar heks/http--expectations (make-hash-table :test #'equal)
  "\"METHOD url\" to the status the request is expected to answer with.")

(defvar heks/http--bases nil
  "Alist of project key to the URL `{{base}}' stands for there.")

(defvar heks/http--session-secrets nil
  "Alist of the environment-variable name of a secret to its value, for this session.

What a request that was saved or pasted had in a secret header, so that the
`{{AUTHORIZATION}}' it was saved with works now without the secret ever being
in a file.  An environment variable of the same name takes over in a new session.")

(defun heks/http--env-name (name)
  "Return NAME as the environment variable a saved request reads it from."
  (upcase (replace-regexp-in-string "[^A-Za-z0-9]" "_" name)))

(defun heks/http--keep-secrets (request)
  "Remember the secret headers of REQUEST for this session, under the names a saved one uses."
  (dolist (name (plist-get request :secrets))
    (setf (alist-get (heks/http--env-name name) heks/http--session-secrets nil nil #'equal)
          (cdr (assoc name (plist-get request :headers))))))

(defun heks/http--key ()
  "Return the project the current buffer belongs to, as a directory name."
  (expand-file-name
   (or (ignore-errors (when-let* ((project (project-current))) (project-root project)))
       default-directory)))

;;
;; ====== The .http format ======
;;

(defun heks/http--blocks (text)
  "Return TEXT split at its `###' lines into (NAME . TEXT) pairs."
  (let ((marks nil) (start 0))
    (while (string-match "^###[ \t]*\\(.*\\)$" text start)
      (push (list (match-beginning 0) (match-end 0) (string-trim (match-string 1 text))) marks)
      (setq start (match-end 0)))
    (setq marks (nreverse marks))
    (cons (cons nil (substring text 0 (if marks (car (car marks)) (length text))))
          (cl-loop for (mark . rest) on marks
                   collect (cons (nth 2 mark)
                                 (substring text (nth 1 mark)
                                            (if rest (car (car rest)) (length text))))))))

(defun heks/http--parse-block (name text)
  "Return the request in TEXT, the block called NAME, as a plist; nil when it has none."
  (let ((title (and name (not (string-empty-p name)) name))
        (expect nil) (captures nil) (request nil) (headers nil) (body nil)
        (phase 'preamble))
    (dolist (line (split-string text "\n"))
      (let ((line (string-trim-right line "\r")))
        (pcase phase
          ('preamble
           (cond
            ((string-match "\\`[#/]\\{1,2\\}[ \t]*@\\(name\\|expect\\|capture\\)[ \t]+\\(.*\\)\\'" line)
             (let ((value (string-trim (match-string 2 line))))
               (pcase (match-string 1 line)
                 ("name" (setq title value))
                 ("expect" (setq expect value))
                 ("capture"
                  (when (string-match "\\`\\([A-Za-z_][A-Za-z0-9_]*\\)[ \t]*=[ \t]*\\(.+\\)\\'" value)
                    (push (cons (match-string 1 value) (string-trim (match-string 2 value)))
                          captures))))))
            ((string-match-p "\\`[ \t]*\\(?:#\\|//\\|@\\|\\'\\)" line))
            ((string-match
              "\\`\\(?:\\([A-Za-z]+\\)[ \t]+\\)?\\([^ \t]+\\)\\(?:[ \t]+HTTP/[0-9.]+\\)?[ \t]*\\'" line)
             (setq request (cons (upcase (or (match-string 1 line) "GET")) (match-string 2 line))
                   phase 'headers))))
          ('headers
           (cond ((string-empty-p (string-trim line)) (setq phase 'body))
                 ((string-match "\\`\\([^:]+\\):[ \t]*\\(.*\\)\\'" line)
                  (push (cons (string-trim (match-string 1 line)) (match-string 2 line)) headers))))
          ('body (push line body)))))
    (when request
      (let ((text (string-trim-right (mapconcat #'identity (nreverse body) "\n"))))
        (list :name (or title (format "%s %s" (car request) (cdr request)))
              :method (car request) :url (cdr request)
              :headers (nreverse headers)
              :body (and (not (string-empty-p text)) text)
              :expect expect :captures (nreverse captures))))))

(defun heks/http-parse (text)
  "Return the requests in the `.http' TEXT, each a plist."
  (delq nil (mapcar (lambda (block) (heks/http--parse-block (car block) (cdr block)))
                    (heks/http--blocks text))))

(defun heks/http-file-variables (text)
  "Return the `@name = value' lines of TEXT as an alist."
  (let ((found nil) (start 0))
    (while (string-match "^@\\([A-Za-z_][A-Za-z0-9_]*\\)[ \t]*=[ \t]*\\(.*\\)$" text start)
      (push (cons (match-string 1 text) (string-trim (match-string 2 text))) found)
      (setq start (match-end 0)))
    (nreverse found)))

(defun heks/http-serialize (block)
  "Return the request BLOCK as the text of a `.http' file."
  (concat (format "### %s\n" (plist-get block :name))
          (if (plist-get block :expect) (format "# @expect %s\n" (plist-get block :expect)) "")
          (mapconcat (lambda (capture) (format "# @capture %s = %s\n" (car capture) (cdr capture)))
                     (plist-get block :captures) "")
          (format "%s %s\n" (plist-get block :method) (plist-get block :url))
          (mapconcat (lambda (header) (format "%s: %s\n" (car header) (cdr header)))
                     (plist-get block :headers) "")
          (if (plist-get block :body) (concat "\n" (plist-get block :body) "\n") "")))

;;
;; ====== Values: variables and what was captured ======
;;

(defun heks/http-capture-value (name)
  "Return what the request that captured NAME in this project got back, or nil."
  (cdr (assoc name (cdr (assoc (heks/http--key) heks/http--captures)))))

(defun heks/http--base ()
  "Return the URL `{{base}}' stands for: the chosen environment, asked for once."
  (let ((key (heks/http--key)))
    (or (cdr (assoc key heks/http--bases))
        (seq-some (lambda (buffer)
                    (and (eq (buffer-local-value 'major-mode buffer) 'heks/openapi-preview-mode)
                         (buffer-local-value 'heks/openapi-preview--server buffer)))
                  (buffer-list))
        (let* ((choices (and (boundp 'heks/openapi-environments) heks/openapi-environments))
               (choice (completing-read "{{base}} is: " (mapcar #'car choices)))
               (url (cond ((cdr (assoc choice choices)))
                          ((string-match-p "\\`https?://" choice) choice)
                          (t (user-error "`%s' is neither an environment nor a URL" choice)))))
          (push (cons key url) heks/http--bases)
          url))))

(defun heks/http--resolver (file-variables)
  "Return a function of a variable name that gives its value, or nil.

A captured value wins, then FILE-VARIABLES, then `heks/http-variables',
then `base', and last the environment variable of that name -- where a
secret belongs."
  (lambda (name)
    (or (heks/http-capture-value name)
        (cdr (assoc name file-variables))
        (cdr (assoc name heks/http-variables))
        (and (equal name "base") (heks/http--base))
        (cdr (assoc name heks/http--session-secrets))
        (let ((value (getenv name))) (and value (not (string-empty-p value)) value)))))

(defun heks/http--substitute (text resolver &optional depth)
  "Return TEXT with every `{{name}}' given the value RESOLVER finds for it."
  (replace-regexp-in-string
   "{{[ \t]*\\([A-Za-z_][A-Za-z0-9_.-]*\\)[ \t]*}}"
   (lambda (match)
     (let* ((name (progn (string-match "{{[ \t]*\\([^ \t}]+\\)" match) (match-string 1 match)))
            (value (or (funcall resolver name)
                       (user-error "Nothing gives {{%s}} a value" name))))
       (if (and (string-match-p "{{" value) (< (or depth 0) 3))
           (heks/http--substitute value resolver (1+ (or depth 0)))
         value)))
   text t t))

(defun heks/http--secret-name-p (name)
  "Return whether the header NAME holds a secret."
  (and (member-ignore-case name heks/http-secret-headers) t))

(defun heks/http--request (block resolver)
  "Return the request BLOCK becomes once RESOLVER has given its variables a value."
  (let* ((fill (lambda (text) (heks/http--substitute text resolver)))
         (url (funcall fill (plist-get block :url)))
         (headers (mapcar (lambda (header) (cons (car header) (funcall fill (cdr header))))
                          (plist-get block :headers))))
    (unless (string-match-p "\\`https?://" url)
      (user-error "`%s' is not an http URL" url))
    (list :method (plist-get block :method) :url url :shown-url url :headers headers
          :body (and (plist-get block :body) (funcall fill (plist-get block :body)))
          :expect (plist-get block :expect)
          :secrets (seq-filter #'heks/http--secret-name-p (mapcar #'car headers)))))

(defun heks/http--saved-block (request name)
  "Return REQUEST as a block that holds no secret, for a file: they are `{{VARIABLES}}'."
  (list :name name :method (plist-get request :method)
        :url (replace-regexp-in-string
              "\\([?&]\\)\\([^=&]+\\)=\\*\\*\\*"
              (lambda (match)
                (string-match "\\([?&]\\)\\([^=&]+\\)=" match)
                (format "%s%s={{%s}}" (match-string 1 match) (match-string 2 match)
                        (heks/http--env-name (match-string 2 match))))
              (plist-get request :shown-url) t t)
        :headers (mapcar (lambda (header)
                           (if (member (car header) (plist-get request :secrets))
                               (cons (car header) (format "{{%s}}" (heks/http--env-name (car header))))
                             header))
                         (plist-get request :headers))
        :body (plist-get request :body)))

(defun heks/http--shown-block (request name)
  "Return REQUEST as a block to look at: the URL as shown and each secret as `***'."
  (list :name name :method (plist-get request :method) :url (plist-get request :shown-url)
        :headers (mapcar (lambda (header)
                           (if (member (car header) (plist-get request :secrets))
                               (cons (car header) "***")
                             header))
                         (plist-get request :headers))
        :body (plist-get request :body)))

(defun heks/http--unmask (block original)
  "Return BLOCK with the secrets of the ORIGINAL request put back where it says `***'."
  (let ((url (plist-get block :url)))
    (append
     (list :url (if (equal url (plist-get original :shown-url)) (plist-get original :url) url)
           :headers (mapcar (lambda (header)
                              (if (equal (cdr header) "***")
                                  (cons (car header)
                                        (or (cdr (assoc (car header) (plist-get original :headers)))
                                            "***"))
                                header))
                            (plist-get block :headers)))
     block)))

;;
;; ====== Sending ======
;;

(defun heks/http--send (request title &optional captures)
  "Send REQUEST and show the answer as TITLE; keep what CAPTURES name from it."
  (let ((key (heks/http--key)) (send nil))
    (setq send (lambda ()
                 (message "Sending %s…" title)
                 (heks/openapi--send
                  request
                  (lambda (response)
                    (let ((default-directory key))
                      (heks/http--capture captures response))
                    (heks/openapi--show-response title request response send)))))
    (funcall send)))

(defun heks/http--send-block (block variables)
  "Send the request BLOCK, its `{{variables}}' given a value from VARIABLES and elsewhere."
  (heks/http--send (heks/http--request block (heks/http--resolver variables))
                   (plist-get block :name) (plist-get block :captures)))

(defun heks/http--block-at-point ()
  "Return the request around point in a `.http' buffer."
  (let* ((text (buffer-substring-no-properties (point-min) (point-max)))
         (begin (save-excursion (end-of-line)
                                (if (re-search-backward "^###" nil t) (match-beginning 0) (point-min))))
         (end (save-excursion (end-of-line)
                              (if (re-search-forward "^###" nil t) (match-beginning 0) (point-max)))))
    (list (car (heks/http-parse (buffer-substring-no-properties begin end)))
          (heks/http-file-variables text))))

(defvar-local heks/http--original nil
  "In a buffer that edits a sent request, the request, so its secrets can be put back.")

(defun heks/http-send-at-point ()
  "Send the request around point."
  (interactive)
  (pcase-let ((`(,block ,variables) (heks/http--block-at-point)))
    (unless block (user-error "There is no request here"))
    (heks/http--send-block
     (if heks/http--original (heks/http--unmask block heks/http--original) block)
     variables)))

(defvar heks/http-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'heks/http-send-at-point)
    map)
  "Keys of a `.http' buffer.")

(defun heks/http--json-matcher (regexp)
  "Return a font-lock matcher of REGEXP that only matches on lines that look like JSON.

A line is JSON when it begins with a bracket, a quote, a comma or a digit:
a header never does, and a request line begins with its method."
  (lambda (limit)
    (let ((found nil))
      (while (and (not found) (re-search-forward regexp limit t))
        (when (save-excursion (goto-char (match-beginning 0))
                              (beginning-of-line)
                              (looking-at-p "[ \t]*[][{}\",0-9-]"))
          (setq found t)))
      found)))

(defconst heks/http-font-lock-keywords
  `(("^###.*$" 0 font-lock-comment-face)
    ("^[#/]\\{1,2\\} *\\(@[a-z]+\\)[ \t]+\\([^=\n]+\\)\\(?:=[ \t]*\\(.*\\)\\)?$"
     (1 font-lock-preprocessor-face)
     (2 font-lock-constant-face)
     (3 font-lock-string-face nil t))
    ("^[#/]\\{1,2\\} .*$" 0 font-lock-comment-face)
    ("^\\(GET\\)\\_>" 1 'success)
    ("^\\(POST\\)\\_>" 1 font-lock-function-name-face)
    ("^\\(PUT\\|PATCH\\)\\_>" 1 'warning)
    ("^\\(DELETE\\)\\_>" 1 'error)
    ("^\\(HEAD\\|OPTIONS\\|TRACE\\)\\_>" 1 'shadow)
    ("^[A-Z]+[ \t]+\\(\\S-+\\)" 1 font-lock-string-face)
    ("[?&]\\([A-Za-z0-9_.-]+\\)=" 1 font-lock-variable-name-face t)
    ("[ \t]\\(HTTP/[0-9.]+\\)[ \t]*$" 1 'shadow)
    ("^\\(?:Authorization\\|Proxy-Authorization\\|Cookie\\|X-Api-Key\\|X-Auth-Token\\|X-Access-Token\\):[ \t]*\\(.*\\)$"
     1 'warning t)
    ("^\\(@[A-Za-z_][A-Za-z0-9_]*\\)[ \t]*=" 1 font-lock-variable-name-face)
    ("{{[^}\n]*}}" 0 font-lock-constant-face t)
    ("^\\([A-Za-z][A-Za-z0-9-]*\\):" 1 font-lock-type-face)
    (,(heks/http--json-matcher "\\(\"\\(?:[^\"\\\\\n]\\|\\\\.\\)*\"\\)[ \t]*:") 1 'font-lock-property-name-face)
    (,(heks/http--json-matcher "\"\\(?:[^\"\\\\\n]\\|\\\\.\\)*\"") 0 font-lock-string-face)
    (,(heks/http--json-matcher "\\_<-?[0-9]+\\(?:\\.[0-9]+\\)?\\(?:[eE][-+]?[0-9]+\\)?\\_>") 0 font-lock-constant-face)
    (,(heks/http--json-matcher "\\_<\\(?:true\\|false\\|null\\)\\_>") 0 font-lock-keyword-face))
  "What a `.http' file is drawn with: the method by its kind, the URL and its
query, headers, the ones that carry a secret in a warning colour, `{{values}}',
the directives, and a JSON body.")

(define-derived-mode heks/http-mode text-mode "HTTP"
  "Requests in a file: `###' between them, `{{name}}' for a value.

\\{heks/http-mode-map}"
  (setq-local comment-start "# "
              font-lock-defaults '(heks/http-font-lock-keywords nil nil)))

(add-to-list 'auto-mode-alist '("\\.http\\'" . heks/http-mode))

;;
;; ====== History ======
;;

(defun heks/http--entries ()
  "Return what this project has sent, newest first."
  (gethash (heks/http--key) heks/http--history))

(defun heks/http--record (title request response)
  "Remember RESPONSE to REQUEST, called TITLE, in this project's history."
  (let ((key (heks/http--key)))
    (puthash key
             (seq-take (cons (list :title title :request request
                                   :status (plist-get response :status)
                                   :error (plist-get response :error)
                                   :elapsed (plist-get response :elapsed)
                                   :body (plist-get response :body)
                                   :time (float-time))
                             (gethash key heks/http--history))
                       heks/http-history-size)
             heks/http--history)))

(defun heks/http--history-label (entry)
  "Return the line that stands for ENTRY, with its URL and no secret."
  (let ((request (plist-get entry :request)))
    (format "%s  %-6s %s  →  %s  %s"
            (format-time-string "%H:%M:%S" (plist-get entry :time))
            (plist-get request :method) (plist-get request :shown-url)
            (or (plist-get entry :status) "no response")
            (if (plist-get entry :elapsed) (format "%.0f ms" (* 1000 (plist-get entry :elapsed))) ""))))

(defun heks/http--edit (request title)
  "Open REQUEST, called TITLE, in a buffer to be changed and sent with \\`C-c C-c'."
  (with-current-buffer (generate-new-buffer "*HTTP request*")
    (insert (heks/http-serialize (heks/http--shown-block request title)))
    (heks/http-mode)
    (setq heks/http--original request
          header-line-format "C-c C-c sends it; a header that says *** keeps its secret")
    (goto-char (point-min))
    (pop-to-buffer (current-buffer))))

(defun heks/http-history (&optional edit)
  "Send again a request of this project's history; with EDIT, change it first."
  (interactive "P")
  (let* ((entries (or (heks/http--entries) (user-error "Nothing has been sent from this project yet")))
         (labels (mapcar (lambda (entry) (cons (heks/http--history-label entry) entry)) entries))
         (choice (completing-read
                  "Again: "
                  (lambda (string predicate action)
                    (if (eq action 'metadata)
                        '(metadata (display-sort-function . identity))
                      (complete-with-action action (mapcar #'car labels) string predicate)))
                  nil t))
         (entry (cdr (assoc choice labels))))
    (if edit
        (heks/http--edit (plist-get entry :request) (plist-get entry :title))
      (heks/http--send (plist-get entry :request) (plist-get entry :title)))))

;;
;; ====== Reading a response ======
;;

(defvar-local heks/http--request nil "The request the response buffer shows the answer to.")
(defvar-local heks/http--response nil "The response the buffer shows.")

(defun heks/http--json (text)
  "Return the JSON in TEXT as alists and vectors, or nil when it is not JSON."
  (condition-case nil
      (json-parse-string (or text "") :object-type 'alist :array-type 'array)
    (error nil)))

(defun heks/http--text (value)
  "Return the JSON VALUE as the text of it."
  (cond ((stringp value) value)
        ((numberp value) (number-to-string value))
        ((eq value t) "true")
        ((eq value :false) "false")
        ((eq value :null) "null")
        ((null value) "{}")
        (t (or (ignore-errors (json-serialize value)) (format "%s" value)))))

(defun heks/http--path-steps (path)
  "Return the steps of the jq-style PATH: (:key K), (:index N) or (:each)."
  (let* ((path (string-trim path))
         (path (if (string-match-p "\\`[A-Za-z_]" path) (concat "." path) path))
         (position (if (equal path ".") 1 0))
         (steps nil))
    (while (< position (length path))
      (let ((step
             (cond
              ((and (string-match "\\.\\([A-Za-z_][A-Za-z0-9_-]*\\)" path position)
                    (= (match-beginning 0) position))
               (list :key (match-string 1 path)))
              ((and (string-match "\\.?\\[\"\\([^\"]*\\)\"\\]" path position)
                    (= (match-beginning 0) position))
               (list :key (match-string 1 path)))
              ((and (string-match "\\.?\\[\\(-?[0-9]+\\)\\]" path position)
                    (= (match-beginning 0) position))
               (list :index (string-to-number (match-string 1 path))))
              ((and (string-match "\\.?\\[\\]" path position)
                    (= (match-beginning 0) position))
               (list :each)))))
        (unless step
          (user-error "A path is `.a.b[0]', `.a[].b' or `.[\"a b\"]'; not `%s'" (substring path position)))
        (push step steps)
        (setq position (match-end 0))))
    (nreverse steps)))

(defun heks/http-path-values (data path)
  "Return the values the jq-style PATH selects in DATA, a parsed JSON document."
  (let ((values (list data)))
    (dolist (step (heks/http--path-steps path) values)
      (setq values
            (pcase step
              (`(:key ,key)
               (mapcan (lambda (value)
                         (let ((cell (and (consp value) (assoc-string key value))))
                           (and cell (list (cdr cell)))))
                       values))
              (`(:index ,number)
               (mapcan (lambda (value)
                         (and (vectorp value)
                              (let ((index (if (< number 0) (+ (length value) number) number)))
                                (and (< -1 index (length value)) (list (aref value index))))))
                       values))
              (`(:each)
               (mapcan (lambda (value)
                         (cond ((vectorp value) (append value nil))
                               ((consp value) (mapcar #'cdr value))))
                       values)))))))

(defun heks/http--leaves (value &optional path)
  "Return the (PATH . TEXT) of every scalar in the JSON VALUE, at most 500."
  (let ((path (or path "")))
    (seq-take
     (cond
      ((consp value)
       (mapcan (lambda (pair)
                 (let ((key (symbol-name (car pair))))
                   (heks/http--leaves
                    (cdr pair)
                    (if (string-match-p "\\`[A-Za-z_][A-Za-z0-9_-]*\\'" key)
                        (concat path "." key)
                      (format "%s[\"%s\"]" (if (string-empty-p path) "." path) key)))))
               value))
      ((and (vectorp value) (> (length value) 0))
       (cl-loop for item across (seq-take value 50) for index from 0
                append (heks/http--leaves
                        item (format "%s[%d]" (if (string-empty-p path) "." path) index))))
      (t (list (cons (if (string-empty-p path) "." path) (heks/http--text value)))))
     500)))

(defun heks/http--body-data ()
  "Return the JSON body of the response this buffer shows."
  (or (heks/http--json (plist-get heks/http--response :body))
      (user-error "The body is not JSON")))

(defun heks/http--pretty (text)
  "Return TEXT, pretty-printed when it is JSON."
  (or (and (heks/http--json text)
           (with-temp-buffer (insert text) (json-pretty-print-buffer) (buffer-string)))
      text))

(defun heks/http-filter (filter)
  "Show what FILTER, a `jq' filter or a plain path, selects from the body."
  (interactive (list (read-string "jq filter: " ".")))
  (let ((body (or (plist-get heks/http--response :body) "")))
    (with-current-buffer (get-buffer-create "*HTTP filter*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (if (executable-find "jq")
            (call-process-region body nil "jq" nil t nil filter)
          (dolist (value (heks/http-path-values (heks/http--body-data) filter))
            (insert (heks/http--pretty (heks/http--text value)) "\n")))
        (goto-char (point-min)))
      (if (fboundp 'js-json-mode) (js-json-mode) (special-mode))
      (pop-to-buffer (current-buffer)))))

(defun heks/http--choose-leaf (prompt)
  "Return the (PATH . TEXT) of a value of the body, chosen with PROMPT."
  (let* ((leaves (heks/http--leaves (heks/http--body-data)))
         (choice (let ((completion-extra-properties
                        (list :annotation-function
                              (lambda (path) (concat "  " (truncate-string-to-width
                                                           (or (cdr (assoc path leaves)) "") 40 nil nil "…"))))))
                   (completing-read prompt (mapcar #'car leaves) nil t))))
    (assoc choice leaves)))

(defun heks/http-copy-path ()
  "Copy the path of a value of the body, chosen by completion."
  (interactive)
  (let ((leaf (heks/http--choose-leaf "Copy the path of: ")))
    (kill-new (car leaf))
    (message "Copied %s  (%s)" (car leaf) (truncate-string-to-width (cdr leaf) 40 nil nil "…"))))

(defun heks/http--capture (captures response)
  "Keep, for the next request, what the paths in CAPTURES select from RESPONSE."
  (let ((data (heks/http--json (plist-get response :body))) (key (heks/http--key)))
    (dolist (capture captures)
      (let ((value (and data (car (heks/http-path-values data (cdr capture))))))
        (if (null value)
            (message "Nothing at %s to capture as %s" (cdr capture) (car capture))
          (setf (alist-get (car capture) (alist-get key heks/http--captures nil nil #'equal)
                           nil nil #'equal)
                (heks/http--text value)))))))

(defun heks/http-capture ()
  "Keep a value of the body, chosen by completion, as `{{name}}' for the next request."
  (interactive)
  (let* ((leaf (heks/http--choose-leaf "Capture: "))
         (name (read-string "Call it: "
                            (replace-regexp-in-string "\\`.*[.\\[]\\([A-Za-z_][A-Za-z0-9_]*\\).*\\'" "\\1"
                                                      (car leaf)))))
    (heks/http--capture (list (cons name (car leaf))) heks/http--response)
    (message "Captured {{%s}} = %s" name (truncate-string-to-width (cdr leaf) 40 nil nil "…"))))

(defun heks/http-diff ()
  "Show what changed in the body since the last time this request was sent."
  (interactive)
  (let* ((shown (plist-get heks/http--request :shown-url))
         (method (plist-get heks/http--request :method))
         (same (seq-filter (lambda (entry)
                             (let ((request (plist-get entry :request)))
                               (and (equal (plist-get request :shown-url) shown)
                                    (equal (plist-get request :method) method))))
                           (heks/http--entries)))
         (before (or (nth 1 same) (user-error "This is the first time it was sent")))
         (old (get-buffer-create "*HTTP before*"))
         (new (get-buffer-create "*HTTP now*")))
    (dolist (pair (list (cons old (plist-get before :body)) (cons new (plist-get (car same) :body))))
      (with-current-buffer (car pair)
        (erase-buffer)
        (insert (heks/http--pretty (or (cdr pair) "")) "\n")))
    (diff-buffers old new nil t)))

(defun heks/http--request-key (request)
  "Return what an expectation of REQUEST is kept under."
  (format "%s %s" (plist-get request :method) (plist-get request :shown-url)))

(defun heks/http-status-matches-p (status expected)
  "Return whether STATUS is what EXPECTED, as `200', `2xx' or `200, 404', allows."
  (and (seq-some (lambda (item)
                   (if (string-match-p "\\`[1-5]xx\\'" (downcase item))
                       (= (/ status 100) (- (aref item 0) ?0))
                     (equal item (number-to-string status))))
                 (split-string expected "[, ]+" t))
       t))

(defun heks/http--check (request response)
  "Say whether RESPONSE is the status REQUEST expects, when it expects one."
  (when-let* ((expected (or (plist-get request :expect)
                            (gethash (heks/http--request-key request) heks/http--expectations)))
              (status (plist-get response :status)))
    (if (heks/http-status-matches-p status expected)
        (message "✓ %d, as expected (%s)" status expected)
      (message "✗ expected %s, got %d" expected status))))

(defun heks/http-assert (expected)
  "Expect EXPECTED -- `200', `2xx' or `200, 404' -- of this request from now on."
  (interactive (list (read-string "Expect status: "
                                  (or (gethash (heks/http--request-key heks/http--request)
                                               heks/http--expectations)
                                      "2xx"))))
  (puthash (heks/http--request-key heks/http--request) expected heks/http--expectations)
  (heks/http--check heks/http--request heks/http--response))

(defun heks/http--append-block (block)
  "Add BLOCK to the project's `requests.http' and return the file."
  (let ((file (expand-file-name "requests.http" (heks/http--key))))
    (with-temp-buffer
      (when (file-exists-p file) (insert-file-contents file))
      (goto-char (point-max))
      (unless (or (bobp) (bolp)) (insert "\n"))
      (unless (bobp) (insert "\n"))
      (insert (heks/http-serialize block))
      (write-region nil nil file nil 'silent))
    file))

(defun heks/http-save (name)
  "Add this request to the project's `requests.http', as NAME, without its secrets."
  (interactive (list (read-string "Name: " (car (split-string (buffer-name) "[*]" t)))))
  (heks/http--keep-secrets heks/http--request)
  (message "Saved in %s; the secrets are {{VARIABLES}}, kept for this session and read from the environment after"
           (abbreviate-file-name
            (heks/http--append-block (heks/http--saved-block heks/http--request name)))))

(defun heks/http-edit ()
  "Change this request in a buffer and send it again."
  (interactive)
  (heks/http--edit heks/http--request (plist-get heks/http--request :method)))

(defun heks/http--on-response (title request response)
  "Remember the answer, and say whether it is the one expected: a response hook."
  (setq heks/http--request request heks/http--response response)
  (heks/http--record title request response)
  (heks/http--check request response))

(add-hook 'heks/openapi-response-hook #'heks/http--on-response)
(setq heks/openapi-capture-function #'heks/http-capture-value)

(defvar heks/openapi-response-mode-map)
(let ((map (and (boundp 'heks/openapi-response-mode-map) heks/openapi-response-mode-map)))
  (when map
    (define-key map "j" #'heks/http-filter)
    (define-key map "p" #'heks/http-copy-path)
    (define-key map "c" #'heks/http-capture)
    (define-key map "d" #'heks/http-diff)
    (define-key map "a" #'heks/http-assert)
    (define-key map "s" #'heks/http-save)
    (define-key map "e" #'heks/http-edit)
    (define-key map "h" #'heks/http-history)
    (define-key map "?" #'heks/http-response-menu-open)))

;; `transient-define-prefix' is a macro the byte-compiler needs `transient'
;; for; the interpreter expands it when `transient' loads.  `eval-when-compile'
;; is `progn' in interpreted code, which is how the modules are read, so
;; requiring it there loaded Emacs' own copy ahead of Elpaca's activation
;; ("transient loaded before Elpaca activation").
(when (bound-and-true-p byte-compile-current-file)
  (require 'transient nil t))
(with-eval-after-load 'transient
  (transient-define-prefix heks/http-response-menu ()
    "What can be done with the response in this buffer."
    [:description (lambda ()
                    (format "%s %s" (plist-get heks/http--request :method)
                            (plist-get heks/http--request :shown-url)))
     ["Read"
      ("j" "Filter the body (jq)" heks/http-filter)
      ("p" "Copy the path of a value" heks/http-copy-path)
      ("d" "Diff with the last answer" heks/http-diff)]
     ["Keep"
      ("c" "Capture a value as {{name}}" heks/http-capture)
      ("a" "Expect a status" heks/http-assert)
      ("s" "Save the request in requests.http" heks/http-save)]
     ["Again"
      ("g" "Send again" heks/openapi-response-again)
      ("e" "Edit it, then send" heks/http-edit)
      ("h" "History" heks/http-history)
      ("w" "Copy as curl" heks/openapi-response-copy-curl)]]))

(defun heks/http-response-menu-open ()
  "Open the menu of what can be done with this response."
  (interactive)
  (require 'transient)
  (heks/http-response-menu))

;;
;; ====== curl, in and out ======
;;

(defun heks/http-parse-curl (command)
  "Return the request a `curl' COMMAND makes, as a block.

The command is only read, never run.  `-X', `-H', `-d' and its relatives,
`--json', `-u', `-A', `-b' and the URL are understood; the other options
are ignored.  A body without `-X' makes a POST, as it does for curl."
  (let ((words (split-string-shell-command (replace-regexp-in-string "\\\\\n[ \t]*" " " command)))
        (method nil) (url nil) (headers nil) (data nil))
    (when (equal (car words) "curl") (pop words))
    (while words
      (let ((word (pop words)))
        (cond
         ((member word '("-X" "--request")) (setq method (upcase (or (pop words) ""))))
         ((member word '("-H" "--header"))
          (let ((header (or (pop words) "")))
            (when (string-match "\\`\\([^:]+\\):[ \t]*\\(.*\\)\\'" header)
              (push (cons (match-string 1 header) (match-string 2 header)) headers))))
         ((member word '("-d" "--data" "--data-raw" "--data-binary" "--data-ascii" "--data-urlencode"))
          (let ((piece (or (pop words) "")))
            (setq data (if data (concat data "&" piece) piece))))
         ((equal word "--json")
          (setq data (pop words))
          (push '("Accept" . "application/json") headers)
          (push '("Content-Type" . "application/json") headers))
         ((member word '("-u" "--user"))
          (push (cons "Authorization"
                      (concat "Basic " (base64-encode-string
                                        (encode-coding-string (or (pop words) "") 'utf-8) t)))
                headers))
         ((member word '("-A" "--user-agent")) (push (cons "User-Agent" (or (pop words) "")) headers))
         ((member word '("-b" "--cookie")) (push (cons "Cookie" (or (pop words) "")) headers))
         ((equal word "--url") (setq url (pop words)))
         ((string-match-p "\\`\\(?:https?://\\|{{\\)" word) (setq url word)))))
    (unless url (user-error "That curl command has no URL"))
    (let ((method (or method (if data "POST" "GET"))))
      (list :name (format "%s %s" method url) :method method :url url
            :headers (nreverse headers) :body data))))

(defun heks/http-paste-curl (&optional send)
  "Make a request of a curl command -- the one just copied, or typed -- and keep it.

It is added to the project's `requests.http' with its secrets as
`{{VARIABLES}}', which work for this session.  With SEND it is sent as well."
  (interactive "P")
  (let* ((clip (ignore-errors (current-kill 0 t)))
         (block (heks/http-parse-curl
                 (if (and clip (string-match-p "\\`[ \t\n]*curl\\b" clip))
                     clip
                   (read-string "curl command: "))))
         (name (read-string "Name: " (plist-get block :name)))
         (request (list :method (plist-get block :method) :url (plist-get block :url)
                        :shown-url (plist-get block :url) :headers (plist-get block :headers)
                        :body (plist-get block :body)
                        :secrets (seq-filter #'heks/http--secret-name-p
                                             (mapcar #'car (plist-get block :headers)))))
         (file (progn (heks/http--keep-secrets request)
                      (heks/http--append-block (heks/http--saved-block request name)))))
    (if send
        (heks/http--send request name)
      (find-file file)
      (goto-char (point-max))
      (message "Added to %s; C-c C-c sends it" (abbreviate-file-name file)))))

(defun heks/http-copy-curl ()
  "Copy the request around point as a curl command, its secrets masked."
  (interactive)
  (pcase-let ((`(,block ,variables) (heks/http--block-at-point)))
    (unless block (user-error "There is no request here"))
    (kill-new (heks/openapi--curl-of (heks/http--request block (heks/http--resolver variables))))
    (message "Copied the curl command, with its secrets masked")))

;;
;; ====== Requests in the project's files ======
;;

(defun heks/http-files ()
  "Return the `.http' files of this project: its root and its `http' directory."
  (let ((root (heks/http--key)))
    (append (directory-files root t "\\.http\\'")
            (and (file-directory-p (expand-file-name "http" root))
                 (directory-files (expand-file-name "http" root) t "\\.http\\'")))))

(defun heks/http-saved ()
  "Send a request of the project's `.http' files, chosen by completion."
  (interactive)
  (let ((candidates
         (mapcan (lambda (file)
                   (let* ((text (with-temp-buffer (insert-file-contents file) (buffer-string)))
                          (variables (heks/http-file-variables text)))
                     (mapcar (lambda (block)
                               (cons (format "%s  —  %s %s  (%s)" (plist-get block :name)
                                             (plist-get block :method) (plist-get block :url)
                                             (file-name-nondirectory file))
                                     (cons block variables)))
                             (heks/http-parse text))))
                 (heks/http-files))))
    (unless candidates (user-error "No requests in this project's .http files: C-c a h n opens one"))
    (let ((choice (cdr (assoc (completing-read "Send: " (mapcar #'car candidates) nil t) candidates))))
      (heks/http--send-block (car choice) (cdr choice)))))

(defconst heks/http--template
  "@base = {{base}}\n\n### an example\n# @expect 2xx\nGET {{base}}/health\nAccept: application/json\n"
  "What a new request file holds.")

(defun heks/http-open-file ()
  "Open the project's `requests.http', made with an example when it is new."
  (interactive)
  (let ((file (expand-file-name "requests.http" (heks/http--key))))
    (find-file file)
    (when (zerop (buffer-size))
      (insert heks/http--template)
      (goto-char (point-min)))))

;;
;; ====== Smoke ======
;;

(defun heks/http--smoke-verdict (status documented)
  "Return `pass', `fail' or `error' for STATUS, when DOCUMENTED are the codes written.

Without any written, a success is 2xx."
  (cond ((null status) "error")
        ((if documented (member (number-to-string status) documented) (= (/ status 100) 2)) "pass")
        (t "fail")))

(defun heks/http--documented-codes (operation)
  "Return the success codes the specification writes for OPERATION."
  (let ((responses (heks/openapi-get (plist-get operation :operation) "responses")))
    (and (hash-table-p responses)
         (seq-filter (lambda (code) (string-match-p "\\`2[0-9][0-9]\\'" code))
                     (hash-table-keys responses)))))

(defun heks/http--smoke-values (spec operation)
  "Return the values to call OPERATION of SPEC with: captured, or its example or default."
  (delq nil
        (mapcar (lambda (parameter)
                  (let* ((name (heks/openapi-text (heks/openapi-get parameter "name")))
                         (text (or (heks/http-capture-value name)
                                   (heks/openapi--param-default spec parameter))))
                    (and (not (string-empty-p text))
                         (cons (cons (heks/openapi-text (heks/openapi-get parameter "in")) name) text))))
                (heks/openapi--declared-parameters spec (plist-get operation :operation)
                                                   (plist-get operation :item)))))

(defvar-local heks/http-smoke--requests nil "The request of each row of the smoke table.")

(defvar heks/http-smoke-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'heks/http-smoke-open)
    (define-key map "g" #'heks/http-smoke)
    (define-key map "q" #'quit-window)
    map)
  "Keys of the smoke table.")

(define-derived-mode heks/http-smoke-mode tabulated-list-mode "Smoke"
  "Every GET of the specification, called once, and how each answered.

\\{heks/http-smoke-mode-map}"
  (setq tabulated-list-format [("" 3 t) ("Method" 7 t) ("Path" 40 t) ("Status" 7 t) ("ms" 6 t) ("Note" 40 t)]
        tabulated-list-padding 1))

(defun heks/http-smoke-open ()
  "Send the request at point again and read its answer."
  (interactive)
  (let ((request (nth (1- (or (tabulated-list-get-id) 0)) heks/http-smoke--requests)))
    (unless request (user-error "That one was not sent"))
    (heks/http--send request (format "%s %s" (plist-get request :method) (plist-get request :shown-url)))))

(defun heks/http--smoke-show (rows requests)
  "Show the smoke ROWS, a vector each, and keep the REQUESTS they came from."
  (with-current-buffer (get-buffer-create "*HTTP smoke*")
    (heks/http-smoke-mode)
    (let ((count (lambda (mark) (seq-count (lambda (row) (equal (aref row 0) mark)) rows))))
      (setq mode-name (format "Smoke %d ✓ %d ✗ %d skipped"
                              (funcall count "✓") (funcall count "✗") (funcall count "–"))))
    (setq heks/http-smoke--requests requests
          tabulated-list-entries
          (cl-loop for row in rows for number from 1
                   collect (list number
                                 (vconcat (list (propertize (aref row 0) 'face
                                                            (pcase (aref row 0) ("✓" 'success) ("✗" 'error) (_ 'shadow))))
                                          (seq-subseq row 1)))))
    (tabulated-list-init-header)
    (tabulated-list-print)
    (pop-to-buffer (current-buffer))
    (message "%s" mode-name)))

(defun heks/http--smoke-next (preview spec base operations rows requests)
  "Call the first of OPERATIONS from PREVIEW, then the rest; show the table at the end."
  (if (null operations)
      (heks/http--smoke-show (nreverse rows) (nreverse requests))
    (let* ((operation (car operations))
           (path (plist-get operation :path))
           (request (with-current-buffer preview
                      (condition-case err
                          (heks/openapi-build-request
                           spec operation :base base
                           :values (heks/http--smoke-values spec operation)
                           :credentials (heks/openapi-preview--credentials-for spec operation))
                        (user-error (error-message-string err))))))
      (if (stringp request)
          (heks/http--smoke-next preview spec base (cdr operations)
                                 (cons (vector "–" "GET" path "" "" request) rows)
                                 (cons nil requests))
        (heks/openapi--send
         request
         (lambda (response)
           (let* ((status (plist-get response :status))
                  (verdict (heks/http--smoke-verdict status (heks/http--documented-codes operation))))
             (heks/http--smoke-next
              preview spec base (cdr operations)
              (cons (vector (pcase verdict ("pass" "✓") (_ "✗")) "GET" path
                            (if status (number-to-string status) "")
                            (format "%.0f" (* 1000 (or (plist-get response :elapsed) 0)))
                            (or (plist-get response :error) ""))
                    rows)
              (cons request requests)))))))))

(defun heks/http-smoke ()
  "Call every GET of the specification once, on the chosen environment, and tabulate it.

A call passes when it answers with a success the document writes, or any
2xx when it writes none.  What an operation needs and the document gives no
example of is skipped, and said so."
  (interactive)
  (with-current-buffer (heks/openapi-project-preview)
    (let* ((spec (or (heks/openapi-parse heks/openapi-preview--source)
                     (user-error "The specification cannot be read")))
           (operations (seq-filter (lambda (operation) (equal (plist-get operation :method) "get"))
                                   (heks/openapi-operations spec))))
      (unless operations (user-error "The specification has no GET operations"))
      (unless heks/openapi-preview--server (heks/openapi-preview-server))
      (heks/http--smoke-next (current-buffer) spec (heks/openapi-preview--base) operations nil nil))))

(provide 'heks/http)

;;; http.el ends here
