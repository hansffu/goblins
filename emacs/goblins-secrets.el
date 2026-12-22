;;; goblins-secrets.el --- Give goblins secrets -*- lexical-binding: t; -*-

;;; Commentary:

;; Stores secrets, adds them to projects and grants them to running goblins by
;; running `goblins-secret' on the server's machine.  See the Secrets chapter
;; of docs/USAGE.org.
;;
;; A value goes from `read-passwd' to the command's standard input through a
;; pipe.  `call-process-region' and `process-file' would write it to a
;; temporary file, and TRAMP's processes there have a terminal, so another
;; machine is reached with ssh directly, as `goblins --host' does.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'goblins)
(require 'goblins-views)

(declare-function goblins--sidebar-goblin-at-point "goblins-workspace" ())

(defun goblins--secret-command (daemon arguments directory)
  "The command that runs `goblins-secret' with ARGUMENTS on DAEMON's machine.
It is the one beside the configured goblins executable there, and runs in
DIRECTORY, a path there, or the home directory when that is nil."
  (let* ((destination (goblins--daemon-destination daemon))
         (goblins (if destination
                      (or (plist-get (cdr (goblins--endpoint daemon)) :program) "goblins")
                    goblins-executable))
         (command (append (list (concat (file-name-directory goblins) "goblins-secret")
                                "--state-dir" (file-local-name daemon))
                          arguments)))
    (if (not destination)
        command
      (list (or (getenv "GOBLINS_SSH") "ssh") "-T" destination
            (concat (and directory (format "cd %s && " (shell-quote-argument directory t)))
                    (mapconcat (lambda (word) (shell-quote-argument word t)) command " "))))))

