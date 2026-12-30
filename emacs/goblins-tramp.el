;;; goblins-tramp.el --- /goblins: TRAMP method and shells for running goblins -*- lexical-binding: t; -*-

;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (magit-section "4.0.0"))
;; Keywords: tools, processes

;;; Commentary:
;; Files and processes inside running goblin sandboxes:
;;
;;   C-x C-f /goblins:gribble:/tmp/diagram.svg
;;   M-x goblins-shell     (a Ghostel terminal; also goblins-eshell, goblins-dired)
;;
;; The method runs `goblins exec' as its login program, so dired, eshell,
;; compile, grep, magit and eglot run inside the sandbox.  The host part is an
;; agent name or a session ID; names complete after "/goblins:".
;;
;; Names are reusable, so each connection is pinned to the session it first
;; reached: (state directory, daemon instance, session ID).  Every later
;; command of that connection passes the pin to `goblins exec', which fails
;; rather than reaching another goblin with the same name.  When a goblin
;; stops, its /goblins: buffers and processes are killed before the pin is
;; released.  Files a goblin wrote are visited with only safe local
;; variables and no `eval:'.

;;; Code:

(require 'cl-lib)
(require 'tramp)
(require 'goblins)

(declare-function ghostel-exec "ghostel" (buffer program &optional args identity))
(declare-function goblins-goblin-mode "goblins-terminal" (&optional arg))
(declare-function goblins--sidebar-render-all "goblins-workspace" ())
(defvar server-window)
(defvar server-raise-frame)
(declare-function server-send-string "server" (proc string))
(declare-function server-quote-arg "server" (arg))
(declare-function server-delete-client "server" (proc &optional noframe))
(declare-function eshell-mode "esh-mode" ())
(declare-function desktop-save-buffer-p "desktop" (filename bufname mode &rest rest))
(defvar ghostel-kill-buffer-on-exit)
(defvar ghostel-identity)

(defconst goblins-tramp-method "goblins"
  "The TRAMP method for files and processes inside running goblins.")

(defun goblins-tramp-file-p (name)
  "Whether NAME is a /goblins: file name."
  (and (stringp name)
       (string-prefix-p (concat "/" goblins-tramp-method ":") name)))

(defun goblins-tramp--state-directory ()
  "The daemon /goblins: means: the one goblins.el is configured for."
  (goblins--resolve-directory
   (or goblins-state-directory (goblins--default-directory))))

(defun goblins-tramp--live-source (directory)
  "DIRECTORY's status buffer if it is connected and has a snapshot."
  (let ((buffer (get-buffer (format "*Goblins: %s*" directory))))
    (and buffer
         (buffer-local-value 'goblins--subscription buffer)
         (buffer-local-value 'goblins--snapshot buffer)
         buffer)))

(defun goblins-tramp--cli (directory &rest args)
  "Run the Goblins CLI for DIRECTORY with ARGS and parse its JSON output.
Always runs locally, whatever `default-directory' is."
  (with-temp-buffer
    (let* ((default-directory temporary-file-directory)
           (code (apply #'call-process goblins-executable nil '(t nil) nil
                        (append (goblins--daemon-arguments directory) args))))
      (unless (eq code 0)
        (error "Goblins: %s failed" (string-join args " ")))
      (goto-char (point-min))
      (json-parse-buffer :object-type 'plist :array-type 'list))))

(defun goblins-tramp--sessions (directory)
  "Return (INSTANCE . SESSIONS) for DIRECTORY's daemon."
  (if-let* ((source (goblins-tramp--live-source directory)))
      (with-current-buffer source
        (cons goblins--instance (append (plist-get goblins--snapshot :sessions) nil)))
    (cons (plist-get (goblins-tramp--cli directory "rpc" "server.status" "{}") :instance)
          (goblins-tramp--cli directory "list"))))

(defun goblins-tramp--running-p (session)
  (equal (plist-get session :state) "running"))

