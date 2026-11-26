;;; goblins-presets.el --- Launch presets for Goblins -*- lexical-binding: t; -*-

;;; Commentary:

;; `goblins-launch' starts a project's usual goblin or raid in one command.
;; A preset is (NAME . PLIST): a single goblin, or with :members a raid of
;; several, each started as a host launch once the previous one runs.  See
;; docs/specs/EMACS-LAUNCH-PRESETS.org.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'jsonrpc)
(require 'goblins)
(require 'goblins-raids)

(defcustom goblins-launch-presets nil
  "Launch presets for `goblins-launch', as (NAME . PLIST) entries.
Without :members a preset is a single goblin and the member keys go in its
plist; with :members it is a raid of those members, launched in order.
Member keys: :configuration (required), :role (raid members only),
:options (an alist of (OPTION . CHOICE)), :prompt (the first message once it
runs), :scope, :name (an agent name), :dev-shell (t for the launch
directory's flake.nix, nil for none, or PATH[#ATTR]) and :detached.  A raid
preset may name its raid with :raid, which defaults to the preset's name.
Projects add presets of their own with `goblins-project-launch-presets'."
  :type '(alist :key-type symbol :value-type plist)
  :group 'goblins)

(defvar goblins-project-launch-presets nil
  "A project's launch presets; set it in `.dir-locals.el'.
They are offered before `goblins-launch-presets', and one hides a user
preset of the same name.  Read from the launch directory and not marked
safe, so Emacs asks before using a value.")

(defvar goblins-project-launch-preset nil
  "The preset `goblins-launch' starts in this project; set it in
`.dir-locals.el'.  Read from the launch directory and not marked safe.")

(defconst goblins--raid-name-regexp "\\`[a-z][a-z0-9-]\\{0,31\\}\\'"
  "What a raid name looks like.")

(defun goblins--raid-name-p (name)
  "Whether NAME is a valid raid name, case sensitively."
  (let ((case-fold-search nil))
    (string-match-p goblins--raid-name-regexp name)))

(defconst goblins--preset-member-keys
  '(:configuration :role :options :prompt :scope :name :dev-shell :detached)
  "The keys of a preset member.")

;;;; Presets

(defun goblins--preset-candidates (project user)
  "PROJECT presets, then USER presets, each name once with its source.
Return a list of (NAME SOURCE PLIST), SOURCE being `project' or `user'."
  (let (seen candidates)
    (dolist (source (list (cons 'project project) (cons 'user user)))
      (dolist (preset (cdr source))
        (unless (memq (car preset) seen)
          (push (car preset) seen)
          (push (list (car preset) (car source) (cdr preset)) candidates))))
    (nreverse candidates)))

(defun goblins--preset-plan (name plist)
  "Check preset NAME with PLIST and return (RAID MEMBERS).
RAID is the raid name, nil for a single goblin; MEMBERS are member plists."
  (let ((members (plist-get plist :members)))
    (if (not (plist-member plist :members))
        (progn
          (when (plist-member plist :role)
            (user-error "Preset %s is a single goblin, which has no :role" name))
          (goblins--preset-check-member name plist)
          (list nil (list plist)))
      (when (cl-some (lambda (key) (plist-member plist key)) goblins--preset-member-keys)
        (user-error "Preset %s has :members and member keys of its own" name))
      (unless (and (consp members) (proper-list-p members))
        (user-error "Preset %s has no members" name))
      (mapc (lambda (member) (goblins--preset-check-member name member)) members)
      (let ((raid (or (plist-get plist :raid) (symbol-name name))))
        (unless (and (stringp raid) (goblins--raid-name-p raid))
          (user-error "Preset %s needs a :raid name matching [a-z][a-z0-9-]{0,31}" name))
        (list raid members)))))

(defun goblins--preset-check-member (name member)
  "Refuse MEMBER of preset NAME unless it names a configuration."
  (unless (stringp (plist-get member :configuration))
    (user-error "A member of preset %s has no :configuration" name))
  (let ((agent (plist-get member :name)))
    (when (and agent (not (and (stringp agent)
                               (let ((case-fold-search nil))
                                 (string-match-p goblins--agent-name-regexp agent)))))
      (user-error "Preset %s: agent name %s does not match [a-z][a-z0-9-]{0,31}" name agent))))

