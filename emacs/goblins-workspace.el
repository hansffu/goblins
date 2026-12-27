;;; goblins-workspace.el --- Sidebar workspace for Goblins -*- lexical-binding: t; -*-

;; Version: 0.1.0
;; Package-Requires: ((emacs "28.1") (magit-section "4.0.0") (transient "0.4.0"))
;; Keywords: tools, processes

;;; Commentary:
;; M-x goblins-workspace shows a sidebar listing every goblin, grouped by
;; raid and then by project directory, beside a main window holding the last
;; used goblin terminal (or the Goblins status buffer).
;;
;; Window management is deliberately pluggable: set
;; `goblins-workspace-switch-or-create-function' to e.g.
;; `tabspaces-switch-or-create-workspace' to use your own workspace package.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'goblins)
(require 'goblins-views)
(require 'goblins-raids)
(require 'goblins-messages)
(require 'goblins-questions)
(require 'project)
(require 'hl-line)
(require 'transient)

(declare-function evil-set-initial-state "evil-core" (mode state))
(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))
(declare-function evil-make-intercept-map "evil-core" (keymap &optional state aux))
(declare-function goblins-switch "goblins-completion" (&optional directory))
(declare-function goblins-shell "goblins-tramp" (&optional session display source))
(declare-function goblins-eshell "goblins-tramp" (&optional session display source))
(declare-function goblins-dired "goblins-tramp" (&optional session display source))
(declare-function goblins-find-file "goblins-tramp" (&optional session source))
(declare-function goblins-terminal-attach "goblins-tramp"
                  (&optional terminal session display source))
(defvar ghostel-identity)

(defcustom goblins-workspace-name "*goblins*"
  "Name passed to `goblins-workspace-switch-or-create-function'."
  :type 'string :group 'goblins)

(defcustom goblins-sidebar-width 34
  "Width of the Goblins sidebar in columns, until you resize it.
A sidebar you resize keeps its width while this Emacs runs."
  :type 'integer :group 'goblins)

(defvar goblins--sidebar-resized-width nil
  "The width the sidebar was last resized to, which the next sidebar opens at.")
(defvar goblins--sidebar-layout-width nil
  "The width the sidebar's text is being laid out for, bound while rendering.")
(defvar-local goblins--sidebar-rendered-width nil
  "The width this sidebar's text was last laid out for.")

(defun goblins--sidebar-width ()
  "The columns the sidebar's text is laid out for: its window's while it shows,
else the width the next sidebar opens at."
  (or goblins--sidebar-layout-width goblins--sidebar-resized-width goblins-sidebar-width))

(defcustom goblins-workspace-switch-or-create-function #'goblins-workspace-default-switch
  "Function called with the workspace name to switch to or create a workspace.
`goblins-workspace' then builds the sidebar layout if it is not yet there.
The default saves the window configuration and clears the frame.  Point it at
your workspace package instead, for example
`tabspaces-switch-or-create-workspace'."
  :type 'function :group 'goblins)

(defcustom goblins-workspace-quit-function #'goblins-workspace-default-quit
  "Function called with no arguments to leave the workspace.
The default closes the sidebar and restores the configuration saved by
`goblins-workspace-default-switch'.  Set this to close your workspace instead."
  :type 'function :group 'goblins)

(defface goblins-sidebar-header '((t :inherit goblins-heading))
  "Raid headings in the sidebar, and their fold arrows." :group 'goblins)
(defface goblins-sidebar-project
  '((((class color) (background dark)) :foreground "#4db5bd" :weight bold)
    (((class color) (background light)) :foreground "#0e7c86" :weight bold)
    (t :weight bold))
  "The project name on a directory heading in the sidebar." :group 'goblins)
(defface goblins-sidebar-configuration '((t :inherit goblins-dim))
  "An unfolded goblin's configuration, such as goblins-claude." :group 'goblins)
(defface goblins-sidebar-directory '((t :inherit shadow :weight bold))
  "A directory heading in the sidebar that belongs to no project." :group 'goblins)

(defcustom goblins-sidebar-raid-icon
  '(:svg "swords.svg" :color goblins-sidebar-header :text "⚔")
  "The icon before a raid's name in the sidebar, a plist like the entries of
`goblins-agent-icons'."
  :type '(plist :options ((:svg file) (:color (choice color face)) (:text string)))
  :group 'goblins)
(defcustom goblins-sidebar-host-command-icon
  '(:svg "shield-alert.svg" :color error :text "⚠")
  "The icon before a running host command in the sidebar, a plist like the
entries of `goblins-agent-icons'.  A host command runs with your rights, so
the default is a red warning shield."
  :type '(plist :options ((:svg file) (:color (choice color face)) (:text string)))
  :group 'goblins)
(defcustom goblins-sidebar-terminal-icon
  '(:svg "terminal.svg" :color shadow :text "›")
  "The icon before a terminal in the sidebar, a plist like the entries of
`goblins-agent-icons'.  The terminals you create are drawn in :color; those
its agent created wear the colour of its goblin's icon in `goblins-agent-icons'."
  :type '(plist :options ((:svg file) (:color (choice color face)) (:text string)))
  :group 'goblins)
(defcustom goblins-sidebar-external-agent-icon
  '(:svg "bot.svg" :color shadow :text "»")
  "The icon before an external agent in the sidebar, a plist like the entries
of `goblins-agent-icons'.  A buffer sets its own with
`goblins-external-agent-icon'."
  :type '(plist :options ((:svg file) (:color (choice color face)) (:text string)))
  :group 'goblins)
(defcustom goblins-sidebar-port-icon
  '(:svg "ethernet-port.svg" :color goblins-dim :text "↦")
  "The icon before a forward in an unfolded goblin's block in the sidebar, a
plist like the entries of `goblins-agent-icons'."
  :type '(plist :options ((:svg file) (:color (choice color face)) (:text string)))
  :group 'goblins)
(defcustom goblins-sidebar-port-lines 4
  "The most forwards an unfolded goblin lists in the sidebar.  When it has
more, the last line counts the rest and opens its network's ports."
  :type 'integer :group 'goblins)
(defface goblins-sidebar-daemon '((t :inherit font-lock-constant-face :weight bold))
  "A daemon's heading in a sidebar that lists several." :group 'goblins)
(defface goblins-sidebar-selected '((t :inherit region :extend t))
  "The sidebar line at point, which the sidebar's keys act on." :group 'goblins)
(defface goblins-sidebar-active '((t))
  "The goblin block or shell whose terminal is shown in the main window.
Plain by default, so the bar alone marks it; give it a background to tint it."
  :group 'goblins)
(defface goblins-sidebar-bar-shown '((t :inherit font-lock-keyword-face))
  "The bar of a goblin or shell shown in a window beside the sidebar.
A bar's colour is its face's foreground." :group 'goblins)
(defface goblins-sidebar-bar-attached '((t :inherit shadow))
  "The bar of a goblin whose terminal buffer exists here but is not shown."
  :group 'goblins)
(defface goblins-sidebar-permission '((t :inherit error :weight bold))
  "A goblin's pending permission requests, and the counts of them." :group 'goblins)

(defvar-local goblins--sidebar-source nil
  "The status buffer of this sidebar's own daemon, which it lists first.
The other daemons it lists are those of `goblins-endpoints'.")

(defcustom goblins-sidebar-show-finished nil
  "Whether the sidebar lists stopped and failed goblins.
The status buffer always lists them."
  :type 'boolean :group 'goblins)

(defcustom goblins-sidebar-line-spacing 0.25
  "Extra space around each sidebar line, as a fraction of the line height.
Half goes above the line and half below it.  Nil adds none."
  :type '(choice (const :tag "None" nil) float) :group 'goblins)

(defcustom goblins-sidebar-initial-view 'contents
  "How much the sidebar shows when it opens, as \\[goblins-sidebar-cycle] cycles it.
`overview' shows only the raid and directory headings, `contents' every
goblin on its name line, and `all' every goblin with its details."
  :type '(choice (const :tag "Headings only" overview)
                 (const :tag "Goblins folded" contents)
                 (const :tag "Everything unfolded" all))
  :group 'goblins)

(defvar goblins--sidebar-projects (make-hash-table :test #'equal)
  "Directory to its project as (NAME . ROOT), or nil, as last looked up.")

(defvar-local goblins--sidebar-view nil
  "The sidebar's view, one of `goblins-sidebar-initial-view''s values.")
(defvar-local goblins--sidebar-toggled nil
  "Keys of groups and goblins folded otherwise than the view folds them.
A group's key is its `goblins-group' value, a goblin's (goblin ID).")

(defun goblins--sidebar-reset-folds ()
  "Start this sidebar over from `goblins-sidebar-initial-view'.
Projects are looked up again, too."
  (setq goblins--sidebar-view goblins-sidebar-initial-view
        goblins--sidebar-toggled nil)
  (clrhash goblins--sidebar-projects))

(defun goblins--sidebar-project (dir)
  "The project of the local directory DIR as (NAME . ROOT), or nil.
A remote, missing or projectless directory, or a failing project backend,
gives nil."
  (when (and (stringp dir) (not (string-empty-p dir)) (not (file-remote-p dir)))
    (let ((known (gethash dir goblins--sidebar-projects 'unknown)))
      (if (not (eq known 'unknown))
          known
        (puthash dir
                 (condition-case nil
                     (when-let* (((file-directory-p dir))
                                 (project (project-current nil dir))
                                 (root (directory-file-name
                                        (expand-file-name (project-root project)))))
                       (cons (if (fboundp 'project-name)
                                 (project-name project)
                               (file-name-nondirectory root))
                             root))
                   (error nil))
                 goblins--sidebar-projects)))))

(defun goblins--sidebar-folds ()
  "This sidebar's fold state, for `goblins--sidebar-text'."
  (cons (or goblins--sidebar-view goblins-sidebar-initial-view) goblins--sidebar-toggled))

(defun goblins--sidebar-folded-p (key folds)
  "Whether the group or goblin KEY is folded in FOLDS, a (VIEW . TOGGLED)
pair; nil FOLDS unfolds everything."
  (and folds
       (not (eq (not (member key (cdr folds)))
                (not (pcase (car folds)
                       ;; A view folds what is inside a daemon, never the daemon.
                       ((guard (eq (car key) 'daemon)) nil)
                       ('overview t)
                       ('contents (eq (car key) 'goblin))
                       (_ nil)))))))

(defun goblins--sidebar-toggle (key)
  "Fold KEY if it is unfolded in this sidebar, else unfold it."
  (setq goblins--sidebar-toggled
        (if (member key goblins--sidebar-toggled)
            (remove key goblins--sidebar-toggled)
          (cons key goblins--sidebar-toggled))))
(defvar-local goblins--sidebar-active-overlays nil)

;;;; External agents

(defvar-local goblins-external-agent-name nil
  "The name the sidebar gives this external agent; nil means the buffer's name.")
(defvar-local goblins-external-agent-icon nil
  "The icon the sidebar gives this external agent, a plist like the entries of
`goblins-agent-icons'; nil means `goblins-sidebar-external-agent-icon'.")
(defvar-local goblins--external-agent-process nil
  "This external agent's process as last seen live, so its exit shows.")

(define-minor-mode goblins-external-agent-mode
  "List this buffer in the Goblins sidebar as an external agent.
An external agent is any buffer, such as an agent running outside Goblins.
The sidebar lists it under its `default-directory', beside the goblins
there, and \\[goblins-sidebar-dwim] on it shows it in the agent window with
the windows you keep beside it, as for a goblin.  Nothing else of Goblins
applies to it.  `goblins-external-agent-name' and `goblins-external-agent-icon'
change how the sidebar shows it."
  :lighter nil
  (if goblins-external-agent-mode
      (progn (add-hook 'kill-buffer-hook #'goblins--external-agent-killed nil t)
             (goblins--external-agent-watch (current-buffer)))
    (remove-hook 'kill-buffer-hook #'goblins--external-agent-killed t)
    (goblins--external-agent-forget (current-buffer)))
  (goblins--sidebar-render-all))

(defun goblins--external-agent-killed ()
  (goblins-external-agent-mode -1))

(defun goblins--external-agent-forget (buffer)
  "Forget BUFFER as the selected agent and its saved windows."
  (let ((key (cons 'external buffer)))
    (remhash key goblins--layouts)
    (when (equal goblins--last-goblin key) (setq goblins--last-goblin nil))
    (when (equal goblins--previous-goblin key) (setq goblins--previous-goblin nil))))

(defun goblins--external-agent-p (buffer)
  "Whether BUFFER is a live external agent."
  (and (buffer-live-p buffer) (buffer-local-value 'goblins-external-agent-mode buffer)))

(defun goblins--external-agent-label (buffer)
  (or (buffer-local-value 'goblins-external-agent-name buffer) (buffer-name buffer)))

(defun goblins--external-agent-watch (buffer)
  "Remember BUFFER's live process, and redraw the sidebars when it exits.
The process keeps its own sentinel; the redraw runs after it."
  (let ((process (get-buffer-process buffer)))
    (when (and (process-live-p process)
               (not (eq process (buffer-local-value 'goblins--external-agent-process buffer))))
      (with-current-buffer buffer (setq goblins--external-agent-process process))
      (add-function :after (process-sentinel process) #'goblins--external-agent-sentinel))))

(defun goblins--external-agent-sentinel (_process _event)
  (goblins--sidebar-render-all))

(defun goblins--external-agent-exited-p (buffer)
  "Whether the process BUFFER had has exited."
  (goblins--external-agent-watch buffer)
  (let ((process (buffer-local-value 'goblins--external-agent-process buffer)))
    (and process (not (process-live-p process)))))

(defun goblins--external-agents ()
  "The external agents, by name."
  (sort (cl-remove-if-not #'goblins--external-agent-p (buffer-list))
        (lambda (a b) (string< (goblins--external-agent-label a)
                               (goblins--external-agent-label b)))))

(defun goblins--external-agent-directory (buffer)
  "The directory BUFFER is grouped under, without a trailing slash."
  (directory-file-name (expand-file-name (buffer-local-value 'default-directory buffer))))

;;;; Data

(defun goblins--sidebar-group-worktree (dir sessions)
  "The worktree (REPOSITORY . NAME) that SESSIONS share as directory DIR, or nil.
REPOSITORY is the name of the folder that holds it, the main checkout's
basename."
  (when-let* ((worktree (cl-some (lambda (session)
                                   (let ((w (and (not (bufferp session))
                                                 (goblins--session-worktree session))))
                                     (and w (equal (directory-file-name (plist-get w :path)) dir) w)))
                                 sessions)))
    (cons (file-name-nondirectory
           (directory-file-name (file-name-directory (directory-file-name dir))))
          (plist-get worktree :label))))

(defun goblins--sidebar-raid-prompts (raid-id permissions)
  "Count pending PERMISSIONS prompts for the paused raid RAID-ID whose
former owner is no longer one of its members."
  (cl-count-if (lambda (r) (and (equal (plist-get r :kind) "raid-owner")
                                (equal (plist-get r :state) "pending")
                                (equal (plist-get (plist-get r :preview) :raid) raid-id)
                                (not (cl-find (plist-get r :session)
                                              (append (plist-get (plist-get r :preview) :members) nil)
                                              :key (lambda (m) (plist-get m :id))
                                              :test #'equal))))
               permissions))

(defun goblins--sidebar-pending (session-id permissions)
  "Count pending PERMISSIONS requests of SESSION-ID."
  (cl-count-if (lambda (r) (and (equal (plist-get r :session) session-id)
                                (equal (plist-get r :state) "pending")))
               permissions))

;;;; Rendering

(defun goblins--sidebar-shells (source)
  "Hash of session ID to the open shells of SOURCE's daemon, by number."
  (let ((shells (make-hash-table :test #'equal))
        (directory (buffer-local-value 'goblins--directory source)))
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (when (and goblins--shell-number (equal goblins--directory directory))
          (push buffer (gethash (alist-get 'session (bound-and-true-p ghostel-identity)) shells)))))
    (maphash (lambda (id buffers)
               (puthash id (sort buffers (lambda (a b)
                                           (< (buffer-local-value 'goblins--shell-number a)
                                              (buffer-local-value 'goblins--shell-number b))))
                        shells))
             shells)
    shells))

(defun goblins--sidebar-key-at (pos)
  "Return the identity of the line at POS, for restoring point."
  (save-excursion
    (goto-char pos)
    (let ((p (line-beginning-position)))
      (or (and (get-text-property p 'goblins-terminal)
               (cons 'terminal (get-text-property p 'goblins-terminal)))
          (and (get-text-property p 'goblins-session-terminal)
               (cons 'session-terminal (get-text-property p 'goblins-session-terminal)))
          (and (get-text-property p 'goblins-host-job)
               (cons 'host-job (get-text-property p 'goblins-host-job)))
          (and (get-text-property p 'goblins-port)
               (cons 'port (get-text-property p 'goblins-port)))
          (and (get-text-property p 'goblins-external)
               (cons 'external (get-text-property p 'goblins-external)))
          (and (get-text-property p 'goblins-id)
               (cons 'id (get-text-property p 'goblins-id)))
          (and (get-text-property p 'goblins-detail)
               (cons 'id (get-text-property p 'goblins-detail)))
          (and (get-text-property p 'goblins-group)
               (cons 'group (get-text-property p 'goblins-group)))))))

(defun goblins--sidebar-keys-at (pos)
  "The identity of the line at POS, then those of its goblin and of the groups
holding it, for restoring point when a fold hides the line."
  (let* ((p (save-excursion (goto-char pos) (line-beginning-position)))
         (owner (get-text-property p 'goblins-parent))
         (group (or (get-text-property p 'goblins-in-group)
                    (get-text-property p 'goblins-group)))
         (daemon (get-text-property p 'goblins-daemon)))
    (delete-dups
     (delq nil (list (goblins--sidebar-key-at pos)
                     (and owner (cons 'id owner))
                     (and group (cons 'group group))
                     (and (eq (car-safe group) 'dir) (cadr group)
                          (cons 'group (append (list 'raid (cadr group))
                                               (nthcdr 3 group))))
                     (and daemon
                          (cons 'group (list 'daemon (goblins--sidebar-daemon-tag daemon)))))))))

(defun goblins--sidebar-find (key)
  "Return the start of the line identified by KEY, or nil."
  (when key
    (let ((prop (pcase (car key)
                  ('id 'goblins-id) ('terminal 'goblins-terminal)
                  ('session-terminal 'goblins-session-terminal)
                  ('host-job 'goblins-host-job) ('port 'goblins-port)
                  ('external 'goblins-external)
                  (_ 'goblins-group)))
          (pos (point-min)) found)
      (while (and (not found) (setq pos (next-single-property-change pos prop)))
        (when (equal (get-text-property pos prop) (cdr key))
          (setq found pos)))
      (or found
          (and (equal (get-text-property (point-min) prop) (cdr key))
               (point-min))))))

(defun goblins--sidebar-badge (pending)
  (if (> pending 0) (propertize (format " !%d" pending) 'face 'goblins-sidebar-permission) ""))

(defun goblins--sidebar-room (indent pending)
  "The columns of the sidebar left for a heading's label at INDENT with a
PENDING badge."
  (- (goblins--sidebar-width) 1 indent 2 (string-width (goblins--sidebar-badge (or pending 0)))))

(defun goblins--sidebar-directory-label (dir &optional room worktree)
  "The label of DIR's heading: its project's name and its path,
\"goblins (~/code/goblins)\", or its path when it belongs to no project.
The path is cut to fit ROOM columns; without ROOM, a project shows only its
name.  For a WORKTREE, (REPOSITORY . NAME), the name is \"goblins ⎇ fix-login\"."
  (let* ((project (if worktree
                      (cons (format "%s ⎇ %s" (goblins--safe (car worktree))
                                    (goblins--safe (cdr worktree)))
                            dir)
                    ;; DIR is a path on the daemon's machine.
                    (goblins--sidebar-project (goblins--host-file goblins--directory dir))))
         (path (if (string-empty-p dir) "unknown"
                 (abbreviate-file-name (file-name-as-directory dir))))
         (cut (lambda (text room)
                (if room (truncate-string-to-width text (max room 1) nil nil "…") text))))
    (propertize
     (if (not project)
         (propertize (funcall cut (goblins--safe path) room) 'face 'goblins-sidebar-directory)
       (let ((name (goblins--safe (car project))))
         (concat (propertize name 'face 'goblins-sidebar-project)
                 (if room
                     (propertize (format " (%s)" (funcall cut (goblins--safe (directory-file-name path))
                                                          (- room (string-width name) 3)))
                                 'face 'goblins-dim)
                   ""))))
     'help-echo (if (string-empty-p dir) "Directory unknown" dir))))

(defun goblins--sidebar-raid-label (name paused dir &optional worktree room)
  "The label of raid NAME's heading: the raid icon and its name, \"· paused\"
while PAUSED, and with DIR, the one directory of its goblins, that
directory's project, or the WORKTREE (REPOSITORY . NAME) it is.
Return (LABEL . CONTINUED): when the label with DIR is wider than ROOM, DIR
moves to CONTINUED, the heading's second line, cut to fit beneath it."
  (let* ((icon (goblins--icon goblins-sidebar-raid-icon))
         (raid (concat icon " "
                       (propertize (goblins--safe name) 'face 'goblins-sidebar-header)
                       (if paused (propertize " · paused" 'face 'goblins-sidebar-header) "")))
         (place (and dir (goblins--sidebar-directory-label dir nil worktree)))
         (merged (and place (concat raid (propertize " · " 'face 'goblins-dim) place))))
    (cond ((not place) (cons raid nil))
          ((or (not room) (<= (string-width merged) room)) (cons merged nil))
          ;; The second line starts under the raid's name.
          (t (cons raid
                   (concat (goblins--sidebar-blank (concat icon " "))
                           (truncate-string-to-width
                            place (max 1 (- room (string-width icon) 1)) nil nil "…")))))))

(defun goblins--sidebar-blank (text)
  "A blank as wide as TEXT shows: in a GUI a fold arrow or an icon may be
wider or narrower than its columns.  It is no space character, so it never
counts as indentation, where the bars are drawn."
  (propertize "\u200b" 'display
              (if (and (display-graphic-p) (fboundp 'string-pixel-width))
                  `(space :width (,(string-pixel-width text)))
                `(space :width ,(string-width text)))))

(defun goblins--sidebar-insert-group (key indent label folds &optional properties pending
                                          continued)
  "Insert the heading of group KEY with LABEL, text PROPERTIES and a PENDING
badge, and CONTINUED, if any, on a second line of the heading, under LABEL.
A blank line parts it from the goblins above.  Return non-nil unless KEY is
folded in FOLDS."
  (let* ((folded (goblins--sidebar-folded-p key folds))
         (text (concat
                (propertize (concat (make-string indent ?\s) (if folded "▸ " "▾ "))
                            'face 'goblins-sidebar-header)
                label
                (goblins--sidebar-badge (or pending 0))
                "\n"
                (when continued
                  (propertize (concat (goblins--sidebar-blank
                                       (propertize (concat (make-string indent ?\s)
                                                           (if folded "▸ " "▾ "))
                                                   'face 'goblins-sidebar-header))
                                      continued "\n")
                              'goblins-continued t)))))
    (add-text-properties 0 (length text) (list 'goblins-group key) text)
    (add-text-properties 0 (length text) properties text)
    (unless (or (bobp) (get-text-property (line-beginning-position 0) 'goblins-group))
      (insert "\n"))
    (insert text)
    (not folded)))

(defun goblins--sidebar-insert-detail (depth id group-key text &optional lead)
  "Insert TEXT as a line of goblin ID's block at DEPTH, after LEAD, a blank
that puts it under the goblin's name.  Movement passes it by."
  (let ((start (point)))
    (insert (make-string (* 2 depth) ?\s) (or lead "") text "\n")
    (add-text-properties start (point) (list 'goblins-detail id 'goblins-parent id
                                             'goblins-in-group group-key))))

(defun goblins--sidebar-insert-shell (shell depth id group-key)
  "Insert the line of SHELL, a terminal inside goblin ID, at DEPTH."
  (let ((start (point))
        (name (let ((number (buffer-local-value 'goblins--shell-number shell)))
                (format "shell%s" (if (> number 1) (format " %d" number) "")))))
    (insert (make-string (* 2 depth) ?\s)
            (if (process-live-p (goblins--terminal-process shell))
                (concat "› " name)
              (propertize (concat "› " name " · exited") 'face 'goblins-dim))
            "\n")
    (add-text-properties start (point) (list 'goblins-terminal shell 'goblins-parent id
                                             'goblins-in-group group-key))))

(defun goblins--sidebar-terminal-icon (session record)
  "The icon of RECORD, a terminal of SESSION: `goblins-sidebar-terminal-icon', in
the colour of its goblin's icon when the goblin's agent created it."
  (goblins--icon
   (if (equal (plist-get record :origin) "agent")
       (let ((agent (cdr (or (assoc (goblins--session-integration session) goblins-agent-icons)
                             (assq t goblins-agent-icons)))))
         (plist-put (copy-sequence goblins-sidebar-terminal-icon) :color (plist-get agent :color)))
     goblins-sidebar-terminal-icon)))

(defun goblins--sidebar-insert-terminal (session record depth group-key)
  "Insert the line of RECORD, a terminal of SESSION, at DEPTH: its icon and label."
  (let* ((start (point))
         (id (plist-get session :id))
         ;; The icon takes up to two columns, then a space either side.
         (room (max 1 (- (goblins--sidebar-width) 1 (* 2 depth) 2 1 1)))
         (label (truncate-string-to-width (goblins--terminal-label record) room nil nil "…")))
    (insert (make-string (* 2 depth) ?\s)
            (goblins--sidebar-terminal-icon session record) " " label "\n")
    (add-text-properties start (point)
                         (list 'goblins-session-terminal (cons id (plist-get record :id))
                               'goblins-parent id 'goblins-in-group group-key))))

(defun goblins--sidebar-insert-external (buffer depth group-key)
  "Insert the line of BUFFER, an external agent, at DEPTH: its icon and name,
dimmed once its process has exited."
  (let* ((start (point))
         ;; The icon takes up to two columns, then a space either side.
         (room (max 1 (- (goblins--sidebar-width) 1 (* 2 depth) 2 1 1)))
         (exited (goblins--external-agent-exited-p buffer))
         (label (truncate-string-to-width
                 (concat (goblins--safe (goblins--external-agent-label buffer))
                         (if exited " · exited" ""))
                 room nil nil "…")))
    (insert (make-string (* 2 depth) ?\s)
            (goblins--icon (or (buffer-local-value 'goblins-external-agent-icon buffer)
                               goblins-sidebar-external-agent-icon))
            " " (if exited (propertize label 'face 'goblins-dim) label) "\n")
    (add-text-properties start (point) (list 'goblins-external buffer
                                             'goblins-in-group group-key))))

(defvar goblins--sidebar-snapshot nil
  "The snapshot of the daemon whose goblins are being drawn, bound while drawing.")

(defun goblins--sidebar-forwards (session)
  "The forwards and reverses in SESSION's network: its own, then its
scope's, each by host port."
  (append (goblins--session-forwards session)
          (goblins--scope-forwards goblins--sidebar-snapshot (plist-get session :scope))))

(defun goblins--sidebar-port-line (depth lead text tag)
  "A port line at DEPTH under the goblin's name, after LEAD: the port icon and
TEXT, and TAG dimmed at the right edge.  The tag is left out before TEXT is
cut to fit."
  (let* ((icon (goblins--icon goblins-sidebar-port-icon))
         ;; The icon takes up to two columns, then a space either side; the
         ;; tag ends a column short of the edge.
         (room (- (goblins--sidebar-width) 1 (* 2 depth) (string-width lead) 2 1 1))
         (tag (and tag (<= (+ (string-width text) 1 (string-width tag)) room) tag)))
    (concat (make-string (* 2 depth) ?\s) lead icon " "
            (truncate-string-to-width text (max 1 room) nil nil "…")
            (if tag
                (concat (propertize " " 'display `(space :align-to (- right ,(1+ (string-width tag)))))
                        (propertize tag 'face 'goblins-dim))
              "")
            "\n")))

(defun goblins--sidebar-insert-ports (session depth group-key lead)
  "Insert a line for each forward that reaches SESSION, at DEPTH under its
name after LEAD; past `goblins-sidebar-port-lines', a line that counts the rest."
  (let* ((id (plist-get session :id))
         (forwards (goblins--sidebar-forwards session))
         (limit (max 1 goblins-sidebar-port-lines))
         (shown (if (> (length forwards) limit) (seq-take forwards (1- limit)) forwards)))
    (dolist (m shown)
      (let ((start (point)))
        (insert (goblins--sidebar-port-line depth lead (goblins--port-label m) (goblins--port-tag m)))
        (add-text-properties start (point)
                             ;; Two reverses may share a host port, never a goblin port.
                             (list 'goblins-port (if (goblins--port-reverse-p m)
                                                     (list id 'reverse (plist-get m :goblin_port))
                                                   (list id (plist-get m :host_address)
                                                         (plist-get m :host_port)))
                                   'goblins-port-mapping m
                                   'goblins-parent id 'goblins-in-group group-key))))
    (when (< (length shown) (length forwards))
      (let ((start (point)))
        (insert (goblins--sidebar-port-line
                 depth lead
                 (propertize (format "+ %d more ports" (- (length forwards) (length shown)))
                             'face 'goblins-dim)
                 nil))
        (add-text-properties start (point)
                             (list 'goblins-port (list id 'more)
                                   'goblins-parent id 'goblins-in-group group-key))))))

(defun goblins--sidebar-running-jobs (session-id permissions)
  "SESSION-ID's running host commands among PERMISSIONS, oldest first."
  (sort (cl-remove-if-not (lambda (r) (and (equal (plist-get r :kind) "host-command")
                                           (equal (plist-get r :state) "running")
                                           (equal (plist-get r :session) session-id)))
                          permissions)
        (lambda (a b) (< (or (plist-get a :started_at) 0) (or (plist-get b :started_at) 0)))))

(defun goblins--sidebar-insert-host-job (request depth id group-key)
  "Insert the line of REQUEST, a running host command of goblin ID, at DEPTH:
its icon, its name, and how long it has run at the right edge."
  (let* ((start (point))
         (age (or (goblins--host-duration (plist-get request :started_at)) ""))
         ;; The icon takes up to two columns, then a space either side.
         (room (max 1 (- (goblins--sidebar-width) 1 (* 2 depth) 2 1 1 (string-width age))))
         (name (truncate-string-to-width
                (goblins--safe (or (plist-get request :name) "host command"))
                room nil nil "…")))
    (insert (make-string (* 2 depth) ?\s)
            (goblins--icon goblins-sidebar-host-command-icon) " " name
            (propertize " " 'display `(space :align-to (- right ,(1+ (string-width age)))))
            (propertize age 'face 'goblins-dim)
            "\n")
    (add-text-properties start (point) (list 'goblins-host-job (plist-get request :id)
                                             'goblins-parent id
                                             'goblins-in-group group-key))))

(defun goblins--sidebar-permission-line (request)
  "REQUEST as \"! jq (package)\", or \"! docker\" when its package names its kind.
A paused raid's prompt reads \"! raid crew paused\", and a host command
\"! docker-tests (host command)\", by its name instead of its whole command."
  (let ((package (goblins--safe (plist-get request :package)))
        (kind (goblins--safe (or (plist-get request :kind) "package"))))
    (propertize (cond ((equal kind "raid-owner") (format "! raid %s paused" package))
                      ((and (equal kind "host-command") (plist-get request :name))
                       (format "! %s (host command)" (goblins--safe (plist-get request :name))))
                      ((equal package kind) (concat "! " package))
                      (t (format "! %s (%s)" package kind)))
                'face 'goblins-sidebar-permission)))

(defun goblins--sidebar-inbox-line (session)
  "SESSION's queued messages, like \"✉ 2 messages\", or nil."
  (let ((count (or (plist-get session :inbox) 0)))
    (when (> count 0)
      (propertize (format "✉ %d message%s" count (if (= count 1) "" "s"))
                  'face 'goblins-inbox))))

(defun goblins--sidebar-finished-line (session)
  "SESSION's whole block once it has stopped, like \"✗ old (claude) · exited 1\"."
  (let* ((code (plist-get session :exit_code))
         (failed (or (equal (plist-get session :state) "failed")
                     (and (integerp code) (/= code 0)))))
    (concat (if failed (propertize "✗" 'face 'goblins-state-failed)
              (propertize "○" 'face 'goblins-dim))
            " "
            (propertize (format "%s (%s) · %s"
                                (goblins--safe (plist-get session :agent_name))
                                (goblins--safe (plist-get session :name))
                                (cond ((and (integerp code) (/= code 0)) (format "exited %d" code))
                                      ((integerp code) "exited")
                                      (t (goblins--safe (plist-get session :state)))))
                        'face 'goblins-dim))))

(defun goblins--sidebar-elsewhere (session shells)
  "SESSION's shells and commands not open here, like \"⇄ Tramp connected\", or nil.
SHELLS are its shell buffers the sidebar lists."
  (let ((others (max 0 (- (or (plist-get session :shells) 0)
                          (cl-count-if (lambda (shell)
                                         (process-live-p (goblins--terminal-process shell)))
                                       shells))))
        (execs (or (plist-get session :execs) 0)))
    (when (or (> others 0) (> execs 0))
      (propertize
       (concat "⇄ " (string-join
                     (delq nil (list (and (> others 0)
                                          (format "%d shell%s" others (if (= others 1) "" "s")))
                                     (and (> execs 0) "Tramp connected")))
                     " · "))
       'face 'goblins-dim))))

(defun goblins--sidebar-activity (session)
  "SESSION's activity in short, like \"◐ 4m\", or its state while it is not
running, \"⚠\" when its activity cannot be known for a reason the daemon
gives, or nil while it is otherwise unknown."
  (let ((state (plist-get session :state)))
    (cond
     ((not (equal state "running"))
      (propertize (format "◌ %s" (goblins--safe state)) 'face 'goblins-dim))
     ((goblins--activity-problem session)
      (propertize "⚠" 'face 'goblins-attention
                  'help-echo (goblins--activity-problem session)))
     (t
      (when-let* ((activity (pcase (plist-get session :agent_state)
                              ("working" '("◐" goblins-activity-working))
                              ((or "waiting-input" "waiting-approval")
                               '("◆" goblins-activity-waiting))
                              ("idle" '("○" goblins-activity-idle)))))
        (propertize (concat (car activity)
                            (when-let* ((age (goblins--sidebar-duration
                                              (plist-get session :agent_state_since))))
                              (concat " " age)))
                    'face (cadr activity)))))))

(defun goblins--sidebar-badges (session shells)
  "What a folded goblin shows on the right of its name: \"⇄\" for shells
and commands open elsewhere, \"✉N\" for queued messages, then its
activity.  SHELLS are its shell buffers the sidebar lists.  Nil when empty."
  (let ((parts (delq nil
                     (list (and (goblins--sidebar-elsewhere session shells)
                                (propertize "⇄" 'face 'goblins-dim))
                           (let ((count (or (plist-get session :inbox) 0)))
                             (and (> count 0)
                                  (propertize (format "✉%d" count) 'face 'goblins-inbox)))
                           (goblins--sidebar-activity session)))))
    (and parts (string-join parts " "))))

(defun goblins--sidebar-name-line (session badges &optional depth)
  "SESSION's name line at DEPTH: its agent's icon, its name in its colour and
its role, and BADGES, if any, at the right edge.  Where they do not all fit,
the role is cut with … first, then the name, so the badges keep their place."
  (let* ((role (when-let* ((raid (plist-get session :raid)) ((listp raid))
                           (role (plist-get raid :role)) ((stringp role)))
                 (goblins--safe role)))
         (name (goblins--safe (plist-get session :agent_name)))
         ;; The icon takes up to two columns and a space; the badges end a
         ;; column short of the edge, a space apart from the name.
         (room (max 1 (- (goblins--sidebar-width) (* 2 (or depth 0)) 2 1 1
                         (if badges (1+ (string-width badges)) 0))))
         (role-room (and role (- room (string-width name) 3))))
    (cond ((null role))
          ((>= role-room (string-width role)))
          ((>= role-room 2) (setq role (truncate-string-to-width role role-room nil nil "…")))
          (t (setq role nil)))
    (unless role (setq name (truncate-string-to-width name room nil nil "…")))
    (concat (goblins--agent-icon session) " "
            (propertize name 'face (goblins--goblin-face (plist-get session :id)))
            (if role (propertize (format " (%s)" role) 'face 'goblins-dim) "")
            (if badges
                ;; A column short of the edge, where a terminal shows its
                ;; truncation glyph.
                (concat (propertize " " 'display
                                    `(space :align-to (- right ,(1+ (string-width badges)))))
                        badges)
              ""))))

(defun goblins-sidebar-questions ()
  "Open this goblin's sole pending question or its filtered list."
  (interactive)
  (let* ((source (goblins--sidebar-ensure-source))
         (id (goblins--sidebar-messages-goblin))
         (rows (goblins--questions-for source id)))
    (if (length= rows 1)
        (goblins--question-open source (car rows))
      (goblins--questions-show source id))))

(defun goblins--sidebar-question-badge (questions)
  (when questions
    (propertize (format "?%d" (length questions))
                'face (if (equal (plist-get (car questions) :status) "blocking") 'error 'warning)
                'mouse-face 'highlight 'help-echo "Open conversations (m q)"
                'keymap (let ((map (make-sparse-keymap)))
                          (define-key map [mouse-1]
                                      (lambda (event) (interactive "e")
                                        (mouse-set-point event)
                                        (goblins-sidebar-questions)))
                          map))))

(defun goblins--sidebar-insert-goblin (session depth group-key permissions shells folds source)
  "Insert the block of SESSION's goblin at DEPTH.
Unfolded in FOLDS, the block is the goblin's icon, name and role, then,
under its name, its activity, pending requests, queued messages and what it
has open elsewhere, then its SHELLS.  Folded, the name
line carries that in short on its right, and only the pending requests and
the shells follow it.  Only the name and the shells are stops for movement."
  (let* ((id (plist-get session :id))
         (finished (goblins--sidebar-finished-p session))
         (folded (goblins--sidebar-folded-p (list 'goblin id) folds))
         (requests (cl-remove-if-not
                    (lambda (r) (and (equal (plist-get r :session) id)
                                     (equal (plist-get r :state) "pending")))
                    permissions))
         (own (gethash id shells))
         (questions (goblins--sidebar-question-badge (goblins--questions-for source id)))
         (badges (and folded (goblins--sidebar-badges session own)))
         ;; Detail lines start under the name, past the icon.
         (lead (goblins--sidebar-blank (concat (goblins--agent-icon session) " "))))
    (let ((start (point)))
      (insert (make-string (* 2 depth) ?\s)
              (if finished
                  (goblins--sidebar-finished-line session)
                (goblins--sidebar-name-line session
                                            (cond ((and questions badges) (concat questions " " badges))
                                                  (questions questions)
                                                  (t badges))
                                            depth))
              "\n")
      (add-text-properties start (point) (list 'goblins-id id 'goblins-in-group group-key))
      (when requests
        (put-text-property start (point) 'goblins-pending t)))
    (unless finished
      (dolist (line (if folded
                        (mapcar #'goblins--sidebar-permission-line requests)
                      `(,(when-let* ((name (plist-get session :name)) ((stringp name)))
                           (propertize (goblins--safe name) 'face 'goblins-sidebar-configuration))
                        ,(goblins--sidebar-status session)
                        ,@(mapcar #'goblins--sidebar-permission-line requests)
                        ,(goblins--sidebar-inbox-line session))))
        (when line (goblins--sidebar-insert-detail depth id group-key line lead))))
    ;; Above the shells, so the lines that point can stop on come last.
    (when-let* (((not folded))
                (elsewhere (goblins--sidebar-elsewhere session own)))
      (goblins--sidebar-insert-detail depth id group-key elsewhere lead))
    (unless (or folded finished)
      (goblins--sidebar-insert-ports session depth group-key lead))
    (unless finished
      (dolist (record (append (plist-get session :terminals) nil))
        (goblins--sidebar-insert-terminal session record depth group-key)))
    (dolist (shell own)
      (goblins--sidebar-insert-shell shell depth id group-key))
    ;; After the shells, folded or not.
    (unless finished
      (dolist (request (goblins--sidebar-running-jobs id permissions))
        (goblins--sidebar-insert-host-job request depth id group-key)))))

(defun goblins--sidebar-finished-p (session)
  (member (plist-get session :state) '("stopped" "failed")))

(defun goblins--sidebar-sessions (snapshot)
  "The sessions of SNAPSHOT the sidebar lists."
  (let ((sessions (append (plist-get snapshot :sessions) nil)))
    (if goblins-sidebar-show-finished
        sessions
      (cl-remove-if #'goblins--sidebar-finished-p sessions))))

(defun goblins--sidebar-group-keys (session &optional tag)
  "The keys of the raid and directory groups that contain SESSION, outermost
first.  TAG is its daemon's, see `goblins--sidebar-daemon-tag'."
  (let* ((rkey (goblins--session-raid-id session))
         (dir (goblins--sidebar-directory session))
         (tail (and tag (list tag))))
    (delq nil (list (and rkey (append (list 'raid rkey) tail))
                    (append (list 'dir rkey dir) tail)))))

;;;; Daemons

(defun goblins--sidebar-daemon-source (key)
  "The status buffer of daemon KEY, or nil when it has none."
  (get-buffer (format "*Goblins: %s*" key)))

(defun goblins--sidebar-daemon-connected-p (key)
  "Whether daemon KEY has a status buffer with a snapshot."
  (let ((source (goblins--sidebar-daemon-source key)))
    (and source (buffer-local-value 'goblins--snapshot source) t)))

(defun goblins--sidebar-daemons (source)
  "The keys of the daemons a sidebar of SOURCE lists.
SOURCE's own comes first, then the others of `goblins-endpoints': those
connected, then the rest, each in the order of `goblins-endpoints'."
  (let* ((own (buffer-local-value 'goblins--directory source))
         (others (delete-dups
                  (delq nil (mapcar (lambda (entry)
                                      (let ((key (ignore-errors (goblins--endpoint-key entry))))
                                        (and key (not (equal key own)) key)))
                                    goblins-endpoints))))
         (connected (cl-remove-if-not #'goblins--sidebar-daemon-connected-p others)))
    (cons own (append connected (cl-remove-if #'goblins--sidebar-daemon-connected-p others)))))

(defun goblins--sidebar-daemon-tag (key)
  "What tells daemon KEY's groups from this sidebar's own: KEY, or nil for
the sidebar's own daemon, whose group keys stay as they are without daemons."
  (and key (not (equal key goblins--directory)) key))

(defun goblins--sidebar-insert-daemon (key source own folds)
  "Insert the heading of daemon KEY and return non-nil unless it is folded.
SOURCE is its status buffer, or nil when it has none, and OWN the key of the
sidebar's own daemon."
  (let* ((snapshot (and source (buffer-local-value 'goblins--snapshot source)))
         (pending (cl-count-if (lambda (r) (equal (plist-get r :state) "pending"))
                               (append (plist-get snapshot :permissions) nil)))
         (label (concat (propertize (concat (if (file-remote-p key) "⇄" "⌂") " "
                                            (goblins--safe (goblins--daemon-name key)))
                                    'face 'goblins-sidebar-daemon)
                        (cond ((not source) (propertize " · not connected" 'face 'goblins-dim))
                              ;; No connection, and none being made.
                              ((not (or (buffer-local-value 'goblins--subscription source)
                                        (buffer-local-value 'goblins--connection source)))
                               (propertize " ✖ not running" 'face 'goblins-status-failed))
                              (t "")))))
    (let ((group (list 'daemon (and (not (equal key own)) key))))
      (goblins--sidebar-insert-group
       group 0
       (truncate-string-to-width label (max 1 (goblins--sidebar-room 0 pending)) nil nil "…")
       ;; A daemon that is not connected has nothing to unfold.
       (if source folds (list 'all group))
       (list 'goblins-daemon-heading key) pending))))

(defun goblins--sidebar-insert-contents (source externals folds base tag)
  "Insert the goblins of SOURCE's snapshot, and the EXTERNALS agents, folded
as FOLDS says, indented by BASE columns.  TAG is the daemon's, see
`goblins--sidebar-daemon-tag'."
  (when (buffer-live-p source)
    (with-current-buffer source (goblins--questions-watch)))
  (let* ((snapshot (and (buffer-live-p source)
                        (buffer-local-value 'goblins--snapshot source)))
         (sessions (and snapshot (goblins--sidebar-sessions snapshot)))
         (tail (and tag (list tag)))
         (margin (make-string base ?\s)))
    (cond
     ((not snapshot)
      (insert margin
              (propertize
               (format "%s\n" (goblins--safe
                               (if (buffer-live-p source)
                                   (replace-regexp-in-string
                                    "\\<r\\( to reconnect\\| now\\)" "g\\1"
                                    (buffer-local-value 'goblins--notice source))
                                 "No server; g to reconnect")))
               'face 'goblins-dim)))
     ((and (null sessions) (null externals))
      (insert margin (propertize "No running goblins\n" 'face 'goblins-dim))))
    (when (or sessions externals)
      (let* ((shells (if snapshot (goblins--sidebar-shells source)
                       (make-hash-table :test #'equal)))
             (permissions (append (plist-get snapshot :permissions) nil))
             (goblins--sidebar-snapshot snapshot)
             (count (lambda (members)
                      (apply #'+ (mapcar (lambda (s) (goblins--sidebar-pending
                                                      (plist-get s :id) permissions))
                                         (cl-remove-if #'bufferp members)))))
             (raids (append (plist-get snapshot :raids) nil)))
        (dolist (raid (goblins--sidebar-groups sessions externals))
          (let* ((rkey (car raid))
                 ;; A raid whose goblins share one directory has one
                 ;; heading for both; its goblins sit under the raid.
                 (merged (and rkey (null (cdr (cddr raid)))))
                 (indent (+ base (if (and rkey (not merged)) 2 0)))
                 ;; A paused raid's prompt is its former owner's,
                 ;; which may no longer be a member.
                 (pending (and rkey
                               (+ (funcall count (apply #'append (mapcar #'cdr (cddr raid))))
                                  (goblins--sidebar-raid-prompts rkey permissions)))))
            (when (or (null rkey)
                      (let ((label (goblins--sidebar-raid-label
                                    (or (cadr raid) rkey)
                                    (eq (plist-get (cl-find rkey raids
                                                            :key (lambda (r) (plist-get r :id))
                                                            :test #'equal)
                                                   :paused)
                                        t)
                                    (and merged (car (nth 2 raid)))
                                    (and merged
                                         (goblins--sidebar-group-worktree
                                          (car (nth 2 raid)) (cdr (nth 2 raid))))
                                    (goblins--sidebar-room base pending))))
                        (goblins--sidebar-insert-group
                         (append (list 'raid rkey) tail) base (car label)
                         folds
                         (append (list 'goblins-raid (or (cadr raid) rkey))
                                 (and merged (list 'goblins-directory (car (nth 2 raid)))))
                         pending (cdr label))))
              (dolist (dir (cddr raid))
                (let ((gkey (append (list 'dir rkey (car dir)) tail)))
                  (when (or merged
                            (goblins--sidebar-insert-group
                             gkey indent
                             (goblins--sidebar-directory-label
                              (car dir) (goblins--sidebar-room indent (funcall count (cdr dir)))
                              (goblins--sidebar-group-worktree (car dir) (cdr dir)))
                             folds (list 'goblins-directory (car dir))
                             (funcall count (cdr dir))))
                    (dolist (session (cdr dir))
                      (if (bufferp session)
                          (goblins--sidebar-insert-external
                           session (1+ (/ indent 2)) gkey)
                        (goblins--sidebar-insert-goblin
                         session (1+ (/ indent 2)) gkey permissions shells folds source)))))))))))))

(defun goblins--sidebar-text (source folds)
  "Return the sidebar text for SOURCE's daemon, folded as FOLDS says.
With `goblins-endpoints' it lists every daemon under a heading of its own,
see `goblins--sidebar-daemons'.  FOLDS is a sidebar's `goblins--sidebar-folds';
nil unfolds everything.  The text is built apart from the sidebar so a
failure cannot blank it."
  (let* ((own (and (buffer-live-p source) (buffer-local-value 'goblins--directory source)))
         (daemons (and own (goblins--sidebar-daemons source)))
         ;; External agents show even without a server, with your own daemon.
         (externals (goblins--external-agents)))
    (with-temp-buffer
      ;; Daemon headings come with endpoints, even when all name this daemon.
      (if (or (null daemons) (null goblins-endpoints))
          (progn
            ;; The daemon whose paths the labels and icons look up.
            (setq goblins--directory own)
            (goblins--sidebar-insert-contents source externals folds 0 nil)
            (when own (put-text-property (point-min) (point-max) 'goblins-daemon own)))
        (dolist (key daemons)
          (let ((start (point))
                (daemon (if (equal key own) source (goblins--sidebar-daemon-source key))))
            (setq goblins--directory key)
            (when (and (goblins--sidebar-insert-daemon key daemon own folds) daemon)
              (goblins--sidebar-insert-contents
               daemon (and (equal key own) externals) folds 2
               (and (not (equal key own)) key)))
            (put-text-property start (point) 'goblins-daemon key))))
      (buffer-string))))

(defun goblins--sidebar-render ()
  "Redraw the sidebar from its source buffer's snapshot, keeping point.
The text fits the width of the sidebar's window."
  (let* ((windows (get-buffer-window-list (current-buffer) nil t))
         (goblins--sidebar-layout-width (and windows (window-total-width (car windows))))
         (text (goblins--sidebar-text goblins--sidebar-source (goblins--sidebar-folds)))
         (inhibit-read-only t)
         (keys (mapcar (lambda (w) (cons w (goblins--sidebar-keys-at (window-point w))))
                       windows))
         (point-keys (goblins--sidebar-keys-at (point)))
         (line (line-number-at-pos)))
    (setq goblins--sidebar-rendered-width (goblins--sidebar-width))
    (erase-buffer)
    (insert text)
    (dolist (entry keys)
      (when (window-live-p (car entry))
        (set-window-point (car entry)
                          (or (cl-some #'goblins--sidebar-find (cdr entry))
                              (save-excursion (goto-char (point-min))
                                              (forward-line (1- line))
                                              (point))))))
    (goto-char (or (cl-some #'goblins--sidebar-find point-keys)
                   (progn (goto-char (point-min)) (forward-line (1- line)) (point))))
    (goblins--sidebar-pad)
    (goblins--sidebar-mask-margins)
    (goblins--sidebar-highlight-selection)
    (goblins--sidebar-update-active)
    ;; A running host command may have come into view or gone.
    (when goblins--sidebar-timer (goblins--sidebar-schedule))))

(defun goblins--sidebar-pad ()
  "Put the upper half of `goblins-sidebar-line-spacing' above each line: a
line taller than its text gets the extra height above it."
  (when goblins-sidebar-line-spacing
    (let ((inhibit-read-only t)
          (height (1+ (/ goblins-sidebar-line-spacing 2.0))))
      (save-excursion
        (goto-char (point-min))
        (while (search-forward "\n" nil t)
          (put-text-property (1- (point)) (point) 'line-height height))))))

(defun goblins--sidebar-resized (window)
  "Fit the sidebar's text to WINDOW's new width, and open the next sidebar at it.
WINDOW, from `window-size-change-functions', shows the sidebar."
  (with-current-buffer (window-buffer window)
    (let ((width (window-total-width window)))
      ;; Apart from the redraw: one since the resize already fits the width.
      (when (window-parameter window 'window-side)
        (unless (eql width (or goblins--sidebar-resized-width goblins-sidebar-width))
          (setq goblins--sidebar-resized-width width))
        ;; Keep the new width when other windows split or balance.
        (window-preserve-size window t t))
      (unless (eql width goblins--sidebar-rendered-width)
        (condition-case err (goblins--sidebar-render)
          (error (message "goblins sidebar: %s" (error-message-string err))))))))

(defun goblins--sidebar-restore-motion-state (&optional window)
  "Put the sidebar back in Evil's motion state once its window is selected.
Its keys are bound in motion state; a stray switch to another state, such as
normal or Emacs state, would otherwise leave them shadowed or unbound.
WINDOW, from `window-selection-change-functions', shows the sidebar."
  (with-current-buffer (if window (window-buffer window) (current-buffer))
    (when (and (eq (window-buffer) (current-buffer))
               (bound-and-true-p evil-local-mode)
               (fboundp 'evil-motion-state)
               (not (eq (bound-and-true-p evil-state) 'motion)))
      (evil-motion-state))))

(defun goblins--sidebar-highlight-selection (&optional window)
  "Highlight the selection only while a window of the sidebar is selected.
Elsewhere it would mark a goblin that the active bar may contradict.  WINDOW,
from `window-selection-change-functions', shows the sidebar."
  (with-current-buffer (if window (window-buffer window) (current-buffer))
    (when hl-line-mode
      (if (eq (window-buffer) (current-buffer))
          (hl-line-highlight)
        (hl-line-unhighlight)))))

(defconst goblins--sidebar-target-properties
  '(goblins-id goblins-detail goblins-terminal goblins-session-terminal
    goblins-host-job goblins-port goblins-external goblins-group)
  "Text properties of the sidebar lines that RET and a click act on.")

(defun goblins--sidebar-target-p (pos)
  "Whether the line at POS is one that RET and a click act on."
  (save-excursion
    (goto-char pos)
    (let ((start (line-beginning-position)))
      (cl-some (lambda (p) (get-text-property start p)) goblins--sidebar-target-properties))))

(defun goblins--sidebar-mask-margins ()
  "Keep highlights off each line's indentation and the active bars' columns.
The selection and the active block are overlays over whole lines; an overlay
above them gives the indentation the buffer's own background, so they start
before the text, clear of the bars: half a column before it in a GUI, a
column before it in a terminal."
  (remove-overlays (point-min) (point-max) 'goblins-margin t)
  (save-excursion
    (goto-char (point-min))
    (while (not (eobp))
      (let ((indent (current-indentation)))
        (when (and (> indent 1)
                   (goblins--sidebar-target-p (point))
                   ;; A heading's second line is highlighted with it, as one.
                   (not (get-text-property (point) 'goblins-continued)))
          (let ((mask (make-overlay (point) (+ (point) indent -1))))
            (overlay-put mask 'goblins-margin t)
            (overlay-put mask 'face 'default)
            (overlay-put mask 'priority (1+ hl-line-overlay-priority)))
          (when (display-graphic-p)
            ;; The last indentation column, unmasked up to its middle.
            (let ((half (make-overlay (+ (point) indent -1) (+ (point) indent))))
              (overlay-put half 'goblins-margin t)
              (overlay-put half 'before-string
                           (propertize " " 'display `(space :align-to ,(- indent 0.5))
                                       'face 'default))
              (overlay-put half 'display `(space :align-to ,indent))))))
      (forward-line 1))))

(defun goblins--sidebar-render-for (source)
  "Redraw every sidebar that lists SOURCE's daemon."
  (dolist (buffer (buffer-list))
    (when (and (buffer-local-value 'goblins--sidebar-source buffer)
               (or (eq (buffer-local-value 'goblins--sidebar-source buffer) source)
                   (goblins--endpoint (buffer-local-value 'goblins--directory source))))
      (with-current-buffer buffer
        (condition-case err (goblins--sidebar-render)
          (error (message "goblins sidebar: %s" (error-message-string err))))))))

(defun goblins--sidebar-render-all ()
  "Redraw every sidebar, after goblin shells opened, exited or closed."
  (dolist (buffer (buffer-list))
    (when (buffer-local-value 'goblins--sidebar-source buffer)
      (with-current-buffer buffer
        (condition-case err (goblins--sidebar-render)
          (error (message "goblins sidebar: %s" (error-message-string err))))))))

(defvar goblins--sidebar-timer nil
  "Redraws shown sidebars now and then, so activity durations stay current.")
(defvar goblins--sidebar-timer-interval nil
  "Seconds between the redraws of `goblins--sidebar-timer'.")

(defun goblins--sidebar-lists-host-job-p ()
  "Whether a shown sidebar lists a running host command."
  (cl-some (lambda (buffer)
             (and (buffer-local-value 'goblins--sidebar-source buffer)
                  (get-buffer-window buffer t)
                  (with-current-buffer buffer
                    (text-property-not-all (point-min) (point-max) 'goblins-host-job nil))))
           (buffer-list)))

(defun goblins--sidebar-schedule ()
  "Redraw every second while a shown sidebar lists a running host command,
else every 30 seconds."
  (let ((interval (if (goblins--sidebar-lists-host-job-p) 1 30)))
    (unless (and goblins--sidebar-timer (eql interval goblins--sidebar-timer-interval))
      (when goblins--sidebar-timer (cancel-timer goblins--sidebar-timer))
      (setq goblins--sidebar-timer-interval interval
            goblins--sidebar-timer (run-with-timer interval interval #'goblins--sidebar-tick)))))

(defun goblins--sidebar-tick ()
  "Redraw every shown sidebar; stop the timer once no sidebar is left."
  (let ((live nil))
    (dolist (buffer (buffer-list))
      (when (buffer-local-value 'goblins--sidebar-source buffer)
        (setq live t)
        (when (get-buffer-window buffer t)
          (with-current-buffer buffer
            (condition-case err (goblins--sidebar-render)
              (error (message "goblins sidebar: %s" (error-message-string err))))))))
    (if live
        (goblins--sidebar-schedule)
      (cancel-timer goblins--sidebar-timer)
      (setq goblins--sidebar-timer nil))))

(defun goblins--sidebar-after-snapshot ()
  (goblins--sidebar-render-for (current-buffer)))
(add-hook 'goblins-snapshot-hook #'goblins--sidebar-after-snapshot)

;;;; Windows

(defun goblins--sidebar-window ()
  (get-buffer-window goblins--sidebar-buffer-name))

(defun goblins--sidebar-key-source (key)
  "In a sidebar, the status buffer of daemon KEY, or nil when it has none.
A nil KEY is the sidebar's own daemon."
  (if (or (null key) (equal key goblins--directory))
      goblins--sidebar-source
    (goblins--sidebar-daemon-source key)))

(defun goblins--sidebar-source-at (pos)
  "The status buffer of the daemon of the sidebar line at POS, or nil."
  (goblins--sidebar-key-source (get-text-property pos 'goblins-daemon)))

(defun goblins--sidebar-buffer-source (buffer)
  "In a sidebar, the status buffer of the daemon goblin BUFFER belongs to."
  (goblins--sidebar-key-source (buffer-local-value 'goblins--directory buffer)))

(defun goblins--sidebar-update-active ()
  "Draw the bars of the sidebar's goblins and shells, and mark those shown.
A goblin's block has a bar in `goblins-sidebar-bar-shown' while its terminal
or page is shown beside the sidebar, else in `goblins-sidebar-bar-attached'
while its terminal buffer exists here, else none.  A shown shell has a second
bar, in `goblins-sidebar-bar-shown', inside its goblin's.  Shown blocks and
shells also get `goblins-sidebar-active'."
  (when (buffer-live-p (get-buffer goblins--sidebar-buffer-name))
    (with-current-buffer goblins--sidebar-buffer-name
      (mapc #'delete-overlay goblins--sidebar-active-overlays)
      (setq goblins--sidebar-active-overlays nil)
      (let ((shown-ids nil) (shown-shells nil) (shown-terminals nil) (shown-externals nil))
        (dolist (shown (mapcar #'window-buffer (goblins--main-windows)))
          (let ((key (buffer-local-value 'goblins--session-key shown))
                (terminal (buffer-local-value 'goblins--terminal-id shown)))
            (cond (terminal
                   ;; Only a live attachment of this daemon's terminal: a
                   ;; buffer whose client ended is shown but detached.
                   (let ((session (alist-get 'session
                                             (buffer-local-value 'ghostel-identity shown))))
                     (when (and (buffer-live-p (goblins--sidebar-buffer-source shown))
                                (eq (goblins--session-terminal-buffer
                                     (goblins--sidebar-buffer-source shown) session terminal)
                                    shown))
                       (push (cons session terminal) shown-terminals))))
                  ((buffer-local-value 'goblins--shell-number shown)
                   (push shown shown-shells))
                  ((buffer-local-value 'goblins-external-agent-mode shown)
                   (push shown shown-externals))
                  (t (push (if key (nth 2 key) (buffer-local-value 'goblins--view-session shown))
                           shown-ids)))))
        (save-excursion
          (goto-char (point-min))
          (let ((goblin nil) (block-end (point-min)))
            (while (not (eobp))
              (let* ((id (get-text-property (point) 'goblins-id))
                     (shell (get-text-property (point) 'goblins-terminal))
                     (terminal (get-text-property (point) 'goblins-session-terminal))
                     (external (get-text-property (point) 'goblins-external))
                     (line-end (line-beginning-position 2)))
                (when id
                  (setq block-end (goblins--sidebar-block-end (point))
                        goblin (cond ((member id shown-ids) 'goblins-sidebar-bar-shown)
                                     ((and (buffer-live-p (goblins--sidebar-source-at (point)))
                                           (with-current-buffer (goblins--sidebar-source-at (point))
                                             (goblins--terminal-buffer id)))
                                      'goblins-sidebar-bar-attached)))
                  (when (eq goblin 'goblins-sidebar-bar-shown)
                    (goblins--sidebar-mark-shown (point) block-end)))
                (when (>= (point) block-end) (setq goblin nil))
                ;; An external agent's buffer always exists: only shown counts.
                (when (and external (memq external shown-externals))
                  (goblins--sidebar-mark-shown (point) line-end)
                  (setq goblins--sidebar-active-overlays
                        (nconc (goblins--sidebar-bar (point) 'goblins-sidebar-bar-shown nil)
                               goblins--sidebar-active-overlays)))
                (let ((inner (cond
                              ((and shell (memq shell shown-shells))
                               (goblins--sidebar-mark-shown (point) line-end)
                               'goblins-sidebar-bar-shown)
                              ((and terminal (member terminal shown-terminals))
                               (goblins--sidebar-mark-shown (point) line-end)
                               'goblins-sidebar-bar-shown)
                              ((and terminal (buffer-live-p (goblins--sidebar-source-at (point)))
                                    (goblins--session-terminal-buffer
                                     (goblins--sidebar-source-at (point))
                                     (car terminal) (cdr terminal)))
                               'goblins-sidebar-bar-attached))))
                  (when (or goblin inner)
                    (setq goblins--sidebar-active-overlays
                          (nconc (goblins--sidebar-bar (point) goblin inner)
                                 goblins--sidebar-active-overlays))))
                (goto-char line-end)))))))))

(defun goblins--sidebar-mark-shown (start end)
  "Give the lines from START to END `goblins-sidebar-active', under the
selection's highlight."
  (let ((block (make-overlay start end)))
    (overlay-put block 'face 'goblins-sidebar-active)
    (overlay-put block 'priority (1- hl-line-overlay-priority))
    (push block goblins--sidebar-active-overlays)))

(defun goblins--sidebar-bar (start goblin shell)
  "Draw the bars of the line at START in its last two indentation columns.
GOBLIN is the face of the outer bar, of the goblin's block, and SHELL that of
the inner bar, of a shell line; either may be nil.  A bar's colour is its
face's foreground.  In a GUI a bar is a strip half a column wide that fills
the line's height, so the bars of a block join; the inner one ends a quarter
column before the highlight, which `goblins--sidebar-mask-margins' starts
half a column before the text.  A terminal shows a ▌ in each column.
Return the overlays."
  (save-excursion
    (goto-char start)
    (let* ((text (+ start (current-indentation)))
           (outer (make-overlay (- text 2) (1- text))))
      (if (display-graphic-p)
          (let ((bar (lambda (face) (propertize " " 'display '(space :width 0.5)
                                                'face `(:inherit ,face :inverse-video t))))
                (gap (lambda (width) (propertize " " 'display `(space :width ,width)
                                                 'face 'default))))
            (overlay-put outer 'before-string
                         (concat (if goblin (funcall bar goblin) (funcall gap 0.5))
                                 (when shell (concat (funcall gap 0.25) (funcall bar shell)))))
            ;; Nothing more when the inner bar already reaches past it.
            (overlay-put outer 'display `(space :align-to ,(- text start 1)))
            (list outer))
        (let ((inner (make-overlay (1- text) text)))
          (when goblin (overlay-put outer 'display (propertize "▌" 'face goblin)))
          (when shell (overlay-put inner 'display (propertize "▌" 'face shell)))
          (list outer inner))))))

(defun goblins--sidebar-block-end (pos)
  "The end of the block of the goblin whose name is on the line at POS: its
detail and shell lines."
  (let ((id (get-text-property pos 'goblins-id)))
    (save-excursion
      (goto-char pos)
      (forward-line 1)
      (while (and (not (eobp)) (equal (get-text-property (point) 'goblins-parent) id))
        (forward-line 1))
      (point))))

(defun goblins--sidebar-selection ()
  "The selection's extent for `hl-line-range-function': the line at point, a
heading with its second line, or a goblin's name with its detail lines, which
movement treats as one line."
  (let* ((id (or (get-text-property (line-beginning-position) 'goblins-id)
                 (get-text-property (line-beginning-position) 'goblins-detail)))
         (start (or (and id (goblins--sidebar-find (cons 'id id)))
                    (save-excursion
                      (beginning-of-line)
                      (while (and (get-text-property (point) 'goblins-continued)
                                  (zerop (forward-line -1))))
                      (point)))))
    (save-excursion
      (goto-char start)
      (forward-line 1)
      (while (and (not (eobp))
                  (or (get-text-property (point) 'goblins-continued)
                      (and id (equal (get-text-property (point) 'goblins-detail) id))))
        (forward-line 1))
      (cons start (point)))))

(defun goblins--sidebar-window-changed (_frame-or-window)
  (goblins--sidebar-update-active)
  ;; The sidebar may have just become visible.
  (when goblins--sidebar-timer (goblins--sidebar-schedule)))
(add-hook 'window-buffer-change-functions #'goblins--sidebar-window-changed)
(add-hook 'window-selection-change-functions #'goblins--sidebar-window-changed)

;;;; Commands

(defun goblins--sidebar-lines (direction)
  "Move to the next line in DIRECTION (1 or -1): a group, a goblin, a terminal,
a running host command, a forward or an external agent.
A goblin's detail lines and blank lines are passed by."
  (let ((start (point)) found)
    (while (and (not found) (zerop (forward-line direction)))
      (when (and (not (get-text-property (point) 'goblins-continued))
                 (or (get-text-property (point) 'goblins-id)
                (get-text-property (point) 'goblins-terminal)
                (get-text-property (point) 'goblins-session-terminal)
                (get-text-property (point) 'goblins-host-job)
                (get-text-property (point) 'goblins-port)
                (get-text-property (point) 'goblins-external)
                (get-text-property (point) 'goblins-group)))
        (setq found t)))
    (if found
        (beginning-of-line)
      (goto-char start))))

(defun goblins-sidebar-next (&optional n)
  "Move to the next goblin or group, N times."
  (interactive "p")
  (dotimes (_ (abs (or n 1)))
    (goblins--sidebar-lines (if (< (or n 1) 0) -1 1))))

(defun goblins-sidebar-previous (&optional n)
  "Move to the previous goblin or group, N times."
  (interactive "p")
  (goblins-sidebar-next (- (or n 1))))

(defun goblins--sidebar-daemon-at-point ()
  "The key of the daemon of the line at point: this sidebar's own unless the
line is under another daemon's heading."
  (or (get-text-property (line-beginning-position) 'goblins-daemon) goblins--directory))

(defun goblins--sidebar-own-source ()
  "Return the status buffer of this sidebar's own daemon, recreating and
reconnecting it if killed."
  (unless (buffer-live-p goblins--sidebar-source)
    (setq goblins--sidebar-source (goblins--status-buffer goblins--directory))
    (with-current-buffer goblins--sidebar-source (goblins-refresh)))
  goblins--sidebar-source)

(defun goblins--sidebar-ensure-source ()
  "Return the status buffer of the daemon of the line at point.
It is recreated and reconnected if it was killed."
  (let ((key (goblins--sidebar-daemon-at-point)))
    (if (equal key goblins--directory)
        (goblins--sidebar-own-source)
      (or (goblins--sidebar-daemon-source key)
          (let ((source (goblins--status-buffer key)))
            (with-current-buffer source (goblins-refresh))
            source)))))

(defun goblins--sidebar-session (id)
  "The record of goblin ID of the daemon of the line at point."
  (goblins--snapshot-session
   (buffer-local-value 'goblins--snapshot (goblins--sidebar-ensure-source)) id))

(defun goblins--sidebar-source-of (source id)
  "The status buffer, among the daemons a sidebar of SOURCE lists, whose
snapshot has goblin ID; SOURCE when none has."
  (or (cl-some (lambda (key)
                 (let ((daemon (if (equal key (buffer-local-value 'goblins--directory source))
                                   source
                                 (goblins--sidebar-daemon-source key))))
                   (and daemon
                        (goblins--snapshot-session
                         (buffer-local-value 'goblins--snapshot daemon) id)
                        daemon)))
               (goblins--sidebar-daemons source))
      source))

(defun goblins-sidebar-daemon ()
  "Connect the daemon on this heading, or show its status buffer once it is
connected."
  (interactive)
  (let* ((key (or (get-text-property (line-beginning-position) 'goblins-daemon-heading)
                  (user-error "Select a daemon's heading")))
         (source (goblins--status-buffer key)))
    (if (buffer-local-value 'goblins--snapshot source)
        (goblins--display-main source)
      (with-current-buffer source
        (unless (process-live-p goblins--server-process) (goblins-refresh)))
      (goblins--sidebar-render))))

(defun goblins-sidebar-fold ()
  "Fold or unfold the group or goblin at point.
On a goblin's detail or shell line, fold or unfold that goblin."
  (interactive)
  (let* ((p (line-beginning-position))
         (group (get-text-property p 'goblins-group))
         (id (or (get-text-property p 'goblins-id) (get-text-property p 'goblins-parent)))
         (key (cond (group) (id (list 'goblin id))
                    (t (user-error "Nothing to fold here")))))
    (goblins--sidebar-toggle key)
    ;; Rendering keeps point's line, or moves it to its goblin or group.
    (goblins--sidebar-render)))

(defun goblins-sidebar-cycle ()
  "Show the next view of the whole sidebar, as S-TAB does in Org:
only the headings, then every goblin on its name line, then everything."
  (interactive)
  (setq goblins--sidebar-view (pcase (car (goblins--sidebar-folds))
                                ('overview 'contents) ('contents 'all) (_ 'overview))
        goblins--sidebar-toggled nil)
  (goblins--sidebar-render)
  (message "%s" (pcase goblins--sidebar-view
                  ('overview "Overview") ('contents "Contents") (_ "Show all"))))

(defun goblins-sidebar-dwim ()
  "Act on the sidebar line at point, or select the sidebar.
On a goblin show it beside the sidebar, attaching if necessary.  If it is
attached elsewhere, only offer to detach it and keep the sidebar selected, so
the command can be repeated to attach it.  On a terminal show or attach it; on
a running host command follow its output; on a forward open it in the browser,
or on a reverse or the line counting more, the goblin's ports; on an external
agent show it as a goblin; on a raid heading open its page; on a directory
heading fold or unfold it.  Outside the sidebar, select it, opening the
workspace or showing the sidebar as needed."
  (interactive)
  (cond
   ((not (derived-mode-p 'goblins-sidebar-mode))
    (goblins-workspace-select-sidebar))
   ((get-text-property (line-beginning-position) 'goblins-terminal)
    (goblins-select-goblin (goblins--sidebar-ensure-source)
                           (get-text-property (line-beginning-position) 'goblins-parent)
                           (get-text-property (line-beginning-position) 'goblins-terminal)))
   ((get-text-property (line-beginning-position) 'goblins-session-terminal)
    (let* ((source (goblins--sidebar-ensure-source))
           (terminal (get-text-property (line-beginning-position) 'goblins-session-terminal))
           (session (goblins--snapshot-session
                     (buffer-local-value 'goblins--snapshot source) (car terminal))))
      (unless session (user-error "The daemon no longer retains this goblin"))
      (goblins-terminal-attach (cdr terminal) session nil source)))
   ((get-text-property (line-beginning-position) 'goblins-host-job)
    (goblins-host-job-log (goblins--sidebar-ensure-source)
                          (get-text-property (line-beginning-position) 'goblins-host-job)))
   ((get-text-property (line-beginning-position) 'goblins-port)
    (let ((mapping (get-text-property (line-beginning-position) 'goblins-port-mapping)))
      (if (and mapping (not (goblins--port-reverse-p mapping)))
          (goblins--browse-forward (goblins--sidebar-ensure-source) mapping)
        (goblins-sidebar-ports))))
   ((get-text-property (line-beginning-position) 'goblins-external)
    (goblins-select-external (get-text-property (line-beginning-position) 'goblins-external)))
   ((or (get-text-property (line-beginning-position) 'goblins-id)
        (get-text-property (line-beginning-position) 'goblins-detail))
    (let ((source (goblins--sidebar-ensure-source))
          (id (or (get-text-property (line-beginning-position) 'goblins-id)
                  (get-text-property (line-beginning-position) 'goblins-detail)))
          (window (selected-window)))
      (goblins-open-session source id)
      ;; Attached elsewhere, it was at most detached: stay here to try again.
      (unless (with-current-buffer source (goblins--terminal-buffer id))
        (select-window window))))
   ((get-text-property (line-beginning-position) 'goblins-daemon-heading)
    (goblins-sidebar-daemon))
   ((get-text-property (line-beginning-position) 'goblins-raid)
    (goblins--display-main
     (goblins-raid-buffer (goblins--sidebar-ensure-source)
                          (get-text-property (line-beginning-position) 'goblins-raid))))
   (t (goblins-sidebar-fold))))

(defun goblins-sidebar-click (event)
  "Act on the sidebar line clicked in EVENT as \\[goblins-sidebar-dwim] does.
A click on a blank line does nothing."
  (interactive "e")
  (let* ((posn (event-start event))
         (window (posn-window posn))
         (pos (posn-point posn)))
    (when (and (windowp window) (integer-or-marker-p pos)
               (with-current-buffer (window-buffer window)
                 (and (derived-mode-p 'goblins-sidebar-mode)
                      (goblins--sidebar-target-p pos))))
      (select-window window)
      (goto-char pos)
      (beginning-of-line)
      (goblins-sidebar-dwim))))

(defun goblins--sidebar-goblin-at-point ()
  "Return (SOURCE . SESSION-ID) for the goblin on this line, or of its shell."
  (let ((id (or (get-text-property (line-beginning-position) 'goblins-id)
                (get-text-property (line-beginning-position) 'goblins-parent))))
    (unless id (user-error "Select a goblin"))
    (cons (goblins--sidebar-ensure-source) id)))

(defun goblins-sidebar-permissions ()
  "Show the permission requests of the goblin at point in the main window.
The current request is focused; earlier ones follow as history."
  (interactive)
  (let ((goblin (goblins--sidebar-goblin-at-point)))
    (goblins--show-in-main (goblins-permissions-buffer (car goblin) (cdr goblin)))))

(defun goblins-sidebar-invite ()
  "Invite the goblin at point into a raid you choose.
On a raid heading, invite a goblin you choose into that raid."
  (interactive)
  (let ((id (get-text-property (line-beginning-position) 'goblins-id))
        (raid (get-text-property (line-beginning-position) 'goblins-raid))
        (source (goblins--sidebar-ensure-source)))
    (cond
     (id (goblins--invite-to-chosen-raid source id))
     (raid
      (let ((snapshot (buffer-local-value 'goblins--snapshot source)))
        (goblins--raid-invite
         source raid (plist-get (goblins--read-session source
                                                       (goblins--raid-candidates snapshot)
                                                       (format "Invite to %s: " raid))
                                :id))))
     (t (user-error "Select a goblin or a raid")))))

(defun goblins--read-revocable-path (sessions target)
  "Choose an exact explicit destination from SESSIONS for TARGET."
  (let (paths)
    (dolist (session sessions)
      (seq-doseq (raw (goblins-api-session-grants (goblins-api-session session)))
        (let ((grant (goblins-api-path-grant raw)))
          (when (equal (goblins-api-path-grant-kind grant) "explicit")
            (cl-pushnew (goblins-api-path-grant-path grant) paths :test #'equal)))))
    (unless paths (user-error "No explicit path grants for %s" target))
    (let ((path (completing-read (format "Revoke from %s: " target) paths nil t)))
      (or (car (member path paths)) (user-error "Select an explicit grant")))))

(defun goblins--read-grant-path (daemon prompt)
  "Read a file or directory on DAEMON's machine with PROMPT."
  (let* ((default-directory (expand-file-name (goblins--host-file daemon "~/")))
         (path (expand-file-name (read-file-name prompt nil nil t))))
    (goblins--check-launch-directory daemon path)
    (directory-file-name (file-local-name path))))

(defun goblins--check-path-outcomes (outcomes snapshot target)
  "Report failures in raid OUTCOMES for TARGET with names from SNAPSHOT."
  (let ((failures
         (cl-loop for entry in (append outcomes nil)
                  for err = (plist-get entry :error)
                  when (stringp err)
                  collect (format "%s: %s"
                                  (goblins--session-label snapshot (plist-get entry :session))
                                  (goblins--safe err)))))
    (when failures
      (user-error "%s: %d of %d failed (%s)" target (length failures)
                  (length outcomes) (string-join failures ", ")))))

(defun goblins--sidebar-change-path (action)
  "Apply ACTION to the goblin or raid on this line."
  ;; Capture the group ID, not the reusable name in `goblins-raid'.
  (let* ((pos (line-beginning-position))
         (id (or (get-text-property pos 'goblins-id)
                 (get-text-property pos 'goblins-detail)))
         (group (get-text-property pos 'goblins-group))
         (raid (and (eq (car-safe group) 'raid) (cadr group))))
    (unless (or id raid) (user-error "Select a goblin or a raid"))
    (with-current-buffer (goblins--sidebar-ensure-source)
      (unless (member "path-grants" goblins--features)
        (user-error "This daemon does not advertise path grants"))
      (let* ((instance goblins--instance)
             (snapshot goblins--snapshot)
             (sessions
              (seq-filter
               (lambda (s)
                 (and (equal (plist-get s :state) "running")
                      (if id (equal id (plist-get s :id))
                        (equal raid (plist-get (plist-get s :raid) :id)))))
               (append (plist-get snapshot :sessions) nil)))
             (target (cond
                      ((null sessions) (user-error "No running goblin at this target"))
                      (id (goblins--session-label snapshot id))
                      (t (format "raid %s" (goblins--safe
                                            (plist-get (plist-get (car sessions) :raid) :name))))))
             (revoke (eq action 'revoke))
             (path (if revoke (goblins--read-revocable-path sessions target)
                     (goblins--read-grant-path
                      goblins--directory (format "Grant %s to %s: " action target))))
             (params (append (if id (list :session id) (list :raid raid))
                             (list :path path)
                             (unless revoke
                               (list :readonly (if (eq action 'read-only) t :json-false))))))
        (unless (equal instance goblins--instance)
          (user-error "The Goblins daemon changed while choosing a path"))
        ;; The state subscription refreshes all open views, including on
        ;; partial success.  A raid result's session represents only one member.
        (let* ((method (if revoke goblins-api-sessions-revoke goblins-api-sessions-grant))
               (result (goblins--host-call (current-buffer) method params)))
          (goblins--check-path-outcomes (plist-get result :propagation) snapshot target)
          (message "%s %s %s" (if revoke "Revoked from" "Granted to") target
                   (goblins--safe path)))))))

(defun goblins-sidebar-grant-read-write ()
  "Grant a host file or directory read-write to this goblin or raid."
  (interactive)
  (goblins--sidebar-change-path 'read-write))

(defun goblins-sidebar-grant-read-only ()
  "Grant a host file or directory read-only to this goblin or raid."
  (interactive)
  (goblins--sidebar-change-path 'read-only))

(defun goblins-sidebar-revoke-path ()
  "Revoke an explicit path grant from this goblin or raid."
  (interactive)
  (goblins--sidebar-change-path 'revoke))

(defvar goblins-sidebar-path-map
  (let ((map (make-sparse-keymap)))
    (define-key map "f" #'goblins-sidebar-grant-read-write)
    (define-key map "F" #'goblins-sidebar-grant-read-only)
    (define-key map "r" #'goblins-sidebar-revoke-path)
    (define-key map "s" #'goblins-sidebar-grant-secret)
    (define-key map "S" #'goblins-sidebar-revoke-secret)
    map)
  "Host path commands for a goblin or raid, and secrets for a goblin.")

(defun goblins-sidebar-info ()
  "Show what the daemon knows about the goblin at point in the main window."
  (interactive)
  (let ((goblin (goblins--sidebar-goblin-at-point)))
    (goblins--show-in-main (goblins-info-buffer (car goblin) (cdr goblin)))))

(defun goblins--sidebar-directory-at-point ()
  "Return the project directory of the goblin or directory group on this line."
  (let* ((props (list (or (get-text-property (line-beginning-position) 'goblins-id)
                          (get-text-property (line-beginning-position) 'goblins-parent))
                      (get-text-property (line-beginning-position) 'goblins-group)))
         (id (car props))
         (group (or (cadr props)
                    (get-text-property (line-beginning-position) 'goblins-in-group)))
         (cwd (if id
                  (goblins--session-directory (goblins--sidebar-session id))
                (or (get-text-property (line-beginning-position) 'goblins-directory)
                    (and (eq (car-safe group) 'dir) (nth 2 group))))))
    (if (and (stringp cwd) (not (string-empty-p cwd)))
        cwd
      (user-error "Select a goblin or a directory with a known project"))))

(defun goblins--sidebar-run-in (directory &optional ask)
  (with-current-buffer (goblins--sidebar-ensure-source)
    (goblins-run directory nil ask)))

(defun goblins-sidebar-run (&optional ask)
  "Run a new goblin in the project of the goblin or directory at point.
On a daemon's heading, in a directory you choose on its machine.  With a
prefix argument ASK, ask for everything a launch can set, as `goblins-run'
does."
  (interactive "P")
  (goblins--sidebar-run-in
   (if-let* ((key (get-text-property (line-beginning-position) 'goblins-daemon-heading)))
       ;; A daemon's heading has no directory: ask for one on its machine.
       (read-directory-name "Run a goblin in: " (goblins--host-file key "~/"))
     ;; The sidebar holds paths on the daemon's machine.
     (goblins--host-file (goblins--sidebar-daemon-at-point)
                         (goblins--sidebar-directory-at-point)))
   ask))

(defun goblins-sidebar-run-in-project (&optional ask)
  "Choose a project, then run a new goblin there.
With a prefix argument ASK, ask for everything a launch can set."
  (interactive "P")
  (goblins--sidebar-run-in (project-prompt-project-dir) ask))

(defun goblins--sidebar-next-waiting (source key &optional backward)
  "Return the ID of the next goblin of SOURCE with a pending request after the
line identified by KEY, in sidebar order with every group unfolded; BACKWARD,
the one before it.  Wrap around, but never return the goblin on that line."
  (with-temp-buffer
    (insert (goblins--sidebar-text source nil))
    (let* ((here (or (and key (goblins--sidebar-find key))
                     (if backward (1+ (point-max)) (1- (point-min)))))
           (stops nil)
           (pos (point-min)))
      (while pos
        (when (get-text-property pos 'goblins-pending)
          (push (cons pos (get-text-property pos 'goblins-id)) stops))
        (setq pos (next-single-property-change pos 'goblins-pending)))
      (let* ((stops (nreverse stops))
             (before (cl-remove-if-not (lambda (stop) (< (car stop) here)) stops))
             (after (cl-remove-if-not (lambda (stop) (> (car stop) here)) stops)))
        (cdr (if backward
                 (or (car (last before)) (car (last after)))
               (or (car after) (car before))))))))

(defun goblins--sidebar-reveal (source id &optional sidebar)
  "Put the point of SIDEBAR, by default the sidebar, on goblin ID of SOURCE,
unfolding its groups."
  (when-let* ((sidebar (or sidebar (get-buffer goblins--sidebar-buffer-name)))
              (own (buffer-local-value 'goblins--sidebar-source sidebar))
              ((memq source (list own (goblins--sidebar-source-of own id))))
              (session (goblins--snapshot-session
                        (buffer-local-value 'goblins--snapshot source) id)))
    (with-current-buffer sidebar
      ;; Outermost first, and only until the goblin shows: a raid merged
      ;; with its one directory has no directory heading to open, and that
      ;; directory's fold must outlive the merge.
      (dolist (key (let ((tag (goblins--sidebar-daemon-tag
                               (buffer-local-value 'goblins--directory source))))
                     (cons (list 'daemon tag) (goblins--sidebar-group-keys session tag))))
        (when (and (not (goblins--sidebar-find (cons 'id id)))
                   (goblins--sidebar-folded-p key (goblins--sidebar-folds)))
          (goblins--sidebar-toggle key)
          (goblins--sidebar-render)))
      (when-let* ((pos (goblins--sidebar-find (cons 'id id))))
        (goto-char pos)
        (dolist (window (get-buffer-window-list sidebar nil t))
          (set-window-point window pos))))))

(defun goblins--sidebar-reveal-external (buffer)
  "Put the sidebar's point on the external agent BUFFER, unfolding its group."
  (when-let* ((sidebar (get-buffer goblins--sidebar-buffer-name)))
    (with-current-buffer sidebar
      ;; Its daemon's heading, if there is one, then its directory.
      (dolist (key (list (list 'daemon nil)
                         (list 'dir nil (goblins--external-agent-directory buffer))))
        (when (and (not (goblins--sidebar-find (cons 'external buffer)))
                   (goblins--sidebar-folded-p key (goblins--sidebar-folds)))
          (goblins--sidebar-toggle key)
          (goblins--sidebar-render)))
      (when-let* ((pos (goblins--sidebar-find (cons 'external buffer))))
        (goto-char pos)
        (dolist (window (get-buffer-window-list sidebar nil t))
          (set-window-point window pos))))))

(defun goblins--sidebar-move-to-waiting (backward)
  (let* ((source (goblins--sidebar-own-source))
         (target (goblins--sidebar-next-waiting source (goblins--sidebar-key-at (point))
                                                backward)))
    (if target
        (goblins--sidebar-reveal (goblins--sidebar-source-of source target) target
                                 (current-buffer))
      (message "No other goblin is waiting for a decision"))))

(defun goblins-sidebar-next-pending ()
  "Move to the next goblin with a pending request, unfolding its groups.
Goblins in folded groups count too, in the order of the unfolded sidebar."
  (interactive)
  (goblins--sidebar-move-to-waiting nil))

(defun goblins-sidebar-previous-pending ()
  "Move to the previous goblin with a pending request, unfolding its groups."
  (interactive)
  (goblins--sidebar-move-to-waiting t))

(defun goblins-sidebar-stop ()
  "Stop the host command at point, close the terminal at point, remove the
forward or reverse at point, or else stop the goblin at point, after
confirming."
  (interactive)
  (let ((line (line-beginning-position)))
    (cond
     ((get-text-property line 'goblins-host-job)
      (goblins-stop-host-job (goblins--sidebar-ensure-source)
                             (get-text-property line 'goblins-host-job)))
     ((get-text-property line 'goblins-port-mapping)
      (goblins--remove-mapping (goblins--sidebar-ensure-source)
                               (get-text-property line 'goblins-port-mapping)))
     ;; The line counting more forwards: never the goblin itself.
     ((get-text-property line 'goblins-port)
      (user-error "Select one forward to remove; RET lists them all"))
     ((get-text-property line 'goblins-session-terminal)
      (let ((terminal (get-text-property line 'goblins-session-terminal)))
        (goblins-close-terminal (goblins--sidebar-ensure-source) (car terminal) (cdr terminal))))
     (t (let ((goblin (goblins--sidebar-goblin-at-point)))
          (goblins-stop-goblin (car goblin) (cdr goblin)))))))

(defun goblins-sidebar-copy-url ()
  "Copy the URL of the forward at point."
  (interactive)
  (let ((mapping (get-text-property (line-beginning-position) 'goblins-port-mapping)))
    (unless mapping (user-error "Select a forward"))
    (goblins--copy-forward-url (goblins--sidebar-ensure-source) mapping)))

(defun goblins-sidebar-ports ()
  "Show the ports of the goblin at point's network in the main window."
  (interactive)
  (let ((goblin (goblins--sidebar-goblin-at-point)))
    (goblins--display-main (goblins--ports-buffer (car goblin) (cons 'session (cdr goblin))))))

(defun goblins--sidebar-open-in (open)
  "Call OPEN with the session record and status buffer of the goblin at
point (or of its shell); it shows the buffer right of the goblin's agent."
  (let* ((goblin (goblins--sidebar-goblin-at-point))
         (session (goblins--snapshot-session
                   (buffer-local-value 'goblins--snapshot (car goblin)) (cdr goblin))))
    (unless session (user-error "The daemon no longer retains this goblin"))
    (funcall open session nil (car goblin))))

(defun goblins-sidebar-terminal ()
  "Open a new shell terminal of the goblin at point; it is listed below it."
  (interactive)
  (goblins--sidebar-open-in #'goblins-shell))

(defun goblins-sidebar-eshell ()
  "Open Eshell inside the goblin at point."
  (interactive)
  (goblins--sidebar-open-in #'goblins-eshell))

(defun goblins-sidebar-find-file ()
  "Visit a file inside the goblin at point."
  (interactive)
  (goblins--sidebar-open-in (lambda (session _display source)
                              (goblins-find-file session source))))

(defun goblins-sidebar-dired ()
  "Open Dired inside the goblin at point, in its working directory."
  (interactive)
  (goblins--sidebar-open-in #'goblins-dired))

(defun goblins-sidebar-kill-execs ()
  "Kill every shell and command running inside the goblin at point."
  (interactive)
  (let ((goblin (goblins--sidebar-goblin-at-point)))
    (goblins-kill-goblin-execs (car goblin) (cdr goblin))))

(defun goblins-sidebar-destroy-raid (&optional stop)
  "Dissolve the raid on this heading after confirming.  Its goblins keep
running; with a prefix argument STOP, they are stopped too."
  (interactive "P")
  (let ((raid (get-text-property (line-beginning-position) 'goblins-raid)))
    (unless raid (user-error "Select a raid heading"))
    (goblins-destroy-raid (goblins--sidebar-ensure-source) raid stop)))

(defun goblins-sidebar-help ()
  "Describe the sidebar keys."
  (interactive)
  (goblins--describe-keys
   "Goblins sidebar"
   '(("Move" ("j / k" . "next / previous goblin, terminal or group")
             ("n / N" . "next / previous goblin waiting for a decision")
             ("TAB" . "fold or unfold the goblin or group")
             ("S-TAB" . "cycle: headings only, goblins folded, everything"))
     ("Goblin" ("RET" . "show or attach its terminal; on a terminal, show or attach it; on a host command, follow its output; on a forward, open it in the browser; on an external agent, show it")
               ("p" . "permission requests")
               ("I" . "info")
               ("K" . "stop it; on a terminal, close it; on a host command, stop that command; on a forward, remove it")
               ("P" . "its network's ports: forwards, requests and listeners")
               ("w" . "on a forward: copy its URL")
               ("t" . "a shell terminal of it, listed below it")
               ("e" . "Eshell inside it")
               ("d" . "Dired inside it")
               ("f" . "visit a file inside it")
               ("X" . "kill its shells and commands"))
     ("Host paths for a goblin or raid"
      ("+ f" . "grant read-write access to a file or directory")
      ("+ F" . "grant read-only access to a file or directory")
      ("+ r" . "revoke an explicit path grant"))
     ("Secrets for a goblin"
      ("+ s" . "give it a stored or new secret, and its project if you like")
      ("+ S" . "take back a secret granted to it"))
     ("Raids" ("r" . "create a raid around the goblin, or join one")
              ("i" . "invite the goblin to a raid; on a raid, invite into it")
              ("RET" . "on a raid: open its page")
              ("D" . "on a raid: dissolve it; C-u D also stops its members"))
     ("Messages" ("m s" . "send a message")
                 ("m q" . "this goblin's conversations")
                 ("m Q" . "user inbox across raids")
                 ("m m" . "the goblin's messages; on a raid, those sent within it")
                 ("m f" . "the messages the goblin sent")
                 ("m t" . "the messages the goblin received"))
     ("Run" ("c" . "run a goblin in the project at point")
            ("C" . "run a goblin in a project you choose"))
     ("Daemons" ("RET" . "on a daemon: connect it; once connected, its status buffer")
                ("c" . "on a daemon: run a goblin in a directory on its machine")
                ("g" . "reconnect the daemon at point"))
     ("Workspace" ("q" . "leave") ("?" . "this help")))))

(defun goblins-sidebar-refresh ()
  "Reconnect the daemon of the line at point for a fresh snapshot."
  (interactive)
  (let ((source (goblins--sidebar-source-at (line-beginning-position))))
    (if (buffer-live-p source)
        (with-current-buffer source (goblins-refresh))
      ;; Recreated, which reconnects it.
      (goblins--sidebar-ensure-source))))

(defun goblins-workspace-default-quit ()
  "Close the sidebar and restore the saved window configuration."
  (when-let* ((window (goblins--sidebar-window))) (delete-window window))
  (when (get-buffer goblins--sidebar-buffer-name)
    (kill-buffer goblins--sidebar-buffer-name))
  (when-let* ((config (frame-parameter nil 'goblins-workspace-saved-config)))
    (set-frame-parameter nil 'goblins-workspace-saved-config nil)
    (set-window-configuration config)))

(defun goblins-workspace-quit ()
  "Leave the Goblins workspace, saving the selected goblin's windows."
  (interactive)
  (goblins--save-layout)
  (dolist (window (window-list nil 'no-minibuf))
    (when (window-parameter window 'goblins-workspace)
      (goblins--release-agent-window window)
      (set-window-parameter window 'goblins-workspace nil)))
  (funcall goblins-workspace-quit-function)
  ;; Whatever the quit function does with it, the next sidebar starts afresh:
  ;; its folds, and its modes and Evil state, which a stray key may have
  ;; changed.  Its window goes with it.
  (when-let* ((sidebar (get-buffer goblins--sidebar-buffer-name)))
    (kill-buffer sidebar)))

(defun goblins--workspace-source ()
  "The status buffer of the workspace's server: the sidebar's, else that of
the goblin selected last, else the default server's."
  (let ((sidebar (get-buffer goblins--sidebar-buffer-name)))
    (if (and sidebar (buffer-live-p (buffer-local-value 'goblins--sidebar-source sidebar)))
        (buffer-local-value 'goblins--sidebar-source sidebar)
      (goblins--status-buffer (goblins--selected-directory)))))

(defun goblins--sidebar-show (source)
  "Show the sidebar of SOURCE's server on the left, and return its window."
  (let ((sidebar (goblins--sidebar-buffer source)))
    (or (goblins--sidebar-window)
        (let ((window (display-buffer-in-side-window
                       sidebar `((side . left) (slot . 0)
                                 (window-width . ,(or goblins--sidebar-resized-width
                                                      goblins-sidebar-width))
                                 ;; Other windows' splits and balancing
                                 ;; leave its width alone; you may resize it.
                                 (preserve-size . (t . nil))
                                 (window-parameters (no-delete-other-windows . t))))))
          (set-window-dedicated-p window t)
          (goblins--sidebar-update-active)
          window))))

(defun goblins-sidebar-toggle ()
  "Hide the sidebar, or show it and select it.
Hiding it keeps the workspace: goblins keep their windows, and what Goblins
opens still goes beside the agent.  Without a workspace, open it."
  (interactive)
  (cond
   ((goblins--sidebar-window)
    (let ((selected (eq (selected-window) (goblins--sidebar-window))))
      (delete-window (goblins--sidebar-window))
      (when selected (select-window (goblins--agent-window)))))
   (t (goblins-workspace-select-sidebar))))

;;;; Moving around the workspace

(defun goblins-workspace-select-sidebar ()
  "Select the sidebar, showing it if hidden and opening the workspace if needed."
  (interactive)
  (select-window (goblins--sidebar-show (if (goblins--in-workspace-p)
                                            (goblins--workspace-source)
                                          (goblins--workspace-open)))))

(defun goblins-workspace-select-agent ()
  "Select the agent window."
  (interactive)
  (unless (goblins--in-workspace-p) (user-error "Not in the Goblins workspace"))
  (select-window (goblins--agent-window)))

(defun goblins-workspace-select-right ()
  "Select a window beside the agent: the one used last, or from one of
them, the next."
  (interactive)
  (unless (goblins--in-workspace-p) (user-error "Not in the Goblins workspace"))
  (let* ((agent (goblins--agent-window))
         (area (goblins--area-windows agent))
         (others (cl-remove-if-not (lambda (w) (and (memq w area) (not (eq w agent))))
                                   (window-list nil 'no-minibuf agent))))
    (unless others (user-error "Nothing beside the agent"))
    (select-window (if (memq (selected-window) others)
                       (or (cadr (memq (selected-window) others)) (car others))
                     (goblins--right-window)))))

(defun goblins--sidebar-order (source)
  "The IDs of the running goblins a sidebar of SOURCE lists, and the buffers of
the external agents, in the order of the unfolded sidebar."
  (let (ids)
    (with-temp-buffer
      (insert (goblins--sidebar-text source nil))
      (goto-char (point-min))
      (while (not (eobp))
        (let ((id (or (get-text-property (point) 'goblins-id)
                      (get-text-property (point) 'goblins-external))))
          (when (and id (not (member id ids))
                     (or (bufferp id)
                         (not (goblins--sidebar-finished-p
                               (goblins--snapshot-session
                                (buffer-local-value 'goblins--snapshot
                                                    (goblins--sidebar-source-of source id))
                                id)))))
            (push id ids)))
        (forward-line 1)))
    (nreverse ids)))

(defun goblins--workspace-current (source)
  "The ID of the selected goblin, if a sidebar of SOURCE lists its daemon, or
the buffer of the selected external agent."
  (cond ((eq (car goblins--last-goblin) 'external) (cdr goblins--last-goblin))
        ((member (car goblins--last-goblin) (goblins--sidebar-daemons source))
         (cdr goblins--last-goblin))))

(defun goblins--workspace-goto (source id)
  "Show goblin ID beside the sidebar, its line selected there.
It is a goblin of SOURCE's daemon or of another one its sidebar lists.  ID
may be an external agent's buffer instead."
  (if (bufferp id)
      (progn (goblins--sidebar-reveal-external id)
             (goblins-select-external id))
    (let ((source (goblins--sidebar-source-of source id)))
      (goblins--sidebar-reveal source id)
      (goblins-open-session source id))))

(defun goblins-workspace-next-goblin (&optional n)
  "Show the next goblin in sidebar order, N times; wrap around."
  (interactive "p")
  (let* ((source (goblins--workspace-source))
         (ids (goblins--sidebar-order source))
         (current (goblins--workspace-current source))
         (n (or n 1))
         (index (cl-position current ids :test #'equal))
         (target (cond ((null index) (if (< n 0) (car (last ids)) (car ids)))
                       ((cdr ids) (nth (mod (+ index n) (length ids)) ids)))))
    (if target
        (goblins--workspace-goto source target)
      (message (if ids "No other goblin" "No running goblins")))))

(defun goblins-workspace-previous-goblin (&optional n)
  "Show the previous goblin in sidebar order, N times; wrap around."
  (interactive "p")
  (goblins-workspace-next-goblin (- (or n 1))))

(defun goblins--workspace-waiting (backward)
  (let* ((source (goblins--workspace-source))
         (current (goblins--workspace-current source))
         (target (goblins--sidebar-next-waiting
                  source (and current (cons (if (bufferp current) 'external 'id) current))
                  backward)))
    (if target
        (goblins--workspace-goto source target)
      (message "No other goblin is waiting for a decision"))))

(defun goblins-workspace-next-waiting ()
  "Show the next goblin waiting for a decision, in sidebar order."
  (interactive)
  (goblins--workspace-waiting nil))

(defun goblins-workspace-previous-waiting ()
  "Show the previous goblin waiting for a decision, in sidebar order."
  (interactive)
  (goblins--workspace-waiting t))

(defun goblins-workspace-last-goblin ()
  "Show the goblin, or external agent, selected before this one."
  (interactive)
  (let ((key (or goblins--previous-goblin (user-error "No goblin selected before"))))
    (if (eq (car key) 'external)
        (goblins--workspace-goto nil (cdr key))
      (let* ((source (goblins--status-buffer (car key)))
             (session (goblins--snapshot-session (buffer-local-value 'goblins--snapshot source)
                                                 (cdr key))))
        (when (or (null session) (goblins--sidebar-finished-p session))
          (user-error "The goblin selected before has stopped"))
        (goblins--workspace-goto source (cdr key))))))

(transient-define-prefix goblins-workspace-menu ()
  "Move around the Goblins workspace.
Moving keeps the menu open; any other key closes it and runs as usual."
  :transient-non-suffix 'transient--do-exit
  :display-action '(display-buffer-in-side-window
                    (side . bottom) (slot . -1) (dedicated . t) (inhibit-same-window . t))
  [["Windows"
    ("s" "sidebar" goblins-workspace-select-sidebar :transient t)
    ("g" "agent" goblins-workspace-select-agent :transient t)
    ("o" "beside the agent" goblins-workspace-select-right :transient t)]
   ["Goblins"
    ("n" "next" goblins-workspace-next-goblin :transient t)
    ("p" "previous" goblins-workspace-previous-goblin :transient t)
    ("w" "next waiting" goblins-workspace-next-waiting :transient t)
    ("W" "previous waiting" goblins-workspace-previous-waiting :transient t)
    ("l" "selected before" goblins-workspace-last-goblin)
    ("b" "choose…" goblins-switch)]]
  [["Request"
    ("a" "accept" goblins-request-popup-accept)
    ("d" "deny" goblins-request-popup-deny)
    ("h" "port: other host side" goblins-request-popup-host-side)
    ("0" "port: any free port" goblins-request-popup-any-port)
    ("r" "all requests" goblins-request-popup-all)]
   ["Workspace"
    ("t" "hide/show sidebar" goblins-sidebar-toggle)
    ("Q" "leave" goblins-workspace-quit)]])

;;;; Mode

;;;; Messages

(defun goblins--sidebar-messages-goblin ()
  "The goblin whose block this line is in, but not its shells."
  (or (get-text-property (line-beginning-position) 'goblins-id)
      (get-text-property (line-beginning-position) 'goblins-detail)
      (user-error "Select a goblin")))

(defun goblins-sidebar-messages ()
  "Show the messages of the goblin at point.
On a raid, show those sent within it."
  (interactive)
  (let ((source (goblins--sidebar-ensure-source))
        (raid (get-text-property (line-beginning-position) 'goblins-raid)))
    (if raid
        (goblins-raid-messages
         source (or (plist-get (goblins--snapshot-raid (buffer-local-value 'goblins--snapshot source)
                                                       raid)
                               :id)
                    raid))
      (goblins--messages-open source (list :goblin (goblins--sidebar-messages-goblin))))))

(defun goblins-sidebar-messages-from ()
  "Show the messages the goblin at point sent."
  (interactive)
  (goblins--messages-open (goblins--sidebar-ensure-source)
                          (list :from (goblins--sidebar-messages-goblin))))

(defun goblins-sidebar-messages-to ()
  "Show the messages the goblin at point received."
  (interactive)
  (goblins--messages-open (goblins--sidebar-ensure-source)
                          (list :to (goblins--sidebar-messages-goblin))))

(defvar goblins-sidebar-messages-map
  (let ((map (make-sparse-keymap)))
    (define-key map "s" #'goblins-send-message)
    (define-key map "q" #'goblins-sidebar-questions)
    (define-key map "Q" (lambda () (interactive)
                          (goblins--questions-show (goblins--sidebar-ensure-source))))
    (define-key map "m" #'goblins-sidebar-messages)
    (define-key map "f" #'goblins-sidebar-messages-from)
    (define-key map "t" #'goblins-sidebar-messages-to)
    map)
  "The prefix m in the sidebar: a goblin's messages, or a raid's.")

(defvar goblins-sidebar-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (dolist (binding '(("j" . goblins-sidebar-next) ("k" . goblins-sidebar-previous)
                       ("<down>" . goblins-sidebar-next) ("<up>" . goblins-sidebar-previous)
                       ("RET" . goblins-sidebar-dwim) ("p" . goblins-sidebar-permissions)
                       ("i" . goblins-sidebar-invite) ("I" . goblins-sidebar-info)
                       ("r" . goblins-raid) ("?" . goblins-sidebar-help)
                       ("n" . goblins-sidebar-next-pending) ("N" . goblins-sidebar-previous-pending)
                       ("K" . goblins-sidebar-stop)
                       ("D" . goblins-sidebar-destroy-raid)
                       ("t" . goblins-sidebar-terminal) ("e" . goblins-sidebar-eshell)
                       ("d" . goblins-sidebar-dired) ("f" . goblins-sidebar-find-file)
                       ("X" . goblins-sidebar-kill-execs)
                       ("P" . goblins-sidebar-ports) ("w" . goblins-sidebar-copy-url)
                       ("TAB" . goblins-sidebar-fold) ("<tab>" . goblins-sidebar-fold)
                       ("<backtab>" . goblins-sidebar-cycle)
                       ("g" . goblins-sidebar-refresh)
                       ("c" . goblins-sidebar-run) ("C" . goblins-sidebar-run-in-project)
                       ("q" . goblins-workspace-quit)
                       ("<mouse-1>" . goblins-sidebar-click)
                       ;; No region to drag; a double click is not two.
                       ("<down-mouse-1>" . ignore) ("<drag-mouse-1>" . ignore)
                       ("<double-mouse-1>" . ignore)
                       ("<triple-mouse-1>" . ignore)))
      (define-key map (kbd (car binding)) (cdr binding)))
    (define-key map (kbd "m") goblins-sidebar-messages-map)
    (define-key map (kbd "+") goblins-sidebar-path-map)
    map))

;; Keep Evil optional; its motion state would otherwise shadow j/k/p/RET.
;; The sidebar's own motion-state keys intercept: no minor mode, such as
;; evil-snipe with its t, can shadow them.  Other keys (a leader on SPC,
;; C-w, gg, /) still go through Evil.
(with-eval-after-load 'evil
  (evil-set-initial-state 'goblins-sidebar-mode 'motion)
  (evil-define-key* 'motion goblins-sidebar-mode-map
    (kbd "j") #'goblins-sidebar-next
    (kbd "k") #'goblins-sidebar-previous
    (kbd "<down>") #'goblins-sidebar-next
    (kbd "<up>") #'goblins-sidebar-previous
    (kbd "RET") #'goblins-sidebar-dwim
    (kbd "p") #'goblins-sidebar-permissions
    (kbd "i") #'goblins-sidebar-invite
    (kbd "I") #'goblins-sidebar-info
    (kbd "r") #'goblins-raid
    (kbd "?") #'goblins-sidebar-help
    (kbd "n") #'goblins-sidebar-next-pending
    (kbd "N") #'goblins-sidebar-previous-pending
    (kbd "K") #'goblins-sidebar-stop
    (kbd "D") #'goblins-sidebar-destroy-raid
    (kbd "t") #'goblins-sidebar-terminal
    (kbd "e") #'goblins-sidebar-eshell
    (kbd "d") #'goblins-sidebar-dired
    (kbd "f") #'goblins-sidebar-find-file
    (kbd "X") #'goblins-sidebar-kill-execs
    (kbd "P") #'goblins-sidebar-ports
    (kbd "w") #'goblins-sidebar-copy-url
    (kbd "TAB") #'goblins-sidebar-fold
    (kbd "<tab>") #'goblins-sidebar-fold
    (kbd "<backtab>") #'goblins-sidebar-cycle
    (kbd "gr") #'goblins-sidebar-refresh
    (kbd "c") #'goblins-sidebar-run
    (kbd "C") #'goblins-sidebar-run-in-project
    (kbd "q") #'goblins-workspace-quit
    (kbd "m") goblins-sidebar-messages-map
    (kbd "+") goblins-sidebar-path-map
    ;; Evil's motion state drags a region with the mouse.
    (kbd "<mouse-1>") #'goblins-sidebar-click
    (kbd "<down-mouse-1>") #'ignore
    (kbd "<drag-mouse-1>") #'ignore
    (kbd "<double-mouse-1>") #'ignore
    (kbd "<triple-mouse-1>") #'ignore)
  (evil-make-intercept-map goblins-sidebar-mode-map 'motion t))

(define-derived-mode goblins-sidebar-mode special-mode "Goblins-Sidebar"
  "Sidebar listing goblins grouped by raid and directory.
\\<goblins-sidebar-mode-map>
\\[goblins-sidebar-next] and \\[goblins-sidebar-previous] move, \\[goblins-sidebar-dwim] opens or attaches,
\\[goblins-sidebar-permissions] shows permission requests, \\[goblins-sidebar-fold] folds, \\[goblins-workspace-quit] leaves."
  (setq-local truncate-lines t
              ;; Room above and below each line, so the icons do not crowd.
              ;; The lower half of the room; `goblins--sidebar-pad' adds
              ;; the upper.
              line-spacing (and goblins-sidebar-line-spacing
                                (/ goblins-sidebar-line-spacing 2.0))
              cursor-type nil
              mode-line-format nil
              header-line-format " Goblins   ? keys"
              revert-buffer-function (lambda (&rest _) (goblins-sidebar-refresh))
              hl-line-face 'goblins-sidebar-selected
              hl-line-range-function #'goblins--sidebar-selection)
  (goblins--sidebar-schedule)
  ;; Point shows as the highlighted line, never as a cursor, Evil's included.
  (dolist (cursor '(evil-default-cursor evil-normal-state-cursor evil-motion-state-cursor
                    evil-emacs-state-cursor evil-visual-state-cursor
                    evil-operator-state-cursor))
    (set (make-local-variable cursor) (list nil)))
  (hl-line-mode 1)
  (add-hook 'window-selection-change-functions #'goblins--sidebar-highlight-selection nil t)
  (add-hook 'window-selection-change-functions #'goblins--sidebar-restore-motion-state nil t)
  (add-hook 'window-size-change-functions #'goblins--sidebar-resized nil t)
  (goblins--sidebar-highlight-selection))

;;;; Entry points

(defun goblins-workspace-default-switch (_name)
  "Save the window configuration and use the whole frame for the workspace."
  (unless (frame-parameter nil 'goblins-workspace-saved-config)
    (set-frame-parameter nil 'goblins-workspace-saved-config
                         (current-window-configuration)))
  (delete-other-windows))

(defun goblins--sidebar-buffer (source)
  (let ((buffer (get-buffer-create goblins--sidebar-buffer-name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'goblins-sidebar-mode) (goblins-sidebar-mode))
      ;; Folds belong to one server's goblins.
      (unless (eq goblins--sidebar-source source) (goblins--sidebar-reset-folds))
      (setq goblins--sidebar-source source)
      (setq goblins--directory (buffer-local-value 'goblins--directory source))
      (goblins--sidebar-render))
    buffer))

(defun goblins--workspace-restore (source)
  "Show the goblin of SOURCE's server, or the external agent, selected last,
with its saved windows.  Else the most recently used goblin terminal, else
the status buffer alone."
  (if (and (eq (car goblins--last-goblin) 'external)
           (goblins--external-agent-p (cdr goblins--last-goblin)))
      (progn (goblins--enter-external (cdr goblins--last-goblin))
             (goblins--popup-close))
    (goblins--workspace-restore-goblin source)))

(defun goblins--workspace-restore-goblin (source)
  "Show the goblin of SOURCE's server selected last, with its saved windows.
Else the most recently used goblin terminal, else the status buffer alone."
  (let* ((directory (buffer-local-value 'goblins--directory source))
         (last (and (equal (car goblins--last-goblin) directory)
                    (with-current-buffer source
                      (goblins--terminal-buffer (cdr goblins--last-goblin)))
                    (cdr goblins--last-goblin)))
         (recent (cl-find-if (lambda (buffer)
                               (let ((key (buffer-local-value 'goblins--session-key buffer)))
                                 (and key (equal (car key) directory) (buffer-live-p buffer))))
                             (buffer-list)))
         (id (or last (and recent (nth 2 (buffer-local-value 'goblins--session-key recent))))))
    (if id
        (progn (goblins--enter-goblin source id)
               (goblins--popup-follow source id))
      (setq goblins--last-goblin nil)
      (let ((window (goblins--only-agent-window)))
        (goblins--set-agent-buffer window source)
        (select-window window)))))

;;;###autoload
(defun goblins-workspace (&optional directory)
  "Open the Goblins workspace and select its sidebar of goblins.
Beside it the goblin selected last: its agent terminal on the left and its
saved windows on the right.  Without any goblin terminal the status buffer
shows until the first agent opens.  In the workspace, open
`goblins-workspace-menu' for moving around it.
With a prefix argument, choose the daemon: an endpoint or a state directory.
Switching or creating the workspace is delegated to
`goblins-workspace-switch-or-create-function'."
  (interactive (list (when current-prefix-arg
                       (goblins--read-daemon "Goblins daemon"))))
  (if (and (goblins--in-workspace-p) (not directory))
      (goblins-workspace-menu)
    (select-window (goblins--sidebar-show (goblins--workspace-open directory)))))

(defun goblins--workspace-open (&optional directory)
  "Open the workspace of DIRECTORY's server and return its status buffer.
The goblin selected last comes back, its agent window selected."
  (let ((source (goblins--status-buffer directory)))
    (if (goblins--in-workspace-p)
        ;; Already shown: these windows are the selected goblin's.
        (goblins--save-layout)
      (funcall goblins-workspace-switch-or-create-function goblins-workspace-name))
    (with-current-buffer source
      (unless (or goblins--connection (process-live-p goblins--server-process))
        (goblins-refresh)))
    (goblins--sidebar-show source)
    (goblins--workspace-restore source)
    (goblins--sidebar-update-active)
    source))

;;;###autoload
(defun goblins-show-in-workspace (source id)
  "Show goblin ID of SOURCE's server in the workspace, opening it if needed.
Its agent terminal, attached if needed, and its saved windows come back, the
agent window selected."
  (interactive (let ((goblin (goblins--read-goblin "Show in workspace: "
                                                   (goblins--default-source))))
                 (list (car goblin) (cdr goblin))))
  (unless (goblins--in-workspace-p)
    (goblins--workspace-open (buffer-local-value 'goblins--directory source)))
  (goblins-open-session source id))

(provide 'goblins-workspace)
;;; goblins-workspace.el ends here
