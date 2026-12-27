;;; ai.el --- AI configuration for Emacs -*- lexical-binding: t -*-

;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:

;; AI in this configuration is two tools in front of one choice: GPTel
;; for a question about what is at point, and ECA for an agentic chat that reads
;; and edits the project.  Both can talk to either of two accounts -- the
;; GitHub Copilot subscription the machine at work is signed in to, or a
;; personal DeepSeek key -- and which one a session starts with is not
;; written into this checkout, because the same checkout is used on both
;; machines.  `auto' reads `HEKS_AI_PROVIDER' and, when that names
;; nothing, takes the presence of a DeepSeek key -- in the environment, or
;; in the encrypted file `heks/ai-deepseek-key-file' -- as the
;; answer.  Copilot is what is left, and it needs no key here at all --
;; GPTel and ECA keep its login themselves.
;;
;; `C-c x p' moves the session to the other account without a restart,
;; and `heks/ai-provider' or `HEKS_AI_PROVIDER' names one outright
;; on a machine whose environment cannot say so.
;;
;; The provider is ECA's default model and not a value forced onto every
;; chat: `heks/ai--eca-model' answers with it unless a chat chose one
;; with `C-c x m', which ECA refuses while `eca-chat-custom-model' is
;; set.  `heks/ai-eca-agent' is the default agent in the same way,
;; while `C-c x g' chooses one for a chat.
;;
;; A chat opens on the whole frame (`heks/ai-eca-full-frame'), as an
;; ordinary buffer rather than a side split, and its title sits at the
;; top of the window; `C-c x T' asks the model for a better one.
;;
;; ECA's server is started in the background, once, for the project the
;; reader is in -- quietly, without a window and without a message -- so
;; that the first chat opens at once rather than seconds after the key.
;; What is prepared is a project and not a directory: see "Preparing ECA
;; before it is asked for" below for why the daemon cannot prepare
;; anything at startup, and what `heks/ai-eca-prepare' turns off.

;;; Code:

(require 'cl-lib)

;; ECA's own settings, declared so this file may read them before ECA is loaded.
(defvar eca-custom-command)
(defvar eca-chat-custom-model)
(defvar eca-chat--title)
(defvar eca-chat--custom-title)
(defvar eca-chat--id)
(defvar eca-chat--display-buffer)

;;;
;;; Customization
;;;

(defcustom heks/ai-provider 'auto
  "Which AI account a session of this Emacs should use.

`auto' obeys `HEKS_AI_PROVIDER' when it names `copilot' or `deepseek',
then chooses DeepSeek when its key is where `heks/ai-deepseek-api-key'
looks for it -- `DEEPSEEK_API_KEY' or `heks/ai-deepseek-key-file' --
and GitHub Copilot otherwise.  Naming one here does not depend on either,
which is what a machine whose key lives somewhere else needs."
  :type '(choice (const :tag "From the environment" auto)
                 (const :tag "GitHub Copilot" copilot)
                 (const :tag "DeepSeek" deepseek))
  :group 'heks)