(defun goblins--read-preset (candidates default)
  "Choose a preset from CANDIDATES, annotated with where each comes from.
No default is shown; empty input picks DEFAULT, and without one the
selector asks again."
  (let* ((names (mapcar (lambda (c) (symbol-name (car c))) candidates))
         (table (lambda (string predicate action)
                  (if (eq action 'metadata)
                      `(metadata
                        ;; Project presets first, as listed.
                        (display-sort-function . identity)
                        (cycle-sort-function . identity)
                        (annotation-function
                         . ,(lambda (name)
                              (format "  %s" (nth 1 (assq (intern name) candidates))))))
                    (complete-with-action action names string predicate)))))
    (unless candidates (user-error "No launch presets; set goblins-launch-presets"))
    (let (chosen)
      (while (not chosen)
        (let ((typed (completing-read "Launch preset: " table nil t)))
          (cond ((not (string-empty-p typed)) (setq chosen (intern typed)))
                (default (setq chosen default))
                (t (message "Choose a preset") (sit-for 1)))))
      chosen)))

;;;; Launching

(cl-defstruct (goblins--preset-run (:constructor goblins--preset-run-create))
  "One preset's launch, member by member."
  name status configs directory project-scope raid raid-id joining members
  index display started)

(defun goblins--preset-say (run format &rest arguments)
  (message "Preset %s: %s" (goblins--preset-run-name run)
           (apply #'format-message format arguments)))

(defun goblins--preset-member-label (run member)
  (format "member %d (%s)" (1+ (goblins--preset-run-index run))
          (plist-get member :configuration)))

(defun goblins--preset-settings (run member)
  "The checked launch settings of MEMBER in RUN, as `goblins--launch-parameters'
takes them, plus :dev-shell and :detached."
  (let* ((configs (goblins--preset-run-configs run))
         (name (plist-get member :configuration))
         (scope (or (goblins--preset-run-project-scope run) (plist-get member :scope)))
         (directory (goblins--preset-run-directory run))
         (dev-shell (plist-get member :dev-shell)))
    (unless (member name (plist-get configs :names))
      (user-error "Preset %s: no configuration %s" (goblins--preset-run-name run) name))
    (goblins--check-scope configs name scope)
    (list :scope scope
          :agent-name (plist-get member :name)
          :options (plist-get member :options)
          :dev-shell (cond ((eq dev-shell t)
                            (directory-file-name (file-local-name (file-truename directory))))
                           ((stringp dev-shell)
                            (let ((parts (split-string dev-shell "#")))
                              (concat (directory-file-name
                                       (file-local-name (expand-file-name (car parts) directory)))
                                      (if (cdr parts) (concat "#" (string-join (cdr parts) "#")) "")))))
          :detached (plist-get member :detached))))

(defun goblins--preset-request (status method params)
  "Send METHOD with PARAMS on STATUS's connection; refusals and lost answers
signal `jsonrpc-error'."
  (with-current-buffer status
    (unless goblins--connection
      (signal 'jsonrpc-error '("Disconnected" (jsonrpc-error-message . "Disconnected"))))
    (jsonrpc-request goblins--connection method params :timeout 5)))

(defun goblins--preset-stop-sequence (run member step reason)
  "Stop RUN at MEMBER's STEP for REASON; started goblins keep running."
  (goblins--preset-say run "%s failed at %s: %s; %s"
                       (goblins--preset-member-label run member) step reason
                       (if (goblins--preset-run-started run)
                           (format "%s keep running, the rest were not launched"
                                   (string-join (reverse (goblins--preset-run-started run)) ", "))
                         "nothing else was launched")))

(defun goblins--preset-next (run)
  "Launch RUN's next member, or report that every member runs."
  (let ((member (nth (goblins--preset-run-index run) (goblins--preset-run-members run))))
    (if (not member)
        (goblins--preset-say run "launched %s"
                             (string-join (reverse (goblins--preset-run-started run)) ", "))
      (condition-case err
          (goblins--preset-launch-member run member)
        (user-error (goblins--preset-stop-sequence run member "start"
                                                   (error-message-string err)))))))

(defun goblins--preset-launch-member (run member)
  "Start MEMBER of RUN and follow it in the state subscription."
  (let* ((settings (goblins--preset-settings run member))
         (configs (goblins--preset-run-configs run))
         (directory (goblins--preset-run-directory run))
         (raid (goblins--preset-run-raid run))
         (status (goblins--preset-run-status run))
         (launch (goblins--start-session
                  status
                  (append (goblins--launch-parameters
                           (plist-get member :configuration) (plist-get configs :configuration)
                           (file-local-name directory) (plist-get settings :dev-shell) settings)
                          (and raid (list :raid raid))
                          (and (plist-get settings :detached) (list :detached t)))))
         (session (plist-get launch :session))
         (terminal
          (unless (plist-get settings :detached)
            (condition-case err
                (with-current-buffer status
                  (goblins--open-terminal session (plist-get launch :agent_name)
                                          (file-name-as-directory directory)
                                          (goblins--preset-run-display run)))
              (error
               (ignore-errors (goblins--preset-request status 'sessions.stop
                                                       (list :session session)))
               (user-error "its terminal failed: %s" (error-message-string err))))))
         (checked (not raid)))
    (with-current-buffer status
      (goblins--watch-session
       session
       (lambda (record)
         (catch 'done
           ;; The raid, from the first record that shows one, so a member in
           ;; the wrong raid is stopped before its startup completes.
           (unless (or checked
                       (not (member (plist-get record :state) '("starting" "running")))
                       (and (equal (plist-get record :state) "starting")
                            (not (plist-get record :raid))))
             (setq checked t)
             (unless (goblins--preset-raid-check run member record)
               (throw 'done t)))
           (pcase (plist-get record :state)
             ("starting" nil)
             (_ (goblins--preset-running run member record terminal) t))))))))

(defun goblins--preset-raid-error (run record)
  "Why RECORD, a started member of RUN, is not in the preset's raid, or nil."
  (let* ((raid (plist-get record :raid))
         (id (and (listp raid) (plist-get raid :id)))
         (recorded (goblins--preset-run-raid-id run)))
    (cond ((not id) "it is in no raid")
          ((and (zerop (goblins--preset-run-index run))
                (not (goblins--preset-run-joining run)))
           (unless (equal (plist-get raid :owner) (plist-get record :id))
             "it joined an existing raid instead of creating one"))
          ((not (equal id recorded)) "its raid was replaced by another of the same name"))))

(defun goblins--preset-raid-check (run member record)
  "Check MEMBER's RECORD is in RUN's raid and return non-nil when it is.
Otherwise request its stop at once and end the sequence; for the first
member, ask again whether to join or name a new raid once the stop was
accepted."
  (if-let* ((wrong (goblins--preset-raid-error run record)))
      (let ((refused (condition-case err
                         (progn (goblins--preset-request (goblins--preset-run-status run)
                                                         'sessions.stop
                                                         (list :session (plist-get record :id)))
                                nil)
                       (jsonrpc-error (or (alist-get 'jsonrpc-error-message (cdr err))
                                          "no answer")))))
        (goblins--preset-stop-sequence
         run member "joining the raid"
         (format "the raid changed (%s); %s" wrong
                 (if refused (format "stopping it failed: %s" refused)
                   "its stop was requested")))
        (when (and (not refused) (zerop (goblins--preset-run-index run)))
          (goblins--preset-begin run))
        nil)
    (when (and (zerop (goblins--preset-run-index run)) (not (goblins--preset-run-joining run)))
      (setf (goblins--preset-run-raid-id run) (plist-get (plist-get record :raid) :id)))
    t))

(defun goblins--preset-running (run member record terminal)
  "Continue RUN once MEMBER's RECORD is no longer starting; TERMINAL is its
terminal buffer, nil when detached."
  (let ((session (plist-get record :id))
        (status (goblins--preset-run-status run)))
    (catch 'stopped
      (unless (equal (plist-get record :state) "running")
        (goblins--preset-stop-sequence
         run member "startup"
         (format "it %s%s" (plist-get record :state)
                 (if (stringp (plist-get record :detail))
                     (concat ": " (goblins--safe (plist-get record :detail))) "")))
        (throw 'stopped nil))
      ;; Attaching runs on its own and can fail after the terminal opened.
      (when (and terminal (not (goblins--terminal-live-p terminal)))
        (goblins--preset-stop-sequence run member "terminal" "its terminal ended")
        (throw 'stopped nil))
      (dolist (step `((role raids.set_role ,(plist-get member :role)
                            (:raid ,(goblins--preset-run-raid run) :session ,session
                                   :role ,(plist-get member :role)))
                      (prompt messages.send ,(plist-get member :prompt)
                              (:key ,(goblins--launch-key) :to ,session
                                    :body ,(plist-get member :prompt)))))
        (when (nth 2 step)
          (condition-case err
              (goblins--preset-request status (nth 1 step) (nth 3 step))
            (jsonrpc-error
             (goblins--preset-stop-sequence
              run member (symbol-name (car step))
              (or (alist-get 'jsonrpc-error-message (cdr err)) "no answer"))
             (throw 'stopped nil)))))
      (push (goblins--safe (plist-get record :agent_name)) (goblins--preset-run-started run))
      (cl-incf (goblins--preset-run-index run))
      (goblins--preset-next run))))

(defun goblins--preset-begin (run)
  "Decide RUN's raid, joining an existing one or naming a new one, and launch
its first member."
  (when-let* ((raid (goblins--preset-run-raid run)))
    (let (decided)
      (while (not decided)
        (let ((existing (goblins--snapshot-raid
                         (buffer-local-value 'goblins--snapshot (goblins--preset-run-status run))
                         raid)))
          (cond ((not existing)
                 (setf (goblins--preset-run-joining run) nil
                       (goblins--preset-run-raid-id run) nil
                       decided t))
                ((y-or-n-p (format "Raid %s exists; join it, keeping its owner? " raid))
                 (setf (goblins--preset-run-joining run) t
                       (goblins--preset-run-raid-id run) (plist-get existing :id)
                       decided t))
                (t (setq raid (read-string "New raid name: "))
                   (unless (goblins--raid-name-p raid)
                     (user-error "A raid name matches [a-z][a-z0-9-]{0,31}"))
                   (setf (goblins--preset-run-raid run) raid)))))))
  (goblins--preset-next run))

;;;###autoload
(defun goblins-launch (&optional choose display)
  "Launch the project's preset, `goblins-project-launch-preset'.
Without one, or with a prefix argument CHOOSE, choose among the project's
presets (`goblins-project-launch-presets') and yours
(`goblins-launch-presets').  Project values are read from the dir-locals of
the launch directory; the status buffer reads none.  A raid preset's members
start one at a time, each once the previous one runs; a member that fails
stops the rest, and the goblins already running keep running.  DISPLAY is
as for `goblins-run'."
  (interactive (list current-prefix-arg))
  (goblins--status-needs-server)
  (when (string-prefix-p "/goblins:" default-directory)
    (user-error "This buffer is inside a goblin; launch from a directory outside it"))
  (let* ((projectless (derived-mode-p 'goblins-status-mode))
         (daemon (goblins--resolve-directory))
         (directory (goblins--launch-directory))
         (project (lambda (variable)
                    (unless projectless (goblins--project-value directory variable))))
         (preset (funcall project 'goblins-project-launch-preset))
         (candidates (goblins--preset-candidates
                      (funcall project 'goblins-project-launch-presets)
                      goblins-launch-presets))
         (name (progn
                 (when (and preset (not (assq preset candidates)))
                   (user-error "Launch preset %s is not defined" preset))
                 (if (and preset (not choose))
                     preset
                   (goblins--read-preset candidates preset))))
         (plan (goblins--preset-plan name (nth 2 (assq name candidates)))))
    ;; Only attached members need Ghostel.
    (unless (cl-every (lambda (member) (plist-get member :detached)) (cadr plan))
      (goblins--require-ghostel))
    (goblins--check-launch-directory daemon directory)
    (let ((run (goblins--preset-run-create
                :name name :status (goblins--connect daemon)
                :configs (goblins--configurations daemon)
                :directory directory
                :project-scope (funcall project 'goblins-project-scope)
                :raid (car plan) :members (cadr plan) :index 0 :display display)))
      ;; Every member is checked before the first one starts.
      (dolist (member (cadr plan)) (goblins--preset-settings run member))
      (goblins--preset-begin run)
      run)))

(provide 'goblins-presets)
;;; goblins-presets.el ends here
