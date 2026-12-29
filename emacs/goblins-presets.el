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
(require 'goblins-views)

(defcustom goblins-launch-presets nil
  "Launch presets for `goblins-launch', as (NAME . PLIST) entries.
Without :members a preset is a single goblin and the member keys go in its
plist; with :members it is a raid of those members, launched in order.
Member keys: :configuration (required), :role (raid members only),
:options (an alist of (OPTION . CHOICE)), :prompt (the first message once it
runs), :scope, :name (an agent name), :dev-shell, :detached and :focus.
:dev-shell is t for the launch directory's flake.nix, none for no dev shell,
ask to ask, always and never as t and none, or a PATH[#ATTR] flake; unset
means ask unless the project says otherwise.  t, none and ask are defaults
a project's dir-locals can override; always and never are not, nor is a
PATH[#ATTR] string.  A project overrides them with
`goblins-project-dev-shell'.  Emacs asks at most once per launch, for every
member on ask, and only when the launch directory has a flake.nix; without
one those members get no dev shell.  A member whose flake.nix is missing
launches without a dev shell, and Emacs says so.  A configuration with
allowNix never gets a dev shell.
A raid preset may name its raid with :raid; without one, or with :raid nil,
`goblins-launch' asks for the raid name once the preset and its members are
checked.  Its :show chooses which members' terminals are displayed: `one' (the
default) only the focus member's, the others attached hidden; `all' each as
it opens; `workspace' the focus member's in the Goblins workspace, the others
reached from its sidebar; `none' no terminal.  The focus member is the one
with :focus t, else the first member without :detached t; it is displayed
and selected once every member runs.  Members with :detached t get no
terminal.  Projects add presets of their own with
`goblins-project-launch-presets'."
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
  '(:configuration :role :options :prompt :scope :name :dev-shell :detached :focus)
  "The keys of a preset member.")

(defconst goblins--preset-show-values '(one all workspace none)
  "What a raid preset's :show may be.")

(defconst goblins--preset-dev-shell-values '(nil t none ask always never)
  "What a member's :dev-shell may be, besides a PATH[#ATTR] string.")

(defconst goblins--dev-shell-reference-regexp
  "\\`[^#?]*\\(?:#[A-Za-z0-9_+'-]\\{1,256\\}\\)?\\'"
  "What a PATH[#ATTR] dev shell looks like, as the daemon accepts it.")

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
  "Check preset NAME with PLIST and return (RAID MEMBERS SHOW FOCUS).
RAID is the raid name, nil for a single goblin and `ask' for a raid without
a :raid, whose name is asked for; MEMBERS are member plists;
SHOW is the raid's :show, nil for a single goblin; FOCUS is the index of the
focus member, nil when every member is detached or for a single goblin."
  (let ((members (plist-get plist :members)))
    (if (not (plist-member plist :members))
        (progn
          (when (plist-member plist :role)
            (user-error "Preset %s is a single goblin, which has no :role" name))
          (when (plist-member plist :show)
            (user-error "Preset %s is a single goblin, which has no :show" name))
          (goblins--preset-check-member name plist)
          (list nil (list plist) nil nil))
      (when (cl-some (lambda (key) (plist-member plist key)) goblins--preset-member-keys)
        (user-error "Preset %s has :members and member keys of its own" name))
      (unless (and (consp members) (proper-list-p members))
        (user-error "Preset %s has no members" name))
      (mapc (lambda (member) (goblins--preset-check-member name member)) members)
      (let ((raid (plist-get plist :raid))
            (show (if (plist-member plist :show) (plist-get plist :show) 'one))
            (focused (cl-loop for member in members for index from 0
                              when (plist-get member :focus) collect index)))
        (unless (or (null raid) (and (stringp raid) (goblins--raid-name-p raid)))
          (user-error "Preset %s needs a :raid name matching [a-z][a-z0-9-]{0,31}" name))
        (unless (memq show goblins--preset-show-values)
          (user-error "Preset %s: :show is one, all, workspace or none, not %S" name show))
        (when (cdr focused)
          (user-error "Preset %s has more than one :focus member" name))
        (when (and focused (plist-get (nth (car focused) members) :detached))
          (user-error "Preset %s: a :detached member cannot have :focus" name))
        (list (or raid 'ask) members show
              (or (car focused)
                  (cl-position-if-not (lambda (member) (plist-get member :detached))
                                      members)))))))

(defun goblins--preset-check-member (name member)
  "Refuse MEMBER of preset NAME unless it names a configuration."
  (unless (stringp (plist-get member :configuration))
    (user-error "A member of preset %s has no :configuration" name))
  (unless (memq (plist-get member :focus) '(nil t))
    (user-error "Preset %s: :focus is t or nil" name))
  (let ((dev-shell (plist-get member :dev-shell)))
    (unless (or (memq dev-shell goblins--preset-dev-shell-values)
                (and (stringp dev-shell)
                     (string-match-p goblins--dev-shell-reference-regexp dev-shell)))
      (user-error "Preset %s: :dev-shell is t, none, ask, always, never or a valid PATH[#ATTR], not %S"
                  name dev-shell)))
  (let ((agent (plist-get member :name)))
    (when (and agent (not (and (stringp agent)
                               (let ((case-fold-search nil))
                                 (string-match-p goblins--agent-name-regexp agent)))))
      (user-error "Preset %s: agent name %s does not match [a-z][a-z0-9-]{0,31}" name agent))))

(defun goblins--read-raid-name (preset)
  "Ask for the raid name of PRESET, a raid preset without :raid.
No default is shown and PRESET's name is offered only as future history;
empty input and a name that is not a raid name ask again."
  (let (raid)
    (while (not raid)
      (let ((typed (read-from-minibuffer "Raid name: " nil nil nil nil
                                         (symbol-name preset))))
        (cond ((goblins--raid-name-p typed) (setq raid typed))
              (t (message (if (string-empty-p typed) "Name the raid"
                            "A raid name matches [a-z][a-z0-9-]{0,31}"))
                 (sit-for 1)))))
    raid))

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
  name status configs directory project-scope raid raid-id joining members dev-shells
  index display started show focus hidden focus-terminal focus-display focus-session)

(defun goblins--preset-say (run format &rest arguments)
  (message "Preset %s: %s" (goblins--preset-run-name run)
           (apply #'format-message format arguments)))

(defun goblins--preset-member-label (run member)
  (format "member %d (%s)" (1+ (goblins--preset-run-index run))
          (plist-get member :configuration)))

(defun goblins--preset-settings (run member)
  "The checked launch settings of MEMBER in RUN, as `goblins--launch-parameters'
takes them, plus :detached."
  (let* ((configs (goblins--preset-run-configs run))
         (name (plist-get member :configuration))
         (scope (or (goblins--preset-run-project-scope run) (plist-get member :scope))))
    (unless (member name (plist-get configs :names))
      (user-error "Preset %s: no configuration %s" (goblins--preset-run-name run) name))
    (goblins--check-scope configs name scope)
    (list :scope scope
          :agent-name (plist-get member :name)
          :options (plist-get member :options)
          :detached (plist-get member :detached))))

(defun goblins--resolve-dev-shell (value project)
  "A member's dev shell from its :dev-shell VALUE and the PROJECT's
`goblins-project-dev-shell': always, never or a PATH[#ATTR] VALUE, else
PROJECT, else VALUE, else ask."
  (cond ((or (memq value '(always never)) (stringp value)) value)
        (project)
        (value)
        (t 'ask)))

(defun goblins--preset-dev-shells (directory members configs project)
  "The dev shell of each of MEMBERS launched from DIRECTORY, in order: nil
for none, t for DIRECTORY's flake.nix or a PATH[#ATTR] string.  PROJECT is
the project's `goblins-project-dev-shell', and CONFIGS lists the
configurations with allowNix and the boxes, which get none.  Ask once, for every member on
ask, when DIRECTORY has a flake.nix; without one they get none.  A
PATH[#ATTR] on another machine than DIRECTORY is refused before anything is
asked."
  (let* ((resolved (mapcar (lambda (member)
                             (unless (member (plist-get member :configuration)
                                             (plist-get configs :nix))
                               (goblins--resolve-dev-shell (plist-get member :dev-shell)
                                                           project)))
                           members))
         (answer (progn
                   (dolist (value resolved)
                     (when (stringp value)
                       (goblins--dev-shell-flake directory (car (split-string value "#")))))
                   (and (memq 'ask resolved) (goblins--ask-dev-shell directory)))))
    (mapcar (lambda (value)
              (pcase value
                ((or 't 'always) t)
                ('ask (and answer t))
                ((pred stringp) value)))
            resolved)))

(defun goblins--preset-request (status method params)
  "Send METHOD with PARAMS on STATUS's connection; refusals and lost answers
signal `jsonrpc-error'."
  (with-current-buffer status
    (unless goblins--connection
      (signal 'jsonrpc-error '("Disconnected" (jsonrpc-error-message . "Disconnected"))))
    (goblins--rpc-sync goblins--connection method params :timeout 5)))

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
        (progn
          (goblins--preset-say run "launched %s%s"
                               (string-join (reverse (goblins--preset-run-started run)) ", ")
                               (if-let* ((hidden (goblins--preset-run-hidden run)))
                                   (format "; terminals of %s are hidden"
                                           (string-join (reverse hidden) ", "))
                                 ""))
          (goblins--preset-show-focus run))
      (condition-case err
          (goblins--preset-launch-member run member)
        (user-error (goblins--preset-stop-sequence run member "start"
                                                   (error-message-string err)))))))

(defun goblins--preset-display-mode (run member)
  "How RUN shows MEMBER's terminal: nil for none, `hidden', `display' with
the launch's display function, or `workspace'."
  (let ((focus (eql (goblins--preset-run-index run) (goblins--preset-run-focus run))))
    (cond ((plist-get member :detached) nil)
          ((memq (goblins--preset-run-show run) '(nil all)) 'display)
          ((not focus) 'hidden)
          (t (pcase (goblins--preset-run-show run)
               ('one 'display)
               ('workspace 'workspace)
               (_ 'hidden))))))

(declare-function goblins--sidebar-show "goblins-workspace" (source))

(defun goblins--preset-show-in-workspace (status session)
  "Show SESSION of STATUS's daemon in the Goblins workspace, opening it if
needed.  An open workspace's sidebar is sourced from STATUS's daemon, and
shown if hidden, so the raid's hidden members are reachable from it."
  (require 'goblins-workspace)
  (when (goblins--in-workspace-p) (goblins--sidebar-show status))
  (goblins-show-in-workspace status session))

(defun goblins--preset-open-terminal (run session launch mode)
  "Attach a terminal to SESSION, started by RUN, as MODE says, and return it.
For the focus member, remember the terminal and how it was displayed."
  (let* ((status (goblins--preset-run-status run))
         (display (pcase mode
                    ('display (or (goblins--preset-run-display run)
                                  #'goblins--display-new-agent))
                    ('workspace (lambda (_buffer)
                                  (goblins--preset-show-in-workspace status session)))))
         (terminal (with-current-buffer status
                     (goblins--open-agent launch session (plist-get launch :agent_name)
                                             (file-name-as-directory
                                              (goblins--preset-run-directory run))
                                             (and (eq mode 'display) display)
                                             (not (eq mode 'display))))))
    ;; Shown once registered, so the workspace finds it.
    (when (eq mode 'workspace)
      (condition-case err
          (funcall display terminal)
        (error (kill-buffer terminal)
               (signal (car err) (cdr err)))))
    (when (eql (goblins--preset-run-index run) (goblins--preset-run-focus run))
      (setf (goblins--preset-run-focus-terminal run) terminal
            (goblins--preset-run-focus-display run) display
            (goblins--preset-run-focus-session run) (cons session (plist-get launch :agent_name))))
    terminal))

(defun goblins--preset-show-focus (run)
  "Once every member of RUN runs, select the focus member's terminal and make
it the selected goblin.  A terminal no longer shown is first shown again
with the function that displayed it; one still shown keeps its windows, so
the workspace layout opened beside it stays.  A terminal that ended is left
alone."
  (let ((terminal (goblins--preset-run-focus-terminal run))
        (display (goblins--preset-run-focus-display run)))
    (when (and terminal display (goblins--terminal-live-p terminal))
      (condition-case err
          (progn
            (unless (get-buffer-window terminal t) (funcall display terminal))
            (when-let* ((window (get-buffer-window terminal t)))
              (select-window window)
              (goblins--note-selected
               (cons (buffer-local-value 'goblins--directory (goblins--preset-run-status run))
                     (car (goblins--preset-run-focus-session run))))))
        (error (goblins--preset-say run "showing %s failed: %s"
                                    (goblins--safe (cdr (goblins--preset-run-focus-session run)))
                                    (error-message-string err)))))))

(defun goblins--preset-launch-member (run member)
  "Start MEMBER of RUN and follow it in the state subscription."
  (let* ((settings (goblins--preset-settings run member))
         (mode (goblins--preset-display-mode run member))
         (configs (goblins--preset-run-configs run))
         (directory (goblins--preset-run-directory run))
         (dev-shell (goblins--dev-shell-parameter
                     directory
                     (nth (goblins--preset-run-index run) (goblins--preset-run-dev-shells run))
                     (lambda (flake)
                       (goblins--preset-say run "%s: no flake.nix in %s; launching without a dev shell"
                                            (goblins--preset-member-label run member) flake))))
         (raid (goblins--preset-run-raid run))
         (status (goblins--preset-run-status run))
         (launch (goblins--start-session
                  status
                  (append (goblins--launch-parameters
                           (plist-get member :configuration) (plist-get configs :configuration)
                           (file-local-name directory) dev-shell settings)
                          (and raid (list :raid raid))
                          (and (plist-get settings :detached) (list :detached t)))))
         (session (plist-get launch :session))
         (terminal
          (when mode
            (condition-case err
                (goblins--preset-open-terminal run session launch mode)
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
             (_ (goblins--preset-running run member record terminal
                                         (eq mode 'hidden))
                t))))))))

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

(defun goblins--preset-running (run member record terminal hidden)
  "Continue RUN once MEMBER's RECORD is no longer starting; TERMINAL is its
terminal buffer, nil when detached, and HIDDEN whether it was attached hidden."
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
      (when hidden
        (push (goblins--safe (plist-get record :agent_name)) (goblins--preset-run-hidden run)))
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
as for `goblins-run'; a raid displays with it the terminals its :show `one'
or `all' displays."
  (interactive (list current-prefix-arg))
  (goblins--status-needs-server)
  (when (string-prefix-p "/goblins:" default-directory)
    (user-error "This buffer is inside a goblin; launch from a directory outside it"))
  (let* ((projectless (derived-mode-p 'goblins-status-mode))
         (daemon (goblins--resolve-directory))
         (directory (goblins--launch-directory))
         ;; Read at once, so Emacs asks at most once about unsafe values.
         (values (unless projectless
                   (goblins--project-values directory
                                            '(goblins-project-launch-preset
                                              goblins-project-launch-presets
                                              goblins-project-scope
                                              goblins-project-dev-shell))))
         (project (lambda (variable) (alist-get variable values)))
         (preset (funcall project 'goblins-project-launch-preset))
         (project-dev-shell (goblins--project-dev-shell
                             (funcall project 'goblins-project-dev-shell)))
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
    (goblins--check-launch-directory daemon directory)
    (let ((run (goblins--preset-run-create
                :name name :status (goblins--connect daemon)
                :configs (goblins--configurations daemon)
                :directory directory
                :project-scope (funcall project 'goblins-project-scope)
                :raid (car plan) :members (cadr plan) :index 0 :display display
                :show (nth 2 plan) :focus (nth 3 plan))))
      ;; Every member is checked before the first one starts, and before the
      ;; raid name is asked for.
      (dolist (member (cadr plan))
        (goblins--preset-settings run member)
        (unless (or (plist-get member :detached)
                    (equal (goblins--configuration-field
                            (goblins--preset-run-configs run) :protocols
                            (plist-get member :configuration)) "acp"))
          (goblins--require-ghostel)))
      (setf (goblins--preset-run-dev-shells run)
            (goblins--preset-dev-shells directory (cadr plan)
                                        (goblins--preset-run-configs run) project-dev-shell))
      (when (eq (car plan) 'ask)
        (setf (goblins--preset-run-raid run) (goblins--read-raid-name name)))
      (goblins--preset-begin run)
      run)))

(provide 'goblins-presets)
;;; goblins-presets.el ends here