(defcustom heks/ai-copilot-model 'claude-sonnet-5.5
  "The GitHub Copilot model GPTel and ECA should use."
  :type 'symbol
  :group 'heks)

(defcustom heks/ai-deepseek-model 'deepseek-flash
  "The DeepSeek model GPTel and ECA should use.

`deepseek-flash' is DeepSeek's current general model, and the one this
configuration starts from because it is the cheaper of the two the
account offers.  `deepseek-v4-pro' is the stronger, dearer one."
  :type 'symbol
  :group 'heks)

(defcustom heks/ai-deepseek-key-file "~/.config/heks/deepseek.key.gpg"
  "A file the DeepSeek API key may be kept in.

A file whose name ends in `.gpg' or `.asc' is decrypted with GPG when a
request is made; any other file is read as it is, which is convenient but
not what this configuration recommends for a key that is meant to
outlive the machine.  Only the file's existence is looked at when `auto'
decides which account this Emacs is for, never its contents: decrypting
it at startup would ask for a passphrase before the reader asked for
anything.  `nil', or a file that is not there, means there is no key
file."
  :type '(choice (const :tag "No key file" nil) file)
  :group 'heks)

(defcustom heks/ai-eca-full-frame t
  "Whether a fresh ECA chat opens on the whole frame.

The chat is then an ordinary buffer in an ordinary window -- it can be
split, moved and buried like any other -- but opening one gives it the
frame rather than a side split.  Switching chats, making another tab,
or asking while a chat is already on screen leaves the layout the
reader chose; `nil' here never closes a window for the chat."
  :type 'boolean
  :group 'heks)

(defcustom heks/ai-eca-title-timeout 20
  "How many seconds to wait for the model's chat title suggestions.

A request that has not answered by then is given up on and the current
title is offered for editing instead."
  :type 'number
  :group 'heks)

(defcustom heks/ai-eca-agent nil
  "The ECA agent a chat starts with, or nil for the server's own default.

A name the ECA server offers -- the same names `C-c x g' completes
over.  Naming one here replaces the server's default for chats that
have not chosen an agent themselves; choosing one in a chat with
`C-c x g' still wins for that chat, and `C-c x G' cycles them."
  :type '(choice (const :tag "The server's default" nil) string)
  :group 'heks)

;;;
;;; Which account this session is for
;;;

(defconst heks/ai--providers '(copilot deepseek)
  "The AI accounts this configuration knows how to reach.")

(defun heks/ai--non-empty (value)
  "Return VALUE trimmed, when it is a string with something in it."
  (when (and (stringp value)
             (not (string-empty-p (string-trim value))))
    (string-trim value)))

(defun heks/ai--provider-from-environment ()
  "Return the provider `HEKS_AI_PROVIDER' names, or nil.

A name this configuration does not know is ignored rather than obeyed: a
typo should send a prompt nowhere, not to the wrong account."
  (when-let* ((named (heks/ai--non-empty (getenv "HEKS_AI_PROVIDER")))
              (provider (intern-soft named)))
    (when (memq provider heks/ai--providers)
      provider)))

(defun heks/ai--deepseek-key ()
  "Return the DeepSeek API key as the environment holds it, or nil.

Only the environment is read here, because this is what `auto' asks at
startup: an encrypted key file or auth source would turn choosing between
two accounts into a question about a passphrase.  See
`heks/ai-deepseek-api-key' for where a request looks for the key."
  (heks/ai--non-empty (getenv "DEEPSEEK_API_KEY")))

(defun heks/ai--deepseek-key-file-name ()
  "Return the expanded name of `heks/ai-deepseek-key-file', or nil."
  (when-let* ((name (heks/ai--non-empty heks/ai-deepseek-key-file)))
    (expand-file-name name)))

(defun heks/ai--deepseek-key-file-p ()
  "Return non-nil when a DeepSeek key file this Emacs can read is configured.

Only its existence and whether it can be read are checked, never its
contents: `auto' asks this at startup, and decrypting the file there would
ask for a passphrase before the reader asked for anything."
  (when-let* ((file (heks/ai--deepseek-key-file-name)))
    (file-readable-p file)))

(defun heks/ai--gpg-decrypt (file)
  "Return what GPG decrypts FILE into, or nil when it cannot.

Standard error is discarded rather than mixed into the answer, and a
missing `gpg' is an answer too -- nil -- because the caller has other
places to look and a message that names them all."
  (condition-case nil
      (with-temp-buffer
        (when (eq 0 (call-process "gpg" nil (list t nil) nil
                                  "--batch" "--quiet" "--decrypt" file))
          (heks/ai--non-empty (buffer-string))))
    (file-missing nil)))

(defun heks/ai--deepseek-key-file-key ()
  "Return the key `heks/ai-deepseek-key-file' holds, or nil.

An encrypted file is decrypted with GPG; a plain one is read as it is, so
a machine that already keeps a 0600 file can point this at it without
renaming anything.  A file that is not there, or a `gpg' that is not
installed, is nil rather than an error: the request has other places to
look, and `heks/ai-deepseek-api-key' says what they are when none
of them answers."
  (let ((file (heks/ai--deepseek-key-file-name)))
    (when (and file (file-readable-p file))
      (if (string-match-p "\\.\\(gpg\\|asc\\)\\'" file)
          (heks/ai--gpg-decrypt file)
        (condition-case nil
            (with-temp-buffer
              (insert-file-contents file)
              (heks/ai--non-empty (buffer-string)))
          (file-error nil))))))

(defun heks/ai-provider ()
  "Return the provider this session should use: `copilot' or `deepseek'."
  (pcase heks/ai-provider
    ('auto (or (heks/ai--provider-from-environment)
               (if (or (heks/ai--deepseek-key)
                       (heks/ai--deepseek-key-file-p))
                   'deepseek
                 'copilot)))
    ((or 'copilot 'deepseek) heks/ai-provider)
    (_ (user-error "`heks/ai-provider' is %S, not `auto', `copilot' or `deepseek'"
                   heks/ai-provider))))

(defun heks/ai-deepseek-api-key ()
  "Return the DeepSeek API key, from wherever this machine keeps it.

The environment comes first, then `heks/ai-deepseek-key-file', then
the auth source -- `machine api.deepseek.com login apikey password ...'
in `~/.authinfo.gpg'.  All three are read when a request is made rather
than at startup, and finding none of them is an error that names all
three: a request that left without a key would only come back as a 401."
  (or (heks/ai--deepseek-key)
      (heks/ai--deepseek-key-file-key)
      (when (fboundp 'gptel-api-key-from-auth-source)
        (condition-case nil
            (gptel-api-key-from-auth-source "api.deepseek.com")
          (user-error nil)))
      (user-error "No DeepSeek API key: set DEEPSEEK_API_KEY, write one to %s, or add a `machine api.deepseek.com' entry to ~/.authinfo.gpg"
                  (or (heks/ai--deepseek-key-file-name) "a key file"))))

(defun heks/ai-model (provider)
  "Return the model symbol PROVIDER should use."
  (pcase provider
    ('copilot heks/ai-copilot-model)
    ('deepseek heks/ai-deepseek-model)
    (_ (user-error "Unknown AI provider: %S" provider))))

(defun heks/ai-eca-model (provider)
  "Return the model id ECA knows PROVIDER by, as `provider/model'.

ECA names a model by its provider and the provider's own name for it,
which is not how this configuration names the account: `copilot' is
`github-copilot' to ECA, the name it logs in with."
  (format "%s/%s"
          (pcase provider
            ('copilot "github-copilot")
            ('deepseek "deepseek")
            (_ (user-error "Unknown AI provider: %S" provider)))
          (heks/ai-model provider)))

(defun heks/ai--eca-model (orig)
  "Answer which model a chat uses, with this configuration's provider as default.

ORIG is ECA's own answer.  A model chosen in the chat with `C-c x m'
-- a buffer-local selection -- wins, and so does a
`eca-chat-custom-model' set by hand.  Without either, the model of the
provider this configuration selected is the answer.

`heks/ai-use-provider' deliberately does not set `eca-chat-custom-model'
itself: ECA refuses `eca-chat-select-model' while that variable is set,
so forcing the provider that way would close the per-chat choice this
has to keep open."
  (if (or (bound-and-true-p eca-chat-custom-model)
          (local-variable-p 'eca-chat--selected-model))
      (funcall orig)
    (or (ignore-errors
          (heks/ai-eca-model (or heks/ai--current (heks/ai-provider))))
        (funcall orig))))

(defun heks/ai--eca-agent (orig)
  "Answer which agent a chat uses, with `heks/ai-eca-agent' as default.

ORIG is ECA's own answer.  A chat that chose an agent with `C-c x g'
keeps that choice; every other chat starts on `heks/ai-eca-agent' when
it is set, and on ECA's own default when it is not."
  (if (and heks/ai-eca-agent
           (not (local-variable-p 'eca-chat--selected-agent)))
      heks/ai-eca-agent
    (funcall orig)))

(defun heks/ai-eca-chat-finished ()
  "Say when a chat finished while the reader was looking elsewhere.

`eca-chat-finished-hook' runs with the chat buffer current.  A chat
that is not the buffer of the selected window is one whose answer
would otherwise be found only by going back to it, so the echo area
says so; a chat on screen says nothing, because the answer is there."
  (unless (eq (current-buffer) (window-buffer (selected-window)))
    (let ((title (and (fboundp 'eca-chat-title)
                      (ignore-errors (eca-chat-title)))))
      (message "ECA finished: %s"
               (if (and (stringp title) (not (string-empty-p title)))
                   title
                 (buffer-name (current-buffer)))))))

(defun heks/ai-eca-tool-call-notice (_session content)
  "Say when a tool call waits for approval in a chat the reader is not in.

`eca-chat-tool-call-functions' runs with the chat buffer current after
the call was rendered.  A call with `:manualApproval' is one the reader
has to answer before the turn can continue, so when the chat is not the
selected window's buffer the echo area says which call it is."
  (when (and (plist-get content :manualApproval)
             (not (eq (current-buffer) (window-buffer (selected-window)))))
    (let ((title (if (fboundp 'eca-chat-title)
                     (substring-no-properties (eca-chat-title))
                   (buffer-name (current-buffer)))))
      (message "ECA needs approval (%s): %s"
               title
               (or (plist-get content :summary)
                   (plist-get content :name)
                   "a tool call")))))

(defun heks/ai--eca-display-full-frame (orig buffer)
  "Display BUFFER with ORIG, on the whole frame when the chat opens fresh.

A chat asked for from outside a chat gets the frame to itself: the
window the reader was in shows the chat and the other windows are
closed, which is the layout a conversation is read in.  A buffer that
is already a chat -- switching chats, a new tab, a fork -- keeps the
layout the reader gave it, and so does a chat that is already visible.
`heks/ai-eca-full-frame' turns this off."
  (if (and heks/ai-eca-full-frame
           (not (derived-mode-p 'eca-chat-mode))
           (not (get-buffer-window buffer))
           (not (window-minibuffer-p (selected-window)))
           (not (window-dedicated-p (selected-window))))
      (progn
        (delete-other-windows)
        (funcall orig buffer))
    (funcall orig buffer)))

(defvar heks/ai--eca-title-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "<header-line> <mouse-1>")
      #'heks/ai-eca-suggest-title)
    map)
  "Keymap for the chat title in the header line.")

(defun heks/ai--eca-header-line-with-title (orig session)
  "Prepend the chat title to the header line ORIG builds for SESSION.

The title is what tells one chat window from another, so it is at the
top where a reader looks for it, in `eca-chat-title-face' which this
configuration makes larger and bold, and a click on it offers a new
title.  Without a session there is no chat to name, and ORIG is asked
as it is."
  (if (not session)
      (funcall orig session)
    (append
     (list (propertize (substring-no-properties (eca-chat-title))
                       'face 'eca-chat-title-face
                       'font-lock-face 'eca-chat-title-face
                       'pointer 'hand
                       'help-echo "Change this chat's title"
                       'keymap heks/ai--eca-title-map)
           "   ")
     (funcall orig session))))

(defun heks/ai--eca-chat-buffer ()
  "Return the ECA chat buffer this command is about, or nil.

The chat buffer at point when there is one; otherwise the active chat
of the session ECA resolves for this buffer."
  (cond
   ((derived-mode-p 'eca-chat-mode) (current-buffer))
   ((and (fboundp 'eca-session)
         (ignore-errors (eca-chat--get-active-buffer (eca-session)))))))

(defun heks/ai--eca-chat-transcript (buffer &optional limit)
  "Return the conversation text of chat BUFFER, at most LIMIT characters.

The most recent part is kept, because a title is about what the chat
has become rather than how it began."
  (with-current-buffer buffer
    (let* ((text (buffer-substring-no-properties (point-min) (point-max)))
           (limit (or limit 6000)))
      (if (> (length text) limit)
          (substring text (- (length text) limit))
        text))))

(defun heks/ai--eca-title-prompt (buffer)
  "Return the prompt asking the model for titles for chat BUFFER."
  (let ((current (with-current-buffer buffer
                   (substring-no-properties (eca-chat-title)))))
    (format "Suggest 3 short titles for the following chat conversation.
Each title must name the subject specifically, at most 5 words, in the
language of the conversation, with no numbering, quotes or trailing
punctuation.  Return only the titles, one per line.

Current title: %s

Conversation:
%s"
            current
            (heks/ai--eca-chat-transcript buffer))))

(defun heks/ai--clean-title (line)
  "Return LINE as a bare chat title, without a list marker or quotes."
  (let ((case-fold-search t)
        (title (string-trim line)))
    (setq title (replace-regexp-in-string "\\`[0-9]+[.):]\\s-*" "" title))
    (setq title (replace-regexp-in-string
                 "\\`([0-9]+)[.):]?\\s-*" "" title))
    (setq title (replace-regexp-in-string "\\`[-*•]\\s-+" "" title))
    (setq title (replace-regexp-in-string
                 "\\`\\(?:title\\|suggestion\\):\\s-*" "" title))
    (string-trim title "[ \t\"'`]+" "[ \t\"'`.!?:]+")))

(defun heks/ai--title-lines (text)
  "Return the title candidates TEXT lists, cleaned and in order.

A line that introduces the list rather than naming the chat -- \"Here
are three titles:\", \"Sure\" -- and a fence the model wrapped the
answer in are not candidates."
  (when (stringp text)
    (delete-dups
     (cl-loop for line in (split-string text "\n" t)
              for title = (heks/ai--clean-title line)
              when (and (not (string-empty-p title))
                        (not (string-match-p "\\`\\(?:```\\|~~~\\)" line))
                        (not (let ((case-fold-search t))
                               (string-match-p
                                "\\`\\(?:here\\(?:'s\\| are\\)\\|sure\\|certainly\\|okay\\)\\b"
                                title)))
                        (<= (length title) 80))
              collect title))))

(defun heks/ai--gptel-request-sync (prompt &optional timeout)
  "Return the text gptel's model answers PROMPT with, or nil.

The request runs in a scratch buffer, so nothing is inserted into the
chat, and the caller waits for the answer -- TIMEOUT seconds, or
`heks/ai-eca-title-timeout' -- before giving up."
  (require 'gptel-request)
  (let* ((scratch (generate-new-buffer " *heks-ai-title*"))
         (done nil)
         (response nil)
         (limit (+ (float-time) (or timeout heks/ai-eca-title-timeout))))
    (unwind-protect
        (progn
          (gptel-request prompt
            :buffer scratch
            :stream nil
            :system "You name chat sessions with short, specific titles."
            :callback (lambda (result _info)
                        (setq response (and (stringp result) result)
                              done t)))
          (while (and (not done) (< (float-time) limit))
            (accept-process-output nil 0.1))
          response)
      (when (buffer-live-p scratch)
        (kill-buffer scratch)))))

(defun heks/ai--eca-set-title (buffer title)
  "Set chat BUFFER's title to TITLE locally and on the ECA server."
  (let ((session (ignore-errors (eca-session))))
    (with-current-buffer buffer
      (setq-local eca-chat--title title)
      (setq-local eca-chat--custom-title nil)
      (when (fboundp 'eca-chat--invalidate-tab-line-cache)
        (eca-chat--invalidate-tab-line-cache session))
      (when (and session (fboundp 'eca-api-request-sync))
        (condition-case err
            (eca-api-request-sync session
                                  :method "chat/update"
                                  :params (list :chatId eca-chat--id
                                                :title title))
          (error (message "Title set here; the server did not take it: %s"
                          (error-message-string err)))))
      (when (fboundp 'eca-chat--notify-status-changed)
        (eca-chat--notify-status-changed session))
      (force-mode-line-update t)))
  title)

(defun heks/ai-eca-suggest-title ()
  "Give the current ECA chat a title suggested by the model.

The chat's text and current title go to the model through gptel's
request API, whose backend is the account this configuration already
uses.  The titles it answers with are offered with completion, and the
one chosen -- or a title typed by hand, since completion accepts it --
is written to the chat and to the server.  When the model cannot be
asked or does not answer in `heks/ai-eca-title-timeout' seconds, the
current title is still offered for editing."
  (interactive)
  (let* ((buffer (or (heks/ai--eca-chat-buffer)
                     (user-error "No ECA chat to name")))
         (_session (or (ignore-errors (eca-session))
                       (user-error "No ECA session is running")))
         (current (with-current-buffer buffer
                    (substring-no-properties (eca-chat-title))))
         (response (progn
                     (message "Asking the model for chat titles...")
                     (condition-case err
                         (heks/ai--gptel-request-sync
                          (heks/ai--eca-title-prompt buffer))
                       (error
                        (message "Title suggestion failed: %s"
                                 (error-message-string err))
                        nil))))
         (suggestions (heks/ai--title-lines response))
         (candidates (delete-dups
                      (append suggestions
                              (unless (string-empty-p current)
                                (list current)))))
         (choice (completing-read "Chat title: " candidates nil nil nil nil
                                  (or (car suggestions) current))))
    (when (and (not (string-empty-p choice))
               (not (string= choice current)))
      (heks/ai--eca-set-title buffer choice))))

;;;
;;; Pointing the tools at one of them
;;;

(defvar heks/ai--gptel-backends nil
  "The GPTel backends made so far, as an alist of provider to backend.")

(defvar heks/ai--current nil
  "The provider last applied to GPTel and ECA.

A project can record a provider of its own in its `.dir-locals.el', and
this is how a buffer of that project knows the choice has already been
applied: opening a second file is not a second choice.")

(defun heks/ai-gptel-backend (provider)
  "Return the GPTel backend for PROVIDER, making it the first time it is asked for.

Both are registered in `gptel--known-backends', which is what `gptel-menu'
offers, and the one not in use costs nothing: the DeepSeek backend reads
its key when a request is made, not when the backend is made, so the
personal account is never needed to start Emacs at work."
  (require 'gptel)
  ;; The two constructors live beside `gptel', not in it, and are normally
  ;; reached through the package's autoloads.  Asking for them here means a
  ;; backend can be made in a session where nothing has loaded them yet, and
  ;; the nil that says they are elsewhere leaves the autoload to answer.
  (require 'gptel-gh nil t)
  (require 'gptel-openai-extras nil t)
  (or (alist-get provider heks/ai--gptel-backends)
      (setf (alist-get provider heks/ai--gptel-backends)
            (pcase provider
              ('copilot (gptel-make-gh-copilot "Copilot"))
              ('deepseek (gptel-make-deepseek "DeepSeek"
                           :stream t
                           :key #'heks/ai-deepseek-api-key))
              (_ (user-error "Unknown AI provider: %S" provider))))))

(defun heks/ai-use-provider (&optional provider)
  "Point GPTel and ECA at PROVIDER.

Called without an argument -- which is how the configuration calls it at
startup -- this uses the provider `heks/ai-provider' resolves to.
Called interactively it asks which account to use, offering the one in
use as the answer, so moving to the other one is a key rather than an
edit and a restart.

ECA uses the model of the provider in use for a chat that has not chosen
one itself (`heks/ai--eca-model'), so `C-c x m' still picks a model for
one chat without the provider choice being written over every chat."
  (interactive
   (let* ((current (heks/ai-provider))
          (chosen (completing-read
                   (format "AI provider (now %s): " current)
                   (mapcar #'symbol-name heks/ai--providers)
                   nil t nil nil (symbol-name current))))
     (list (intern chosen))))
  (let* ((provider (or provider (heks/ai-provider)))
         (model (heks/ai-model provider)))
    (setq gptel-backend (heks/ai-gptel-backend provider)
          gptel-model model
          heks/ai--current provider)
    (message "AI: %s (%s)" provider model)))

(defun heks/ai--known-provider-p (value)
  "Return non-nil when VALUE is a provider this configuration knows."
  (memq value heks/ai--providers))

;; A project's `.dir-locals.el' may say which account to use, and the value
;; is one of the two providers: that is the whole of what it may say, so it
;; is safe to accept without asking on every visit.
(put 'heks/ai-provider 'safe-local-variable #'heks/ai--known-provider-p)

(defun heks/ai-project-provider (provider &optional root)
  "Record PROVIDER for the project at ROOT, and use it now.

The choice is written into the project's own `.dir-locals.el' rather than
into this checkout, because which account a repository is worked on with
is a fact about that repository: `C-c x p' moves the session, and this
makes the move stick for the files of the project.  ROOT defaults to the
project of the current buffer, and its `.dir-locals.el' is written with
`add-dir-local-variable' so that a file that already has one keeps it."
  (interactive
   (let ((current (heks/ai-provider)))
     (list (intern (completing-read
                    (format "AI provider for this project (now %s): " current)
                    (mapcar #'symbol-name heks/ai--providers)
                    nil t nil nil (symbol-name current))))))
  (unless (heks/ai--known-provider-p provider)
    (user-error "Unknown AI provider: %S" provider))
  (let* ((root (or root
                   (heks/ai--project-root)
                   (user-error "This buffer is in no project to record a provider for")))
         (file (expand-file-name ".dir-locals.el" root)))
    (require 'files-x)
    (let ((visiting (find-buffer-visiting file)))
      (add-dir-local-variable nil 'heks/ai-provider provider file)
      ;; `add-dir-local-variable' visits the file and leaves the change in a
      ;; buffer; nothing is on disk until that buffer is saved.  Older
      ;; Emacsen wrote the file themselves, and then there is nothing to
      ;; save.  A buffer this opened is closed again after the save: the
      ;; file is a setting, not something the key was pressed to read.
      (when-let* ((buffer (find-buffer-visiting file)))
        (with-current-buffer buffer
          (when (buffer-modified-p) (save-buffer)))
        (unless (eq buffer visiting)
          (kill-buffer buffer))))
    (message "AI: %s is now this project's provider, recorded in %s" provider file)
    ;; The buffer that asked is already in the project, so the choice is
    ;; applied now as well as the next time one of its files is opened.
    (condition-case err
        (heks/ai-use-provider provider)
      (error (message "Recorded %s; it applies when a file of the project is opened (%s)"
                      provider (error-message-string err))))
    file))

(defun heks/ai--apply-local-provider ()
  "Use the provider this buffer's project records, when it is not in use.

`hack-local-variables-hook' runs after the project's `.dir-locals.el' has
been read, which is the moment the choice is known and the right one to
apply it at.  A file of the same project opened after that has the same
value and changes nothing."
  (when (and (local-variable-p 'heks/ai-provider)
             (heks/ai--known-provider-p heks/ai-provider)
             (not (eq heks/ai-provider heks/ai--current)))
    (let ((provider heks/ai-provider))
      (setq heks/ai--current provider)
      (heks/ai-use-provider provider))))

(add-hook 'hack-local-variables-hook #'heks/ai--apply-local-provider)

;; GPTel answers a prompt about what is at point.
(use-package gptel
  :ensure t
  :after (f)
  :config
  (heks/ai-use-provider))

;; ECA is the chat that reads and edits the project.  It arrives as a package
;; like the others, and its absence is not the configuration's: a recipe that
;; cannot be resolved, a source that will not clone -- the failure is raised
;; while the package is being queued, which is here -- is a chat this
;; configuration does not have, and what is left of it still loads: GPTel, the
;; provider above and every key but the six of the chat.  Without this the
;; whole module stopped at this form, and the module after it with it.
(condition-case-unless-debug err
    (use-package eca
      :ensure t
      :bind (("C-c x o" . eca)
             ("C-c x t" . eca-chat-toggle-window)
             ("C-c x n" . eca-chat-new)
             ("C-c x s" . eca-chat-select)
             ("C-c x a" . eca-chat-add-context-to-user-prompt)
             ("C-c x S" . eca-chat-add-context-to-system-prompt)
             ("C-c x d" . eca-chat-drop-context-from-system-prompt)
             ("C-c x k" . eca-chat-stop-prompt)
             ("C-c x m" . eca-chat-select-model)
             ("C-c x g" . eca-chat-select-agent)
             ("C-c x G" . eca-chat-cycle-agent)
             ("C-c x c" . eca-chat-compose)
             ("C-c x i" . eca-chat-inline-prompt)
             ("C-c x w" . eca-rewrite)
             ("C-c x T" . heks/ai-eca-suggest-title)
             ("C-c x ." . eca-transient-menu)
             ("C-c x r" . eca-restart)
             ("C-c x K" . eca-stop)
             ("C-c x p" . heks/ai-use-provider)
             ("C-c x P" . heks/ai-project-provider))
      :config
      (setq eca-chat-auto-revert-changed-files t
            ;; The chat is an ordinary buffer on the whole frame, not a
            ;; side split: it can be split, moved and buried freely, and
            ;; `heks/ai--eca-display-full-frame' gives a fresh chat the
            ;; frame while leaving a layout the reader made alone.
            eca-chat-window-side nil
            eca-chat-use-side-window nil
            ;; Keep what a chat attaches -- images, saved prompts -- inside
            ;; the project it belongs to rather than in this checkout.
            eca-chat-save-chat-initial-path 'workspace-root
            eca-chat-restore-on-restart 'all
            eca-chat-diff-tool 'smerge
            ;; A tool call is approved one at a time: trust is a decision
            ;; the reader makes for a chat, never one this file makes for
            ;; them.
            eca-chat-trust-enable nil)
      (add-hook 'eca-chat-finished-hook #'heks/ai-eca-chat-finished)
      (add-hook 'eca-chat-tool-call-functions #'heks/ai-eca-tool-call-notice)
      (heks/ai-use-provider))
  (error (message "ECA is not installed: %s" (error-message-string err))))

;;;
;;; Preparing ECA before it is asked for
;;;
;; A chat that has to start the server first is one that opens seconds
;; after the key was pressed, so the server is started in the background,
;; once, for the project the reader is in.  What it may not be is a start
;; that shows something: `eca' always ends by opening a chat window, and
;; not at the moment it returns -- the window is opened from the callback
;; that answers the server's `initialize' request, which is why wrapping
;; the call in `save-window-excursion' (as this file used to) closed
;; nothing at all.
;;
;; So the preparation says what it is, for as long as it lasts: a flag the
;; two advices below read.  The chat buffer is still made -- `C-c x t'
;; with no chat to toggle would show whatever buffer happened to be
;; current -- but it is given no window, and the progress ECA reports is
;; not printed, because a start nobody asked for should not talk.  The
;; first chat that is opened spends the flag, and a timer clears it in
;; case the server never answers, so a chat the reader does ask for can
;; never be the quiet one.
;;
;; There is no project to prepare at startup either: Emacs here is a
;; daemon the compositor starts, in a directory that is nobody's project,
;; and a session rooted there would claim every project under it -- which
;; is what the previous version did, since `eca-session' answers with the
;; session whose workspace folder is an ancestor, and one rooted at $HOME
;; is an ancestor of all of them.  The preparation therefore waits for the
;; first file of a project to be visited, and that file is the earliest
;; moment Emacs knows which project the reader is in.  An Emacs started
;; with `emacs .' knows already, and is prepared at its first idle moment.

(defcustom heks/ai-eca-prepare t
  "Whether to start ECA's server in the background, before a chat is asked for.
The server is prepared once per Emacs, for the project of the first file
visited in one, without a window and without a message.  The chats opened
later are the ones that show themselves, and they open at once because
the server is already there."
  :type 'boolean
  :group 'heks)

(defcustom heks/ai-eca-prepare-delay 1
  "How many seconds of idleness to wait before preparing ECA.
Long enough that starting a server does not hold up the first frame or
the first file, short enough that the first chat asked for is one the
server is already up for."
  :type 'number
  :group 'heks)

(defconst heks/ai--eca-quiet-patience 120
  "How long a background start may keep the next chat quiet, in seconds.
The flag exists for the one chat `eca' opens once its server answers.
A server that never answers -- no network, a binary that will not run --
would otherwise leave it set, and the next chat the reader asked for
would be the one that opened without a window.")

(defvar heks/ai--eca-prepared nil
  "Non-nil once ECA has been prepared, or asked to be, in this Emacs.")

(defvar heks/ai--eca-quiet nil
  "Non-nil while the background ECA start is still preparing.
`heks/ai--eca-say-nothing' and
`heks/ai--eca-open-without-window' read it; the first chat that is
opened clears it.")

(defvar heks/ai--eca-quiet-timer nil
  "The timer that gives up waiting for the prepared session, if any.")

(defun heks/ai--eca-quiet-off ()
  "Stop keeping ECA's next chat quiet."
  (setq heks/ai--eca-quiet nil)
  (when (timerp heks/ai--eca-quiet-timer)
    (cancel-timer heks/ai--eca-quiet-timer))
  (setq heks/ai--eca-quiet-timer nil))

(defun heks/ai--eca-say-nothing (orig &rest args)
  "Say nothing instead of what ORIG would say with ARGS, while preparing."
  (unless heks/ai--eca-quiet
    (apply orig args)))

(defun heks/ai--eca-open-without-window (orig session)
  "Open SESSION's chat with ORIG, but without a window while preparing it.

The chat buffer is still created and registered, which is what makes the
first `C-c x t' a chat rather than the current buffer shown in a side
window; what is skipped is `eca-chat--display-buffer', the one call that
decides where the chat goes.  This is the open the quiet flag was kept
for, so the flag is spent here: every later one is the reader's."
  (if (not heks/ai--eca-quiet)
      (funcall orig session)
    (heks/ai--eca-quiet-off)
    (cl-letf (((symbol-function 'eca-chat--display-buffer) #'ignore))
      (funcall orig session))))

(defun heks/ai-eca-client-on-path ()
  "Return the `eca' on PATH when it is eca-cli, ECA's terminal client.

ECA is two programs, and only one of them is a server: the server answers
`eca 0.171.1' to `--version', while the terminal client answers
`eca-cli 0.1.107' and reads the `server' argument ECA's package gives it as
a prompt.  A chat started with the client waits at `Starting process' for
an answer that never comes, so the two are told apart before one is
started.  A machine with no `eca' on PATH is not this problem: the package
downloads a server of its own there."
  (when-let* ((binary (executable-find "eca")))
    (with-temp-buffer
      (when (eq 0 (ignore-errors (call-process binary nil t nil "--version")))
        (goto-char (point-min))
        (when (looking-at-p "eca-cli\\b")
          binary)))))

(defun heks/ai--eca-start-with-the-server (orig session on-start handle-msg)
  "Start SESSION with ORIG, unless the `eca' on PATH is the terminal client.

The client is not a server: it reads the `server' argument as a prompt, and
the chat that started it waits at `Starting process' for an answer that
never comes.  Saying so when somebody asks for a chat is better than that
wait.  `eca-custom-command' names a server somewhere else, and a remote
session starts the program on the machine that holds the project, so
neither is judged from here."
  (if-let* ((client (unless (or (bound-and-true-p eca-custom-command)
                                (file-remote-p default-directory))
                      (heks/ai-eca-client-on-path))))
      (user-error "`%s' is eca-cli, ECA's terminal client, not the server: the chat would wait at \"Starting process\"; install the ECA server there, or name one with `eca-custom-command'" client)
    (funcall orig session on-start handle-msg)))

(with-eval-after-load 'eca
  (advice-add 'eca-info :around #'heks/ai--eca-say-nothing)
  (advice-add 'eca-process-start :around #'heks/ai--eca-start-with-the-server)
  (advice-add 'eca-chat-open :around #'heks/ai--eca-open-without-window)
  (advice-add 'eca-chat--display-buffer :around #'heks/ai--eca-display-full-frame)
  (advice-add 'eca-chat--header-line-string :around #'heks/ai--eca-header-line-with-title)
  ;; The provider this configuration chose is the default model and the
  ;; configured agent the default one, while a chat that chose either
  ;; itself keeps it (`C-c x m', `C-c x g').
  (advice-add 'eca-chat--model :around #'heks/ai--eca-model)
  (advice-add 'eca-chat--agent :around #'heks/ai--eca-agent)
  ;; A chat that is asked for is the reader's, even when it lands in the
  ;; middle of the start nobody asked for: the same `eca-chat-open' opens
  ;; both, so the asking is what has to end the quietness.
  (advice-add 'eca-chat-new :before #'heks/ai--eca-quiet-off))

(defun heks/ai--project-root (&optional directory)
  "Return the root of the project DIRECTORY is in, or nil when it is in none.

DIRECTORY defaults to `default-directory'.  A directory on another
machine is nobody's project here, and a project without a root -- a
project backend that answers something else -- is nil as well."
  (let ((default-directory (file-name-as-directory
                            (expand-file-name (or directory default-directory)))))
    (when (and (file-directory-p default-directory)
               (not (file-remote-p default-directory))
               (fboundp 'project-current))
      (ignore-errors
        (when-let* ((project (project-current nil default-directory))
                    (root (if (fboundp 'project-root)
                              (project-root project)
                            (car (with-no-warnings (project-roots project))))))
          (file-name-as-directory (expand-file-name root)))))))

(defun heks/ai--eca-start-for-project (root)
  "Start ECA's server for the project at ROOT, without showing a chat.

A failure -- no network, no release to fetch, an ECA that is not
installed at all -- is reported once and never raised, because an Emacs
that cannot reach ECA is still an Emacs."
  (setq heks/ai--eca-quiet t
        heks/ai--eca-quiet-timer
        (run-with-timer heks/ai--eca-quiet-patience nil
                        #'heks/ai--eca-quiet-off))
  (condition-case err
      (let ((default-directory root))
        (require 'eca)
        ;; A session that is already there is one that is already prepared.
        (unless (and (fboundp 'eca-session-for-root)
                     (eca-session-for-root root))
          (eca)))
    (error (heks/ai--eca-quiet-off)
           (message "ECA was not prepared: %s" (error-message-string err)))))

(defun heks/ai-eca-prepare (&optional root)
  "Prepare ECA for ROOT -- the project at point by default -- once, quietly.
Nothing is prepared outside a project, and nothing is prepared twice:
the second project of a session starts its own server when a chat is
asked for, as it always did.  ROOT is asked for by the callers below
rather than found here, because this runs from an idle timer, where the
current buffer is whichever one happens to be current and not the one
that said which project to prepare."
  (when heks/ai-eca-prepare
    (let ((root (or root (heks/ai--project-root))))
      (when (and root (not heks/ai--eca-prepared))
        (setq heks/ai--eca-prepared t)
        (heks/ai--eca-start-for-project root)))))

(defun heks/ai--eca-prepare-when-visiting ()
  "Prepare ECA for the project of the file just visited, and watch no more."
  (if (not heks/ai-eca-prepare)
      (remove-hook 'find-file-hook #'heks/ai--eca-prepare-when-visiting)
    (when-let* ((root (heks/ai--project-root)))
      (remove-hook 'find-file-hook #'heks/ai--eca-prepare-when-visiting)
      (run-with-idle-timer heks/ai-eca-prepare-delay nil
                           #'heks/ai-eca-prepare root))))

(defun heks/ai--eca-prepare-soon ()
  "Arrange to prepare ECA for the project this Emacs is in, in the background.

Emacs started inside a project -- `emacs .' -- has one already, and is
prepared at the first idle moment.  The daemon the compositor starts has
none: its `default-directory' is nobody's project, and a session rooted
there would take every project under it for its workspace.  It watches
for the first file of a project instead, and prepares that one."
  (when heks/ai-eca-prepare
    (if-let* ((root (heks/ai--project-root)))
        (run-with-idle-timer heks/ai-eca-prepare-delay nil
                             #'heks/ai-eca-prepare root)
      (add-hook 'find-file-hook #'heks/ai--eca-prepare-when-visiting))))

;; Idle, so that starting a server does not delay the first frame.
(unless noninteractive
  (add-hook 'emacs-startup-hook #'heks/ai--eca-prepare-soon))

(provide 'heks/ai)

;;; ai.el ends here