(defun goblins--secret-run (daemon arguments &optional value directory)
  "Run `goblins-secret' with ARGUMENTS on DAEMON's machine; return its output.
VALUE, a string or nil, is its standard input and is cleared once sent.
DIRECTORY is as for `goblins--secret-command'.  Signal a `user-error' with
the command's own message if it fails.  GPG may wait for the user, so other
processes are served meanwhile and quitting ends the command."
  (let* ((default-directory (file-name-as-directory
                             (or (and directory (not (file-remote-p daemon)) directory)
                                 (expand-file-name "~/"))))
         (output (generate-new-buffer " *goblins-secret*"))
         (errors (generate-new-buffer " *goblins-secret stderr*"))
         process)
    (unwind-protect
        (with-temp-message "Running goblins-secret; GPG may ask for your passphrase..."
          (setq process (make-process
                         :name "goblins-secret" :buffer output :stderr errors :noquery t
                         :connection-type 'pipe :coding 'utf-8-unix :sentinel #'ignore
                         :command (goblins--secret-command daemon arguments directory)))
          (set-process-sentinel (get-buffer-process errors) #'ignore)
          ;; One that failed already reads nothing; its status says why.
          (ignore-errors
            (when value (process-send-string process value))
            (process-send-eof process))
          (when value (clear-string value))
          (while (process-live-p process)
            (accept-process-output process 0.1))
          ;; Standard error has its own pipe, which may lag the exit.
          (when-let* ((pipe (get-buffer-process errors)))
            (accept-process-output pipe 0.1))
          (unless (eq (process-exit-status process) 0)
            (let ((err (string-trim (with-current-buffer errors (buffer-string)))))
              (user-error
               "%s%s"
               (goblins--safe (string-replace "\n" "; " (string-remove-prefix "goblins-secret: " err)))
               (if (string-search "cannot decrypt" err)
                   (format " (if GPG is locked, run goblins-secret unlock in a terminal on %s)"
                           (or (goblins--daemon-destination daemon) "this machine"))
                 ""))))
          (string-trim (with-current-buffer output (buffer-string))))
      (when value (clear-string value))
      (when (process-live-p process) (delete-process process))
      (kill-buffer output)
      (when-let* ((pipe (get-buffer-process errors))) (delete-process pipe))
      (kill-buffer errors))))

(defun goblins--secret-json (daemon &rest arguments)
  "Run `goblins-secret' with ARGUMENTS and --json; return the reply as an alist."
  (json-parse-string (goblins--secret-run daemon (append arguments '("--json")))
                     :object-type 'alist :array-type 'list
                     :null-object nil :false-object nil))

(defun goblins--read-secret (daemon prompt &optional wanted)
  "Choose a secret stored on DAEMON's machine with PROMPT, or name a new one.
WANTED, an alist of (SECRET . VARIABLE) a project still needs approval for,
comes first.  Return (SECRET . VALUE), where VALUE is nil for a stored one.
Listing them decrypts the file, so this is where a locked GPG asks."
  (let* ((stored (alist-get 'secrets (goblins--secret-json daemon "list")))
         (names (delete-dups (append (mapcar #'car wanted) (copy-sequence stored))))
         (secret (completing-read
                  prompt
                  (lambda (string predicate action)
                    (if (eq action 'metadata)
                        `(metadata
                          (display-sort-function . identity) (cycle-sort-function . identity)
                          (annotation-function
                           . ,(lambda (name)
                                (when-let* ((variable (cdr (assoc name wanted))))
                                  (format "  asked for in .goblins as %s, not approved" variable)))))
                      (complete-with-action action names string predicate))))))
    (when (string-empty-p secret) (user-error "No secret chosen"))
    (cons secret
          (unless (member secret stored)
            (let ((value (read-passwd (format "Value of new secret %s: " (goblins--safe secret)))))
              (when (string-empty-p value) (user-error "No value given for %s" secret))
              value)))))

;;;###autoload
(defun goblins-secret-add ()
  "Give the goblins of the current project a secret.
Choose a stored one or enter a new name and its value, then the environment
variable they get it as.  This adds the variable to .goblins in the directory
`goblins-run' launches in, and approves the secret for that project."
  (interactive)
  (when (string-prefix-p "/goblins:" default-directory)
    (user-error "This buffer is inside a goblin; add secrets from a directory outside it"))
  (let* ((daemon (goblins--resolve-directory))
         (directory (progn (goblins--check-launch-directory daemon default-directory)
                           (goblins--launch-directory)))
         (secret (goblins--read-secret
                  daemon (format "Secret for %s (or a new name): " (abbreviate-file-name directory)))))
    (unwind-protect
        (let ((variable (read-string (format "Environment variable for %s: " (car secret)))))
          (message "%s" (goblins--safe
                         (goblins--secret-run daemon (list "add" (car secret) "--as" variable)
                                              (cdr secret) (file-local-name directory)))))
      (when (cdr secret) (clear-string (cdr secret))))))

;;;###autoload
(defun goblins-secret-unlock ()
  "Let GPG ask for your passphrase now, so that goblins can fetch secrets."
  (interactive)
  (message "%s" (goblins--safe (goblins--secret-run (goblins--resolve-directory) '("unlock")))))

(defun goblins-sidebar-grant-secret ()
  "Give the goblin at point a secret until it stops, and its project if you like.
Choose one, those its project's .goblins asks for without approval first, or
enter a new name and its value, then the environment variable."
  (interactive)
  (pcase-let* ((`(,source . ,id) (goblins--sidebar-goblin-at-point))
               (daemon (buffer-local-value 'goblins--directory source))
               (status (goblins--secret-json daemon "status" id))
               (goblin (goblins--safe (alist-get 'goblin status)))
               (project (alist-get 'project status))
               (asked (mapcar (lambda (entry)
                                (list (alist-get 'secret entry) (alist-get 'variable entry)
                                      (alist-get 'approved entry)))
                              (alist-get 'secrets project)))
               (secret (goblins--read-secret
                        daemon (format "Secret for %s (or a new name): " goblin)
                        (cl-loop for (name variable approved) in asked
                                 unless approved collect (cons name variable)))))
    (unwind-protect
        (let* ((variable (read-string (format-prompt "Environment variable for %s"
                                                     (cadr (assoc (car secret) asked)) (car secret))
                                      nil nil (cadr (assoc (car secret) asked))))
               (directory (alist-get 'directory project))
               ;; First, since it can refuse the project's file.
               (added (when (and project
                                 (y-or-n-p (format "Also add it to %s for all its goblins? "
                                                   (goblins--safe
                                                    (expand-file-name ".goblins" directory)))))
                        (prog1 (goblins--secret-run daemon (list "add" (car secret) "--as" variable)
                                                    (cdr secret) directory)
                          (setcdr secret nil))))
               (granted (goblins--secret-run
                         daemon (list "grant" id (concat variable "=" (car secret))) (cdr secret))))
          (message "%s" (mapconcat #'goblins--safe (delq nil (list granted added)) "; ")))
      (when (cdr secret) (clear-string (cdr secret))))))

(defun goblins-sidebar-revoke-secret ()
  "Take back a secret granted to the goblin at point."
  (interactive)
  (pcase-let* ((`(,source . ,id) (goblins--sidebar-goblin-at-point))
               (daemon (buffer-local-value 'goblins--directory source))
               (status (goblins--secret-json daemon "status" id))
               (goblin (goblins--safe (alist-get 'goblin status)))
               (grants (mapcar (lambda (grant) (cons (symbol-name (car grant)) (cdr grant)))
                               (alist-get 'grants status)))
               (completion-extra-properties
                (list :annotation-function
                      (lambda (variable) (concat "  " (cdr (assoc variable grants)))))))
    (unless grants (user-error "No secrets were granted to %s" goblin))
    (let ((variable (completing-read (format "Take back from %s: " goblin) grants nil t)))
      (unless (assoc variable grants) (user-error "Select a granted secret"))
      (message "%s" (goblins--safe (goblins--secret-run daemon (list "revoke" id variable)))))))

(provide 'goblins-secrets)
;;; goblins-secrets.el ends here
