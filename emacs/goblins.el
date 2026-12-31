;;; goblins.el --- Goblins agent status and approvals -*- lexical-binding: t; -*-

;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (magit-section "4.0.0"))
;; Keywords: tools, processes

;;; Commentary:
;; Run M-x goblins-status; use M-x goblins-start-server if needed.
;; Connects directly to the daemon's host socket using JSON-RPC API 1.

;;; Code:

(require 'cl-lib)
(require 'jsonrpc)
(require 'goblins-api-generated)
(require 'magit-section)
(require 'subr-x)

(declare-function evil-set-initial-state "evil-core" (mode state))
(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))
(declare-function project-root "project" (project))
(declare-function ghostel-exec "ghostel" (buffer program &optional args identity))
(declare-function ghostel-make-terminal "ghostel" (buffer-or-name &rest keys))
(declare-function ghostel-terminal-size "ghostel" ())
(declare-function ghostel-set-size "ghostel" (size))
(declare-function ghostel-restore-snapshot "ghostel" (data))
(declare-function ghostel-write-output "ghostel" (bytes &optional no-reply))
(declare-function ghostel-end-terminal "ghostel" ())
(declare-function ghostel-fit-window "ghostel" (window))
(declare-function goblins--display-new-agent "goblins-views" (buffer))
(defvar goblins--last-goblin)
(declare-function goblins--note-selected "goblins-views" (key))
(declare-function goblins--session-label "goblins-views" (snapshot id))
(defvar ghostel-kill-buffer-on-exit)
(defvar ghostel-identity)
(defvar ghostel--process)
(defvar ghostel-exit-functions)
(declare-function goblins-goblin-mode "goblins-terminal" (&optional arg))
(declare-function goblins--update-header "goblins-dashboard" ())
(declare-function goblins--render-overview "goblins-dashboard" ())
(declare-function goblins--fetch-server-status "goblins-dashboard" ())
(declare-function goblins--refresh-server-status "goblins-dashboard" (before after))
(defvar goblins--server-status)
(defvar goblins--server-status-pending)

(defgroup goblins nil "Goblins agent status and approvals." :group 'tools)

(defcustom goblins-executable "goblins"
  "Packaged Goblins executable used to start and stop the server.
Use an absolute path if Goblins is not on Emacs' `exec-path'."
  :type 'string)

(defcustom goblins-state-directory nil
  "Daemon state directory, or nil to use the CLI's default.
Set this to the directory passed to `goblins --state-dir'."
  :type '(choice (const :tag "Automatic" nil) directory))

(defcustom goblins-endpoints nil
  "Named Goblins daemons, as a list of (NAME . PLIST).
PLIST has :host (an ssh destination; absent for a daemon on this machine),
:state-dir (the daemon's state directory there; required with :host) and
:program (the goblins executable there; with :host only, default \"goblins\")."
  :type '(alist :key-type string :value-type plist))

(defvar goblins--file-prefix-override nil
  "For tests: what `goblins--host-file' puts before a path, when non-nil.")

(defvar-local goblins--directory nil
  "The key of this buffer's daemon: its state directory, as
/ssh:DESTINATION:STATE-DIR when the daemon is on another machine.")
(defvar-local goblins--connection nil)
(defvar-local goblins--server-process nil)
(defvar-local goblins--instance nil)
(defvar-local goblins--subscription nil)
(defvar-local goblins--sequence nil)
(defvar-local goblins--snapshot nil)
(defvar-local goblins--notice "Disconnected; r to reconnect")
(defvar-local goblins--decisions nil)
(defvar-local goblins--details nil
  "Details identity as (KIND ID INSTANCE), or nil for the overview.")
(defvar-local goblins--overview-position nil)
(defvar-local goblins--overview-folds nil)
(defvar goblins--terminal-buffers (make-hash-table :test #'equal)
  "Emacs-only mapping from (directory instance session) to Ghostel buffers.")
(defvar-local goblins--session-key nil)
(defvar-local goblins--shell-number nil
  "This goblin shell's number among its goblin's open shells, from 1.
Set only for the exec shells of a daemon without terminals.")
(defvar-local goblins--terminal-id nil
  "The ID, like \"t1\", of the daemon terminal this Ghostel buffer is attached to.")
(defvar-local goblins--features nil
  "The features, strings, of the daemon this status buffer is connected to.")
(defvar goblins-run-history nil)

(defvar goblins-project-scope nil
  "The scope the goblins of this project join; set it in `.dir-locals.el'.
A launch from the project sends it instead of a preset's or the
configuration's own scope; a scope typed at a \[universal-argument] \[goblins-run] prompt
wins over it.  It is read from the dir-locals of the launch directory, not
from the current buffer, and is not marked safe: Emacs asks before using a
value, so a cloned repository cannot put goblins into a trusted scope.")

(defvar goblins-project-dev-shell nil
  "Whether this project's goblins use a dev shell; set it in `.dir-locals.el'.
t uses the launch directory's flake.nix, none no dev shell, and ask asks
whether to use the flake.nix when there is one; nil leaves it unset.
t, none and ask are defaults a project's dir-locals can override; always and
never are not, nor is a PATH[#ATTR] string.  So this replaces a preset
member's :dev-shell t, none or ask, but not its always, never or PATH[#ATTR],
and those three are refused here.  For `goblins-run', t and none decide
without asking.  It is read from the dir-locals of the launch directory and
is not marked safe.  A configuration with allowNix never gets a dev shell.")

(defcustom goblins-reconnect-delays '(1 2 5 10 30)
  "Seconds to wait before each attempt to reconnect a lost server connection.
The last delay repeats until a connection succeeds.  nil disables reconnecting."
  :type '(repeat number))

(defvar goblins-request-hook nil
  "Abnormal hook run with each permission request that became pending.
Functions run in the server's status buffer and receive the request record.
Requests already pending when Emacs first connects are not announced.")

(defvar goblins-approval-hook nil
  "Abnormal hook run with each goblin whose agent began waiting at its own
permission prompt (one without `bypassPermissions').  Functions run in the
server's status buffer and receive the session record.  Goblins already
waiting when Emacs first connects are not announced.")

(defvar goblins-activity-functions nil
  "Abnormal hook run whenever a goblin's activity changes.
Functions run in the server's status buffer and receive the goblin's session
record, its new activity and its previous activity, each an `agent_state'
string such as \"working\", \"idle\", \"waiting-input\",
\"waiting-approval\" or \"unknown\".  The previous activity is nil for a
goblin the last snapshot did not hold.  The record's `activity_problem' says
why an unknown activity cannot be known.  Activity already shown when Emacs
first connects is not reported.  `goblins-approval-hook' runs after these
functions for a goblin that began waiting for approval.")

(defvar-local goblins--reconnect-timer nil)
(defvar-local goblins--reconnect-attempt 0)
(defvar-local goblins--seen-requests 'unset
  "IDs of the pending requests already announced, or `unset' before the first
snapshot.")
(defvar-local goblins--seen-activity 'unset
  "Alist of (ID . ACTIVITY) of the goblins at the last snapshot, or `unset'
before the first.")
(defvar-local goblins--seen-approvals 'unset
  "IDs of the goblins waiting at their agent's own permission prompt at the
last snapshot, or `unset' before the first.")

(defclass goblins-section (magit-section) ())
(defclass goblins-agent-section (goblins-section) ())
(defclass goblins-request-section (goblins-section)
  ((record :initarg :record :initform nil)
   ;; Rendered with its fields and preview, not as a heading only.
   (details :initarg :details :initform nil)))
(defclass goblins-fold-section (goblins-section) ()
  "Sections TAB folds, also in the details view.")
(defclass goblins-summary-section (goblins-fold-section) ())
(defclass goblins-diff-section (goblins-fold-section) ())
(defclass goblins-diff-file-section (goblins-fold-section) ())

(defface goblins-key '((t :inherit font-lock-keyword-face :weight bold))
  "Keys in a dev shell refresh summary.")
(defface goblins-added '((t :inherit success))
  "Added packages, inputs and new values.")
(defface goblins-removed '((t :inherit error))
  "Removed packages, inputs and old values.")
(defface goblins-changed '((t :inherit warning))
  "Changed entries.")
(defface goblins-attention '((t :inherit warning :weight bold))
  "Refresh details that need the approver's attention.")
(defface goblins-dim '((t :inherit shadow))
  "Unchanged or secondary summary text.")

(defun goblins--diff-face (magit fallback)
  "Use MAGIT's diff face when Magit is installed, else FALLBACK from diff-mode."
  (if (facep magit) magit fallback))

(defun goblins--patch-files (patch)
  "Split a git PATCH into (PATH STATUS LINES) per file, without Git headers."
  (let (files header)
    (dolist (line (split-string patch "\n"))
      (cond
       ((string-prefix-p "diff --git " line)
        (push (list (if (string-match " b/\\(.*\\)\\'" line)
                        (match-string 1 line)
                      (substring line 11))
                    "modified" nil)
              files)
        (setq header t))
       ((null files))
       ((and header (string-prefix-p "new file" line)) (setf (nth 1 (car files)) "new file"))
       ((and header (string-prefix-p "deleted file" line)) (setf (nth 1 (car files)) "deleted"))
       ((string-prefix-p "@@" line)
        (setq header nil)
        (push line (nth 2 (car files))))
       ((not header) (push line (nth 2 (car files))))))
    (mapcar (lambda (file) (list (nth 0 file) (nth 1 file) (nreverse (nth 2 file))))
            (nreverse files))))

;; magit-section buffers render `font-lock-face', not `face'.
(defun goblins--face (text face)
  (propertize (goblins--safe text) 'font-lock-face face))

(defun goblins--nix-file-p (path)
  (string-suffix-p ".nix" path))

(defun goblins--old-new (old new)
  "OLD in the removed face and NEW in the added face; either may be nil."
  (cond ((and old new) (concat (goblins--face old 'goblins-removed) " → "
                               (goblins--face new 'goblins-added)))
        (new (goblins--face new 'goblins-added))
        (old (goblins--face old 'goblins-removed))
        (t "")))

(defun goblins--tag (change)
  (pcase change
    ("added" (propertize "[A] " 'font-lock-face 'goblins-added))
    ("removed" (propertize "[R] " 'font-lock-face 'goblins-removed))
    (_ (propertize "[C] " 'font-lock-face 'goblins-changed))))

(defun goblins--summary-row (key value first)
  (insert "  " (propertize (format "%-10s" (if first key "")) 'font-lock-face 'goblins-key)
          value "\n"))

(defun goblins--summary-rows (key values)
  "Insert VALUES under KEY, or \"unchanged\"."
  (if (null values)
      (goblins--summary-row key (propertize "unchanged" 'font-lock-face 'goblins-dim) t)
    (let ((first t))
      (dolist (value values)
        (goblins--summary-row key value first)
        (setq first nil)))))

(defun goblins--locked (locked)
  (when locked
    (concat (plist-get locked :id)
            (if-let* ((date (plist-get locked :date))) (format " (%s)" date) ""))))

(defun goblins--versions (versions)
  (when versions
    (mapconcat (lambda (v) (if (string-empty-p v) "?" v)) (append versions nil) ", ")))

(defun goblins--attention-text (note)
  (pcase (plist-get note :kind)
    ("input-source" (format "input '%s' now comes from %s (was %s)"
                            (plist-get note :input) (plist-get note :new) (plist-get note :old)))
    ("new-input" (format "new input '%s' from %s" (plist-get note :input) (plist-get note :source)))
    ("nix-config" "the flake declares nixConfig (ignored, never applied)")
    ("local-builds" (format "%s derivation(s) will be built on this machine" (plist-get note :count)))
    ("shell-hook" "shellHook changed; it runs inside the sandbox after approval")
    (kind (format "%s" kind))))

(defun goblins--insert-devshell-summary (request preview)
  "Insert the refresh summary of REQUEST from its structured PREVIEW."
  (let ((files (append (plist-get preview :files) nil)))
    (magit-insert-section (goblins-summary-section (list 'summary request))
      (magit-insert-heading
        (propertize "Dev shell refresh" 'font-lock-face 'magit-section-heading)
        (format " %s · generation %s → %s"
                (goblins--safe (plist-get preview :reference))
                (plist-get preview :from) (plist-get preview :to)))
      (goblins--summary-rows
       "Attention"
       (or (mapcar (lambda (note) (goblins--face (concat "! " (goblins--attention-text note))
                                                 'goblins-attention))
                   (plist-get preview :attention))
           (list (propertize "nothing unusual · inputs locked to allowed sources"
                             'font-lock-face 'success))))
      (let* ((nix (cl-remove-if-not (lambda (f) (goblins--nix-file-p (plist-get f :path))) files))
             (other (- (length files) (length nix))))
        (goblins--summary-rows
         "Source"
         (append
          (mapcar (lambda (f)
                    (concat (goblins--safe (plist-get f :path)) " "
                            (goblins--face (format "+%s" (or (plist-get f :added) "?")) 'goblins-added) " "
                            (goblins--face (format "-%s" (or (plist-get f :removed) "?")) 'goblins-removed)))
                  nix)
          (when (> other 0)
            (list (propertize (format "%d other file%s changed (see Other changes)"
                                      other (if (= other 1) "" "s"))
                              'font-lock-face 'goblins-dim))))))
      (goblins--summary-rows
       "Inputs"
       (mapcar (lambda (c)
                 (let* ((old (plist-get c :old)) (new (plist-get c :new))
                        (old-source (plist-get old :source)) (new-source (plist-get new :source)))
                   (concat (goblins--tag (plist-get c :change))
                           (goblins--safe (plist-get c :name)) "  "
                           (if (and old-source new-source (not (equal old-source new-source)))
                               (concat (goblins--old-new old-source new-source) "  ")
                             (concat (goblins--safe (or new-source old-source)) "  "))
                           (goblins--old-new (goblins--locked old) (goblins--locked new)))))
               (plist-get preview :inputs)))
      (goblins--summary-rows
       "Packages"
       (mapcar (lambda (c)
                 (concat (goblins--tag (plist-get c :change))
                         (goblins--safe (plist-get c :name)) " "
                         (goblins--old-new (goblins--versions (plist-get c :old))
                                           (goblins--versions (plist-get c :new)))))
               (plist-get preview :packages)))
      (goblins--summary-rows
       "Env"
       (mapcar (lambda (c)
                 (concat (goblins--tag (plist-get c :change))
                         (goblins--safe (plist-get c :name)) " "
                         (if (eq (plist-get c :long) t)
                             (propertize "(long value; see the diff)" 'font-lock-face 'goblins-dim)
                           (goblins--old-new (plist-get c :old) (plist-get c :new)))))
               (plist-get preview :env)))
      (let ((build (or (plist-get preview :build) 0)))
        (goblins--summary-row
         "Cost"
         (concat (format "%s to fetch%s · " (plist-get preview :fetch)
                         (if-let* ((d (plist-get preview :download))) (format " (%s)" (goblins--safe d)) ""))
                 (propertize (format "%s to build" build)
                             'font-lock-face (if (> build 0) 'goblins-attention 'default)))
         t))
      (when-let* ((incoming (append (plist-get preview :incoming) nil)))
        ;; Everything the dry run fetches or builds; long lists start folded.
        (magit-insert-section (goblins-fold-section (list 'incoming request) (> (length incoming) 10))
          (magit-insert-heading
            (concat "  " (propertize (format "%-10s" "Incoming") 'font-lock-face 'goblins-key)
                    (format "%d package%s" (length incoming) (if (= (length incoming) 1) "" "s"))))
          (dolist (item incoming)
            (insert "  " (make-string 10 ?\s)
                    (if (equal (plist-get item :action) "build")
                        (propertize "[B] " 'font-lock-face 'goblins-attention)
                      (propertize "[F] " 'font-lock-face 'goblins-added))
                    (goblins--safe (plist-get item :name)) " "
                    (goblins--safe (or (goblins--versions (plist-get item :versions)) "")) "\n")))))))

(defun goblins--insert-diff-files (request files)
  (dolist (file files)
    (let ((nix (goblins--nix-file-p (car file))))
      (magit-insert-section (goblins-diff-file-section (list request (car file)) (not nix))
        (magit-insert-heading
          (propertize (format "%-11s%s" (nth 1 file) (goblins--safe (car file)))
                      'font-lock-face
                      (goblins--diff-face 'magit-diff-file-heading 'diff-file-header)))
        (dolist (line (nth 2 file))
          ;; The newline carries the face too, so backgrounds span the window.
          (insert (propertize
                   (concat (goblins--safe (string-replace "\t" "    " line)) "\n")
                   'font-lock-face
                   (pcase (and (> (length line) 0) (aref line 0))
                     (?@ (goblins--diff-face 'magit-diff-hunk-heading 'diff-hunk-header))
                     (?+ (goblins--diff-face 'magit-diff-added 'diff-added))
                     (?- (goblins--diff-face 'magit-diff-removed 'diff-removed))
                     (_ (goblins--diff-face 'magit-diff-context 'diff-context))))))))))

(defun goblins--insert-diff (request patch)
  "Insert PATCH of REQUEST like a Magit diff: Nix files expanded first, and
all other files in a collapsed section of their own."
  (require 'diff-mode)
  (let* ((files (goblins--patch-files patch))
         (nix (cl-remove-if-not (lambda (f) (goblins--nix-file-p (car f))) files))
         (other (cl-remove-if (lambda (f) (goblins--nix-file-p (car f))) files))
         (count (lambda (n) (format " (%d file%s)" n (if (= n 1) "" "s")))))
    (insert "\n")
    (magit-insert-section (goblins-diff-section (list 'nix-diff request))
      (magit-insert-heading
        (propertize "Nix changes" 'font-lock-face 'magit-section-heading)
        (funcall count (length nix)))
      (unless nix (insert "No Nix changes\n"))
      (goblins--insert-diff-files request nix))
    (when other
      (magit-insert-section (goblins-diff-section (list 'other-diff request) t)
        (magit-insert-heading
          (propertize "Other changes" 'font-lock-face 'magit-section-heading)
          (funcall count (length other)))
        (goblins--insert-diff-files request other)))))

(defun goblins--default-directory ()
  (let ((root (or (getenv "XDG_RUNTIME_DIR")
                  (format "/run/user/%s" (user-uid)))))
    (if (file-directory-p root)
        (expand-file-name "goblins" root)
      (format "/tmp/goblins-control-%s" (user-uid)))))

(defun goblins--endpoint-key (entry)
  "The daemon key of ENTRY, an element of `goblins-endpoints'."
  (let ((host (plist-get (cdr entry) :host))
        (state (plist-get (cdr entry) :state-dir)))
    (cond ((not host)
           (directory-file-name
            ;; On this machine whatever buffer asks, so never relative to a
            ;; remote `default-directory'.
            (expand-file-name (or state goblins-state-directory
                                  (goblins--default-directory))
                              "~/")))
          ((not (and (stringp host)
                     (string-match-p "\\`[^:/[:space:]]+\\'" host)))
           (user-error "Goblins endpoint %s: :host is not an ssh destination"
                       (car entry)))
          ((not (and (stringp state) (string-prefix-p "/" state)))
           (user-error "Goblins endpoint %s: :host needs an absolute :state-dir"
                       (car entry)))
          (t (concat "/ssh:" host ":" (directory-file-name state))))))

(defun goblins--endpoint (directory)
  "The element of `goblins-endpoints' whose key is DIRECTORY, or nil."
  (cl-find-if (lambda (entry)
                (equal (ignore-errors (goblins--endpoint-key entry)) directory))
              goblins-endpoints))

(defcustom goblins-local-daemon-name nil
  "The name of your own daemon where several daemons are listed.
Nil means this machine's host name.  A daemon of `goblins-endpoints' goes by
its name there."
  :type '(choice (const :tag "This machine's host name" nil) string)
  :group 'goblins)

(defun goblins--daemon-name (key)
  "The name of daemon KEY for display: its endpoint's, else
`goblins-local-daemon-name' or this machine's host name."
  (or (car (goblins--endpoint key))
      (goblins--daemon-destination key)
      goblins-local-daemon-name
      (system-name)))

(defun goblins--endpoint-on-machine (directory)
  "The key of the first endpoint on the machine of remote DIRECTORY, or nil.
Two file names are on one machine when their host and user are the same."
  (when (and (not (string-prefix-p "/goblins:" directory))
             (file-remote-p directory))
    (let ((host (file-remote-p directory 'host))
          (user (file-remote-p directory 'user)))
      (cl-loop for entry in goblins-endpoints
               for key = (and (plist-get (cdr entry) :host)
                              (goblins--endpoint-key entry))
               when (and key
                         (equal (file-remote-p key 'host) host)
                         (equal (file-remote-p key 'user) user))
               return key))))

(defun goblins--daemon-destination (directory)
  "The ssh destination of daemon DIRECTORY, or nil for a local daemon."
  (when-let* ((host (file-remote-p directory 'host)))
    (let ((user (file-remote-p directory 'user)))
      (if user (concat user "@" host) host))))

(defun goblins--daemon-arguments (directory)
  "The CLI arguments that select daemon DIRECTORY."
  (let ((destination (goblins--daemon-destination directory))
        (program (plist-get (cdr (goblins--endpoint directory)) :program)))
    (append (and destination (list "--host" destination))
            (and destination program (list "--remote-program" program))
            (list "--state-dir" (file-local-name directory)))))

(defun goblins--host-file (directory path)
  "PATH, a file on the machine of daemon DIRECTORY, as an Emacs file name.
A nil DIRECTORY is a daemon on this machine."
  (concat (or goblins--file-prefix-override
              (and directory (file-remote-p directory))
              "")
          path))

(defun goblins--same-machine-p (one other)
  "Whether file names ONE and OTHER are on one machine: same host, same user."
  (and (equal (file-remote-p one 'host) (file-remote-p other 'host))
       (equal (file-remote-p one 'user) (file-remote-p other 'user))))

(defun goblins--check-launch-directory (daemon directory)
  "Signal a `user-error' unless DIRECTORY is on the machine of DAEMON."
  (unless (goblins--same-machine-p daemon directory)
    (if (file-remote-p directory)
        (user-error "No Goblins endpoint for %s; add one to goblins-endpoints"
                    (file-remote-p directory 'host))
      (user-error "%s is not on this server's machine"
                  (abbreviate-file-name directory)))))

(defun goblins--wait-seconds ()
  "How long to wait for this buffer's daemon to answer while connecting.
A first ssh connection is slow."
  (if (file-remote-p goblins--directory) 15 3))

(defun goblins--read-daemon (prompt)
  "Read a daemon with PROMPT and return its key.
Complete over the names in `goblins-endpoints'; any other input is a state
directory on this machine.  Empty input is the daemon in use."
  (let* ((default (goblins--resolve-directory))
         (input (completing-read (format-prompt prompt default)
                                 (mapcar #'car goblins-endpoints)
                                 nil nil nil nil default))
         (entry (assoc input goblins-endpoints)))
    (cond (entry (goblins--endpoint-key entry))
          ;; The default, or a key typed out: already a daemon key.
          ((file-remote-p input) input)
          ;; A directory on this machine, also from a remote buffer.
          (t (expand-file-name input (and (file-remote-p default-directory) "~/"))))))

;;;###autoload
(defun goblins-remote-connect (name)
  "Connect to the daemon called NAME in `goblins-endpoints'.
The sidebar then lists its goblins under its heading.  Return its status
buffer, which is not displayed."
  (interactive (list (completing-read "Connect to Goblins daemon: "
                                      (mapcar #'car goblins-endpoints) nil t)))
  (let ((source (goblins--status-buffer
                 (goblins--endpoint-key (or (assoc name goblins-endpoints)
                                            (user-error "No Goblins endpoint %s" name))))))
    (with-current-buffer source
      (unless (or goblins--connection (process-live-p goblins--server-process))
        (goblins-refresh)))
    source))

(defun goblins--safe (value)
  "Render VALUE on one line, escaping control and bidi formatting characters."
  (replace-regexp-in-string
   "[[:cntrl:]\u2028\u2029\u202a-\u202e\u2066-\u2069]"
   (lambda (s) (format "\\u%04x" (string-to-char s)))
   (format "%s" (or value "—")) t t))

(defun goblins--field (label value)
  (insert (format "    %-12s%s\n" label (goblins--safe value))))

(defun goblins--wrapped-field (label value)
  "Insert a field like `goblins--field', VALUE wrapped to the window.
Long values such as host commands break at spaces where they can, and
continue under the value; no character of VALUE is changed or dropped."
  (let* ((indent (make-string 16 ?\s))
         (window (get-buffer-window (current-buffer) t))
         (width (max 20 (- (if window (window-body-width window) 100) 17)))
         (rest (goblins--safe value))
         (first t))
    (while (or first (not (string-empty-p rest)))
      (let ((cut (if (<= (length rest) width)
                     (length rest)
                   (let ((space (cl-position ?\s rest :end width :from-end t)))
                     (if (and space (> space 0)) (1+ space) width)))))
        (insert (if first (format "    %-12s" label) indent)
                (substring rest 0 cut) "\n")
        (setq rest (substring rest cut) first nil)))))

(defun goblins--insert-host-command (preview)
  "Insert a host command's PREVIEW as fields: its warning, command,
directory, each variable and time limit.  These are the daemon's escaped
values, so no request text can add a line or a field."
  (insert "    " (propertize (goblins--safe (car (split-string
                                                   (or (plist-get preview :description) "")
                                                   "\n")))
                               'face 'goblins-dim)
          "\n")
  (when-let* ((name (plist-get preview :name)))
    (goblins--wrapped-field "Name:" name))
  (goblins--wrapped-field "Command:" (plist-get preview :command))
  (goblins--wrapped-field "Directory:" (plist-get preview :directory))
  (seq-doseq (variable (plist-get preview :environment))
    (goblins--wrapped-field "Variable:" variable))
  (goblins--wrapped-field "Time limit:" (plist-get preview :time_limit)))

(defun goblins--host-duration (started)
  "How long ago STARTED, in Unix seconds, was: \"45s\", \"3m12s\", \"1h05m\" or
\"2d03h\"."
  (when (numberp started)
    (let ((seconds (max 0 (floor (- (float-time) started)))))
      (cond ((< seconds 60) (format "%ds" seconds))
            ((< seconds 3600) (format "%dm%02ds" (/ seconds 60) (% seconds 60)))
            ((< seconds 86400) (format "%dh%02dm" (/ seconds 3600) (/ (% seconds 3600) 60)))
            (t (format "%dd%02dh" (/ seconds 86400) (/ (% seconds 86400) 3600)))))))

(defun goblins--request-state (record)
  "RECORD's state, followed by how long a running host command has run."
  (let ((state (goblins--safe (plist-get record :state))))
    (if-let* (((equal (plist-get record :state) "running"))
              (age (goblins--host-duration (plist-get record :started_at))))
        (format "%s %s" state age)
      state)))

(defun goblins--request-subject (record)
  "What RECORD asks for, on one line.  A host command is cut to 60
characters: its approval shows it whole.  A paused raid's prompt, whose
package is the raid's name, says what it waits for."
  (let ((subject (goblins--safe (plist-get record :package))))
    (pcase (plist-get record :kind)
      ("host-command" (truncate-string-to-width subject 60 nil nil "…"))
      ("raid-owner" (format "raid %s paused%s" subject
                            (if (equal (plist-get record :state) "pending")
                                ": pick a new owner" "")))
      (_ subject))))

;;;; Ports (ADR 0023): what every view says about a forward

(defface goblins-port-live '((t :inherit success))
  "A forward that something in the goblin's network listens behind."
  :group 'goblins)
(defface goblins-port-idle '((t :inherit warning))
  "A forward that nothing listens behind yet." :group 'goblins)
(defface goblins-port-unforwarded '((t :inherit shadow))
  "A port something listens on in a goblin's network that nothing forwards."
  :group 'goblins)
(defface goblins-port-exposed '((t :inherit error))
  "A forward bound beyond the host's loopback, and a refused host side."
  :group 'goblins)
(defface goblins-port-request '((t :inherit goblins-attention))
  "A forward a goblin asks for." :group 'goblins)

(defun goblins--port-endpoint (address port)
  "ADDRESS and PORT as one endpoint, an IPv6 address in brackets."
  (let ((address (goblins--safe address)))
    (if (string-search ":" address) (format "[%s]:%s" address port) (format "%s:%s" address port))))

(defun goblins--port-ipv6-p (address)
  (and (stringp address) (string-search ":" address) t))

(defun goblins--port-wildcard-p (address)
  (member address '("0.0.0.0" "::")))

(defun goblins--port-loopback-p (address)
  "Whether ADDRESS is a loopback address: 127.0.0.0/8 or ::1."
  (and (stringp address)
       (or (equal address "::1") (string-prefix-p "127." address))))

(defun goblins--port-exposure (address)
  "How a forward bound at ADDRESS reaches beyond this machine, or nil: every
interface for a wildcard, else that one address."
  (cond ((goblins--port-loopback-p address) nil)
        ((goblins--port-wildcard-p address) "every interface")
        (t (format "%s only" (goblins--safe address)))))

(defun goblins--port-reverse-p (mapping)
  "Whether MAPPING is a reverse: a goblin port that leads to the host."
  (equal (plist-get mapping :direction) "reverse"))

(defun goblins--port-ipv4-note (mapping)
  "\" (127.0.0.1 only)\" for a reverse that listens on the goblin's 127.0.0.1
alone, else the empty string."
  (if (plist-get mapping :ipv4_only) " (127.0.0.1 only)" ""))

(defun goblins--port-label (mapping &optional compact)
  "MAPPING as its host side, then where it leads when the port differs:
\"5173\", \"41873 → 9229\", \"0.0.0.0:8080 → 3000 ⚠\".  The address shows only
when it is not 127.0.0.1, and a bind beyond loopback ends in ⚠.  A reverse
always shows its goblin port, after an arrow toward the host: \"15432 ← 5432\",
then \" (127.0.0.1 only)\" unless COMPACT.  COMPACT leaves out the spaces
around the arrow."
  (let* ((address (plist-get mapping :host_address))
         (host (plist-get mapping :host_port))
         (goblin (plist-get mapping :goblin_port))
         (exposed (not (goblins--port-loopback-p address))))
    (if (goblins--port-reverse-p mapping)
        (concat (format (if compact "%s←%s" "%s ← %s") host goblin)
                (if compact "" (goblins--port-ipv4-note mapping)))
      (concat (if (equal address "127.0.0.1") (format "%s" host) (goblins--port-endpoint address host))
              (if (eql host goblin) "" (format (if compact "→%s" " → %s") goblin))
              (if exposed (propertize (if compact "⚠" " ⚠") 'face 'goblins-port-exposed
                                      'font-lock-face 'goblins-port-exposed)
                "")))))

(defun goblins--port-reach-address (mapping)
  "The address that reaches MAPPING on the daemon's machine: its bind
address, a wildcard as loopback of its family."
  (pcase (plist-get mapping :host_address) ("0.0.0.0" "127.0.0.1") ("::" "::1") (a a)))

(defun goblins--port-url (mapping)
  "The URL that opens MAPPING on the daemon's machine."
  (format "http://%s/" (goblins--port-endpoint (goblins--port-reach-address mapping)
                                               (plist-get mapping :host_port))))

(defun goblins--port-remote-host (source)
  "The ssh destination of SOURCE's daemon, or nil for one on this machine.
A killed SOURCE is a user error: which machine it named is not known."
  (unless (buffer-live-p source)
    (user-error "The Goblins status buffer of this forward is gone; open the ports again"))
  (goblins--daemon-destination (buffer-local-value 'goblins--directory source)))

(defun goblins--port-check-forward (mapping)
  "Refuse MAPPING unless it is a forward: a reverse has no URL to open."
  (when (goblins--port-reverse-p mapping)
    (user-error "A reverse leads from the goblin to the host; it has no URL to open")))

(defun goblins--browse-forward (source mapping)
  "Open MAPPING, a forward of SOURCE's daemon, in the browser.  A forward on
another machine opens nothing here: its host side is on that machine."
  (goblins--port-check-forward mapping)
  (let ((url (goblins--port-url mapping)))
    (if-let* ((host (goblins--port-remote-host source)))
        (user-error "%s is on %s, not this machine; reach it with ssh -L %s:%s %s"
                    url host (plist-get mapping :host_port)
                    (goblins--port-endpoint (goblins--port-reach-address mapping)
                                            (plist-get mapping :host_port))
                    host)
      (browse-url url))))

(defun goblins--copy-forward-url (source mapping)
  "Copy the URL of MAPPING, a forward of SOURCE's daemon, saying which
machine it is on when that is not this one."
  (goblins--port-check-forward mapping)
  (let ((url (goblins--port-url mapping))
        ;; Before the kill ring changes: a gone source is an error.
        (host (goblins--port-remote-host source)))
    (kill-new url)
    (if host
        (message "Copied %s (on %s)" url host)
      (message "Copied %s" url))))

(defun goblins--port-tag (mapping)
  "Where MAPPING comes from, in short: scope, cfg, host or req."
  (if (and (plist-get mapping :scope) (not (plist-get mapping :session)))
      "scope"
    (pcase (plist-get mapping :source)
      ("configuration" "cfg") ("approved" "req") ("host" "host")
      (other (goblins--safe (or other "?"))))))

(defun goblins--port-holder (mapping)
  "Who holds MAPPING: a goblin's name, or \"scope NAME\"."
  (cond ((plist-get mapping :agent_name) (goblins--safe (plist-get mapping :agent_name)))
        ((plist-get mapping :scope) (format "scope %s" (goblins--safe (plist-get mapping :scope))))
        (t "-")))

(defun goblins--port-sort (mappings)
  "MAPPINGS sorted by host port, then address."
  (sort (copy-sequence mappings)
        (lambda (a b)
          (let ((pa (plist-get a :host_port)) (pb (plist-get b :host_port)))
            (if (eql pa pb)
                (string< (or (plist-get a :host_address) "") (or (plist-get b :host_address) ""))
              (< (or pa 0) (or pb 0)))))))

(defun goblins--session-forwards (session)
  "The forwards and reverses SESSION's supervisor holds, as `ports.list'
entries, by host port."
  (goblins--port-sort
   (mapcar (lambda (m) (append (list :session (plist-get session :id)
                                     :agent_name (plist-get session :agent_name)
                                     :scope (plist-get session :scope))
                               m))
           (append (plist-get session :ports) nil))))

(defun goblins--scope-forwards (snapshot scope)
  "The forwards and reverses SCOPE's process holds in SNAPSHOT, as
`ports.list' entries."
  (when scope
    (goblins--port-sort
     (mapcar (lambda (m) (append (list :session nil :agent_name nil :scope scope) m))
             (append (plist-get (cl-find scope (append (plist-get snapshot :scopes) nil)
                                         :key (lambda (s) (plist-get s :name)) :test #'equal)
                                :ports)
                     nil)))))

(defun goblins--snapshot-forwards (snapshot)
  "Every forward and reverse of SNAPSHOT: each running goblin's, then each
scope's.  A reverse's host port is never a forward's, so a reverse holds its
host port for `goblins--port-holding' too."
  (append (cl-mapcan (lambda (s)
                       (unless (member (plist-get s :state) '("stopped" "failed"))
                         (goblins--session-forwards s)))
                     (append (plist-get snapshot :sessions) nil))
          (cl-mapcan (lambda (scope) (goblins--scope-forwards snapshot (plist-get scope :name)))
                     (append (plist-get snapshot :scopes) nil))))

(defun goblins--port-request-sides (record)
  "The host address, host port and goblin port RECORD, a port request, asks
for, from its preview or else from its spec."
  (let ((preview (plist-get record :preview)))
    (if (and (listp preview) (integerp (plist-get preview :goblin_port)))
        (list (plist-get preview :host_address) (plist-get preview :host_port)
              (plist-get preview :goblin_port))
      (let* ((spec (replace-regexp-in-string "/tcp\\'" "" (or (plist-get record :package) "")))
             (parts (split-string spec ":"))
             (number (lambda (s) (and s (string-match-p "\\`[0-9]+\\'" s) (string-to-number s)))))
        (pcase (length parts)
          (1 (list "127.0.0.1" (funcall number (nth 0 parts)) (funcall number (nth 0 parts))))
          (2 (list "127.0.0.1" (funcall number (nth 0 parts)) (funcall number (nth 1 parts))))
          (3 (list (nth 0 parts) (funcall number (nth 1 parts)) (funcall number (nth 2 parts)))))))))

(defun goblins--port-holding (snapshot address port)
  "The forward of SNAPSHOT that holds host PORT where ADDRESS would bind, or
nil.  As the server decides: the same port and address family, with the same
address or a wildcard on either side."
  (unless (memq port '(nil 0))
    (cl-find-if (lambda (m)
                  (and (eql (plist-get m :host_port) port)
                       (let ((held (plist-get m :host_address)))
                         (and (eq (goblins--port-ipv6-p held) (goblins--port-ipv6-p address))
                              (or (equal held address)
                                  (goblins--port-wildcard-p held)
                                  (goblins--port-wildcard-p address))))))
                (goblins--snapshot-forwards snapshot))))

(defun goblins--port-free-after (snapshot address port)
  "The first host port after PORT that no forward of SNAPSHOT holds at ADDRESS."
  (cl-loop for candidate from (1+ port) to (min 65535 (+ port 100))
           unless (goblins--port-holding snapshot address candidate) return candidate))

(defun goblins--port-conflict (snapshot record)
  "Why RECORD, a port request, cannot be forwarded as asked, or nil: the
forward of SNAPSHOT that holds its host side."
  (pcase-let ((`(,address ,port ,_) (goblins--port-request-sides record)))
    (when-let* ((held (goblins--port-holding snapshot address port)))
      (format "%s is held by %s (%s)"
              (goblins--port-endpoint (plist-get held :host_address) (plist-get held :host_port))
              (goblins--port-holder held) (goblins--port-tag held)))))

(defun goblins--port-badge (session)
  "The forwards SESSION holds, in short, like \"↦ 5173 41873→9229\", or nil.
More than three read \"↦ 5 ports\"."
  (when-let* ((forwards (goblins--session-forwards session)))
    (concat "↦ "
            (if (> (length forwards) 3)
                (format "%d ports" (length forwards))
              (mapconcat (lambda (m) (goblins--port-label m t)) forwards " ")))))

(defun goblins--read-host-side (record &optional initial)
  "Another host side for RECORD, a port request, [ADDR:]PORT or a whole spec,
with INITIAL as the text to edit; nil keeps the side it asked for."
  (let ((side (string-trim
               (read-string (format "Forward %s; host side [ADDR:]PORT, 0 for any free port: "
                                    (goblins--safe (plist-get record :package)))
                            initial))))
    (unless (string-empty-p side) side)))

(defun goblins--port-side-spec (record side)
  "The forward RECORD's approval makes with host SIDE: \"0\" asks for any free
port, as the spec 0:GOBLIN; anything else goes as typed."
  (if (equal side "0")
      (format "0:%s" (nth 2 (goblins--port-request-sides record)))
    side))

(defcustom goblins-messages-goblin-faces
  '(font-lock-keyword-face font-lock-warning-face font-lock-string-face
    font-lock-constant-face font-lock-function-name-face font-lock-type-face)
  "Faces that tell goblins apart in the sidebar and message list.
Goblins take them in order of first appearance."
  :type '(repeat face) :group 'goblins)

(defvar goblins--goblin-colors (make-hash-table :test #'equal)
  "Session ID to its index in `goblins-messages-goblin-faces'.")

(defun goblins--goblin-face (id)
  "The face that marks session ID everywhere, the next free one for a new goblin."
  (let ((faces goblins-messages-goblin-faces))
    (if (null faces) 'bold
      (let ((index (or (gethash id goblins--goblin-colors)
                       (puthash id (hash-table-count goblins--goblin-colors)
                                goblins--goblin-colors))))
        (list (nth (mod index (length faces)) faces) 'bold)))))

(defconst goblins--icons-directory
  (expand-file-name "icons" (file-name-directory
                             (file-truename (or load-file-name buffer-file-name))))
  "The icons shipped with Goblins.")

(defcustom goblins-agent-icons
  '(("claude" :svg "claude.svg" :color "#D97757" :text "✻")
    ("codex" :svg "codex.svg" :color "#7A9DFF" :text "◎")
    (t :svg "terminal.svg" :color goblins-dim :text "›"))
  "Icons for goblins, keyed by their configuration's integration.
Each entry is (INTEGRATION . PLIST), where INTEGRATION is the
\"integration\" of the goblin's configuration, such as \"claude\", and the t
entry is for every other goblin.  :svg is an SVG file, relative to the icons
shipped with Goblins or absolute, drawn at line height; :color, a colour or a
face, colours a single-colour SVG (its currentColor) and :text; :text is
shown where Emacs cannot draw the SVG.  A broken SVG file shows as Emacs's
empty image."
  :type '(alist :key-type (choice string (const :tag "Any other" t))
                :value-type (plist :options ((:svg file) (:color (choice color face))
                                             (:text string))))
  :group 'goblins)

(defvar goblins--integrations (make-hash-table :test #'equal)
  "(DAEMON CONFIGURATION NAME) to that configuration's integration, or nil.")

(defun goblins--read-integration (file name)
  "The integration of configuration NAME in the manifest FILE, or nil.
The symbol `unread' when FILE cannot be read or is no manifest."
  (condition-case nil
      (with-temp-buffer
        (insert-file-contents file)
        (let* ((manifest (json-parse-buffer :object-type 'hash-table :null-object nil))
               (goblin (gethash name (gethash "goblins" manifest)))
               (integration (gethash "integration" goblin)))
          (and (stringp integration) integration)))
    (error 'unread)))

(defun goblins--session-integration (session)
  "The integration of SESSION's configuration, such as \"claude\", or nil.
SESSION belongs to the daemon of the current buffer's `goblins--directory'.
The daemon reports it once the goblin's sandbox has started.  Before that,
and from a daemon too old to report it, it is read from the configuration's
manifest once per Emacs session: a configuration lives in the Nix store and
never changes.  This runs while rendering, so the manifest of a daemon on
another machine is read only once TRAMP has a connection there."
  (let ((integration (plist-get session :integration))
        (file (plist-get session :configuration))
        (name (plist-get session :name)))
    (if (stringp integration)
        integration
      (when (and (stringp file) (stringp name) (file-name-absolute-p file)
                 (not (file-remote-p file)))
        (let* ((daemon goblins--directory)
               (path (goblins--host-file daemon file))
               (key (list daemon file name))
               (known (gethash key goblins--integrations 'unread)))
          (cond ((not (eq known 'unread)) known)
                ((and (file-remote-p path) (not (file-remote-p path nil t))) nil)
                (t (let* ((non-essential t)
                          (read (goblins--read-integration path name)))
                     ;; A failed read is tried again: the link may be back.
                     (unless (eq read 'unread)
                       (puthash key read goblins--integrations))))))))))

(defvar goblins--icon-images (make-hash-table :test #'equal)
  "Icon images by file, colour and the pixel sizes they were made for.")

(defun goblins--icon-color (color)
  "COLOR, a colour name or a face, as a colour name, or nil."
  (cond ((stringp color) color)
        ((and color (symbolp color) (facep color)) (face-foreground color nil t))))

(defun goblins--icon-image (file color)
  "An image of the SVG FILE in COLOR, four fifths as high as a character and at
most two wide, or nil where it cannot be drawn."
  (when (and file (display-images-p) (image-type-available-p 'svg))
    (let* ((file (expand-file-name file goblins--icons-directory))
           ;; A little under the line height, so rows keep some air.
           (height (round (* 0.8 (frame-char-height))))
           (width (* 2 (frame-char-width)))
           (key (list file color height width)))
      (or (gethash key goblins--icon-images)
          (when-let* (((file-readable-p file))
                      (image (ignore-errors
                               (apply #'create-image file 'svg nil
                                      :height height :max-height height :max-width width
                                      :scale 1 :ascent 'center
                                      (and color (list :foreground color))))))
            (puthash key image goblins--icon-images))))))

(defun goblins--icon (spec)
  "The icon of SPEC, a plist like those of `goblins-agent-icons': its SVG
where Emacs can draw it, else its text."
  (let* ((color (goblins--icon-color (plist-get spec :color)))
         (image (goblins--icon-image (plist-get spec :svg) color)))
    (if image
        (propertize "*" 'display image)
      (propertize (or (plist-get spec :text) " ")
                  'face (and color (list :foreground color))))))

(defun goblins--agent-icon (session)
  "The icon of SESSION's agent, from `goblins-agent-icons'."
  (goblins--icon (cdr (or (assoc (goblins--session-integration session) goblins-agent-icons)
                          (assq t goblins-agent-icons)))))

(defun goblins--created-by (session)
  "The name of the raid owner that ran SESSION, or nil if the host started it."
  (let ((creator (plist-get session :created_by)))
    (and (listp creator) (plist-get creator :agent_name))))

(defun goblins--raid-owner-member-line (member)
  "MEMBER of a paused raid's prompt on one line: name, configuration, role,
state, and whether its owner created it."
  (concat (goblins--safe (plist-get member :agent_name))
          (format " (%s)" (goblins--safe (plist-get member :name)))
          (if-let* ((role (plist-get member :role)) ((stringp role)))
              (format "  %s" (goblins--safe role)) "")
          (format "  %s" (goblins--safe (plist-get member :state)))
          (if (eq (plist-get member :created) t) "  created" "")))

(defun goblins--insert-raid-owner-fields (preview)
  "Insert a paused raid's PREVIEW as fields: the raid, its former owner and
each member."
  (goblins--field "Raid:" (plist-get preview :name))
  (goblins--field "Former owner:"
                  (let ((former (plist-get preview :former_owner)))
                    (and (listp former) (plist-get former :agent_name))))
  (let ((members (append (plist-get preview :members) nil)))
    (if (null members)
        (goblins--field "Members:" "none")
      (dolist (member members)
        ;; Already escaped: `goblins--field' would escape it again.
        (insert (format "    %-12s%s\n" (if (eq member (car members)) "Members:" "")
                        (goblins--raid-owner-member-line member)))))))

(defun goblins--awaiting-preview-p (record)
  "Whether RECORD is a dev shell refresh whose preview is not ready yet."
  (and (equal (plist-get record :kind) "devshell")
       (not (plist-get record :preview))))

(defun goblins--insert-request (record &optional details hide heading)
  "Insert RECORD as a section; DETAILS adds its fields and preview.
HIDE starts it folded and HEADING replaces the default heading text."
  (magit-insert-section section
    (goblins-request-section (plist-get record :id) hide)
    (oset section record record)
    (oset section details details)
    (magit-insert-heading
      (or heading
          (concat (format "  %s  %s  [%s]"
                          (goblins--request-agent-label record)
                          (goblins--request-subject record)
                          (goblins--request-state record))
                  (goblins--port-request-note record))))
    (when details
      (goblins--field "Reason:" (plist-get record :reason))
      (goblins--field "Session:" (plist-get record :session))
      (goblins--field "Request:" (plist-get record :id))
      (when-let* ((preview (plist-get record :preview))
                  ((plist-get preview :command)))
        (goblins--insert-host-command preview))
      (when-let* ((preview (plist-get record :preview))
                  ((equal (plist-get record :kind) "raid-owner")))
        (goblins--insert-raid-owner-fields preview))
      (when-let* ((preview (plist-get record :preview))
                  ((not (equal (plist-get preview :kind) "devshell")))
                  ((not (equal (plist-get record :kind) "raid-owner")))
                  ((not (plist-get preview :command))))
        ;; A multi-line description is escaped line by line.
        (let ((lines (split-string
                      (or (plist-get preview :description)
                          (if-let* ((error (plist-get preview :error)))
                              error
                            (format "In store: %s; download: %s; build required: %s"
                                    (if (eq (plist-get preview :in_store) t) "yes" "no")
                                    (or (plist-get preview :download) "unknown")
                                    (if (eq (plist-get preview :build_required) t) "yes" "no"))))
                      "\n")))
          (goblins--wrapped-field "Preview:" (car lines))
          (dolist (line (cdr lines))
            (goblins--wrapped-field "" line))))
      (when (goblins--awaiting-preview-p record)
        (goblins--field "Preview:" "evaluating the refresh; its preview follows"))
      (when-let* ((message (plist-get record :message)))
        (goblins--field "Message:" message))
      (when-let* ((preview (plist-get record :preview)))
        (when (equal (plist-get preview :kind) "devshell")
          (insert "\n")
          (goblins--insert-devshell-summary (plist-get record :id) preview))
        ;; The preview's source diff follows its summary.
        (let ((patch (plist-get preview :diff)))
          (unless (string-empty-p (or patch ""))
            (goblins--insert-diff (plist-get record :id) patch))))
      (insert "\n"))))

(defun goblins--port-request-note (record)
  "For RECORD, a pending port request whose host side is taken, what holds
it and a free port to approve instead; else the empty string."
  (if-let* (((equal (plist-get record :kind) "port"))
            ((equal (plist-get record :state) "pending"))
            (conflict (goblins--port-conflict goblins--snapshot record)))
      (concat "  " (goblins--face (concat "✕ " conflict) 'goblins-port-exposed)
              (pcase-let ((`(,address ,port ,_) (goblins--port-request-sides record)))
                (if-let* ((free (goblins--port-free-after goblins--snapshot address port)))
                    (goblins--face (format " · a offers %s" free) 'goblins-dim)
                  "")))
    ""))

(defun goblins--request-agent-label (request)
  "Name REQUEST's sandbox, from the snapshot while its session is retained."
  (let ((agent (cl-find (plist-get request :session)
                        (append (plist-get goblins--snapshot :sessions) nil)
                        :key (lambda (s) (plist-get s :id)) :test #'equal)))
    (goblins--safe (or (plist-get agent :agent_name) (plist-get request :agent_name)))))

(defun goblins--finished-p (session)
  "Whether SESSION has stopped or failed."
  (member (plist-get session :state) '("stopped" "failed")))

(defun goblins--insert-agent-fields (agent)
  (goblins--field "Session:" (plist-get agent :id))
  (goblins--field "State:" (plist-get agent :state))
  (goblins--field "Activity:"
                  (concat (or (plist-get agent :agent_state) "unknown")
                          (when-let* ((since (plist-get agent :agent_state_since))
                                      ((numberp since)))
                            (concat " for " (goblins--host-duration (/ since 1000.0))))))
  (when-let* ((problem (goblins--activity-problem agent)))
    (goblins--field "" problem))
  (goblins--field "Config:" (plist-get agent :name))
  (when-let* ((creator (goblins--created-by agent)))
    (goblins--field "Created by:" creator))
  (goblins--field "Startup:" (string-join (append (plist-get agent :initial_packages) nil) ", "))
  (goblins--field "Granted:" (string-join (append (plist-get agent :packages) nil) ", "))
  (when-let* ((auto (append (plist-get agent :auto_approve) nil)))
    (goblins--field "Auto:" (string-join auto ", ")))
  (when-let* ((detail (plist-get agent :detail)))
    (goblins--field "Detail:" detail)))

(defun goblins--pending-port-requests (id)
  "The pending port requests of goblin ID in this status buffer's snapshot."
  (cl-remove-if-not (lambda (r) (and (equal (plist-get r :session) id)
                                     (equal (plist-get r :kind) "port")
                                     (equal (plist-get r :state) "pending")))
                    (append (plist-get goblins--snapshot :permissions) nil)))

(defun goblins--insert-forwards (forwards)
  "Insert FORWARDS, every forward and reverse the server holds, one line each
by host port."
  (dolist (m (goblins--port-sort forwards))
    (let ((exposed (not (goblins--port-loopback-p (plist-get m :host_address)))))
      (insert "  "
              (if exposed (goblins--face "⚠ " 'goblins-port-exposed) "  ")
              (goblins--face (format "%-22s" (goblins--port-endpoint (plist-get m :host_address)
                                                                     (plist-get m :host_port)))
                             (if exposed 'goblins-port-exposed 'default))
              (format (if (goblins--port-reverse-p m) " ← %-24s %-14s %-6s " " → %-24s %-14s %-6s ")
                      ;; The network it leads into: a member's forward
                      ;; reaches its scope's.
                      (format "%s:%s" (if (plist-get m :scope)
                                          (format "scope %s" (goblins--safe (plist-get m :scope)))
                                        (goblins--safe (plist-get m :agent_name)))
                              (plist-get m :goblin_port))
                      (goblins--port-holder m) (goblins--port-tag m))
              (goblins--face (concat (plist-get m :spec) (goblins--port-ipv4-note m)) 'goblins-dim)
              "\n"))))

(defun goblins-toggle-section ()
  "Expand or collapse the section at point: a group of the overview, or a
summary or diff section, which also fold in the details view."
  (interactive)
  (when-let* ((section (magit-current-section)))
    (when (or (object-of-class-p section 'goblins-fold-section)
              (and (not goblins--details) (oref section children)))
      (magit-section-toggle section))))

(defun goblins-details ()
  "Show the selected sandbox or request in the details view."
  (interactive)
  (unless goblins--details
    (let* ((section (magit-current-section))
           (kind (cond ((object-of-class-p section 'goblins-agent-section) 'agent)
                       ((object-of-class-p section 'goblins-request-section) 'request))))
      (when kind
        (setq goblins--overview-position
              (cons (magit-section-ident section) (- (point) (oref section start)))
              goblins--overview-folds nil)
        (cl-labels ((remember (item)
                      (when (oref item children)
                        (push (cons (magit-section-ident item) (oref item hidden))
                              goblins--overview-folds))
                      (mapc #'remember (oref item children))))
          (remember magit-root-section))
        (setq goblins--details (list kind (oref section value) goblins--instance))
        (goto-char (point-min))
        (goblins--render)))))

(defun goblins-back ()
  "Return from details to the overview, preserving selection and folds."
  (interactive)
  (when goblins--details
    (setq goblins--details nil)
    (goblins--render)
    (dolist (fold goblins--overview-folds)
      (when-let* ((section (magit-get-section (car fold))))
        (oset section hidden (cdr fold))))
    (magit-section-show magit-root-section)
    (goto-char (point-min))
    (when-let* ((section (magit-get-section (car goblins--overview-position))))
      (goto-char (min (+ (oref section start) (cdr goblins--overview-position))
                      (1- (oref section end)))))
    (setq goblins--overview-position nil goblins--overview-folds nil)))

(defun goblins--render-details ()
  "Render live details for the retained immutable identity."
  (let* ((kind (nth 0 goblins--details))
         (id (nth 1 goblins--details))
         (record (and (equal (nth 2 goblins--details) goblins--instance)
                      (cl-find id (append (plist-get goblins--snapshot
                                                     (if (eq kind 'agent) :sessions :permissions)) nil)
                               :key (lambda (r) (plist-get r :id)) :test #'equal)))
         (offset (point))
         (inhibit-read-only t))
    (erase-buffer)
    (magit-insert-section (goblins-section 'details-root)
      (insert (propertize "Goblins details\n" 'font-lock-face 'magit-section-heading)
              (goblins--safe goblins--notice) "\n")
      (goblins--insert-messaging-warning goblins--snapshot)
      (insert "b / q: back to overview    t: terminal    a / d: decide request\n\n")
      (cond
       ((null record) (insert "This entry is no longer retained. Return to the overview with b.\n"))
       ((eq kind 'agent)
        (magit-insert-section (goblins-agent-section id)
          (magit-insert-heading (goblins--safe (plist-get record :agent_name)))
          (goblins--insert-agent-fields record)))
       (t (goblins--insert-request record t))))
    (magit-section-show magit-root-section)
    (goto-char (min offset (1- (point-max))))
    ;; Entering details starts on the identity-bearing section, so actions
    ;; use the displayed request even before the user navigates its fields.
    (unless (or (object-of-class-p (magit-current-section) 'goblins-agent-section)
                (object-of-class-p (magit-current-section) 'goblins-request-section))
      (when-let* ((section (car (oref magit-root-section children))))
        (goto-char (oref section start))))
    (set-buffer-modified-p nil)))

(defun goblins--messaging-warning (snapshot)
  "What the host must know when SNAPSHOT's communications log fails, or nil.
Messages stop then, while goblins keep running and raids keep their owners."
  (let ((health (plist-get snapshot :messaging)))
    (cond ((eq (plist-get health :audit_failed) t)
           "Messaging stopped: the communications log cannot be written")
          ((eq (plist-get health :raid_audit_failed) t)
           "Raid messages stopped: raid events could not be logged (log full)"))))

(defun goblins--insert-messaging-warning (snapshot)
  "Insert SNAPSHOT's messaging warning on a line of its own, if any."
  (when-let* ((warning (goblins--messaging-warning snapshot)))
    (insert (propertize warning 'font-lock-face 'goblins-attention 'face 'goblins-attention)
            "\n")))

(defun goblins--render ()
  ;; Details show a live record: without a connection, the overview says so.
  (when (and goblins--details (not goblins--subscription))
    (setq goblins--details nil goblins--overview-position nil goblins--overview-folds nil))
  (goblins--update-header)
  (if goblins--details (goblins--render-details) (goblins--render-overview))
  (run-hooks 'goblins-snapshot-hook))

(defun goblins--disconnect ()
  (let ((connection goblins--connection))
    (setq goblins--connection nil
          goblins--subscription nil)
    (when connection
      ;; `jsonrpc-shutdown' only waits for the process to end: close it first.
      (delete-process (jsonrpc--process connection))
      (jsonrpc-shutdown connection t))))

(defun goblins--quiet-sentinel (sentinel process change)
  "Run jsonrpc's SENTINEL for PROCESS and CHANGE without its exit message.
jsonrpc announces every closed connection, twice for each deliberate
disconnect; the status buffer's notice already reports it."
  (let ((inhibit-message t) (message-log-max nil))
    (funcall sentinel process change)))

(defun goblins--client-process (name command)
  "Start COMMAND as the process of the jsonrpc connection called NAME.
Its standard error goes to the buffer jsonrpc expects under exactly this
name; without one the client's messages would join the JSON stream."
  (let* ((default-directory (expand-file-name "~/"))
         (stderr (get-buffer-create (format "*%s stderr*" name)))
         (process (condition-case err
                      (make-process :name "goblins" :command command
                                    :connection-type 'pipe :coding 'binary
                                    :noquery t :stderr stderr)
                    ;; A missing executable: nothing will use the buffer.
                    (error (kill-buffer stderr)
                           (signal (car err) (cdr err))))))
    (when-let* ((pipe (get-buffer-process stderr)))
      ;; No "Process finished" line among the client's messages.
      (set-process-sentinel pipe #'ignore)
      (set-process-query-on-exit-flag pipe nil))
    process))

(defun goblins--loss-notice (connection)
  "The notice for CONNECTION having ended.
A connection that never subscribed reports what the client said on standard
error, such as that no server is running; any other is just disconnected."
  (let* ((stderr (ignore-errors (jsonrpc-stderr-buffer connection)))
         (pipe (and (buffer-live-p stderr) (get-buffer-process stderr)))
         (deadline (+ (float-time) 0.5)))
    ;; Standard error has its own pipe, which may lag the client's exit.
    ;; The client closed its end, so this normally stops at end of file.
    (while (and pipe (process-live-p pipe) (< (float-time) deadline))
      (accept-process-output pipe 0.1))
    (or (and (not goblins--subscription)
             (buffer-live-p stderr)
             (with-current-buffer stderr
               (save-excursion
                 (goto-char (point-min))
                 (and (re-search-forward
                       "^\\(?:goblins: \\)?\\([^\n]*[^ \t\n][^\n]*\\)$" nil t)
                      (concat "Cannot connect: " (match-string 1))))))
        "Disconnected")))

(defun goblins--cancel-reconnect ()
  (when goblins--reconnect-timer
    (cancel-timer goblins--reconnect-timer)
    (setq goblins--reconnect-timer nil)))

(defun goblins--schedule-reconnect ()
  "Arrange the next reconnection attempt; return its delay, or nil if none."
  (goblins--cancel-reconnect)
  (when-let* ((delays goblins-reconnect-delays)
              (delay (nth (min goblins--reconnect-attempt (1- (length delays))) delays)))
    (let ((buffer (current-buffer)))
      (setq goblins--reconnect-timer
            (run-at-time
             delay nil
             (lambda ()
               (when (buffer-live-p buffer)
                 (with-current-buffer buffer
                   (setq goblins--reconnect-timer nil)
                   (unless (or goblins--connection (process-live-p goblins--server-process))
                     (setq goblins--reconnect-attempt (1+ goblins--reconnect-attempt))
                     (goblins--connect-now))))))))
    delay))

(defun goblins--fail (message)
  (goblins--disconnect)
  (let ((delay (goblins--schedule-reconnect)))
    (setq goblins--notice
          (concat message
                  (when (and goblins--decisions
                             (let (pending)
                               (maphash (lambda (_id state)
                                          (when (eq state t) (setq pending t)))
                                        goblins--decisions)
                               pending))
                    "; in-flight decision outcome unknown")
                  (if delay
                      (format "; reconnecting in %ss (r now)" delay)
                    "; r to reconnect"))))
  (goblins--render))

(defun goblins--announce-new (items seen hook)
  "Run HOOK with each of ITEMS whose id the buffer-local SEEN did not hold,
unless it is `unset', and leave SEEN holding ITEMS' ids.  SEEN is updated
before HOOK runs: a hook that waits, as a desktop notification does, can
process the next snapshot meanwhile, which must not announce them again."
  (let ((before (symbol-value seen)))
    (set seen (mapcar (lambda (item) (plist-get item :id)) items))
    (unless (eq before 'unset)
      (dolist (item items)
        (unless (member (plist-get item :id) before)
          (condition-case-unless-debug err
              (run-hook-with-args hook item)
            (error (message "%s: %S" hook err))))))))

(defun goblins--note-requests ()
  "Run `goblins-request-hook' for requests that became pending, and
`goblins-approval-hook' for goblins that began waiting for approval."
  ;; Settled requests never become pending again, so only pending IDs matter.
  (goblins--announce-new (cl-remove-if-not
                          (lambda (r) (equal (plist-get r :state) "pending"))
                          (append (plist-get goblins--snapshot :permissions) nil))
                         'goblins--seen-requests 'goblins-request-hook)
  (goblins--note-activity)
  (goblins--note-approvals))

(defun goblins--note-activity ()
  "Run `goblins-activity-functions' for each goblin whose activity changed
since the last snapshot, or that it did not hold.  As in
`goblins--announce-new', the baseline moves before the functions run."
  (let ((before goblins--seen-activity)
        (sessions (append (plist-get goblins--snapshot :sessions) nil)))
    (setq goblins--seen-activity
          (mapcar (lambda (s) (cons (plist-get s :id) (plist-get s :agent_state)))
                  sessions))
    (unless (eq before 'unset)
      (dolist (session sessions)
        (let ((seen (assoc (plist-get session :id) before))
              (now (plist-get session :agent_state)))
          (unless (and seen (equal (cdr seen) now))
            (condition-case-unless-debug err
                (run-hook-with-args 'goblins-activity-functions session now (cdr seen))
              (error (message "goblins-activity-functions: %S" err)))))))))

(defun goblins--activity-problem (session)
  "Why SESSION's activity cannot be known, as a one-line warning like
\"⚠ activity unknown: MESSAGE (CODE)\", or nil when it can."
  (when-let* ((problem (plist-get session :activity_problem))
              ((listp problem))
              (code (plist-get problem :code))
              ((stringp code)))
    (let ((message (plist-get problem :message)))
      (goblins--safe (if (and (stringp message) (not (equal message "")))
                         (format "⚠ activity unknown: %s (%s)" message code)
                       (format "⚠ activity unknown (%s)" code))))))

(defun goblins--waiting-approval (snapshot)
  "The running goblins of SNAPSHOT waiting at their agent's own permission
prompt."
  (cl-remove-if-not (lambda (s) (and (equal (plist-get s :state) "running")
                                     (equal (plist-get s :agent_state) "waiting-approval")))
                    (append (plist-get snapshot :sessions) nil)))

(defun goblins--note-approvals ()
  "Run `goblins-approval-hook' for goblins that began waiting for approval.
A goblin that stops waiting and waits again is announced again: it is a new
prompt."
  (goblins--announce-new (goblins--waiting-approval goblins--snapshot)
                         'goblins--seen-approvals 'goblins-approval-hook))

(defun goblins--echo-unless-shown (buffer text)
  "Show TEXT in the echo area when no window shows status BUFFER."
  (unless (get-buffer-window buffer t)
    (message "Goblins: %s" text)))

(defun goblins--server-command (action)
  "Run server ACTION asynchronously for this buffer's state directory."
  (goblins--ensure-status-buffer)
  (when (process-live-p goblins--server-process)
    (user-error "A server command is already in progress"))
  (let ((buffer (current-buffer))
        (output (generate-new-buffer " *goblins server command*"))
        ;; The CLI runs here even when this buffer's directory is remote.
        (default-directory (expand-file-name "~/")))
    (when (equal action "stop") (goblins--disconnect))
    (setq goblins--notice (if (equal action "start")
                              "Starting server…"
                            "Stopping server and all agents…"))
    (goblins--render)
    (condition-case err
        (setq goblins--server-process
              (make-process
               :name "goblins-server-command" :buffer output
               :command (cons goblins-executable
                              (append (goblins--daemon-arguments goblins--directory)
                                      (list "server" action)))
               :connection-type 'pipe :noquery t
               :sentinel
               (lambda (process _event)
                 (when (memq (process-status process) '(exit signal))
                   (unwind-protect
                       (when (buffer-live-p buffer)
                         (with-current-buffer buffer
                           (when (eq process goblins--server-process)
                             (setq goblins--server-process nil)
                             (let ((result (with-current-buffer output
                                             (string-trim (buffer-string)))))
                               (if (= (process-exit-status process) 0)
                                   (progn
                                     (goblins--echo-unless-shown buffer result)
                                     (if (equal action "start")
                                         (goblins-refresh)
                                       (setq goblins--snapshot nil goblins--instance nil
                                             goblins--sequence nil goblins--decisions nil
                                             goblins--notice "Server stopped")
                                       (goblins--render)))
                                 (goblins--fail
                                  (format "Server %s failed: %s" action result))
                                 (goblins--echo-unless-shown buffer goblins--notice))))))
                     (when (buffer-live-p output) (kill-buffer output)))))))
      (error
       (kill-buffer output)
       (setq goblins--server-process nil)
       (goblins--fail (format "Cannot %s server: %s" action
                              (error-message-string err)))
       (goblins--echo-unless-shown buffer goblins--notice)))))

(defun goblins-start-server ()
  "Start the server and connect, opening its status buffer if needed."
  (interactive)
  (goblins--server-command "start"))

;;;###autoload
(defun goblins-ensure-server (&optional directory)
  "Start the server for DIRECTORY unless it is already running, then connect.
Unlike `goblins-start-server' this never displays the status buffer: it
reports in the echo area, so it suits init files and hooks."
  (interactive)
  (with-current-buffer (goblins--status-buffer directory)
    (cond (goblins--subscription (message "Goblins: Server already running"))
          ((process-live-p goblins--server-process)
           (message "Goblins: A server command is already in progress"))
          ;; `server start' leaves a running server alone, so this also
          ;; covers one that is up but not yet connected.
          (t (goblins--server-command "start")))))

(defun goblins-stop-server ()
  "Stop the server and all its agents, opening its status buffer if needed."
  (interactive)
  (goblins--server-command "stop"))

(defun goblins--changed (_connection method params)
  (let ((params (goblins-api-state-change params)))
    (if (and (eq method goblins-api-state-changed)
             (equal (goblins-api-state-change-subscription params) goblins--subscription)
             (integerp (goblins-api-state-change-sequence params))
             goblins--sequence
             (= (goblins-api-state-change-sequence params) (1+ goblins--sequence))
             (equal (goblins-api-state-snapshot-instance
                     (goblins-api-state-snapshot (goblins-api-state-change-snapshot params)))
                    goblins--instance))
	(let ((before goblins--snapshot))
          (setq goblins--sequence (goblins-api-state-change-sequence params)
		goblins--snapshot (goblins-api-state-change-snapshot params))
          (goblins--note-requests)
          (goblins--render)
          (goblins--refresh-server-status before goblins--snapshot))
      (goblins--fail "State stream changed or lost events"))))

(defun goblins--messaging-revision ()
  (let* ((snapshot (goblins-api-state-snapshot goblins--snapshot))
         (messaging (goblins-api-state-snapshot-messaging snapshot)))
    (or (goblins-api-state-messaging-revision (goblins-api-state-messaging messaging)) 0)))

(defun goblins--messaging-read-failed (source connection)
  (when (and (buffer-live-p source)
             (eq connection (buffer-local-value 'goblins--connection source)))
    (with-current-buffer source (goblins--fail "Could not refresh messages"))))

;; The controller accepts no further input while a mailbox call is pending.
;; All users of the shared status connection take turns, including UI actions.
(cl-defstruct goblins--rpc-lane active waiting ready draining)
(defvar goblins--rpc-lanes (make-hash-table :test #'eq :weakness 'key))

(defun goblins--rpc-lane (connection)
  (or (gethash connection goblins--rpc-lanes)
      (puthash connection (make-goblins--rpc-lane) goblins--rpc-lanes)))

(defun goblins--rpc-next (lane)
  ;; A closed process can reject a whole queue immediately. Drain it without
  ;; recursing through the callbacks for every unsent receipt.
  (unless (goblins--rpc-lane-draining lane)
    (setf (goblins--rpc-lane-draining lane) t)
    (unwind-protect
        (while (and (not (goblins--rpc-lane-active lane))
                    (or (goblins--rpc-lane-ready lane) (goblins--rpc-lane-waiting lane)))
          (unless (goblins--rpc-lane-ready lane)
            (setf (goblins--rpc-lane-ready lane) (nreverse (goblins--rpc-lane-waiting lane))
                  (goblins--rpc-lane-waiting lane) nil))
          (funcall (pop (goblins--rpc-lane-ready lane))))
      (setf (goblins--rpc-lane-draining lane) nil))))

(defun goblins--rpc-close (connection)
  (when (and (eieio-object-p connection) (jsonrpc-running-p connection))
    (delete-process (jsonrpc--process connection))))

(cl-defun goblins--rpc-async (connection method params &key success-fn error-fn timeout-fn
                                         (timeout jsonrpc-default-request-timeout))
  "Queue METHOD on CONNECTION.  Release its slot before calling the callback."
  (let* ((lane (goblins--rpc-lane connection))
         (finish (lambda (callback &rest args)
                   (setf (goblins--rpc-lane-active lane) nil)
                   (unwind-protect (when callback (apply callback args))
                     (goblins--rpc-next lane)))))
    (push (lambda ()
            (setf (goblins--rpc-lane-active lane) 'async)
            (condition-case err
                (jsonrpc-async-request
                 connection method params :timeout timeout
                 :success-fn (apply-partially finish success-fn)
                 :error-fn (apply-partially finish error-fn)
                 :timeout-fn (lambda ()
                               ;; The worker might still own the pending call.
                               (goblins--rpc-close connection)
                               (funcall finish timeout-fn)))
              (error (funcall finish error-fn (list :message (error-message-string err))))))
          (goblins--rpc-lane-waiting lane))
    (goblins--rpc-next lane)))

(defun goblins--rpc-sync (connection method params &rest options)
  "Wait for the pending call before sending an interactive request."
  (let ((lane (goblins--rpc-lane connection)))
    (while (goblins--rpc-lane-active lane)
      (when (eq (goblins--rpc-lane-active lane) 'sync)
        (user-error "Another interactive request is in progress"))
      (accept-process-output nil 0.05))
    (setf (goblins--rpc-lane-active lane) 'sync)
    (unwind-protect
        (condition-case err
            (apply #'jsonrpc-request connection method params options)
          ((jsonrpc-error quit)
           (when (or (eq (car err) 'quit) (goblins--uncertain-p err))
             (goblins--rpc-close connection))
           (signal (car err) (cdr err))))
      (setf (goblins--rpc-lane-active lane) nil)
      (goblins--rpc-next lane))))

(defun goblins--request (method params success)
  "Send METHOD with PARAMS; call SUCCESS in the status buffer."
  (let ((buffer (current-buffer))
        (connection goblins--connection))
    (goblins--rpc-async
     connection method params :timeout (goblins--wait-seconds)
     :success-fn (lambda (result)
                   (when (buffer-live-p buffer)
                     (with-current-buffer buffer
                       (when (eq connection goblins--connection)
                         (funcall success result)))))
     :error-fn (lambda (error)
                 (when (buffer-live-p buffer)
                   (with-current-buffer buffer
                     (when (eq connection goblins--connection)
                       (if (not (jsonrpc-running-p connection))
                           (goblins--fail (goblins--loss-notice connection))
                         (when (eq method 'permissions.decide)
                           (remhash (plist-get params :request) goblins--decisions))
                         (goblins--fail
                          ;; The daemon is another installation and may be
                          ;; older or newer than this client.
                          (if (and (eq method 'initialize)
                                   (eql (plist-get error :code) -32002))
                              "Incompatible Goblins daemon"
                            (format "RPC error: %s" (plist-get error :message)))))))))
     :timeout-fn (lambda ()
                   (when (buffer-live-p buffer)
                     (with-current-buffer buffer
                       (when (eq connection goblins--connection)
                         (goblins--fail "RPC timed out"))))))))

;;;###autoload
(defun goblins-refresh ()
  "Reconnect and obtain a fresh authoritative snapshot."
  (interactive)
  (goblins--ensure-status-buffer)
  (when (process-live-p goblins--server-process)
    (user-error "A server command is in progress; status will update automatically"))
  (setq goblins--reconnect-attempt 0)
  (goblins--connect-now))

(defun goblins--initialize-valid-p (result)
  "Check the host initialization boundary against the covered C01 contract."
  (and (equal (plist-get result :api) 1)
       (equal (plist-get result :role) "host")
       (stringp (plist-get result :instance))
       (plist-member result :configuration)
       (null (plist-get result :configuration))
       (vectorp (plist-get result :features))
       (cl-every #'stringp (append (plist-get result :features) nil))
       (let ((limits (plist-get result :limits)))
         (and limits (listp limits)
              (cl-every (lambda (key)
                          (let ((value (plist-get limits key)))
                            (and (integerp value) (<= 0 value 18446744073709551615))))
                        '(:header :body :frame_seconds :depth :response_body
                          :calls :connections :sessions :output_queue
                          :snapshot :terminal_buffer))))))

(defun goblins--connect-now ()
  "Connect this status buffer and subscribe to the daemon's state."
  (goblins--cancel-reconnect)
  (goblins--disconnect)
  ;; Clear stale display before changing daemon identities.
  (setq goblins--snapshot nil goblins--instance nil goblins--sequence nil
        goblins--decisions (make-hash-table :test #'equal)
        goblins--server-status nil
        goblins--server-status-pending nil
        goblins--notice "Connecting…")
  (goblins--render)
  (let ((buffer (current-buffer))
        (name (format "goblins %s" goblins--directory))
        ;; The CLI relays the connection, through ssh when the daemon is on
        ;; another machine.
        (command (cons goblins-executable
                       (append (goblins--daemon-arguments goblins--directory)
                               '("rpc" "--stdio")))))
    (condition-case err
        (progn
          (setq goblins--connection
                (make-instance
                 'jsonrpc-process-connection
                 :name name
                 :process (lambda () (goblins--client-process name command))
                 :notification-dispatcher
                 (lambda (connection method params)
                   (when (buffer-live-p buffer)
                     (with-current-buffer buffer
                       (when (eq connection goblins--connection)
                         (goblins--changed connection method params)))))
                 :on-shutdown
                 (lambda (connection)
                   (when (buffer-live-p buffer)
                     (with-current-buffer buffer
                       (when (eq connection goblins--connection)
                         (let ((notice (goblins--loss-notice connection)))
                           (setq goblins--connection nil)
                           (goblins--fail notice))))))))
          (add-function :around (process-sentinel (jsonrpc--process goblins--connection))
                        #'goblins--quiet-sentinel)
          (goblins--request
           'initialize '(:api 1)
           (lambda (result)
             (if (not (goblins--initialize-valid-p result))
                 (goblins--fail "Incompatible Goblins daemon")
               (setq goblins--instance (plist-get result :instance)
                     goblins--features (append (plist-get result :features) nil))
               (goblins--request
                goblins-api-state-subscribe (make-hash-table)
                (lambda (state)
                  (let ((state (goblins-api-state-subscription state)))
                    (if (not (and (stringp (goblins-api-state-subscription-subscription state))
                                  (integerp (goblins-api-state-subscription-sequence state))
                                  (equal (goblins-api-state-snapshot-instance
                                          (goblins-api-state-snapshot (goblins-api-state-subscription-snapshot state)))
					 goblins--instance)))
			(goblins--fail "Invalid initial snapshot")
                      (setq goblins--subscription (goblins-api-state-subscription-subscription state)
                            goblins--sequence (goblins-api-state-subscription-sequence state)
                            goblins--snapshot (goblins-api-state-subscription-snapshot state)
                            goblins--notice "Connected"
                            goblins--reconnect-attempt 0)
                      (goblins--note-requests)
                      (goblins--render)
                      (goblins--fetch-server-status)))))))))
      (error
       ;; A client that already exited may refuse the first request; its
       ;; own message says more than Emacs's.
       (let ((notice (and goblins--connection
                          (goblins--loss-notice goblins--connection))))
         (goblins--fail (if (member notice '(nil "Disconnected"))
                            (format "Cannot connect: %s" (error-message-string err))
                          notice)))))))

(defun goblins--host-call (source method params)
  "Call the host METHOD with PARAMS on SOURCE's connection and return the result.
Daemon refusals become `user-error's and leave the connection alone."
  (with-current-buffer source
    (unless (and goblins--connection goblins--subscription)
      (user-error "Disconnected from the Goblins server"))
    (condition-case err
        (goblins--rpc-sync goblins--connection method params :timeout 5)
      (jsonrpc-error
       (user-error "%s" (or (alist-get 'jsonrpc-error-message (cdr err)) "Request failed"))))))

(defun goblins--section-shows-p (section)
  "Whether SECTION, a request section, shows its whole request: rendered
with its details, and neither it nor a parent folded."
  (and (object-of-class-p section 'goblins-request-section)
       (oref section details)
       (cl-loop for s = section then (oref s parent)
                while s never (oref s hidden))))

(defun goblins--decide (approved)
  (let* ((section (and (derived-mode-p 'goblins-status-mode) (magit-current-section)))
         (record
          (if (derived-mode-p 'goblins-status-mode)
              (and section (object-of-class-p section 'goblins-request-section)
                   (oref section record))
            (goblins--ensure-connected)
            (goblins--read-request (if approved "Accept request: " "Deny request: ")
                                   (current-buffer)))))
    (goblins--decide-record record approved (and section (goblins--section-shows-p section))
                            (and approved (goblins--port-approval-side record current-prefix-arg)))))

(defun goblins--port-approval-side (record ask)
  "The host side to approve RECORD with, if it is a pending port request: the
one you type when ASK is non-nil or its own is taken, offering a free port
then; nil to forward it as asked."
  (when (and (equal (plist-get record :kind) "port")
             (equal (plist-get record :state) "pending"))
    (let ((conflict (goblins--port-conflict goblins--snapshot record)))
      (when (or ask conflict)
        (when conflict (message "%s" conflict))
        (pcase-let ((`(,address ,port ,_) (goblins--port-request-sides record)))
          (let ((side (goblins--read-host-side
                       record
                       (when-let* ((conflict)
                                   (free (and port (goblins--port-free-after goblins--snapshot
                                                                             address port))))
                         (if (equal address "127.0.0.1") (format "%s" free)
                           (goblins--port-endpoint address free))))))
            (cond (side (goblins--port-side-spec record side))
                  (conflict (user-error "%s; give another host side" conflict)))))))))

(defun goblins--request-candidates (records)
  "RECORDS, pending requests, as completion candidates like \"gribble: jq\",
numbered \"<2>\" and on when they would read alike.  Each carries its
request ID as the `goblins-request' property."
  (let ((seen (make-hash-table :test #'equal)))
    (mapcar (lambda (record)
              (let* ((label (format "%s: %s"
                                    (goblins--session-label goblins--snapshot
                                                            (plist-get record :session))
                                    (goblins--request-subject record)))
                     (count (puthash label (1+ (gethash label seen 0)) seen)))
                (propertize (if (> count 1) (format "%s <%d>" label count) label)
                            'goblins-request (plist-get record :id))))
            records)))

(defun goblins--request-annotation (record)
  "Describe the pending request RECORD for completion: its kind and reason."
  (concat (propertize " " 'display '(space :align-to 40))
          (propertize (format "%-9s" (goblins--safe (or (plist-get record :kind) "package")))
                      'face 'goblins-dim)
          " " (goblins--safe (or (plist-get record :reason) ""))))

(defun goblins--connected-sources ()
  "The status buffers that are connected and have a snapshot, by name."
  (sort (cl-remove-if-not
         (lambda (buffer)
           (and (eq (buffer-local-value 'major-mode buffer) 'goblins-status-mode)
                (buffer-local-value 'goblins--subscription buffer)
                (buffer-local-value 'goblins--snapshot buffer)))
         (buffer-list))
        (lambda (a b) (string< (buffer-name a) (buffer-name b)))))

(declare-function goblins--sidebar-ensure-source "goblins-workspace" ())
(declare-function goblins--default-source "goblins-views" ())

(defun goblins--read-attachment ()
  "Choose an attached agent or terminal; return (SOURCE SESSION TERMINAL).
TERMINAL is nil for the agent.  Include every connected daemon."
  (require 'goblins-views)
  (let ((sources (or (goblins--connected-sources) (list (goblins--default-source))))
        (seen (make-hash-table :test #'equal)) choices)
    (dolist (source sources)
      (dolist (session (append (plist-get (buffer-local-value 'goblins--snapshot source)
                                         :sessions) nil))
        (dolist (target (append
                         (when (eq (plist-get session :terminal_attached) t) '(nil))
                         (cl-remove-if-not
                          (lambda (r) (eq (plist-get r :attached) t))
                          (append (plist-get session :terminals) nil))))
          (let* ((label (format "%s: %s @%s"
                                (goblins--safe (plist-get session :agent_name))
                                (if target (goblins--terminal-label target) "agent")
                                (goblins--safe (goblins--daemon-name
                                               (buffer-local-value 'goblins--directory source)))))
                 (candidate label)
                 (number 1))
            (while (gethash candidate seen)
              (setq candidate (format "%s <%d>" label (cl-incf number))))
            (puthash candidate t seen)
            (push (cons candidate (list source (plist-get session :id)
                                        (plist-get target :id))) choices)))))
    (goblins--choose "Detach: " (nreverse choices) "No attached agents or terminals")))

;;;###autoload
(defun goblins-detach (source session &optional terminal)
  "Detach SESSION's agent terminal, or TERMINAL, from SOURCE's daemon.
On a goblin or terminal line in the sidebar, detach that attachment.
Else choose among attached agents and terminals on every connected daemon.
The goblin and its terminals keep running."
  (interactive
   (if (derived-mode-p 'goblins-sidebar-mode)
       (let* ((position (line-beginning-position))
              (terminal (get-text-property position 'goblins-session-terminal))
              (id (or (car terminal) (get-text-property position 'goblins-id))))
         (if id
             (list (goblins--sidebar-ensure-source) id (cdr terminal))
           (goblins--read-attachment)))
     (goblins--read-attachment)))
  (goblins--host-call source (if terminal 'terminals.detach 'sessions.detach)
                      (append (list :session session)
                              (when terminal (list :terminal terminal)))))

(defun goblins--detach-before-attach (source session &optional terminal)
  "When SESSION or TERMINAL is already attached, offer to detach it.
Return non-nil if it was attached, whether or not the user agreed.  The
caller must stop without attaching; the user can attach again afterward."
  (let* ((record (goblins--snapshot-session
                  (buffer-local-value 'goblins--snapshot source) session))
         (target (and terminal (goblins--session-terminal record terminal))))
    (when (eq (if terminal (plist-get target :attached)
                (plist-get record :terminal_attached)) t)
      (when (y-or-n-p
             (format "%s is already attached.  Detach it? "
                     (if terminal (goblins--terminal-label target)
                       (goblins--safe (plist-get record :agent_name)))))
        (goblins-detach source session terminal)
        (message "Detached; run the attach command again to attach here"))
      t)))

(defun goblins--request-choices (sources)
  "The pending requests of SOURCES, status buffers, as a list of
\(CANDIDATE SOURCE RECORD).  With several SOURCES each candidate ends in its
daemon's name, like \"gribble: jq @buildbox\"; two daemons that go by one
name have their candidates numbered apart."
  (cl-loop
   with seen = (make-hash-table :test #'equal)
   for source in sources
   append (let* ((records (cl-remove-if-not
                           (lambda (request) (equal (plist-get request :state) "pending"))
                           (append (plist-get (buffer-local-value 'goblins--snapshot source)
                                              :permissions)
                                   nil)))
                 (name (and (cdr sources)
                            (propertize
                             (format " @%s" (goblins--safe
                                             (goblins--daemon-name
                                              (buffer-local-value 'goblins--directory source))))
                             'face 'goblins-dim))))
            (cl-mapcar (lambda (candidate record)
                         (let* ((label (if name (concat candidate name) candidate))
                                (count (puthash label (1+ (gethash label seen 0)) seen)))
                           (list (if (> count 1) (format "%s <%d>" label count) label)
                                 source record)))
                       (with-current-buffer source (goblins--request-candidates records))
                       records))))

(defun goblins--read-request-among (prompt sources)
  "Choose a pending request of SOURCES, status buffers, with PROMPT; return
\(SOURCE RECORD).  Candidates are in the `goblins-request' completion category."
  (let* ((choices (goblins--request-choices sources))
         (candidates (mapcar #'car choices))
         (annotate (lambda (candidate)
                     (when-let* ((choice (assoc candidate choices)))
                       (goblins--request-annotation (nth 2 choice))))))
    (unless choices (user-error "No pending requests"))
    (let ((found (assoc (completing-read
                         prompt
                         (lambda (string predicate action)
                           (if (eq action 'metadata)
                               `(metadata (category . goblins-request)
                                          (annotation-function . ,annotate))
                             (complete-with-action action candidates string predicate)))
                         nil t)
                        choices)))
      (unless found (user-error "Select a request"))
      (cdr found))))

(defun goblins--read-request (prompt source)
  "Choose a pending request of SOURCE's server with PROMPT; return its record."
  (cadr (goblins--read-request-among prompt (list source))))

(declare-function goblins--review-request "goblins-views" (source record))
(declare-function goblins--popup-show "goblins-views" (source id))
(declare-function goblins--display-right "goblins-windows" (buffer &optional alist))

(defun goblins--decide-record (record approved &optional shown port)
  "Send the decision APPROVED for RECORD, a pending request, from a status buffer.
SHOWN means the caller displays the whole request.  A host command is
accepted only then: its command, directory, variables and time limit are
what the approval grants, and a list or completion shows only a label.
Otherwise its details open instead.  PORT, for an approved port request,
is another host side to forward instead, [ADDR:]PORT."
  (let ((id (plist-get record :id)))
    (unless (and goblins--connection goblins--subscription)
      (user-error "Disconnected; use M-x goblins-refresh to reconnect"))
    (unless (equal (plist-get record :state) "pending")
      (user-error "Place point on a pending request"))
    (when (equal (plist-get record :kind) "raid-owner")
      (when (fboundp 'goblins--popup-show)
        (goblins--popup-show (current-buffer) (plist-get record :session)))
      (user-error "A paused raid takes a new owner or dissolves: o, x or k in its request popup"))
    (when (and approved (equal (plist-get record :kind) "host-command") (not shown))
      (when (fboundp 'goblins--review-request)
        (goblins--review-request (current-buffer) record))
      (user-error "Review the whole host command, then accept it there"))
    ;; The preview is the approver's whole basis for a refresh.
    (when (and approved (goblins--awaiting-preview-p record))
      (user-error "The refresh is still being evaluated; decide once its preview is shown"))
    (when (gethash id goblins--decisions)
      (user-error "Decision already sent for this request"))
    ;; Capture the displayed immutable identity before yielding to process I/O.
    (puthash id t goblins--decisions)
    (goblins--request
     'permissions.decide
     (append
      (list :session (plist-get record :session) :request id
            :approval (plist-get record :approval)
            :approved (if approved t :json-false))
      (and approved port (equal (plist-get record :kind) "port")
           (list :port port)))
     (lambda (_result)
       (puthash id 'acknowledged goblins--decisions)
       (setq goblins--notice
             (format "%s %s / %s%s"
                     (if approved "Accepted" "Denied")
                     (plist-get record :agent_name) (plist-get record :package)
                     (cond ((not approved) "")
                           ((equal (plist-get record :kind) "port") "; forwarded")
                           (t "; provisioning continues"))))
       (goblins--render)))))

(defun goblins-accept ()
  "Accept the request at point in status, or choose one from another buffer.
A port request whose host side is taken asks for another, offering a free
one; with a prefix argument, any port request asks."
  (interactive)
  (goblins--decide t))

(defun goblins-deny ()
  "Deny the request at point in status, or choose one from another buffer."
  (interactive)
  (goblins--decide nil))

(declare-function goblins-ports "goblins-views" (source target))

(defun goblins-status-ports ()
  "Show the ports of the goblin at point's network, or of one you choose."
  (interactive)
  (let ((section (magit-current-section)))
    (if (and section (object-of-class-p section 'goblins-agent-section))
        (goblins-ports (current-buffer) (cons 'session (oref section value)))
      (call-interactively #'goblins-ports))))

(defun goblins-quit ()
  "Return from details, or close status without stopping agents."
  (interactive)
  (if (and (derived-mode-p 'goblins-status-mode) goblins--details)
      (goblins-back)
    (let ((buffer (if (derived-mode-p 'goblins-status-mode)
                      (current-buffer)
                    (get-buffer (format "*Goblins: %s*" (goblins--resolve-directory))))))
      (when buffer
        (if (eq (window-buffer (selected-window)) buffer)
            (quit-window t)
          (kill-buffer buffer))))))

(defun goblins--choose (prompt choices empty-message)
  "Select a value from CHOICES, an alist, using PROMPT."
  (unless choices (user-error "%s" empty-message))
  (let ((choice (assoc (completing-read prompt choices nil t) choices)))
    (unless choice (user-error "Select an entry"))
    (cdr choice)))

(defun goblins--terminal-buffer (session)
  (let ((buffer (gethash (list goblins--directory goblins--instance session)
                         goblins--terminal-buffers)))
    (and (buffer-live-p buffer) buffer)))

(defun goblins--terminal-label (record)
  "The label of terminal RECORD, safe to show."
  (goblins--safe (or (plist-get record :label) (plist-get record :id))))

(defun goblins--session-terminal (session terminal)
  "The record of TERMINAL (an ID) among SESSION's terminals, or nil."
  (cl-find terminal (append (plist-get session :terminals) nil)
           :key (lambda (r) (plist-get r :id)) :test #'equal))

(defun goblins--session-terminal-buffer (source session terminal)
  "The live Ghostel buffer of this Emacs attached to TERMINAL (an ID like
\"t1\") of goblin SESSION of SOURCE's daemon, or nil."
  (let ((directory (buffer-local-value 'goblins--directory source))
        (instance (buffer-local-value 'goblins--instance source)))
    (cl-find-if
     (lambda (buffer)
       (with-current-buffer buffer
         (and (equal goblins--terminal-id terminal)
              (equal goblins--directory directory)
              (let ((identity (bound-and-true-p ghostel-identity)))
                (and (equal (alist-get 'session identity) session)
                     (equal (alist-get 'instance identity) instance)))
              (process-live-p (goblins--terminal-process)))))
     (buffer-list))))

(defun goblins--render-status-buffers ()
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (derived-mode-p 'goblins-status-mode) (goblins--render)))))

(defun goblins--forget-terminal ()
  (when (eq (current-buffer) (gethash goblins--session-key goblins--terminal-buffers))
    (remhash goblins--session-key goblins--terminal-buffers))
  (goblins--render-status-buffers))

(defvar goblins--pins (make-hash-table :test #'equal)
  "/goblins: host to its pin (DIRECTORY INSTANCE SESSION).
A host is resolved to one goblin session once; every later use passes that
identity to `goblins exec', which fails rather than reach another goblin.
Only releasing the stopped goblin's host removes its pin.")

(defun goblins-pin (host)
  "HOST's pin (DIRECTORY INSTANCE SESSION), or nil."
  (gethash host goblins--pins))

(defun goblins-pin-host (host directory instance session)
  "Pin /goblins:HOST: to SESSION of the daemon at DIRECTORY, INSTANCE.
Return HOST, or signal an error when HOST is pinned to another goblin.  The
daemon calls this through emacsclient before opening a goblin's files."
  (unless (and (stringp host) (stringp directory) (stringp instance) (stringp session))
    (error "Goblins: invalid pin"))
  (let* ((source (cl-find-if
                  (lambda (buffer)
                    (and (eq (buffer-local-value 'major-mode buffer) 'goblins-status-mode)
                         (equal (buffer-local-value 'goblins--instance buffer) instance)))
                  (buffer-list)))
         ;; The daemon gives its own state directory, which is not the key
         ;; of a daemon on another machine.
         (directory (if source (buffer-local-value 'goblins--directory source) directory))
         (pin (list directory instance session))
         (old (gethash host goblins--pins)))
    (cond ((null old) (puthash host pin goblins--pins) host)
          ((equal old pin) host)
          (t (error "Goblins: /goblins:%s: is pinned to another goblin" host)))))

(defun goblins--pin-or-id (host directory instance session)
  "HOST pinned to SESSION, or SESSION itself when HOST is pinned elsewhere."
  (condition-case nil
      (goblins-pin-host host directory instance session)
    (error (goblins-pin-host session directory instance session))))

(defun goblins--release-stopped-pins ()
  "Release the pins of this status buffer's goblins that stopped.
Also those of another instance of this daemon, which restarted."
  (when (and goblins--snapshot goblins--instance)
    (let ((sessions (append (plist-get goblins--snapshot :sessions) nil)))
      (maphash
       (lambda (host pin)
         (when (and (equal (car pin) goblins--directory)
                    (or (not (equal (nth 1 pin) goblins--instance))
                        (not (equal (plist-get (cl-find (nth 2 pin) sessions
                                                        :key (lambda (s) (plist-get s :id))
                                                        :test #'equal)
                                               :state)
                                    "running"))))
           (if (fboundp 'goblins-tramp-release)
               (goblins-tramp-release host (nth 2 pin))
             (remhash host goblins--pins))))
       (copy-hash-table goblins--pins)))))

(defun goblins--reset-stopped-terminals ()
  "Move goblin terminals whose goblin stopped out of its sandbox.
Uses each terminal's immutable session identity, pinned or not."
  (when (and goblins--snapshot goblins--instance)
    (let ((directory goblins--directory)
          (instance goblins--instance)
          (sessions (append (plist-get goblins--snapshot :sessions) nil)))
      (dolist (buffer (buffer-list))
        (with-current-buffer buffer
          (let ((identity (bound-and-true-p ghostel-identity)))
            (when (and (memq (alist-get 'kind identity) '(goblins goblins-shell))
                       (stringp default-directory)
                       (string-prefix-p "/goblins:" default-directory)
                       (equal goblins--directory directory)
                       (or (not (equal (alist-get 'instance identity) instance))
                           (not (equal (plist-get (cl-find (alist-get 'session identity) sessions
                                                           :key (lambda (s) (plist-get s :id))
                                                           :test #'equal)
                                                  :state)
                                       "running"))))
              (setq default-directory (expand-file-name "~/")))))))))

(defun goblins--after-snapshot ()
  (goblins--reset-stopped-terminals)
  (goblins--release-stopped-pins))
(add-hook 'goblins-snapshot-hook #'goblins--after-snapshot)

(defun goblins--osc7-directory (report host)
  "The /goblins: directory for an OSC 7 REPORT from inside goblin HOST."
  (when (string-match "\\`\\(?:file\\|kitty-shell-cwd\\)://[^/]*\\(/.*\\)\\'" report)
    (let* ((raw (match-string 1 report))
           (path (if (string-prefix-p "file:" report)
                     (progn
                       (require 'url-util)
                       (decode-coding-string
                        (url-unhex-string (encode-coding-string raw 'utf-8) t) 'utf-8-unix))
                   raw)))
      (unless (string-match-p "[\0\n]" path)
        (file-name-as-directory (format "/goblins:%s:%s" host path))))))

(defun goblins--terminal-host ()
  "The /goblins: host of this goblin terminal, from its identity or snapshot."
  (or (alist-get 'host ghostel-identity)
      (when-let* ((key goblins--session-key)
                  (source (get-buffer (format "*Goblins: %s*" (car key))))
                  (session (cl-find (nth 2 key)
                                    (append (plist-get (buffer-local-value 'goblins--snapshot source)
                                                       :sessions)
                                            nil)
                                    :key (lambda (s) (plist-get s :id)) :test #'equal)))
        (plist-get session :agent_name))))

(defun goblins--terminal-session ()
  "The session record of this goblin terminal, from its daemon's snapshot."
  (when-let* ((id (alist-get 'session ghostel-identity))
              (source (cl-find-if (lambda (buffer)
                                    (and (eq (buffer-local-value 'major-mode buffer)
                                             'goblins-status-mode)
                                         (equal (buffer-local-value 'goblins--directory buffer)
                                                goblins--directory)))
                                  (buffer-list))))
    (cl-find id (append (plist-get (buffer-local-value 'goblins--snapshot source) :sessions) nil)
             :key (lambda (s) (plist-get s :id)) :test #'equal)))

(defun goblins--pinned-terminal-host ()
  "This goblin terminal's /goblins: host, pinned to its goblin.
Pinned before any TRAMP use, from the terminal's identity."
  (when-let* ((host (goblins--terminal-host)))
    (goblins--pin-or-id host goblins--directory
                        (alist-get 'instance ghostel-identity)
                        (alist-get 'session ghostel-identity))))

(defun goblins--session-selection (session)
  "Return SESSION's selected directory record if it has a path."
  (let ((selection (goblins-api-session-selected-directory (goblins-api-session session))))
    (and (listp selection) (stringp (plist-get selection :path))
         (not (string-empty-p (plist-get selection :path)))
         selection)))

(defun goblins--session-worktree (session)
  "Return the labeled selection used for worktree headings."
  (let ((selection (goblins--session-selection session)))
    (and (stringp (plist-get selection :label)) selection)))

(defun goblins--session-directory (session)
  "Return SESSION's selected directory or launch directory."
  (let ((directory (or (plist-get (goblins--session-selection session) :path)
                       (plist-get session :cwd))))
    (and (stringp directory) (not (string-empty-p directory)) directory)))

(defun goblins--agent-directory ()
  "The directory of this agent terminal: its goblin's selected directory or launch directory.
That is the project, bound at the same path inside the sandbox, so
`project-find-file' and friends work on the host.  A goblin without one
works in its own /workspace, which only exists inside it."
  (let ((directory (goblins--session-directory (goblins--terminal-session))))
    (if directory
        (file-name-as-directory (goblins--host-file goblins--directory directory))
      (when-let* ((host (goblins--pinned-terminal-host)))
        (format "/goblins:%s:/workspace/" host)))))

(defun goblins--pinned-session-id (directory instance)
  "Return the current agent's session ID only for its pinned daemon."
  (when (and goblins--session-key
             (equal directory (car goblins--session-key))
             (equal instance (nth 1 goblins--session-key)))
    (nth 2 goblins--session-key)))

(defun goblins--follow-worktrees ()
  "Move each running agent terminal's `default-directory' to its goblin's
selected directory or launch directory as the snapshot changes.
Magit, `project-find-file' and `find-file' from the terminal then open where
the goblin works."
  (when (and goblins--snapshot goblins--instance)
    (let ((directory goblins--directory)
          (instance goblins--instance)
          (sessions (append (plist-get goblins--snapshot :sessions) nil)))
      (dolist (buffer (buffer-list))
        (with-current-buffer buffer
          (let* ((identity (bound-and-true-p ghostel-identity))
                 (id (if goblins--session-key
                         (goblins--pinned-session-id directory instance)
                       (and (eq (alist-get 'kind identity) 'goblins)
                            (equal goblins--directory directory)
                            (equal (alist-get 'instance identity) instance)
                            (alist-get 'session identity))))
                 (session (and id (cl-find id sessions :key (lambda (s) (plist-get s :id))
                                           :test #'equal)))
                 (target (and session
                              (equal (plist-get session :state) "running")
                              (when-let* ((path (goblins--session-directory session)))
                                (goblins--host-file directory path)))))
            (when (and target
                       (not (equal (file-name-as-directory target) default-directory)))
              (setq default-directory (file-name-as-directory target)))))))))
(add-hook 'goblins-snapshot-hook #'goblins--follow-worktrees)

(defun goblins--ghostel-directory (function directory)
  "Track DIRECTORY reports of goblin terminals.
An agent terminal stays in its goblin's working directory, see
`goblins--agent-directory'.  A goblin shell follows the report as a
/goblins: path: the sandbox's hostname is not an SSH destination, and its
directories need not exist on the host.  Ordinary Ghostel buffers are left
alone."
  (pcase (alist-get 'kind ghostel-identity)
    ('goblins
     (when-let* ((path (goblins--agent-directory)))
       (setq default-directory path)))
    ('goblins-shell
     (when-let* ((host (goblins--pinned-terminal-host))
                 (path (goblins--osc7-directory directory host)))
       (setq default-directory path)))
    (_ (funcall function directory))))

(with-eval-after-load 'ghostel
  (advice-add 'ghostel--update-directory :around #'goblins--ghostel-directory))

(defcustom goblins-display-agent-function #'pop-to-buffer
  "Function that shows a goblin's agent terminal outside the workspace.
It is called with the terminal buffer, and should select its window.
`pop-to-buffer' prefers another window, `pop-to-buffer-same-window' the
selected one; both follow Emacs's usual display rules, `display-buffer-alist'
included.  In the workspace the agent window shows the terminal instead,
except from `goblins-visit', which uses this function there too."
  :type '(choice (function-item pop-to-buffer)
                 (function-item pop-to-buffer-same-window)
                 function))

(defun goblins-visit ()
  "Open the agent at point in status, or choose a terminal from elsewhere.
On other status sections, toggle their visibility."
  (interactive)
  (if (derived-mode-p 'goblins-status-mode)
      (let ((section (magit-current-section)))
        (if (and section (object-of-class-p section 'goblins-agent-section))
            (if-let* ((buffer (goblins--terminal-buffer (oref section value))))
                (funcall goblins-display-agent-function buffer)
              (user-error "No Emacs terminal for this agent; launch with M-x goblins-run"))
          (magit-section-toggle section)))
    (let ((directory (goblins--resolve-directory)) choices)
      (maphash (lambda (key buffer)
                 (when (and (equal (car key) directory) (buffer-live-p buffer))
                   (push (cons (format "%s [%s]" (buffer-name buffer) (nth 2 key)) buffer)
                         choices)))
               goblins--terminal-buffers)
      (funcall goblins-display-agent-function
               (goblins--choose "Goblin terminal: " choices
                                "No Emacs-launched terminal buffers for this server")))))

(defun goblins--configuration-result (result)
  "Convert configurations.list RESULT to the launch and dashboard format."
  (let* ((listing (goblins-api-configurations-list result))
         (path (goblins-api-configurations-list-configuration listing))
         (targets (goblins-api-configurations-list-targets listing))
         names descriptions nix scopes allowed options protocols)
    (unless (and (stringp path) (string-prefix-p "/" path) (vectorp targets))
      (user-error "Invalid Goblins configuration list"))
    (mapc
     (lambda (raw)
       (let* ((target (goblins-api-configuration-target raw))
              (name (goblins-api-configuration-target-name target))
              (key (intern (concat ":" name))))
         (unless (stringp name) (user-error "Invalid Goblins configuration name"))
         (push name names)
         (when (eq t (goblins-api-configuration-target-nix target)) (push name nix))
         (setq protocols (plist-put protocols key (goblins-api-configuration-target-protocol target))
               descriptions (plist-put descriptions key (goblins-api-configuration-target-description target))
               scopes (plist-put scopes key (goblins-api-configuration-target-scope target))
               allowed (plist-put allowed key (append (goblins-api-configuration-target-allowed-scopes target) nil))
               options (plist-put options key (goblins-api-configuration-target-options target)))))
     targets)
    (list :configuration path :names (nreverse names) :descriptions descriptions
          :nix (nreverse nix) :scopes scopes :allowed_scopes allowed :launch_options options
          :protocols protocols)))

(defun goblins--configurations (directory)
  "Read launch choices from DIRECTORY's server, supporting older servers."
  (with-current-buffer (goblins--connect directory)
    (if (not (member "configurations-list" goblins--features))
        (goblins--cli-configurations directory)
      (condition-case err
          (let ((configs (goblins--configuration-result
                          (goblins--rpc-sync goblins--connection 'configurations.list
                                             (make-hash-table) :timeout 5))))
            (unless (plist-get configs :names) (user-error "No Goblins configurations installed"))
            configs)
        (jsonrpc-error
         (if (equal -32601 (alist-get 'jsonrpc-error-code (cdr err)))
             (goblins--cli-configurations directory)
           (user-error "%s" (or (alist-get 'jsonrpc-error-message (cdr err))
                                "Cannot list Goblins configurations"))))))))

(defun goblins--cli-configurations (directory)
  "Read the configuration names and manifest of daemon DIRECTORY's machine.
The manifest is a path on that machine."
  (with-temp-buffer
    (let* ((default-directory (expand-file-name "~/"))
           (code (apply #'call-process goblins-executable nil t nil
                        (append (goblins--daemon-arguments directory)
                                '("configurations")))))
      (unless (eq code 0)
        (user-error "Cannot list goblins: %s" (string-trim (buffer-string))))
      (goto-char (point-min))
      (let ((value (json-parse-buffer :object-type 'plist :array-type 'list)))
        (unless (and (stringp (plist-get value :configuration))
                     (file-name-absolute-p (plist-get value :configuration))
                     (consp (plist-get value :names))
                     (cl-every #'stringp (plist-get value :names)))
          (user-error "Invalid Goblins configuration list"))
        value))))

(defun goblins--project-values (directory variables)
  "The values of VARIABLES in the dir-locals of DIRECTORY, as an alist of
\(VARIABLE . VALUE), nil for one that is not set.  The dir-locals are applied
once, so Emacs asks at most once before applying values that are not marked
safe, as for a file there.  A remote DIRECTORY's dir-locals are read only
with `enable-remote-dir-locals', as for its files."
  (with-temp-buffer
    (setq default-directory (file-name-as-directory directory))
    (hack-dir-local-variables-non-file-buffer)
    (mapcar (lambda (variable)
              (cons variable (and (local-variable-p variable) (symbol-value variable))))
            variables)))

(defun goblins--project-value (directory variable)
  "The value of VARIABLE in the dir-locals of DIRECTORY, or nil.
See `goblins--project-values'."
  (alist-get variable (goblins--project-values directory (list variable))))

(defun goblins--configuration-field (configs field name)
  "The FIELD map entry of configuration NAME in CONFIGS, nil for JSON null."
  (let ((value (plist-get (plist-get configs field) (intern (concat ":" name)))))
    (unless (eq value :null) value)))

(defun goblins--permitted-scopes (configs name)
  "The scopes configuration NAME of CONFIGS may join: its own, then allowed."
  (delete-dups (delq nil (cons (goblins--configuration-field configs :scopes name)
                               (copy-sequence
                                (goblins--configuration-field configs :allowed_scopes name))))))

(defun goblins--check-scope (configs name scope)
  "Refuse SCOPE unless configuration NAME of CONFIGS may join it."
  (when (and scope (plist-member configs :scopes)
             (not (member scope (goblins--permitted-scopes configs name))))
    (user-error "Scope %s is not allowed for %s; allowed: %s" scope name
                (if-let* ((permitted (goblins--permitted-scopes configs name)))
                    (string-join permitted ", ")
                  "none")))
  scope)

(defconst goblins--agent-name-regexp "\\`[a-z][a-z0-9-]\\{0,31\\}\\'"
  "What an agent name looks like.")

(defun goblins--read-launch (configs project-scope)
  "Ask for everything a host launch from CONFIGS can set.
Return (NAME SCOPE AGENT-NAME OPTIONS PROMPT).  No prompt shows a default,
and empty input takes it: the first configuration, PROJECT-SCOPE or the
configuration's own scope, an automatic name, no options and no prompt."
  (let* ((names (plist-get configs :names))
         (selected (completing-read "Run goblin: " names nil t nil 'goblins-run-history))
         (name (if (string-empty-p selected) (car names) selected))
         (scope (let ((typed (completing-read "Scope: " (goblins--permitted-scopes configs name))))
                  (if (string-empty-p typed) project-scope typed)))
         (agent (let ((typed (read-string "Agent name: ")))
                  (unless (string-empty-p typed)
                    (unless (let ((case-fold-search nil))
                              (string-match-p goblins--agent-name-regexp typed))
                      (user-error "An agent name is a lowercase letter, then up to 31 lowercase letters, digits or `-'"))
                    typed)))
         (options
          (cl-loop for (key option) on (goblins--configuration-field configs :launch_options name)
                   by #'cddr
                   for option-name = (substring (symbol-name key) 1)
                   for description = (plist-get option :description)
                   for choices = (cl-loop for (choice _) on (plist-get option :choices) by #'cddr
                                          collect (substring (symbol-name choice) 1))
                   for chosen = (completing-read
                                 (if (stringp description)
                                     (format "%s (%s): " option-name description)
                                   (format "%s: " option-name))
                                 choices nil t)
                   unless (string-empty-p chosen) collect (cons option-name chosen)))
         (prompt (let ((typed (read-string "First prompt: ")))
                   (unless (string-empty-p typed) typed))))
    (goblins--check-scope configs name scope)
    (list name scope agent options prompt)))

(defun goblins--read-configuration (names)
  "Choose from NAMES, using the displayed default for empty input."
  (let* ((default (car names))
         (selected (completing-read (format "Run goblin (default %s): " default)
                                    names nil t nil 'goblins-run-history default))
         (name (if (string-empty-p selected) default selected)))
    (unless (member name names)
      (user-error "Select a configured goblin"))
    name))

;;;###autoload
(defun goblins--launch-directory ()
  "The directory a launch from the current buffer starts in: the root of its
project.el project, or `default-directory' outside one."
  (let ((project (and (require 'project nil t) (project-current))))
    (expand-file-name (if project (project-root project) default-directory))))

(defun goblins--project-dev-shell (value)
  "Return VALUE of `goblins-project-dev-shell', refusing what it may not be."
  (unless (memq value '(nil t none ask))
    (user-error "goblins-project-dev-shell is t, none or ask, not %S" value))
  value)

(defun goblins--dev-shell-flake (directory path)
  "The flake directory PATH names for a launch from DIRECTORY, as a file name
on DIRECTORY's machine, which is the daemon's.  A relative PATH is relative
to DIRECTORY and an absolute one is on its machine; a remote PATH on another
machine is refused."
  (cond ((file-remote-p path)
         (unless (goblins--same-machine-p path directory)
           (user-error "Dev shell %s is not on the machine of %s"
                       path (abbreviate-file-name directory)))
         path)
        ((file-name-absolute-p path)
         (expand-file-name (concat (or (file-remote-p directory) "") path)))
        (t (expand-file-name path directory))))

(defun goblins--dev-shell-parameter (directory value &optional missing)
  "The `dev_shell' parameter of a launch from DIRECTORY with dev shell VALUE.
VALUE is nil for none, t for DIRECTORY's flake.nix, or a PATH[#ATTR] string
whose PATH is as for `goblins--dev-shell-flake'.  The result is a path on the daemon's
machine, or nil for none.  When the flake's directory has no flake.nix the
launch gets no dev shell: return nil and call MISSING, when given, with that
directory, abbreviated."
  (when value
    (let* ((parts (and (stringp value) (split-string value "#")))
           (flake (if parts (goblins--dev-shell-flake directory (car parts)) directory)))
      (cond ((not (file-regular-p (expand-file-name "flake.nix" flake)))
             (when missing
               (funcall missing (abbreviate-file-name (directory-file-name flake))))
             nil)
            (parts (concat (directory-file-name (file-local-name flake))
                           (if (cdr parts) (concat "#" (string-join (cdr parts) "#")) "")))
            (t (directory-file-name (file-local-name (file-truename directory))))))))

(defun goblins--ask-dev-shell (directory)
  "Ask whether to use DIRECTORY's flake.nix as the dev shell; nil without one."
  (let ((flake (expand-file-name "flake.nix" directory)))
    (and (file-regular-p flake)
         (y-or-n-p (format "Use %s as the dev shell? " (abbreviate-file-name flake))))))

(defun goblins--launch-location (&optional nix project)
  "Return (CWD . DEV-SHELL) for a launch from the current buffer.
CWD is the root of its project.el project, or `default-directory' outside
one, and DEV-SHELL the `dev_shell' parameter or nil.  PROJECT is the
project's `goblins-project-dev-shell': t uses CWD's flake.nix, or launches
without a dev shell and says so when there is none; none uses no dev shell.
Otherwise, inside a project whose root has a flake.nix, ask whether to use
it.  NIX non-nil means the configuration has allowNix or is a box: its agent
runs nix develop itself, so it gets no dev shell and there is no question."
  (let* ((in-project (and (require 'project nil t) (project-current)))
         (cwd (goblins--launch-directory)))
    (cons cwd
          (and (not nix)
               (pcase project
                 ('none nil)
                 ('t (goblins--dev-shell-parameter
                      cwd t (lambda (flake)
                              (message "No flake.nix in %s; launching without a dev shell"
                                       flake))))
                 (_ (and in-project (goblins--ask-dev-shell cwd)
                         (goblins--dev-shell-parameter cwd t))))))))

(defcustom goblins-remove-nobreak-underline t
  "Whether agent terminals draw no-break spaces without an underline.
Claude's TUI uses U+00A0 in glyphs such as its thinking indicator, and Emacs
paints those with the underlined `nobreak-space' face."
  :type 'boolean)

(defvar goblins-snapshot-hook nil
  "Normal hook run in a status buffer after it renders a new snapshot.")

(defcustom goblins-terminal-snapshot nil
  "Whether agent and goblin terminal buffers restore a snapshot on attach.
With this on, such a buffer is a Ghostel terminal without a process, fed by
`goblins attach --snapshot' or `goblins terminal attach --snapshot': it
restores the terminal's whole state (screens, scrollback, cursor and modes)
from libghostty-vt's binary snapshot and then follows its output.  Off, the
buffer runs the attach command in Ghostel's own terminal, which redraws the
screen.  Needs Ghostel 0.65 or later.  `goblins-shell' without goblin
terminals is not affected."
  :type 'boolean)

(defun goblins--require-ghostel (&optional attach)
  "Signal a `user-error' unless installed Ghostel can run Goblins terminals.
ATTACH non-nil means the caller attaches a goblin's own or named terminal,
which with `goblins-terminal-snapshot' needs Ghostel's bridged terminals."
  ;; Require the installed module directly, bypassing Ghostel's auto-download.
  (unless (and (require 'ghostel nil t) (require 'ghostel-module nil t)
               (fboundp 'ghostel-exec))
    (user-error "Goblins terminals require installed Ghostel with its native module"))
  (when (and attach goblins-terminal-snapshot
             (not (and (fboundp 'ghostel-make-terminal) (fboundp 'ghostel-restore-snapshot)
                       (fboundp 'ghostel-end-terminal) (fboundp 'ghostel-fit-window))))
    (user-error "`goblins-terminal-snapshot' requires Ghostel 0.65 or later")))

(defvar-local goblins--bridge nil
  "The attach command feeding this bridged terminal, see `goblins--run-attach'.")

(defvar-local goblins--bridge-size nil
  "The size (COLS . ROWS) the daemon last gave this bridged terminal.")

(defvar-local goblins--bridge-resizing nil
  "Non-nil while a resize of this bridged terminal waits for the daemon.")

(defvar-local goblins--bridge-header nil
  "The snapshot frame still being read, as (CHUNKS NEED HAVE), or nil once read.
CHUNKS are the bytes so far, newest first, HAVE their length, and NEED the
frame's length, or nil while its 4-byte length is incomplete.")

(defvar-local goblins--bridge-fallback nil
  "Why this bridged terminal could not restore its snapshot, or nil.
It then attaches again with a redraw, see `goblins--bridge-fall-back'.")

(defun goblins--terminal-process (&optional buffer)
  "The process behind Goblins terminal BUFFER, by default the current one.
Ghostel's own process, or the attach command of a bridged terminal."
  (with-current-buffer (or buffer (current-buffer))
    (or (bound-and-true-p ghostel--process) goblins--bridge)))

(defun goblins--exec-attach (buffer program args identity)
  "Run PROGRAM with ARGS, an attach command, in BUFFER with `ghostel-exec'.
IDENTITY is its `ghostel-identity'.  The terminal is new, so the command need
not move old text to the scrollback."
  (let ((process-environment (cons "GOBLINS_NEW_TERMINAL=1" process-environment)))
    (ghostel-exec buffer program args identity)))

(defun goblins--run-attach (buffer program args identity source resize attached)
  "Run PROGRAM with ARGS, a Goblins attach command, as BUFFER's terminal.
IDENTITY becomes its `ghostel-identity'.  Without `goblins-terminal-snapshot'
this is `ghostel-exec'.  With it BUFFER becomes a bridged Ghostel terminal:
the command runs with --snapshot and the window's size, and once the
snapshot is restored the attached terminal follows its windows' size through
the connection of SOURCE, a status buffer, with the request (METHOD PARAMS)
that RESIZE returns for a size (COLS . ROWS).  Killing BUFFER ends the
command, which detaches.
When Ghostel cannot restore the snapshot, as when its libghostty-vt reads
another snapshot format, the command is ended and, once the daemon no longer
has the terminal attached, run again with `ghostel-exec' and a redraw.
ATTACHED returns the request (METHOD PARAMS TEST) that asks the daemon, and
TEST is called with its result and returns non-nil while it is attached."
  (if (not goblins-terminal-snapshot)
      (goblins--exec-attach buffer program args identity)
    (goblins--require-ghostel t)
    (with-current-buffer
        (ghostel-make-terminal buffer
                               :send (lambda (bytes)
                                       (when (process-live-p goblins--bridge)
                                         (process-send-string goblins--bridge bytes)))
                               :resize (lambda (size)
                                         (goblins--bridge-resize source resize size)))
      (let* ((size (ghostel-terminal-size))
             (errors (generate-new-buffer (format " *%s stderr*" (buffer-name))))
             (stderr (make-pipe-process :name "goblins-attach-stderr" :buffer errors
                                        :noquery t :sentinel #'goblins--bridge-sentinel)))
        (setq-local ghostel-identity identity)
        (setq goblins--bridge-size size
              goblins--bridge-header (list nil nil 0))
        (add-hook 'kill-buffer-hook (lambda () (kill-buffer errors)) nil t)
        (setq goblins--bridge
              (make-process
               :name "goblins-attach" :buffer buffer
               :command (append (list program) args
                                (list "--snapshot" "--size"
                                      (format "%dx%d" (cdr size) (car size))))
               :connection-type 'pipe :coding 'binary :noquery t :stderr stderr
               :filter #'goblins--bridge-filter :sentinel #'goblins--bridge-sentinel))
        (process-put goblins--bridge 'goblins-stderr stderr)
        (process-put stderr 'goblins-terminal buffer)
        (process-put stderr 'goblins-command goblins--bridge)
        (process-put goblins--bridge 'goblins-fallback
                     (list program args identity source attached))
        goblins--bridge))))

(defun goblins--bridge-fit (buffer)
  "Fit bridged terminal BUFFER to the windows showing it, if any."
  (when-let* ((window (get-buffer-window buffer t)))
    (ghostel-fit-window window)))

(defun goblins--bridge-resize (source resize size)
  "Give this bridged terminal SIZE (COLS . ROWS) once the daemon has.
Ask the daemon through SOURCE's connection with the request RESIZE returns,
unless it last gave this terminal SIZE.  Until the snapshot is restored only
the attachment's own size counts: the snapshot is taken before the daemon
resizes the terminal to it, and the attachment is not yet this one.  One
request at a time: Ghostel calls this while windows change size, and once a
request is accepted the terminal is fitted again to the size the windows
have by then.  A refused or lost request keeps the old size."
  (cond
   ((or goblins--bridge-header goblins--bridge-resizing
        (not (process-live-p goblins--bridge))))
   ((equal size goblins--bridge-size) (ghostel-set-size size))
   (t
    (let ((buffer (current-buffer))
          (command goblins--bridge)
          (connection (and (buffer-live-p source)
                           (buffer-local-value 'goblins--connection source))))
      (when (and connection (jsonrpc-running-p connection))
        (pcase-let ((`(,method ,params) (funcall resize size))
                    (settle (lambda (accepted)
                              (when (buffer-live-p buffer)
                                (with-current-buffer buffer
                                  (setq goblins--bridge-resizing nil)
                                  (when (and accepted (process-live-p command))
                                    (setq goblins--bridge-size size)
                                    (ghostel-set-size size)
                                    (goblins--bridge-fit buffer)))))))
          (setq goblins--bridge-resizing t)
          ;; The request is sent before its callbacks are installed, so a
          ;; lost transport signals here instead.
          (condition-case nil
              (goblins--rpc-async
               connection method params :timeout 5
               :success-fn (lambda (_) (funcall settle t))
               :error-fn (lambda (_) (funcall settle nil))
               :timeout-fn (lambda () (funcall settle nil)))
            (error (funcall settle nil)))))))))

(defun goblins--bridge-length (bytes)
  "The 4-byte big-endian length at the start of unibyte BYTES."
  (logior (ash (aref bytes 0) 24) (ash (aref bytes 1) 16) (ash (aref bytes 2) 8) (aref bytes 3)))

(defun goblins--bridge-filter (process output)
  "Restore the snapshot that starts PROCESS's OUTPUT, then write the rest.
The output starts with a 4-byte big-endian length and that many bytes of
snapshot, none for a terminal without a screen; live output follows.  A
snapshot that cannot be restored falls back to a redraw."
  (let ((buffer (process-buffer process)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (cond
         (goblins--bridge-fallback)
         ((null goblins--bridge-header) (ghostel-write-output output))
         (t
          (pcase-let ((`(,chunks ,need ,have) goblins--bridge-header))
            (push output chunks)
            (setq have (+ have (length output)))
            (when (and (null need) (>= have 4))
              (setq chunks (list (apply #'concat (nreverse chunks)))
                    need (+ 4 (goblins--bridge-length (car chunks)))))
            (if (or (null need) (< have need))
                (setq goblins--bridge-header (list chunks need have))
              (let ((bytes (apply #'concat (nreverse chunks))))
                (condition-case err
                    (when (> need 4)
                      (ghostel-restore-snapshot (substring bytes 4 need)))
                  (error
                   (setq goblins--bridge-fallback (error-message-string err))))
                (setq goblins--bridge-header nil)
                (if goblins--bridge-fallback
                    (goblins--bridge-fall-back process)
                  ;; A restored terminal has the snapshot's size, taken
                  ;; before the daemon resized the terminal to this
                  ;; attachment.
                  (ghostel-set-size goblins--bridge-size)
                  (when (> (length bytes) need)
                    (ghostel-write-output (substring bytes need)))
                  ;; The windows may have changed size since the command
                  ;; started.
                  (goblins--bridge-fit buffer)))))))))))

(defun goblins--bridge-sentinel (process event)
  "End the bridged terminal of PROCESS, the attach command or its stderr.
Once the sentinels of both have run, so that Emacs has read all their
output, the terminal shows what the command wrote to stderr, such as why an
attachment was refused, and runs `ghostel-exit-functions'."
  (unless (process-live-p process)
    (process-put process 'goblins-ended event))
  (let* ((stderr (or (process-get process 'goblins-stderr) process))
         (command (process-get stderr 'goblins-command))
         (buffer (process-get stderr 'goblins-terminal)))
    (when (and (buffer-live-p buffer) command
               (process-get stderr 'goblins-ended)
               (process-get command 'goblins-ended))
      (with-current-buffer buffer
        (let ((errors (with-current-buffer (process-buffer stderr)
                        (string-trim-right (buffer-string)))))
          (process-put stderr 'goblins-terminal nil)
          ;; A frame cut short is never restored; let its bytes go.
          (setq goblins--bridge-header nil)
          ;; A bridge falling back is followed by another attachment.
          (unless goblins--bridge-fallback
            (ghostel-end-terminal)
            (ghostel-write-output
             (encode-coding-string
              (concat "\e[!p\r\n"
                      (and (not (string-empty-p errors))
                           (concat (replace-regexp-in-string "\n" "\r\n" errors) "\r\n"))
                      "[Process exited]\r\n")
              'utf-8))
            (with-demoted-errors "Goblins: %S"
              (run-hook-with-args 'ghostel-exit-functions buffer
                                  (process-get command 'goblins-ended)))))))))

(defun goblins--bridge-fall-back (process)
  "Attach the terminal of PROCESS, a bridge that cannot restore, with a redraw.
End PROCESS, which detaches, wait until the daemon no longer has the terminal
attached, then run the attach command without --snapshot in Ghostel's own
terminal, in the same buffer.  The daemon is asked one request at a time and
without blocking; after 10 seconds, or without a connection by then, the
attach is tried anyway, and a refusal shows in the buffer."
  (pcase-let ((buffer (process-buffer process))
              (`(,program ,args ,identity ,source ,attached)
               (process-get process 'goblins-fallback))
              (deadline (+ (float-time) 10))
              (poll nil))
    (message "Goblins: Ghostel cannot restore this terminal's libghostty-vt snapshot (%s); \
attaching with a redraw instead.  Update Ghostel to restore snapshots."
             (buffer-local-value 'goblins--bridge-fallback buffer))
    (delete-process process)
    (setq poll
          (lambda ()
            (when (buffer-live-p buffer)
              (let ((connection (and (buffer-live-p source)
                                     (buffer-local-value 'goblins--connection source)))
                    (again (lambda (still)
                             (when (buffer-live-p buffer)
                               (if still
                                   (run-at-time 0.2 nil poll)
                                 (goblins--bridge-redraw buffer program args identity))))))
                (cond
                 ((>= (float-time) deadline)
                  (goblins--bridge-redraw buffer program args identity))
                 ((not (and connection (jsonrpc-running-p connection)))
                  (funcall again t))
                 (t
                  (pcase-let ((`(,method ,params ,test) (funcall attached)))
                    (condition-case nil
                        (goblins--rpc-async
                         connection method params :timeout 2
                         :success-fn (lambda (result) (funcall again (funcall test result)))
                         :error-fn (lambda (_) (funcall again t))
                         :timeout-fn (lambda () (funcall again t)))
                      (error (funcall again t))))))))))
    ;; Not from the filter: the retry starts a new process in this buffer.
    (run-at-time 0 nil poll)))

(defun goblins--bridge-redraw (buffer program args identity)
  "Run PROGRAM with ARGS in BUFFER with `ghostel-exec', as IDENTITY.
From a local directory, as the first attach: the buffer may be in a goblin's
/goblins: directory or on another machine by now."
  (with-current-buffer buffer
    (setq goblins--bridge nil)
    (let ((directory default-directory))
      (setq default-directory (expand-file-name "~/"))
      (unwind-protect
          (let ((ghostel-kill-buffer-on-exit nil))
            (goblins--exec-attach buffer program args identity))
        (setq default-directory directory)))))

(defcustom goblins-kill-buffer-on-detach t
  "Whether a goblin's terminal buffer closes when it is detached or killed.
A detach from this Emacs, another frontend, the CLI or the goblin itself
closes the buffer of the agent or terminal it ended, while the goblin goes on.
Killing a goblin, from any of these or by its raid's owner, closes its agent's
buffer.  A buffer keeps its last screen when its goblin or terminal ended by
itself, its client failed or its connection dropped, or the daemon cannot say
which."
  :type 'boolean)

(defun goblins--ask-daemon (directory instance method params function)
  "Send METHOD with PARAMS to DIRECTORY's daemon and call FUNCTION with the result.
Only while the daemon's status buffer is connected to INSTANCE, and only if
that connection is still the status buffer's when the result arrives.  An
error, a timeout or a lost connection calls nothing and leaves the connection
alone: the caller only learns whether to close a buffer."
  (when-let* ((status (get-buffer (format "*Goblins: %s*" directory)))
              ((eq (buffer-local-value 'major-mode status) 'goblins-status-mode))
              (connection (buffer-local-value 'goblins--connection status))
              ((equal (buffer-local-value 'goblins--instance status) instance)))
    (condition-case err
        (goblins--rpc-async
         connection method params
         :timeout (with-current-buffer status (goblins--wait-seconds))
         :success-fn (lambda (result)
                       (when (and (buffer-live-p status)
                                  (eq (buffer-local-value 'goblins--connection status)
                                      connection))
                         (funcall function result)))
         :error-fn #'ignore :timeout-fn #'ignore)
      (error (message "Goblins: %s" (error-message-string err))))))

(defun goblins--kill-detached (buffer)
  "Kill BUFFER, whose client ended by a detach or a kill, if it is live.
Its process has ended, so only the user's own `kill-buffer-query-functions'
can keep it."
  (when (buffer-live-p buffer)
    (kill-buffer buffer)))

(defun goblins--terminal-exited (buffer event)
  "Close BUFFER, an agent terminal whose client ended with EVENT, if the
goblin was detached or killed.
The client exits 0 both when detached and when the goblin stopped cleanly, and
with any code when it was killed, so ask the daemon: a killed goblin has a stop
reason, and after a clean exit one that is still running was detached."
  (when-let* ((goblins-kill-buffer-on-detach)
              ((buffer-live-p buffer))
              (key (buffer-local-value 'goblins--session-key buffer)))
    (goblins--ask-daemon (car key) (nth 1 key) 'sessions.get (list :session (nth 2 key))
                         (lambda (record)
                           (when (or (plist-get record :stop_reason)
                                     (and (equal event "finished\n")
                                          (not (goblins--finished-p record))))
                             (goblins--kill-detached buffer))))))

(defcustom goblins-acp-use-comint nil
  "Use the experimental comint viewer for new ACP attachments."
  :type 'boolean :group 'goblins)

(autoload 'goblins-acp-attach-file "goblins-acp-context" nil t)
(autoload 'goblins-acp-send-file "goblins-acp-context" nil t)
(autoload 'goblins-acp-send-file-to "goblins-acp-context" nil t)
(autoload 'goblins-acp-insert-file "goblins-acp-context" nil t)
(autoload 'goblins-acp-send-current-file "goblins-acp-context" nil t)
(autoload 'goblins-acp-send-other-file "goblins-acp-context" nil t)
(autoload 'goblins-acp-send-region "goblins-acp-context" nil t)
(autoload 'goblins-acp-send-region-to "goblins-acp-context" nil t)
(autoload 'goblins-acp-send-clipboard-image "goblins-acp-context" nil t)
(autoload 'goblins-acp-view "goblins-acp-view" nil t)
(autoload 'goblins-acp-view-open "goblins-acp-view")
(autoload 'goblins-acp-demo "goblins-acp-demo" nil t)
(autoload 'goblins-acp-open "goblins-acp")

(defun goblins--require-viewer (configs name &optional snapshot)
  "Check the viewer for NAME in CONFIGS before starting a goblin.
SNAPSHOT requests Ghostel snapshot support for a terminal."
  (cond
   ((equal (goblins--configuration-field configs :protocols name) "acp")
    (condition-case nil
        (require (if goblins-acp-use-comint 'goblins-acp-view 'goblins-acp))
      (file-missing (user-error "Install shell-maker and agent-shell to view ACP goblins"))))
   (snapshot (goblins--require-ghostel t))
   (t (goblins--require-ghostel))))

(defun goblins--open-agent (record &rest arguments)
  "Use the viewer advertised by a launch or session RECORD with ARGUMENTS."
  (if (equal (plist-get record :protocol) "acp")
      (if goblins-acp-use-comint
          (apply #'goblins-acp-view-open arguments)
        (apply #'goblins-acp-open (goblins--session-integration record) arguments))
    (apply #'goblins--open-terminal arguments)))

(defun goblins--open-terminal (session agent-name cwd &optional display hidden)
  "Attach a new Ghostel buffer to SESSION and return it.
Call in a connected status buffer.  AGENT-NAME names the buffer and CWD is its
`default-directory'.  DISPLAY, default `goblins--display-new-agent', shows
the new buffer, which becomes the selected goblin.  With HIDDEN the buffer
is attached and registered but neither shown nor selected, so the selected
and previous goblin stay as they were.
On failure the buffer is killed and the error re-signalled."
  (goblins--require-ghostel t)
  (let* ((source (current-buffer))
         (instance goblins--instance)
         (key (list goblins--directory instance session))
         (executable goblins-executable)
         (buffer (generate-new-buffer (format "*Goblin: %s*" agent-name))))
    (condition-case err
        (progn
          ;; Spawn from a local directory: Ghostel would otherwise run the
          ;; client itself through TRAMP.
          (with-current-buffer buffer
            (setq default-directory (expand-file-name "~/"))
            ;; Tells the workspace whose terminal it shows.
            (setq-local goblins--session-key key))
          (unless hidden (funcall (or display #'goblins--display-new-agent) buffer))
          (let ((ghostel-kill-buffer-on-exit nil))
            (goblins--run-attach buffer executable
                             (append (goblins--daemon-arguments (car key))
                                     (list "attach" session "--instance" instance))
                             `((kind . goblins) (session . ,session) (instance . ,instance))
                             source
                             (lambda (size)
                               (list 'sessions.resize
                                     (list :session session :rows (cdr size) :cols (car size))))
                             (lambda ()
                               (list 'sessions.get (list :session session)
                                     (lambda (record)
                                       (eq (plist-get record :terminal_attached) t))))))
          (with-current-buffer buffer
            (setq default-directory cwd)
            (setq-local goblins--session-key key)
            (setq-local goblins--directory (car key))
            (setq-local ghostel-kill-buffer-on-exit nil)
            (when goblins-remove-nobreak-underline
              (face-remap-add-relative 'nobreak-space :underline nil))
            (goblins-goblin-mode 1)
            (add-hook 'kill-buffer-hook #'goblins--forget-terminal nil t)
            (add-hook 'ghostel-exit-functions #'goblins--terminal-exited nil t))
          (puthash key buffer goblins--terminal-buffers)
          (unless hidden (goblins--note-selected (cons (car key) session)))
          (goblins--render-status-buffers)
          buffer)
      (error
       (when (buffer-live-p buffer) (kill-buffer buffer))
       (signal (car err) (cdr err))))))

(defvar-local goblins--launch-waiters nil
  "In a status buffer, (SESSION . FUNCTION) pairs watching launched sessions.")

(defun goblins--try-waiter (waiter)
  "Call WAITER's function with its session's record, if the snapshot has it.
The waiter is done once its function returns non-nil or signals."
  (when-let* (((memq waiter goblins--launch-waiters))
              (record (goblins--snapshot-session goblins--snapshot (car waiter))))
    (setq goblins--launch-waiters (delq waiter goblins--launch-waiters))
    (unless (condition-case err
                (funcall (cdr waiter) record)
              (error (message "Goblins: %s" (error-message-string err)) t))
      (push waiter goblins--launch-waiters))))

(defun goblins--watch-session (session function)
  "In a status buffer, call FUNCTION with SESSION's record from the state
subscription, now and on each update, until FUNCTION returns non-nil."
  (let ((waiter (cons session function)))
    (push waiter goblins--launch-waiters)
    (goblins--try-waiter waiter)))

(defun goblins--when-started (session function)
  "In a status buffer, call FUNCTION with SESSION's record once the state
subscription shows it running, stopped or failed rather than starting."
  (goblins--watch-session
   session (lambda (record)
             (unless (equal (plist-get record :state) "starting")
               (funcall function record)
               t))))

(defun goblins--run-launch-waiters ()
  "Give each watcher the current snapshot, oldest first."
  (dolist (waiter (reverse goblins--launch-waiters))
    (goblins--try-waiter waiter)))

(defun goblins--terminal-live-p (buffer)
  "Whether BUFFER is a terminal whose attach client still runs."
  (and (bufferp buffer) (buffer-live-p buffer)
       (with-current-buffer buffer
         (process-live-p (goblins--terminal-process)))))
(add-hook 'goblins-snapshot-hook #'goblins--run-launch-waiters)

(defun goblins--launch-key ()
  "A fresh idempotency key for `sessions.start'."
  (concat "emacs-" (md5 (format "%s%s%s" (float-time) (random) (emacs-pid)))))

(defun goblins--uncertain-p (err)
  "Whether ERR, a `jsonrpc-error', leaves a request's outcome unknown: a
timeout or a lost connection rather than the daemon's answer."
  (let ((code (alist-get 'jsonrpc-error-code (cdr err))))
    (or (null code) (eql code -1))))

(defun goblins--ready-p (status)
  "Whether STATUS is connected, its daemon identified and subscribed."
  (with-current-buffer status
    (and goblins--connection goblins--instance goblins--subscription t)))

(defun goblins--start-attempt (status params)
  "Send `sessions.start' with PARAMS on STATUS's connection.
Return the acceptance followed by PARAMS.  An uncertain outcome is repeated
with the same key and parameters, but only against the daemon instance of the
first attempt, which replays a start it accepted; otherwise this signals a
`user-error' saying the outcome is unknown.  A refusal signals the
`jsonrpc-error'."
  (let ((instance (buffer-local-value 'goblins--instance status))
        (attempts 0))
    (catch 'accepted
      (while t
        (condition-case err
            (with-current-buffer status
              (unless goblins--connection
                (signal 'jsonrpc-error '("Disconnected" (jsonrpc-error-message . "Disconnected"))))
              (throw 'accepted (append (goblins--rpc-sync goblins--connection 'sessions.start
                                                          params :timeout 5)
                                       params)))
          (jsonrpc-error
           (unless (goblins--uncertain-p err) (signal (car err) (cdr err)))
           (cl-incf attempts)
           ;; A lost connection comes back on its own: wait until the new one
           ;; has identified its daemon and subscribed.
           (with-timeout (10 nil)
             (while (not (goblins--ready-p status))
               (accept-process-output nil 0.1)))
           (unless (and (< attempts 3) (goblins--ready-p status)
                        (equal (buffer-local-value 'goblins--instance status) instance))
             (user-error "The outcome of its start is unknown (%s)"
                         (alist-get 'jsonrpc-error-message (cdr err))))))))))

(defun goblins--start-session (status params)
  "Start a goblin with PARAMS, its own new key added, on STATUS's daemon.
Return the acceptance.  See `goblins--start-attempt' for uncertain outcomes.
A refusal because the agent name is taken is retried once with a new key and
no name, and Emacs says so; any other refusal signals a `user-error'."
  (condition-case err
      (goblins--start-attempt status (append (list :key (goblins--launch-key)) params))
    (jsonrpc-error
     (let ((reason (or (alist-get 'jsonrpc-error-message (cdr err)) "Request failed"))
           (name (plist-get params :agent_name)))
       (unless (and name (string-match-p "already in use" reason))
         (user-error "%s" reason))
       (message "The name %s is taken; starting the goblin with an automatic name" name)
       (condition-case err
           (goblins--start-attempt
            status (append (list :key (goblins--launch-key))
                           (cl-loop for (key value) on params by #'cddr
                                    unless (eq key :agent_name) append (list key value))))
         (jsonrpc-error
          (user-error "%s" (or (alist-get 'jsonrpc-error-message (cdr err))
                               "Request failed"))))))))

(defun goblins--launch-parameters (name configuration cwd dev-shell &optional settings)
  "The `sessions.start' parameters of a launch, without its key.
SETTINGS is a plist of :scope, :agent-name and :options (an alist of
option names to choices); each is sent only when set."
  (let ((scope (plist-get settings :scope))
        (agent (plist-get settings :agent-name))
        (options (plist-get settings :options)))
    (append
     (list :name name :configuration configuration :cwd cwd :rows 24 :cols 80)
     (and dev-shell (list :dev_shell dev-shell))
     (and scope (list :scope scope))
     (and agent (list :agent_name agent))
     (and options
          (list :options (let ((table (make-hash-table :test #'equal)))
                           (dolist (option options table)
                             (puthash (car option) (cdr option) table))))))))

(defun goblins--launch (daemon name configuration cwd dev-shell display &optional settings)
  "Start goblin NAME of manifest CONFIGURATION on DAEMON and attach a terminal.
CWD, its working directory, and DEV-SHELL, a flake directory or nil, are
paths on the daemon's machine.  DISPLAY shows the terminal, whose buffer is
returned.  The goblin is stopped again if the terminal fails.  SETTINGS is
as for `goblins--launch-parameters', and its :prompt, when set, is sent to
the goblin as its first message once it runs; a goblin that stops or fails
before running gets none, and Emacs says so.  Emacs also shows what the
server has to say about a goblin that runs, such as what a box left out."
  (with-current-buffer (goblins--connect daemon)
    (let* ((launch (goblins--start-session
                    (current-buffer)
                    (goblins--launch-parameters name configuration cwd dev-shell settings)))
           (session (plist-get launch :session))
           (buffer
            (condition-case err
                (goblins--open-agent launch session (plist-get launch :agent_name)
                                        (file-name-as-directory (goblins--host-file daemon cwd))
                                        display)
              (error
               (ignore-errors
                 (goblins--rpc-sync goblins--connection 'sessions.stop (list :session session) :timeout 3))
               (signal (car err) (cdr err))))))
      (goblins--when-started
       session
       (lambda (record)
         (let ((running (equal (plist-get record :state) "running"))
               (prompt (plist-get settings :prompt))
               (detail (plist-get record :detail)))
           (when (and running (stringp detail))
             (message "Goblin %s: %s" (goblins--safe (plist-get record :agent_name))
                      (goblins--safe detail)))
           (when prompt
             (if running
                 (goblins--rpc-sync goblins--connection 'messages.send
                                  (list :key (goblins--launch-key) :to session :body prompt)
                                  :timeout 3)
               (message "Goblin %s %s before running; its first prompt was not sent"
                        (goblins--safe (plist-get record :agent_name))
                        (goblins--safe (plist-get record :state))))))))
      buffer)))

(defun goblins--status-needs-server ()
  "In a status buffer showing no server, refuse to launch: start it first."
  (when (and (derived-mode-p 'goblins-status-mode)
             (eq (bound-and-true-p goblins--dashboard-view) 'disconnected))
    (user-error "Server not running; S starts it")))

(defvar goblins--run-configuration nil
  "When non-nil, the configuration `goblins-run' runs without asking.")

(defun goblins-run (&optional directory display ask)
  "Choose a configured goblin and launch it in a new Ghostel buffer.
Launch from the current project's root, or the current directory outside a
project; see `goblins--launch-location' for the dev shell choice.  Use this
status buffer's server, or outside one the server on the directory's machine:
the first of `goblins-endpoints' there for a remote directory, else the
default server.  The goblin joins `goblins-project-scope', and uses
`goblins-project-dev-shell', when the launch directory's dir-locals set
them, except for a launch from the status buffer without DIRECTORY, which
belongs to a server rather than a project.
With a prefix argument ASK, also ask for its scope, agent name, launch
options and first prompt; see `goblins--read-launch'.  Empty input at every
prompt launches what a launch without ASK does.
DIRECTORY, if given, replaces the current directory as the launch location,
and DISPLAY, default `goblins--display-new-agent', shows the new terminal.
The status buffer is never displayed.
Only launches made here are linked by the terminal command."
  (interactive (list nil nil current-prefix-arg))
  (goblins--status-needs-server)
  (let ((projectless (and (not directory) (derived-mode-p 'goblins-status-mode)))
        (default-directory (file-name-as-directory
                            (expand-file-name (or directory default-directory)))))
    (when (string-prefix-p "/goblins:" default-directory)
      (user-error "This buffer is inside a goblin; run goblins from a directory outside it"))
    (let ((daemon (goblins--resolve-directory)))
      (goblins--check-launch-directory daemon default-directory)
      (let* ((configs (goblins--configurations daemon))
             ;; The status buffer belongs to a server, not a project.
             (project (unless projectless
                        (goblins--project-values (goblins--launch-directory)
                                                 '(goblins-project-scope
                                                   goblins-project-dev-shell))))
             (project-scope (alist-get 'goblins-project-scope project))
             (project-dev-shell (goblins--project-dev-shell
                                 (alist-get 'goblins-project-dev-shell project)))
             (asked (if ask
                        (goblins--read-launch configs project-scope)
                      (let ((name (or (car (member goblins--run-configuration
                                                   (plist-get configs :names)))
                                      (goblins--read-configuration (plist-get configs :names)))))
                        (list name (goblins--check-scope configs name project-scope)))))
             (name (car asked))
             (settings (cl-mapcan (lambda (key value) (and value (list key value)))
                                  '(:scope :agent-name :options :prompt)
                                  (cdr asked)))
             (location (goblins--launch-location
                        (member name (plist-get configs :nix)) project-dev-shell)))
        (goblins--require-viewer configs name t)
        (apply #'goblins--launch daemon name (plist-get configs :configuration)
               (file-local-name (car location))
               (and (cdr location) (file-local-name (cdr location)))
               display
               (and settings (list settings)))))))

(defconst goblins--worktree-name-regexp "\\`[A-Za-z0-9][A-Za-z0-9._-]\\{0,99\\}\\'"
  "What a worktree's name looks like: its branch and its directory name.")

(defun goblins--git-output (directory &rest arguments)
  "Run Git with ARGUMENTS in DIRECTORY on the host and return its output.
Signal a `user-error' with Git's own message if it fails.  The daemon never
runs Git on the host; this is Emacs doing so, as the user."
  (let ((default-directory (file-name-as-directory directory)))
    (with-temp-buffer
      (let ((status (apply #'process-file "git" nil t nil arguments)))
        (unless (eq status 0)
          (user-error "git %s: %s" (string-join arguments " ")
                      (string-trim (buffer-string))))
        (string-trim (buffer-string))))))

(defun goblins--worktree-folder (status)
  "The worktree folder of the current repository on STATUS's server.
It is an Emacs file name, remote when the server is.  That is DIRECTORY/REPO: beneath `worktrees_directory', named after the main
checkout.  Signal a `user-error' when worktrees are off or the current
directory is in no repository."
  (let* ((directory (plist-get (goblins--host-call status 'server.status (make-hash-table))
                               :worktrees_directory))
         (common (progn
                   (unless (and (stringp directory) (not (string-empty-p directory)))
                     (user-error "Worktrees are off: set mkGoblins.worktrees.directory"))
                   (goblins--git-output default-directory "rev-parse" "--path-format=absolute"
                                        "--git-common-dir")))
         (checkout (and (string-suffix-p "/.git" common)
                        (directory-file-name (file-name-directory common)))))
    (unless checkout (user-error "Not in a Git repository with a .git directory"))
    (goblins--host-file (buffer-local-value 'goblins--directory status)
                        (expand-file-name (file-name-nondirectory checkout) directory))))

(defun goblins--worktree-path (status name)
  "The directory of worktree NAME of the current repository on STATUS's server."
  (expand-file-name name (goblins--worktree-folder status)))

(defun goblins--worktree-names (folder)
  "The names of the worktrees in FOLDER, sorted: its directories with a .git file."
  (and (file-directory-p folder)
       (sort (cl-remove-if-not
              (lambda (name)
                (file-regular-p (expand-file-name ".git" (expand-file-name name folder))))
              (directory-files folder nil "\\`[^.]"))
             #'string<)))

(defun goblins--read-worktree-name ()
  "Read a worktree name, completing the current repository's worktrees.
A name that is not one of them is accepted too, for a new worktree."
  (let* ((status (goblins--connect (goblins--resolve-directory)))
         (names (goblins--worktree-names (goblins--worktree-folder status))))
    (completing-read "Worktree name: " names nil nil)))

;;;###autoload
(cl-defun goblins-run-with-worktree (name &key prompt display ask)
  "Create worktree NAME of this repository and run a goblin in it.
The worktree is made here, on the host, beneath the server's worktrees
directory as DIRECTORY/REPO/NAME on a branch NAME (an existing one is checked
out, a new one starts at HEAD); one that exists is reused.  The goblin is
then launched there as `goblins-run' launches one, asking for everything a
launch can set with ASK (interactively, a prefix argument).  With PROMPT, a
string, it is sent to the new goblin as a message.  DISPLAY is as for
`goblins-run'.  Return the goblin's terminal buffer."
  (interactive (list (goblins--read-worktree-name) :ask current-prefix-arg))
  (unless (string-match-p goblins--worktree-name-regexp name)
    (user-error "A worktree name uses letters, digits, `.', `_' and `-', starting with a letter or digit"))
  (let* ((state-directory (goblins--resolve-directory))
         (status (progn
                   ;; Git runs where this directory is.
                   (goblins--check-launch-directory state-directory default-directory)
                   (goblins--connect state-directory)))
         (path (goblins--worktree-path status name)))
    (unless (file-directory-p path)
      (make-directory (file-name-directory path) t)
      (let ((exists (with-temp-buffer
                      (eq 0 (process-file "git" nil t nil "show-ref" "--verify" "--quiet"
                                          (concat "refs/heads/" name))))))
        (if exists
            (goblins--git-output default-directory "worktree" "add"
                                 (file-local-name path) name)
          (goblins--git-output default-directory "worktree" "add" "-b" name
                               (file-local-name path)))))
    (let ((buffer (goblins-run path display ask)))
      (when (and prompt (buffer-live-p buffer))
        (goblins--host-call status 'messages.send
                            (list :key (goblins--launch-key)
                                  :to (nth 2 (buffer-local-value 'goblins--session-key buffer))
                                  :body prompt)))
      buffer)))

(defvar goblins-status-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map magit-section-mode-map)
    (define-key map (kbd "g") #'goblins-refresh)
    (define-key map (kbd "r") #'goblins-refresh)
    (define-key map (kbd "R") #'goblins-run)
    (define-key map (kbd "P") #'goblins-status-ports)
    (define-key map (kbd "a") #'goblins-accept)
    (define-key map (kbd "d") #'goblins-deny)
    (define-key map (kbd "q") #'goblins-quit)
    map))

;; Update existing keymaps too when this file is reloaded.
(dolist (binding '(("RET" . goblins-status-dwim) ("=" . goblins-details) ("TAB" . goblins-toggle-section)
                   ("<tab>" . goblins-toggle-section) ("b" . goblins-back)
                   ("t" . goblins-visit) ("o" . goblins-choose-owner)
                   ("L" . goblins-launch) ("H" . goblins-history) ("S" . goblins-start-server)
                   ("?" . goblins-status-dispatch)))
  (define-key goblins-status-mode-map (kbd (car binding)) (cdr binding)))

;; Also remove the previous bindings when reloading into an existing Emacs.
(define-key goblins-status-mode-map (kbd "s") nil)

;; Keep Evil optional and support either package load order.  These bindings
;; belong only to this mode; in particular, preserve Evil's gg/g prefixes.
(with-eval-after-load 'evil
  (evil-set-initial-state 'goblins-status-mode 'normal)
  (evil-define-key* '(normal motion) goblins-status-mode-map
    (kbd "j") #'magit-section-forward
    (kbd "k") #'magit-section-backward
    (kbd "h") #'magit-section-hide
    (kbd "l") #'magit-section-show
    (kbd "TAB") #'goblins-toggle-section
    (kbd "<tab>") #'goblins-toggle-section
    (kbd "RET") #'goblins-status-dwim
    (kbd "=") #'goblins-details
    (kbd "b") #'goblins-back
    (kbd "t") #'goblins-visit
    (kbd "za") #'goblins-toggle-section
    (kbd "a") #'goblins-accept
    (kbd "d") #'goblins-deny
    (kbd "r") #'goblins-refresh
    (kbd "gr") #'goblins-refresh
    (kbd "s") nil
    (kbd "S") #'goblins-start-server
    (kbd "L") #'goblins-launch
    (kbd "H") #'goblins-history
    (kbd "?") #'goblins-status-dispatch
    (kbd "R") #'goblins-run
    (kbd "P") #'goblins-status-ports
    (kbd "o") #'goblins-choose-owner
    (kbd "q") #'goblins-quit))

(define-derived-mode goblins-status-mode magit-section-mode "Goblins"
  "Status of Goblins agents and permission requests.
\<goblins-status-mode-map>
Use \[goblins-accept] to accept and \[goblins-deny] to deny.
Use \[goblins-refresh] to reconnect."
  (goblins--update-header)
  (setq-local revert-buffer-function (lambda (&rest _) (goblins-refresh)))
  (add-hook 'kill-buffer-hook #'goblins--disconnect nil t)
  (add-hook 'kill-buffer-hook #'goblins--cancel-reconnect nil t))

(defun goblins--resolve-directory (&optional directory)
  "Resolve the daemon to use, as its key.
That is DIRECTORY, else the current Goblins context, else the first endpoint
on the machine of a remote `default-directory', else the configured default."
  (let ((key (or directory goblins--directory
                 (goblins--endpoint-on-machine default-directory)
                 goblins-state-directory (goblins--default-directory))))
    ;; A remote key is already absolute; expanding it could ask TRAMP.
    (directory-file-name (if (file-remote-p key) key (expand-file-name key)))))

(defun goblins--status-buffer (&optional directory)
  "Return an initialized status buffer for DIRECTORY without connecting."
  (let* ((directory (goblins--resolve-directory directory))
         (buffer (get-buffer-create (format "*Goblins: %s*" directory))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'goblins-status-mode)
        (goblins-status-mode))
      (setq goblins--directory directory))
    buffer))

(defun goblins--ensure-status-buffer ()
  "Switch to initialized status before changing any frontend state."
  (unless (and (derived-mode-p 'goblins-status-mode) goblins--directory)
    (goblins--display-right (goblins--status-buffer))))

(defun goblins--connect (&optional directory)
  "Return DIRECTORY's status buffer, connected and with a snapshot.
Unlike `goblins-status' this never displays the buffer."
  (let ((buffer (goblins--status-buffer directory)))
    (with-current-buffer buffer
      (unless (or goblins--connection (process-live-p goblins--server-process))
        (goblins-refresh))
      (let ((deadline (+ (float-time) (goblins--wait-seconds))))
        (while (and goblins--connection (not goblins--subscription)
                    (< (float-time) deadline))
          (accept-process-output nil 0.01)))
      (unless goblins--subscription
        (user-error "Server disconnected; use M-x goblins-start-server")))
    buffer))

(defun goblins--ensure-connected (&optional directory)
  "Open status for DIRECTORY and await its initial snapshot."
  (goblins-status directory)
  (let ((deadline (+ (float-time) (goblins--wait-seconds))))
    (while (and goblins--connection (not goblins--subscription)
                (< (float-time) deadline))
      (accept-process-output nil 0.01)))
  (unless goblins--subscription
    (user-error "Server disconnected; use M-x goblins-start-server")))

;; The workspace lives in its own file, which loads only when first used.  A
;; plain autoload form, not a cookie, so it works without generated autoloads.
(autoload 'goblins-workspace "goblins-workspace" nil t)
(autoload 'goblins-sidebar-dwim "goblins-workspace" nil t)
(autoload 'goblins-sidebar-toggle "goblins-workspace" nil t)
(autoload 'goblins-show-in-workspace "goblins-workspace" nil t)
(autoload 'goblins-external-agent-mode "goblins-workspace" nil t)
(autoload 'goblins-inbox "goblins-questions" nil t)
(autoload 'goblins-inbox-buffer "goblins-questions")
(autoload 'goblins-messages-buffer "goblins-messages")
(autoload 'goblins-raid-buffer "goblins-raids")
(autoload 'goblins-send-message "goblins-questions" nil t)
(autoload 'goblins-compose-message "goblins-questions" nil t)
(autoload 'goblins-questions "goblins-questions" nil t)
(autoload 'goblins-messages "goblins-messages" nil t)
(autoload 'goblins-shell "goblins-tramp" nil t)
(autoload 'goblins-terminal "goblins-tramp" nil t)
(autoload 'goblins-terminal-attach "goblins-tramp" nil t)
(autoload 'goblins-eshell "goblins-tramp" nil t)
(autoload 'goblins-dired "goblins-tramp" nil t)
(autoload 'goblins-find-file "goblins-tramp" nil t)
(autoload 'goblins-secret-add "goblins-secrets" nil t)
(autoload 'goblins-secret-unlock "goblins-secrets" nil t)
(autoload 'goblins-sidebar-grant-secret "goblins-secrets" nil t)
(autoload 'goblins-sidebar-revoke-secret "goblins-secrets" nil t)

;;;###autoload
(defun goblins-status (&optional directory)
  "Show Goblins status for DIRECTORY, a daemon key.
With a prefix argument, choose the daemon: an endpoint or a state directory."
  (interactive (list (when current-prefix-arg
                       (goblins--read-daemon "Goblins daemon"))))
  (goblins--display-right (goblins--status-buffer directory))
  (unless (or goblins--connection (process-live-p goblins--server-process))
    (goblins-refresh)))

(provide 'goblins)

;; The /goblins: TRAMP method, registered whenever TRAMP loads.
(with-eval-after-load 'tramp
  (require 'goblins-tramp))

;; Files a goblin's editor sends wait for approval: the server must check
;; them before visiting, which is what would load TRAMP and goblins-tramp.
(declare-function goblins-tramp--server-execute "goblins-tramp" (function proc files &rest args))
(defun goblins--server-execute (function proc files &rest args)
  "Around `server-execute': hand /goblins: files to `goblins-editor-approval'."
  (if (cl-some (lambda (file) (string-prefix-p "/goblins:" (car file))) files)
      (progn (require 'goblins-tramp)
             (apply #'goblins-tramp--server-execute function proc files args))
    (apply function proc files args)))
(with-eval-after-load 'server
  (advice-add 'server-execute :around #'goblins--server-execute))

;; Terminals turn on `goblins-goblin-mode'; loaded last since it builds on this
;; file.
(require 'goblins-terminal)
;; Commands on a chosen goblin, and what Consult, Embark and Marginalia make
;; of goblins once they load.
(require 'goblins-completion)
;; Launch presets and `goblins-launch'.
(require 'goblins-presets)
;; The status buffer's overview.
(require 'goblins-dashboard)
;;; goblins.el ends here