(defun goblins-tramp--match (host sessions)
  "The running session in SESSIONS that HOST names, as the daemon resolves it."
  (let ((running (cl-remove-if-not #'goblins-tramp--running-p sessions)))
    (or (cl-find host sessions :key (lambda (s) (plist-get s :id)) :test #'equal)
        ;; Names are unique among running goblins; refuse rather than guess.
        (let ((named (cl-remove-if-not
                      (lambda (s) (equal (plist-get s :agent_name) host)) running)))
          (if (cdr named)
              (error "Goblins: ambiguous agent name %s; use its session ID" host)
            (car named))))))

(defun goblins-tramp--resolve (host)
  "Resolve HOST once to the pin (DIRECTORY INSTANCE SESSION)."
  (let* ((directory (goblins-tramp--state-directory))
         (state (goblins-tramp--sessions directory))
         (session (goblins-tramp--match host (cdr state))))
    (unless (and session (goblins-tramp--running-p session))
      (error "Goblins: no running goblin %s" host))
    (list directory (car state) (plist-get session :id))))

(defun goblins-tramp--pin (vec)
  "The pin of VEC's connection, resolving its host on first use.
Pins live in `goblins--pins', apart from TRAMP's connection properties,
which TRAMP flushes when a connection fails: the next use must fail again,
not resolve the name anew."
  (let ((host (tramp-file-name-host vec)))
    (or (goblins-pin host)
        (puthash host (goblins-tramp--resolve host) goblins--pins))))

(defun goblins-tramp--pin-field (n)
  "Field N of the current connection's pin, for `tramp-extra-expand-args'."
  (nth n (goblins-tramp--pin (car tramp-current-connection))))

(defun goblins-tramp--remote-program (directory)
  "The Goblins executable on the machine of remote daemon DIRECTORY, when its
endpoint names one, else the empty string."
  (or (and (file-remote-p directory)
           (plist-get (cdr (goblins--endpoint directory)) :program))
      ""))

(defun goblins-tramp--program ()
  "The local Goblins executable the login program runs."
  (or (executable-find goblins-executable) goblins-executable))

(defun goblins-tramp--completion-function (_method)
  "Running goblins for host completion after /goblins:."
  (ignore-errors
    (let ((sessions (cdr (goblins-tramp--sessions (goblins-tramp--state-directory)))))
      (mapcar (lambda (session) (list nil (plist-get session :agent_name)))
              (cl-remove-if-not #'goblins-tramp--running-p sessions)))))

(defconst goblins-tramp-connection-local-variables
  '(;; Evaluated by `tramp-expand-args' for every connection and process.
    (tramp-extra-expand-args
     ?G (goblins-tramp--program)
     ?H (or (goblins--daemon-destination (goblins-tramp--pin-field 0)) "")
     ?P (goblins-tramp--remote-program (goblins-tramp--pin-field 0))
     ?D (file-local-name (goblins-tramp--pin-field 0))
     ?I (goblins-tramp--pin-field 1)
     ?S (goblins-tramp--pin-field 2))
    ;; Each async process is its own `goblins exec', without the shell.
    (tramp-direct-async-process . t)
    ;; The sandbox's live PATH includes packages granted later.
    (tramp-remote-path . (tramp-own-remote-path tramp-default-remote-path)))
  "Connection-local variables for /goblins: connections.")

(add-to-list 'tramp-methods
             `(,goblins-tramp-method
               (tramp-login-program "%G")
               ;; A terminal only when TRAMP gives the client one: the shell
               ;; connection, not pipe processes such as eglot's.
               ;; TRAMP drops a group with an empty word: the first two
               ;; are there only for a daemon on another machine.
               (tramp-login-args (("--host" "%H") ("--remote-program" "%P")
                                  ("--state-dir" "%D") ("exec") ("--tty=auto")
                                  ("--instance" "%I") ("--session" "%S")
                                  ("%h") ("--") ("%l")))
               (tramp-direct-async ("/bin/sh" "-c"))
               (tramp-remote-shell "/bin/sh")
               (tramp-remote-shell-login ("-l"))
               (tramp-remote-shell-args ("-i" "-c"))
               (tramp-completion-use-cache nil)))

(tramp-set-completion-function
 goblins-tramp-method '((goblins-tramp--completion-function "goblins")))

(connection-local-set-profile-variables
 'goblins-tramp-connection-local-profile goblins-tramp-connection-local-variables)
(connection-local-set-profiles
 `(:application tramp :protocol ,goblins-tramp-method)
 'goblins-tramp-connection-local-profile)

;;; Lifetime

(defun goblins-tramp--vec (name)
  "The /goblins: connection of file NAME, or nil."
  (and (goblins-tramp-file-p name)
       (ignore-errors (tramp-dissect-file-name name))))

(defun goblins-tramp--buffer-vec (buffer)
  "The /goblins: connection BUFFER visits or runs in, or nil."
  (with-current-buffer buffer
    (goblins-tramp--vec (or buffer-file-name
                            ;; TRAMP warnings can create this global buffer
                            ;; with the connection's directory.
                            (and (not (equal (buffer-name) "*Warnings*"))
                                 (stringp default-directory) default-directory)))))

(defun goblins-tramp--terminal-p (buffer)
  "Whether BUFFER is a Goblins terminal; it outlives the connection."
  (with-current-buffer buffer
    (memq (alist-get 'kind (bound-and-true-p ghostel-identity)) '(goblins goblins-shell))))

(defvar goblins-tramp--releasing nil
  "Non-nil while `goblins-tramp-release' kills a host's buffers.")

(defun goblins-tramp-release (host &optional session)
  "Kill HOST's /goblins: buffers and processes, then release its pin.
With SESSION, only when the pin, if any, belongs to SESSION.  Pins of
goblins.el's daemon are released when their goblin stops; use this command
for a pin of another daemon whose goblin is gone."
  (interactive (list (completing-read "Release /goblins: host: "
                                      (hash-table-keys goblins--pins) nil t)))
  (let* ((vec (make-tramp-file-name :method goblins-tramp-method :host host))
         (pin (goblins-pin host))
         (goblins-tramp--releasing t))
    (when (or (null session) (null pin) (equal (nth 2 pin) session))
      (dolist (process (process-list))
        (when-let* ((v (process-get process 'tramp-vector)))
          (when (and (equal (tramp-file-name-method v) goblins-tramp-method)
                     (equal (tramp-file-name-host v) host))
            (delete-process process))))
      (dolist (buffer (buffer-list))
        (when-let* ((v (goblins-tramp--buffer-vec buffer)))
          (when (equal (tramp-file-name-host v) host)
            (if (goblins-tramp--terminal-p buffer)
                ;; A terminal keeps its output; it just leaves the sandbox.
                (with-current-buffer buffer
                  (setq default-directory (expand-file-name "~/")))
              (with-current-buffer buffer
                (set-buffer-modified-p nil))
              (let ((kill-buffer-query-functions nil))
                (kill-buffer buffer))))))
      ;; Only now can a later visit pin to whichever goblin has the name.
      (remhash host goblins--pins)
      (tramp-cleanup-connection vec t))))

(defun goblins-tramp--after-snapshot ()
  "Release unpinned /goblins: buffers that name a stopped goblin.
Pinned hosts are released by `goblins--release-stopped-pins'.  A buffer that
never connected has no pin, but its host still names a stopped goblin by name
or ID: release it unless a running goblin now has that name."
  (when goblins--snapshot
    (let ((sessions (append (plist-get goblins--snapshot :sessions) nil))
          (hosts (make-hash-table :test #'equal)))
      (dolist (buffer (buffer-list))
        (when-let* ((v (goblins-tramp--buffer-vec buffer)))
          (puthash (tramp-file-name-host v) t hosts)))
      (maphash
       (lambda (host _)
         (let ((named (cl-remove-if-not
                       (lambda (s) (member host (list (plist-get s :id) (plist-get s :agent_name))))
                       sessions)))
           (when (and named (not (goblins-pin host))
                      (not (cl-some #'goblins-tramp--running-p named)))
             (goblins-tramp-release host))))
       hosts))))

(add-hook 'goblins-snapshot-hook #'goblins-tramp--after-snapshot)

;; TRAMP keeps a shell open in the goblin for each connection: close it with
;; the last buffer that works there, so the goblin shows no idle exec.
(defvar-local goblins-tramp--held-host nil
  "Goblin connection needed by this buffer even with a local directory.")

(defun goblins-tramp--hold (root)
  "Keep the connection to pinned ROOT open for the current buffer."
  (setq goblins-tramp--held-host (file-remote-p root 'host))
  (unless (file-remote-p root nil t)
    ;; An automatic probe must not pause to show a TRAMP error buffer.
    (let ((tramp-error-show-message-timeout nil))
      (file-attributes root))))

(defun goblins-tramp--unhold ()
  "Stop keeping this buffer's goblin connection open."
  (when-let* ((host goblins-tramp--held-host))
    (setq goblins-tramp--held-host nil)
    (with-demoted-errors "Goblins: closing a connection: %S"
      (goblins-tramp--close-unused host))))

(defun goblins-tramp--host-in-use-p (host &optional except)
  "Whether a buffer other than EXCEPT still works in /goblins:HOST: through TRAMP.
Hidden buffers, TRAMP's own connection and debug buffers, and goblin
terminals, which reach the goblin through their own exec, do not count."
  (cl-some (lambda (buffer)
             (unless (eq buffer except)
               (or (equal host (buffer-local-value 'goblins-tramp--held-host buffer))
                   (when-let* ((v (goblins-tramp--buffer-vec buffer)))
                     (and (equal (tramp-file-name-host v) host)
                          (not (string-prefix-p " " (buffer-name buffer)))
                          (not (member (buffer-name buffer)
                                       (list (tramp-buffer-name v) (tramp-debug-buffer-name v))))
                          (not (goblins-tramp--terminal-p buffer)))))))
           (buffer-list)))

(defun goblins-tramp--close-unused (host &optional except)
  "Close the TRAMP connection to HOST unless a buffer other than EXCEPT
still works there, or TRAMP is using it right now.  The pin stays: the
goblin still runs, and the next use reconnects to it."
  (let* ((vec (make-tramp-file-name :method goblins-tramp-method :host host))
         (process (tramp-get-connection-process vec)))
    (when (and (process-live-p process)
               (not (tramp-get-connection-property process "locked"))
               (not (goblins-tramp--host-in-use-p host except)))
      (tramp-cleanup-connection vec 'keep-debug nil 'keep-processes))))

(defun goblins-tramp--buffer-killed ()
  "Close this buffer's /goblins: connection if no other buffer uses it.
At once: a deferred close could hit a connection TRAMP is opening again."
  (unless (or goblins-tramp--releasing
              (string-prefix-p " " (buffer-name))
              (goblins-tramp--terminal-p (current-buffer)))
    (when-let* ((vec (goblins-tramp--buffer-vec (current-buffer))))
      (with-demoted-errors "Goblins: closing a connection: %S"
        (goblins-tramp--close-unused (tramp-file-name-host vec) (current-buffer))))))
(add-hook 'kill-buffer-hook #'goblins-tramp--buffer-killed)

;; Keep VC out of goblins.  VC runs git asynchronously (diff-hl and dirvish
;; ask for it in Dired), and the process sentinel then runs git synchronously
;; while TRAMP waits for another reply on the same shell connection: TRAMP
;; refuses the reentrant call and drops the connection.  Magit doesn't use VC.
(defconst goblins-tramp-vc-ignore-regexp (concat "\\`/" goblins-tramp-method ":")
  "Added to `vc-ignore-dir-regexp' so that VC never looks inside a goblin.")

(unless (string-search goblins-tramp-vc-ignore-regexp vc-ignore-dir-regexp)
  (setq vc-ignore-dir-regexp
        (concat vc-ignore-dir-regexp "\\|" goblins-tramp-vc-ignore-regexp)))

;; Transfers to and from a goblin are local pipes: compressing them only
;; costs time, and would need gzip or the like inside the sandbox (TRAMP
;; warns when it finds none).
(defun goblins-tramp--inline-compress (function vec &rest args)
  "Around `tramp-get-inline-compress': never compress /goblins: transfers."
  (unless (equal (tramp-file-name-method vec) goblins-tramp-method)
    (apply function vec args)))
(advice-add 'tramp-get-inline-compress :around #'goblins-tramp--inline-compress)

;; Never persist connection data: a name may mean another goblin next time.
(defun goblins-tramp--forget-persistent (&rest _)
  (when (hash-table-p tramp-cache-data)
    (maphash (lambda (key _)
               (when (and (tramp-file-name-p key)
                          (equal (tramp-file-name-method key) goblins-tramp-method))
                 (remhash key tramp-cache-data)))
             tramp-cache-data)))
(advice-add 'tramp-dump-connection-properties :before #'goblins-tramp--forget-persistent)

;; A restored buffer would pin to whichever goblin has the name by then.
(defun goblins-tramp--desktop-save-p (filename bufname &rest _)
  "Refuse /goblins: buffers, also Dired and vc-dir ones that visit no file."
  (not (or (goblins-tramp-file-p filename)
           (when-let* ((buffer (get-buffer bufname)))
             (goblins-tramp-file-p (buffer-local-value 'default-directory buffer))))))
(with-eval-after-load 'desktop
  (advice-add 'desktop-save-buffer-p :before-while #'goblins-tramp--desktop-save-p))

;;; Commands Emacs waits for

;; A process sentinel or timer that runs `process-file' (vc, magit,
;; `shell-command'...) while TRAMP waits for a reply on its shell connection
;; would be refused as a reentrant call, and the connection dropped.  Such a
;; command runs as its own `goblins exec' instead, like asynchronous
;; processes.  Otherwise TRAMP's connection stays: an exec costs about 15 ms
;; per command, the connection about 2 ms, and magit runs dozens.

(defun goblins-tramp--same-host-p (vec name)
  "Whether NAME is a /goblins: file name on VEC's host."
  (when-let* ((v (goblins-tramp--vec name)))
    (equal (tramp-file-name-host v) (tramp-file-name-host vec))))

(defun goblins-tramp--process-environment (vec)
  "The environment `process-file' passes into the goblin, as TRAMP does:
what differs from Emacs's own environment, without PATH, plus TERM and PAGER."
  (let ((ours (seq-remove #'tramp-local-environment-variable-p process-environment))
        env)
    (dolist (elt (append ours
                         (list (concat "INSIDE_EMACS=" (tramp-inside-emacs))
                               "TERM=dumb" "PAGER=cat")
                         (and tramp-propagate-emacsclient-tramp
                              (list (concat "EMACSCLIENT_TRAMP="
                                            (tramp-make-tramp-file-name vec 'noloc))))))
      ;; The first setting of a variable wins, as in `process-environment'.
      (when-let* ((name (and (string-search "=" elt)
                             (substring elt 0 (string-search "=" elt)))))
        (unless (or (equal name "PATH") (length> elt 256) (assoc name env))
          (push (cons name elt) env))))
    (nreverse (mapcar #'cdr env))))

(defun goblins-tramp--process-file (function program &optional infile destination display
                                             &rest args)
  "Run `process-file' in a /goblins: directory as its own `goblins exec'.
FUNCTION is TRAMP's own handler, used for an INFILE or standard error file
on another host."
  (let* ((vec (goblins-tramp--vec default-directory))
         (stderr (and (consp destination) (stringp (cadr destination)) (cadr destination)))
         (remote-in (and infile (file-remote-p infile)))
         (remote-err (and stderr (file-remote-p stderr))))
    (if (or (null vec)
            (and remote-in (not (goblins-tramp--same-host-p vec infile)))
            (and remote-err (not (goblins-tramp--same-host-p vec stderr))))
        (apply function program infile destination display args)
      (let* ((pin (goblins-tramp--pin vec))
             (command
              (if (or remote-in remote-err)
                  ;; Files inside the goblin are opened there.
                  (append (list "/bin/sh" "-c"
                                (concat "in=$1 err=$2; shift 2; "
                                        "if [ -n \"$in\" ]; then exec <\"$in\"; fi; "
                                        "if [ -n \"$err\" ]; then exec 2>\"$err\"; fi; "
                                        "exec \"$@\"")
                                "sh"
                                (if remote-in (tramp-file-local-name (expand-file-name infile)) "")
                                (if remote-err (tramp-file-local-name (expand-file-name stderr)) "")
                                program)
                          args)
                (cons program args)))
             (arguments
              (append (goblins--daemon-arguments (nth 0 pin))
                      (list "exec" "--instance" (nth 1 pin)
                            "--session" (nth 2 pin)
                            "--workdir" (tramp-file-local-name
                                         (expand-file-name default-directory)))
                      (mapcan (lambda (elt) (list "--env" elt))
                              (goblins-tramp--process-environment vec))
                      (list (tramp-file-name-host vec) "--")
                      command))
             (destination (if remote-err (list (car destination) nil) destination))
             (infile (and infile (not remote-in) (expand-file-name infile))))
        (let ((default-directory temporary-file-directory))
          (apply #'call-process (goblins-tramp--program) infile destination display
                 arguments))))))

(defun goblins-tramp--busy-p (vec)
  "Whether TRAMP is waiting for a reply on VEC's connection right now."
  (when-let* ((process (tramp-get-connection-process vec)))
    (tramp-get-connection-property process "locked")))

(defun goblins-tramp--sh-process-file (function program &rest rest)
  "Around `tramp-sh-handle-process-file': run /goblins: commands as an exec
while TRAMP's connection is busy, instead of failing as a reentrant call."
  (let ((vec (goblins-tramp--vec default-directory)))
    (if (and vec (goblins-tramp--busy-p vec))
        (apply #'goblins-tramp--process-file function program rest)
      (apply function program rest))))
(advice-add 'tramp-sh-handle-process-file :around #'goblins-tramp--sh-process-file)

;;; Files the goblin's editor opens

(defun goblins-tramp--editor-goblin (buffer)
  "(SOURCE . SESSION-ID) of the goblin whose /goblins: file BUFFER visits.
From its host's pin, when Emacs has a status buffer for the pin's daemon."
  (when-let* ((vec (goblins-tramp--buffer-vec buffer))
              (pin (goblins-pin (tramp-file-name-host vec)))
              (source (get-buffer (format "*Goblins: %s*" (car pin)))))
    (cons source (nth 2 pin))))

(defvar goblins-tramp--opening-unasked nil
  "Non-nil while files of the selected goblin open without a question.")

(defun goblins-tramp--server-switch-buffer (function &optional next-buffer &rest args)
  "Around `server-switch-buffer': in the workspace, files from a goblin's
editor (emacsclient) open right of its agent and are remembered for it.
Those that open unasked leave the selected window's buffer alone."
  (let* ((goblin (and (goblins--in-workspace-p) (buffer-live-p next-buffer)
                      (goblins-tramp--editor-goblin next-buffer)))
         (show (cond (goblins-tramp--opening-unasked
                      (lambda (buffer)
                        (goblins--display-right buffer '((inhibit-same-window . t)))))
                     (goblin
                      (lambda (buffer)
                        (goblins-select-goblin (car goblin) (cdr goblin) buffer))))))
    (if (not show)
        (apply function next-buffer args)
      (let ((server-window show))
        (apply function next-buffer args)))))
(with-eval-after-load 'server
  (advice-add 'server-switch-buffer :around #'goblins-tramp--server-switch-buffer))

(defcustom goblins-editor-approval 'ask-unless-selected
  "What happens when a goblin's editor asks to open files in this Emacs.
`ask-unless-selected' opens them without asking, and without selecting their
window, when this frame shows the workspace, the goblin is the one selected
there, and each file is new or a regular file smaller than
`goblins-editor-approval-max-size'.  It asks about all others, also when a
file's size cannot be read.  `ask' always asks: the request pops up at the
bottom for you to open or refuse.  `approve' always opens the files, and
`deny' always refuses them.  The goblin's editor waits, and a refusal fails it
with an explanation."
  :type '(choice (const :tag "Open small files from the selected goblin, else ask"
                        ask-unless-selected)
                 (const :tag "Always ask" ask)
                 (const :tag "Always open" approve)
                 (const :tag "Always refuse" deny))
  :group 'goblins)

(defcustom goblins-editor-approval-max-size (* 5 1024 1024)
  "The size in bytes from which Emacs asks before opening a goblin's file.
Used when `goblins-editor-approval' is `ask-unless-selected'."
  :type 'natnum
  :group 'goblins)

(defun goblins-tramp--from-selected-goblin-p (name)
  "Whether /goblins: file NAME is pinned to the goblin selected in the workspace."
  (when-let* ((vec (goblins-tramp--vec name))
              (pin (goblins-pin (tramp-file-name-host vec))))
    (equal (cons (nth 0 pin) (nth 2 pin)) (goblins-selected-goblin))))

(defun goblins-tramp--small-file-p (name)
  "Whether NAME is a regular file below the size limit, or does not exist."
  (let* ((name (file-truename name))
         (attributes (file-attributes name)))
    (if attributes
        ;; The type is nil for devices, pipes and sockets too; the modes tell.
        (and (string-prefix-p "-" (file-attribute-modes attributes))
             (< (file-attribute-size attributes) goblins-editor-approval-max-size))
      ;; It may also be out of reach, in a directory that cannot be searched.
      (while (not (file-exists-p name))
        (setq name (file-name-directory (directory-file-name name))))
      (file-executable-p name))))

(defun goblins-tramp--open-unasked-p (files)
  "Whether `ask-unless-selected' opens FILES, as the server passes them."
  (let ((names (mapcar #'car files))
        (remote-file-name-inhibit-cache t))
    (and (goblins--in-workspace-p)
         (cl-every #'goblins-tramp--from-selected-goblin-p names)
         (or
          ;; A failed lookup asks, and so does C-g during a slow one.
          (with-local-quit
            (ignore-errors (cl-every #'goblins-tramp--small-file-p names)))
          ;; No buffer may follow whose end closes the lookup's connection.
          (ignore
           (goblins-tramp--close-unused
            (tramp-file-name-host (goblins-tramp--vec (car names)))))))))

(defun goblins-tramp--open-unasked (open)
  "Call OPEN, which opens files of the selected goblin, and keep the focus."
  (let ((goblins-tramp--opening-unasked t)
        (server-raise-frame nil))
    (save-selected-window
      ;; The server shows no file while the current buffer is a minibuffer or
      ;; in Isearch, and you would not know that the goblin waits for you.
      (with-current-buffer (goblins--workspace-source)
        (funcall open)))))

(defun goblins-tramp--goblin-label (name)
  "The goblin of /goblins: file NAME, as its agent name when Emacs knows it."
  (let* ((host (tramp-file-name-host (goblins-tramp--vec name)))
         (pin (goblins-pin host))
         (source (and pin (get-buffer (format "*Goblins: %s*" (car pin)))))
         (session (and source (goblins--snapshot-session
                               (buffer-local-value 'goblins--snapshot source) (nth 2 pin)))))
    (if session (plist-get session :agent_name) host)))

(defun goblins-tramp--refuse-edit (proc)
  "Fail the emacsclient PROC: opening its files was refused."
  (when (process-live-p proc)
    (server-send-string
     proc (concat "-error "
                  (server-quote-arg "Goblins: opening the files in Emacs was refused")
                  "\n"))
    (server-delete-client proc)))

(defun goblins-tramp--server-execute (function proc files &rest args)
  "Around `server-execute': files a goblin's editor asks to open wait for
`goblins-editor-approval'.  Until then the emacsclient waits; refused, it fails."
  (cond
   ((or (eq goblins-editor-approval 'approve)
        (not (cl-some (lambda (file) (goblins-tramp-file-p (car file))) files)))
    (apply function proc files args))
   ((eq goblins-editor-approval 'deny)
    (goblins-tramp--refuse-edit proc))
   ((and (eq goblins-editor-approval 'ask-unless-selected)
         (goblins-tramp--open-unasked-p files))
    (goblins-tramp--open-unasked (lambda () (apply function proc files args))))
   (t
    (let (edit)
      (setq edit
            ;; The server keeps FILES last first.
            (list :goblin (goblins-tramp--goblin-label (caar files))
                  :files (mapcar (lambda (file)
                                   (concat (tramp-file-local-name (car file))
                                           (if-let* ((line (car-safe (cdr file))))
                                               (format ":%s" line)
                                             "")))
                                 (reverse files))
                  :live (lambda () (process-live-p proc))
                  :approve (lambda ()
                             (setq goblins--pending-edits (delq edit goblins--pending-edits))
                             (when (process-live-p proc)
                               (apply function proc files args))
                             (goblins--popup-edits-changed))
                  :deny (lambda ()
                          (setq goblins--pending-edits (delq edit goblins--pending-edits))
                          (goblins-tramp--refuse-edit proc)
                          (goblins--popup-edits-changed))))
      (setq goblins--pending-edits (append goblins--pending-edits (list edit)))
      (goblins--popup-edits-changed)))))

;;; Files a goblin wrote

(defun goblins-tramp--hack-local-variables (function &rest args)
  "Apply only safe local variables, and no `eval:', in /goblins: buffers.
This runs before the file's local variables are processed, also for files
emacsclient visits.  The major mode is still chosen from the file name, and
the user's own mode hooks still run."
  (if (goblins-tramp-file-p (or buffer-file-name
                                (and (stringp default-directory) default-directory)))
      (let ((enable-local-variables (and enable-local-variables :safe))
            (enable-local-eval nil))
        (apply function args))
    (apply function args)))
(advice-add 'hack-local-variables :around #'goblins-tramp--hack-local-variables)

;;; Shells, Eshell and Dired

(defun goblins-tramp--choose-session (source prompt)
  "Choose a running session of SOURCE's snapshot with PROMPT."
  (with-current-buffer source
    (goblins--choose prompt
                     (mapcar (lambda (s) (cons (plist-get s :agent_name) s))
                             (cl-remove-if-not
                              #'goblins-tramp--running-p
                              (append (plist-get goblins--snapshot :sessions) nil)))
                     "No running goblins")))

(defun goblins-tramp--current-session (source)
  "The session of the current goblin terminal or /goblins: buffer, if any.
A /goblins: buffer's goblin is its host's pin, when SOURCE's daemon has it."
  (let* ((sessions (append (plist-get (buffer-local-value 'goblins--snapshot source)
                                      :sessions)
                           nil))
         (find (lambda (id) (and id (cl-find id sessions :key (lambda (s) (plist-get s :id))
                                             :test #'equal))))
         (id (if goblins--session-key
                 (goblins--pinned-session-id (buffer-local-value 'goblins--directory source)
                                             (buffer-local-value 'goblins--instance source))
               (alist-get 'session (bound-and-true-p ghostel-identity))))
         ;; A stale agent pin must not fall back to another host by name.
         (vec (unless goblins--session-key (goblins-tramp--vec default-directory)))
         (pin (and vec (goblins-pin (tramp-file-name-host vec)))))
    (cl-find-if #'goblins-tramp--running-p
                (list (funcall find id)
                      (and pin (equal (car pin) (buffer-local-value 'goblins--directory source))
                           (funcall find (nth 2 pin)))
                      (and vec (not pin)
                           (ignore-errors
                             (goblins-tramp--match (tramp-file-name-host vec) sessions)))))))

(defun goblins-tramp--goblin (source session prompt)
  "Return (SOURCE . SESSION), reading what is missing, for a running goblin.
Interactively the goblin is that of the current goblin terminal or /goblins:
buffer, else (or with a prefix argument) one chosen with PROMPT."
  (let* ((source (or source
                     (goblins--connect (and (local-variable-p 'goblins--directory)
                                            goblins--directory))))
         (session (or session
                      (and (not current-prefix-arg) (goblins-tramp--current-session source))
                      (goblins-tramp--choose-session source prompt))))
    (unless (goblins-tramp--running-p session)
      (user-error "%s is not running" (plist-get session :agent_name)))
    (cons source session)))

(defun goblins-tramp--session-host (source session)
  "The /goblins: host of SOURCE's SESSION, pinned to it now.
Its agent name, or its ID when that name is pinned to another goblin.  Pinned
before any TRAMP use, so it never reaches a later goblin with the same name."
  (goblins--pin-or-id (plist-get session :agent_name)
                      (buffer-local-value 'goblins--directory source)
                      (buffer-local-value 'goblins--instance source)
                      (plist-get session :id)))

(defun goblins-tramp--session-directory (source session)
  "SESSION's working directory as a pinned /goblins: directory name."
  (let ((cwd (plist-get session :cwd)))
    (format "/%s:%s:%s" goblins-tramp-method (goblins-tramp--session-host source session)
            (file-name-as-directory
             (if (and (stringp cwd) (not (string-empty-p cwd))) cwd "/workspace")))))

(defcustom goblins-shell-program nil
  "The program `goblins-shell' runs inside the goblin.
nil runs the sandbox's own $SHELL.  A string names a program, such as
\"fish\", looked up on the sandbox's PATH; a list is a program and its
arguments.  The program must be available inside the sandbox."
  :type '(choice (const :tag "The sandbox's $SHELL" nil)
                 (string :tag "Program")
                 (repeat :tag "Program and arguments" string))
  :group 'goblins)

(defun goblins-tramp--shell-number (directory id)
  "The lowest number no open shell of goblin ID of DIRECTORY's daemon has."
  (let ((taken (delq nil (mapcar (lambda (buffer)
                                   (with-current-buffer buffer
                                     (and goblins--shell-number
                                          (equal goblins--directory directory)
                                          (equal (alist-get 'session (bound-and-true-p ghostel-identity)) id)
                                          goblins--shell-number)))
                                 (buffer-list))))
        (n 1))
    (while (memq n taken) (setq n (1+ n)))
    n))

(defun goblins-tramp--shells-changed ()
  "Redraw the sidebars, which list each goblin's shells."
  (when (fboundp 'goblins--sidebar-render-all)
    (goblins--sidebar-render-all)))

(defun goblins-tramp--shell-closed ()
  "Take this shell or terminal buffer out of the sidebar as it is killed."
  (setq goblins--shell-number nil
        goblins--terminal-id nil)
  (goblins-tramp--shells-changed))

(defun goblins-tramp--shell-exited (buffer event)
  "Redraw the sidebars as BUFFER's client ends with EVENT.
Close a terminal's BUFFER if it was detached: its client exits 0 both when
detached and when the terminal ended, so ask the daemon.  A detached terminal
is still listed, no longer attached; an ended one keeps its attachment while
it is listed."
  (goblins-tramp--shells-changed)
  (when-let* ((goblins-kill-buffer-on-detach)
              ((equal event "finished\n"))
              ((buffer-live-p buffer))
              (terminal (buffer-local-value 'goblins--terminal-id buffer))
              (identity (buffer-local-value 'ghostel-identity buffer)))
    (goblins--ask-daemon
     (buffer-local-value 'goblins--directory buffer) (alist-get 'instance identity)
     'terminals.list (list :session (alist-get 'session identity))
     (lambda (result)
       (when (eq (plist-get (cl-find terminal (append (plist-get result :terminals) nil)
                                     :key (lambda (record) (plist-get record :id))
                                     :test #'equal)
                            :attached)
                 :json-false)
         (goblins--kill-detached buffer))))))

;;;###autoload
(defun goblins-shell (&optional session display source)
  "Open a shell inside a running goblin, in a new Ghostel buffer.
It runs `goblins-shell-program', by default the sandbox's own $SHELL, with
its dev shell environment, alongside the agent's terminal, and the sidebar
lists it under its goblin.  The shell is a terminal of the goblin, which keeps
running when the buffer is killed: attach it again from the sidebar or with
`goblins-terminal-attach'.  A daemon without terminals runs it as a command
that ends with the buffer instead.  SESSION is
a session record of SOURCE's daemon, by default that of
`goblins-state-directory'; interactively, the goblin of the current terminal
or /goblins: buffer, else (or with a prefix argument) one you choose.
DISPLAY shows the buffer; by default `goblins-select-goblin' shows it
right of the goblin's agent and remembers it for the goblin."
  (interactive)
  (goblins--require-ghostel)
  (let* ((goblin (goblins-tramp--goblin source session "Shell in goblin: "))
         (source (car goblin))
         (session (cdr goblin)))
    (if (goblins-tramp--terminals-p source)
        (progn
          (goblins--require-ghostel t)
          (goblins-tramp--create-terminal
           source session (and goblins-shell-program (ensure-list goblins-shell-program))
           nil display))
      (goblins-tramp--exec-shell source session display))))

(defun goblins-tramp--terminals-p (source)
  "Whether the daemon of SOURCE has terminals."
  (member "terminals" (buffer-local-value 'goblins--features source)))

(defun goblins-tramp--require-terminals (source)
  "Signal a `user-error' unless the daemon of SOURCE has terminals."
  (unless (goblins-tramp--terminals-p source)
    (user-error "This Goblins daemon has no terminals; restart it")))

(defun goblins-tramp--open-buffer (source session name display start)
  "Open a Ghostel buffer named NAME for goblin SESSION of SOURCE's daemon.
DISPLAY shows it, by default right of the goblin's agent.  START is called
with the buffer, the daemon's directory and instance, the goblin's ID and its
/goblins: host, and must start the program with `ghostel-exec' or
`goblins--run-attach'.  On failure the buffer is killed and the error
re-signalled."
  (let* ((directory (buffer-local-value 'goblins--directory source))
         (instance (buffer-local-value 'goblins--instance source))
         (id (plist-get session :id))
         (host (goblins-tramp--session-host source session))
         (buffer (generate-new-buffer name)))
    (condition-case err
        (progn
          ;; Spawn from a local directory: Ghostel would otherwise run the
          ;; client itself through TRAMP.
          (with-current-buffer buffer (setq default-directory (expand-file-name "~/")))
          (funcall (or display (goblins-tramp--show-for source id)) buffer)
          (let ((ghostel-kill-buffer-on-exit nil))
            (funcall start buffer directory instance id host))
          (with-current-buffer buffer
            ;; Ghostel reads this when the process ends, long after the
            ;; binding above: an ended terminal keeps its last screen, and a
            ;; refused attachment its error.
            (setq-local ghostel-kill-buffer-on-exit nil)
            (setq-local goblins--directory directory)
            (add-hook 'kill-buffer-hook #'goblins-tramp--shell-closed nil t)
            (add-hook 'ghostel-exit-functions #'goblins-tramp--shell-exited nil t)
            (setq default-directory (format "/%s:%s:/" goblins-tramp-method host)))
          buffer)
      (error
       (when (buffer-live-p buffer) (kill-buffer buffer))
       (signal (car err) (cdr err))))))

(defun goblins-tramp--exec-shell (source session display)
  "Open an exec shell in goblin SESSION of SOURCE's daemon, shown by DISPLAY."
  (let* ((number (goblins-tramp--shell-number (buffer-local-value 'goblins--directory source)
                                              (plist-get session :id)))
         (buffer (goblins-tramp--open-buffer
                  source session
                  (format "*Goblin shell: %s*" (plist-get session :agent_name)) display
                  (lambda (buffer directory instance id host)
                    (ghostel-exec buffer goblins-executable
                                  (append (goblins--daemon-arguments directory)
                                          (list "exec" "-t" "--instance" instance
                                                "--session" id host)
                                          (and goblins-shell-program
                                               (cons "--" (ensure-list goblins-shell-program))))
                                  `((kind . goblins-shell) (session . ,id) (instance . ,instance)
                                    (directory . ,directory) (host . ,host)))))))
    (with-current-buffer buffer (setq-local goblins--shell-number number))
    (goblins-tramp--shells-changed)
    buffer))

(defun goblins-tramp--attach-terminal (source session record display)
  "Open a Ghostel buffer attached to RECORD, a terminal of goblin SESSION.
SOURCE is the status buffer of the goblin's daemon and DISPLAY shows the
buffer.  The buffer's process is `goblins terminal attach': killing the
buffer detaches the terminal, which keeps running."
  (let* ((terminal (plist-get record :id))
         (buffer (goblins-tramp--open-buffer
                  source session
                  (format "*Goblin terminal: %s %s*" (plist-get session :agent_name)
                          (goblins--terminal-label record))
                  display
                  (lambda (buffer directory instance id host)
                    (goblins--run-attach buffer goblins-executable
                                     (append (goblins--daemon-arguments directory)
                                             (list "terminal" "attach" id terminal))
                                     `((kind . goblins-shell) (session . ,id) (instance . ,instance)
                                       (directory . ,directory) (host . ,host)
                                       (terminal . ,terminal))
                                     source
                                     (lambda (size)
                                       (list 'terminals.resize
                                             (list :session id :terminal terminal
                                                   :rows (cdr size) :cols (car size))))
                                     (lambda ()
                                       (list 'terminals.list (list :session id)
                                             (lambda (result)
                                               (eq (plist-get (goblins--session-terminal
                                                               result terminal)
                                                              :attached)
                                                   t)))))))))
    (with-current-buffer buffer (setq-local goblins--terminal-id terminal))
    (goblins-tramp--shells-changed)
    buffer))

(defun goblins-tramp--create-terminal (source session argv name display)
  "Create a terminal running ARGV (nil for the sandbox's shell) in goblin SESSION
of SOURCE's daemon, optionally called NAME, and attach it, shown by DISPLAY."
  (goblins-tramp--require-terminals source)
  (let* ((record (goblins--host-call
                  source 'terminals.create
                  (append (list :session (plist-get session :id))
                          (and argv (list :argv (vconcat argv)))
                          (and name (list :name name))))))
    (condition-case err
        (goblins-tramp--attach-terminal source session record display)
      (error
       (ignore-errors
         (goblins--host-call source 'terminals.close
                             (list :session (plist-get session :id) :terminal (plist-get record :id))))
       (signal (car err) (cdr err))))))

(defun goblins-tramp--read-command-line ()
  "Read a command line, split into a program and its arguments like a shell
would split it, without running one.  Nil for an empty line."
  (let ((line (string-trim (read-string "Command (empty: the sandbox's shell): "))))
    (unless (string-empty-p line)
      (if (fboundp 'split-string-shell-command)
          (split-string-shell-command line)
        (split-string-and-unquote line)))))

;;;###autoload
(defun goblins-terminal (&optional argv name session display source)
  "Run a command in a new terminal of a running goblin, attached in Ghostel.
Interactively, read the command line from the minibuffer, split like a shell
would split it but without running one; an empty line runs the sandbox's own
shell.  Then read an optional NAME, which commands and the sidebar use for
the terminal.  The terminal belongs to the goblin and keeps running when its
buffer is killed; `goblins-terminal-attach' attaches it again.  ARGV is the
program and its arguments, SESSION, DISPLAY and SOURCE are as for `goblins-shell'."
  (interactive
   (let* ((goblin (goblins-tramp--goblin nil nil "Terminal in goblin: ")))
     (goblins-tramp--require-terminals (car goblin))
     (let* ((argv (goblins-tramp--read-command-line))
            (name (string-trim (read-string "Name (optional): "))))
       (list argv (unless (string-empty-p name) name) (cdr goblin) nil (car goblin)))))
  (goblins--require-ghostel t)
  (let ((goblin (goblins-tramp--goblin source session "Terminal in goblin: ")))
    (goblins-tramp--create-terminal (car goblin) (cdr goblin) argv name display)))

(defun goblins-tramp--show-terminal (source session terminal &optional display)
  "Show terminal TERMINAL (an ID) of goblin SESSION, a record of SOURCE's daemon.
This Emacs's buffer for it is shown; without one the terminal is attached in a
new buffer.  DISPLAY shows the buffer, by default right of the goblin's
agent.  Return the buffer, or nil when already attached elsewhere, after
offering to detach it so the user can attach again."
  (goblins-tramp--require-terminals source)
  (let ((record (goblins--session-terminal session terminal))
        (buffer (goblins--session-terminal-buffer source (plist-get session :id) terminal)))
    (cond (buffer
           (funcall (or display (goblins-tramp--show-for source (plist-get session :id))) buffer)
           buffer)
          ((null record) (user-error "This terminal has ended"))
          (t
           (unless (goblins--detach-before-attach source (plist-get session :id) terminal)
             (goblins-tramp--attach-terminal source session record display))))))

;;;###autoload
(defun goblins-terminal-attach (&optional terminal session display source)
  "Attach a terminal of a running goblin, chosen with completion, in a Ghostel buffer.
This Emacs's buffer for the terminal is shown if it has one.  TERMINAL is the
terminal's ID; SESSION, DISPLAY and SOURCE are as for `goblins-shell'."
  (interactive
   (let ((goblin (goblins-tramp--goblin nil nil "Attach a terminal of goblin: ")))
     (goblins-tramp--require-terminals (car goblin))
     (list (goblins-tramp--read-terminal (cdr goblin)) (cdr goblin) nil (car goblin))))
  (goblins--require-ghostel t)
  (let ((goblin (goblins-tramp--goblin source session "Attach a terminal of goblin: ")))
    (goblins-tramp--show-terminal (car goblin) (cdr goblin)
                            (or terminal (goblins-tramp--read-terminal (cdr goblin)))
                            display)))

(defun goblins-tramp--read-terminal (session)
  "Read one of SESSION's terminals with completion and return its ID."
  (let* ((records (append (plist-get session :terminals) nil))
         (candidates
          (mapcar (lambda (record)
                    (cons (format "%s (%s)" (goblins--terminal-label record) (plist-get record :id))
                          record))
                  records)))
    (unless candidates
      (user-error "%s has no terminals" (plist-get session :agent_name)))
    (let ((choice (completing-read
                   (format "Terminal of %s: " (plist-get session :agent_name))
                   (lambda (string predicate action)
                     (if (eq action 'metadata)
                         `(metadata
                           (annotation-function
                            . ,(lambda (candidate)
                                 (when-let* ((record (cdr (assoc candidate candidates))))
                                   (format "  %s%s" (goblins--safe (plist-get record :origin))
                                           (if (eq (plist-get record :attached) t)
                                               ", attached" ""))))))
                       (complete-with-action action candidates string predicate)))
                   nil t)))
      (plist-get (cdr (assoc choice candidates)) :id))))

(defvar-local goblins-tramp--eshell-goblin nil
  "(DIRECTORY SESSION-ID) of the goblin this Eshell buffer was opened in.")

;;;###autoload
(defun goblins-eshell (&optional session display source)
  "Open Eshell inside a running goblin, in its working directory.
External commands run in the sandbox over /goblins: TRAMP.  The goblin's
Eshell buffer is reused; it is killed when the goblin stops.  SESSION,
DISPLAY and SOURCE are as for `goblins-shell'."
  (interactive)
  (require 'eshell)
  (let* ((goblin (goblins-tramp--goblin source session "Eshell in goblin: "))
         (source (car goblin))
         (session (cdr goblin))
         (key (list (buffer-local-value 'goblins--directory source) (plist-get session :id)))
         (directory (goblins-tramp--session-directory source session))
         (buffer (or (cl-find key (buffer-list) :test #'equal
                              :key (lambda (b) (buffer-local-value 'goblins-tramp--eshell-goblin b)))
                     (let ((buffer (generate-new-buffer
                                    (format "*Goblin eshell: %s*" (plist-get session :agent_name)))))
                       (condition-case err
                           (with-current-buffer buffer
                             (setq default-directory directory)
                             (eshell-mode)
                             (setq goblins-tramp--eshell-goblin key)
                             buffer)
                         (error (kill-buffer buffer)
                                (signal (car err) (cdr err))))))))
    (funcall (or display (goblins-tramp--show-for source (plist-get session :id))) buffer)
    buffer))

;;;###autoload
(defun goblins-dired (&optional session display source)
  "Open Dired inside a running goblin, in its working directory, over TRAMP.
SESSION, DISPLAY and SOURCE are as for `goblins-shell'."
  (interactive)
  (let* ((goblin (goblins-tramp--goblin source session "Dired in goblin: "))
         (buffer (dired-noselect (goblins-tramp--session-directory (car goblin) (cdr goblin)))))
    (funcall (or display (goblins-tramp--show-for (car goblin) (plist-get (cdr goblin) :id)))
             buffer)
    buffer))

;;;###autoload
(defun goblins-find-file (&optional session source)
  "Visit a file inside a running goblin, over /goblins: TRAMP.
Any path in its sandbox: reading starts in its working directory, and \"/\"
is the sandbox's root.  The goblin is that of the current terminal or
/goblins: buffer, else (or with a prefix argument) one you choose; SESSION
and SOURCE are as for `goblins-shell'.  In the workspace the file opens
right of the goblin's agent."
  (interactive)
  (let* ((goblin (goblins-tramp--goblin source session "Find file in goblin: "))
         (file (let ((default-directory
                      (goblins-tramp--session-directory (car goblin) (cdr goblin))))
                 (read-file-name (format "Find file in %s: "
                                         (plist-get (cdr goblin) :agent_name))))))
    (goblins-select-goblin (car goblin) (plist-get (cdr goblin) :id)
                           (find-file-noselect file))))

(defun goblins-tramp--show-for (source id)
  "A function that shows a buffer for goblin ID of SOURCE's daemon.
It goes right of the goblin's agent, and is remembered for the goblin."
  (lambda (buffer) (goblins-select-goblin source id buffer)))

(provide 'goblins-tramp)
;;; goblins-tramp.el ends here
