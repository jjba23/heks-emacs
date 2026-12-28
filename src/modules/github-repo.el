;;; github-repo.el --- Bestek, and the house settings a repository is given -*- lexical-binding: t -*-

;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:

;; A repository's GitHub settings -- its merge settings, its features, its
;; security features, the permissions of its Actions and the ruleset that
;; guards its default branch -- are a thing one writes down once and gives
;; to the next repository.  The tool that does it is `bestek.el', a package
;; of its own (https://github.com/jjba23/bestek.el): `bestek-capture' reads
;; a repository and returns its settings as Emacs Lisp, `bestek-apply'
;; makes a repository match a spec, and `bestek-verify' says whether it
;; still does.
;;
;; What stays here is the spec.  `heks/github-repo-spec' is the house style,
;; captured from `heks/github-repo-reference', and `heks/github-repo-specs'
;; holds the exceptions, by owner or by repository -- it is the package's
;; `bestek-specs', so a bridge may set either name.  The package is given
;; the house style as its default, and its three commands are `bestek's.
;;
;; It was this module until it stood on its own.  What the port bought is
;; unchanged: the settings are a Lisp value in this configuration rather
;; than a JSON file with `jq' between it and the API, so the tool is written
;; in one language, a setting is read where it is written, and nothing has
;; to be installed beside `gh'.

;;; Code:

(use-package bestek
  :ensure (:host github :repo "jjba23/bestek.el" :branch "trunk")
  :demand t)

(defconst heks/github-repo-reference "jjba23/symbanta"
  "The repository `heks/github-repo-spec' was captured from.")

(defvaralias 'heks/github-repo-specs 'bestek-specs
  "Specs for particular repositories, by owner or OWNER/REPO.
It is `bestek-specs', the package's own setting, whose docstring says what
an entry looks like.")

(defconst heks/github-repo-spec
  '((template . "jjba23/symbanta")
    (captured_at . "2026-11-02T18:04:56Z")
    (repo
     (default_branch . "trunk")
     (visibility . "public")
     (has_issues . t)
     (has_projects . :json-false)
     (has_wiki . :json-false)
     (has_discussions . t)
     (web_commit_signoff_required . :json-false)
     (is_template . :json-false)
     (allow_forking . t)
     (allow_squash_merge . t)
     (allow_merge_commit . :json-false)
     (allow_rebase_merge . t)
     (delete_branch_on_merge . t)
     (allow_auto_merge . t)
     (allow_update_branch . t)
     (squash_merge_commit_title . "PR_TITLE")
     (squash_merge_commit_message . "PR_BODY")
     (merge_commit_title . "MERGE_MESSAGE")
     (merge_commit_message . "PR_TITLE")
     (security_and_analysis
      (secret_scanning (status . "enabled"))
      (secret_scanning_push_protection (status . "enabled"))
      (dependabot_security_updates (status . "enabled"))
      (secret_scanning_non_provider_patterns (status . "disabled"))
      (secret_scanning_validity_checks (status . "disabled"))))
    (private_vulnerability_reporting . t)
    (actions_permissions
     (enabled . t)
     (allowed_actions . "all")
     (sha_pinning_required . :json-false))
    (workflow_permissions
     (default_workflow_permissions . "read")
     (can_approve_pull_request_reviews . :json-false))
    (rulesets
     ((name . "branch-ruleset")
      (target . "branch")
      (enforcement . "active")
      (conditions
       (ref_name
        (exclude . [])
        (include . ("~DEFAULT_BRANCH"))))
      (rules
       ((type . "deletion"))
       ((type . "non_fast_forward"))
       ((type . "required_linear_history"))
       ((type . "required_signatures"))
       ((type . "pull_request")
        (parameters
         (required_approving_review_count . 1)
         (dismiss_stale_reviews_on_push . :json-false)
         (required_reviewers . [])
         (require_code_owner_review . t)
         (require_last_push_approval . :json-false)
         (required_review_thread_resolution . t)
         (require_extra_approval_for_unattributed_changes . t)
         (allowed_merge_methods . ("squash" "rebase"))))
       ((type . "copilot_code_review")
        (parameters
         (review_on_push . :json-false)
         (review_draft_pull_requests . :json-false)))
       ((type . "code_scanning")
        (parameters
         (code_scanning_tools
          ((tool . "CodeQL")
           (security_alerts_threshold . "high_or_higher")
           (alerts_threshold . "errors")))))
       ((type . "code_quality")
        (parameters
         (severity . "errors"))))
      (bypass_actors
       ((actor_id . 5)
        (actor_type . "RepositoryRole")
        (bypass_mode . "always"))))))
  "The GitHub settings every repository of mine is given.
The spec `bestek-apply' is given when neither entry of `bestek-specs' names
the repository.  It is plain Lisp data: a JSON object is an alist, a JSON
array a list or a vector (a vector for an array that is empty, which nil
cannot say), a JSON false is `json-false' and a JSON null is nil.
`bestek-capture' writes this shape, `bestek-apply' sends it, and
`bestek-verify' compares against it; edit it as any other value and the next
`bestek-apply' is what makes a repository match.")

(setq bestek-spec heks/github-repo-spec)

(provide 'heks/github-repo)

;;; github-repo.el ends here
