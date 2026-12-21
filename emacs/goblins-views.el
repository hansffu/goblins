;;; goblins-views.el --- Per-goblin info and permission views -*- lexical-binding: t; -*-

;; Version: 0.1.0
;; Package-Requires: ((emacs "28.1") (magit-section "4.0.0"))
;; Keywords: tools, processes

;;; Commentary:
;; Two buffers scoped to one goblin of a status buffer's server, refreshed
;; whenever the daemon sends a new snapshot:
;;
;; - `goblins-info-mode': what the daemon knows about the goblin.  Extend it
;;   by adding functions to `goblins-info-section-functions'.
;; - `goblins-permissions-mode': the current request, focused and ready to
;;   accept or deny, above the history of earlier requests and their outcome.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'goblins)

(declare-function goblins--external-agent-directory "goblins-workspace" (buffer))
(declare-function evil-set-initial-state "evil-core" (mode state))
(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))
(declare-function evil-make-intercept-map "evil-core" (keymap &optional state aux))

(defface goblins-heading '((t :inherit font-lock-keyword-face :weight bold))
  "Headings in the Goblins views." :group 'goblins)
(defface goblins-state-running '((t :inherit success))
  "Running goblins." :group 'goblins)
(defface goblins-state-failed '((t :inherit error))
  "Failed goblins and denied requests." :group 'goblins)
(defface goblins-activity-working '((t :inherit success))
  "A goblin's agent at work." :group 'goblins)
(defface goblins-activity-waiting '((t :inherit warning :weight bold))
  "A goblin's agent waiting for input or approval." :group 'goblins)
(defface goblins-activity-idle '((t :inherit shadow))
  "A goblin's idle agent." :group 'goblins)
(defface goblins-inbox '((t :inherit font-lock-constant-face))
  "Messages queued in a goblin's inbox." :group 'goblins)

(defconst goblins--info-buffer-name "*Goblins Info*")
(defconst goblins--permissions-buffer-name "*Goblins Permissions*")

(defvar-local goblins--view-source nil
  "The status buffer whose snapshot this view shows.")
(defvar-local goblins--view-render nil
  "Function that redraws this view when the snapshot changes.")
(defvar-local goblins--view-session nil
  "Immutable ID of the goblin this view is about.")

;;;; Shared

(defun goblins--sidebar-duration (since)
  "How long ago SINCE, in Unix milliseconds, was: \"<1m\", \"4m\", \"2h\" or \"3d\"."
  (when (numberp since)
    (let ((seconds (max 0 (floor (- (float-time) (/ since 1000.0))))))
      (cond ((< seconds 60) "<1m")
            ((< seconds 3600) (format "%dm" (/ seconds 60)))
            ((< seconds 86400) (format "%dh" (/ seconds 3600)))
            (t (format "%dd" (/ seconds 86400)))))))

(defun goblins--sidebar-directory (session)
  "The directory SESSION is grouped under: its worktree when it works in
one, else its working directory, without a trailing slash; \"\" if unknown."
  (let ((directory (goblins--session-directory session)))
    (if directory (directory-file-name directory) "")))

(defun goblins--sidebar-groups (sessions &optional externals)
  "Return SESSIONS as ((RAID-KEY RAID-NAME (DIR . SESSIONS)...)...).
Raids come first by name, then goblins outside any raid (RAID-KEY nil).
Directories and sessions keep snapshot order inside each group.  The
EXTERNALS, external agents' buffers, join the goblins outside any raid,
after those in their directory."
  (let (raids)
    (dolist (session (append sessions externals))
      (let* ((raid (and (not (bufferp session)) (plist-get session :raid)))
             (rkey (plist-get raid :id))
             (dir (if (bufferp session)
                      (goblins--external-agent-directory session)
                    (goblins--sidebar-directory session)))
             (entry (or (assoc rkey raids)
                        (car (push (list rkey (plist-get raid :name)) raids))))
             (dirs (cddr entry))
             (group (or (assoc dir dirs)
                        (let ((new (list dir)))
                          (setcdr (cdr entry) (append dirs (list new)))
                          new))))
        (setcdr group (append (cdr group) (list session)))))
    (sort raids
          (lambda (a b)
            (cond ((and (car a) (null (car b))) t)
                  ((and (null (car a)) (car b)) nil)
                  (t (string< (or (cadr a) "") (or (cadr b) ""))))))))

(defun goblins--sidebar-status (session)
  "SESSION's activity line, or its lifecycle state while not running, or nil.
When the daemon says why the activity cannot be known, the line is that
warning."
  (let ((state (plist-get session :state)))
    (cond
     ((not (equal state "running"))
      (propertize (format "◌ %s" (goblins--safe state)) 'face 'goblins-dim))
     ((goblins--activity-problem session)
      (propertize (goblins--activity-problem session) 'face 'goblins-attention))
     (t
      (when-let* ((activity (pcase (plist-get session :agent_state)
                              ("working" '("◐ working" goblins-activity-working))
                              ("waiting-input" '("◆ needs input" goblins-activity-waiting))
                              ("waiting-approval" '("◆ needs approval" goblins-activity-waiting))
                              ("idle" '("○ idle" goblins-activity-idle)))))
        (propertize (concat (car activity)
                            (when-let* ((age (goblins--sidebar-duration
                                              (plist-get session :agent_state_since))))
                              (concat " · " age)))
                    'face (cadr activity)))))))

(defun goblins--state-glyph (state)
  "A one-character marker for the session STATE."
  (cond ((equal state "running") (propertize "●" 'face 'goblins-state-running))
        ((equal state "failed") (propertize "✗" 'face 'goblins-state-failed))
        ((equal state "stopped") (propertize "○" 'face 'goblins-dim))
        (t (propertize "◌" 'face 'goblins-dim))))

(defun goblins--view-snapshot ()
  (and (buffer-live-p goblins--view-source)
       (buffer-local-value 'goblins--snapshot goblins--view-source)))

(defun goblins--snapshot-session (snapshot id)
  (cl-find id (append (plist-get snapshot :sessions) nil)
           :key (lambda (s) (plist-get s :id)) :test #'equal))

(defun goblins--view-session-record ()
  (goblins--snapshot-session (goblins--view-snapshot) goblins--view-session))

(defun goblins--session-label (snapshot id)
  "Name the session ID from SNAPSHOT, or ID itself if it is gone."
  (if-let* ((session (goblins--snapshot-session snapshot id)))
      (goblins--safe (plist-get session :agent_name))
    (goblins--safe id)))

(defconst goblins--sidebar-buffer-name "*Goblins Sidebar*")

(defun goblins-stop-goblin (source id)
  "Stop goblin ID of SOURCE's server after confirming."
  (let ((session (goblins--snapshot-session (buffer-local-value 'goblins--snapshot source) id)))
    (unless session (user-error "The daemon no longer retains this goblin"))
    (when (y-or-n-p (format "Stop %s? " (goblins--safe (plist-get session :agent_name))))
      (goblins--host-call source 'sessions.stop (list :session id))
      (message "Stopping %s" (goblins--safe (plist-get session :agent_name))))))

(defun goblins--host-job-record (source request)
  "The permission record of REQUEST in SOURCE's snapshot, or nil."
  (cl-find request (append (plist-get (buffer-local-value 'goblins--snapshot source)
                                      :permissions)
                           nil)
           :key (lambda (r) (plist-get r :id)) :test #'equal))

(defun goblins-stop-host-job (source request)
  "Stop the running host command REQUEST of SOURCE's server after confirming."
  (let ((record (goblins--host-job-record source request)))
    (unless (and record (equal (plist-get record :state) "running"))
      (user-error "This host command is no longer running"))
    (let ((name (goblins--safe (plist-get record :name))))
      (when (y-or-n-p (format "Stop host command %s? " name))
        (goblins--host-call source 'host.cancel (list :request request))
        (message "Stopping host command %s" name)))))

(defun goblins-close-terminal (source session terminal)
  "Close terminal TERMINAL (an ID) of goblin SESSION of SOURCE's server after
confirming.  Its program and everything it started end."
  (let* ((goblin (goblins--snapshot-session (buffer-local-value 'goblins--snapshot source) session))
         (record (and goblin (goblins--session-terminal goblin terminal))))
    (unless record (user-error "This terminal has ended"))
    (let ((label (goblins--terminal-label record)))
      (when (y-or-n-p (format "Close terminal %s (%s) in %s? " label terminal
                              (goblins--safe (plist-get goblin :agent_name))))
        (goblins--host-call source 'terminals.close (list :session session :terminal terminal))
        (message "Closing terminal %s" label)))))

(defun goblins-host-job-log (source request)
  "Show the output of host command REQUEST of SOURCE's server beside the agent.
The buffer is read-only and follows the file as it grows; it stays with the
final contents when the job ends.  The file is the job's, so what it holds
is never acted on: no mode, format, local variable or evaluation applies to it."
  (let* ((record (goblins--host-job-record source request))
         (log (and (stringp (plist-get record :log))
                   (goblins--host-file (buffer-local-value 'goblins--directory source)
                                       (plist-get record :log)))))
    (unless record (user-error "The daemon no longer retains this host command"))
    (unless (and (stringp log) (file-readable-p log))
      (user-error "No output yet"))
    (let ((buffer (let ((enable-local-variables nil)
                        (enable-local-eval nil)
                        (auto-mode-alist nil)
                        (magic-mode-alist nil)
                        (magic-fallback-mode-alist nil)
                        (interpreter-mode-alist nil)
                        ;; No format, such as text/enriched, decodes it.
                        (format-alist nil)
                        (large-file-warning-threshold nil))
                    (find-file-noselect log t))))
      (with-current-buffer buffer
        (setq-local format-alist nil)
        (setq buffer-read-only t)
        (when (file-remote-p log) (setq-local auto-revert-remote-files t))
        (auto-revert-tail-mode 1)
        (goto-char (point-max)))
      (goblins--display-main buffer)
      (when-let* ((window (get-buffer-window buffer t)))
        (set-window-point window (with-current-buffer buffer (point-max))))
      buffer)))

(defun goblins-kill-goblin-execs (source id)
  "Kill every shell and command inside goblin ID of SOURCE's server, after
confirming."
  (let ((session (goblins--snapshot-session (buffer-local-value 'goblins--snapshot source) id)))
    (unless session (user-error "The daemon no longer retains this goblin"))
    (when (y-or-n-p (format "Kill all shells and commands in %s? "
                            (goblins--safe (plist-get session :agent_name))))
      (goblins--host-call source 'sessions.kill_execs (list :session id)))))

;;;; Workspace windows
;;
;; Beside the sidebar the workspace has an agent window on the left, dedicated
;; to the selected goblin's agent terminal (the status buffer stands in until
;; the first agent opens).  Everything else goes right of it (or below it, in
;; a narrow frame; see `split-width-threshold'): what Goblins opens, and
;; whatever you show, split and arrange there yourself.  Each goblin keeps
;; those windows: leaving it saves them, selecting it again brings them back.
;; The info, permissions and raid views are never saved; they are shared
;; between goblins.

(defvar goblins--layouts (make-hash-table :test #'equal)
  "(DIRECTORY . SESSION-ID) to that goblin's saved windows, see
`goblins--layout-tree'.")

(defvar goblins--last-goblin nil
  "(DIRECTORY . SESSION-ID) of the selected goblin, whose windows show.
For an external agent, see `goblins-external-agent-mode', (external . BUFFER).")

(defvar goblins--previous-goblin nil
  "(DIRECTORY . SESSION-ID) of the goblin selected before `goblins--last-goblin',
or (external . BUFFER).")

(defun goblins--selected-directory ()
  "The server state directory of the selected goblin; nil when none, or an
external agent, is selected."
  (and (stringp (car goblins--last-goblin)) (car goblins--last-goblin)))

(defun goblins--note-selected (key)
  "Make KEY, (DIRECTORY . SESSION-ID), the selected goblin."
  (unless (equal key goblins--last-goblin)
    (setq goblins--previous-goblin goblins--last-goblin
          goblins--last-goblin key)))

(defun goblins--in-workspace-p ()
  "Whether this frame shows the workspace: its sidebar, or with the sidebar
hidden, the agent window.  Window parameters belong to the window
configuration, so another tab of the frame is not in the workspace."
  (and (or (get-buffer-window goblins--sidebar-buffer-name)
           (cl-some (lambda (w) (window-parameter w 'goblins-workspace))
                    (window-list nil 'no-minibuf)))
       t))

(defun goblins--main-windows ()
  "This frame's windows other than side windows and the minibuffer."
  (cl-remove-if (lambda (w) (or (window-parameter w 'window-side) (window-minibuffer-p w)))
                (window-list)))

(defun goblins--agent-window ()
  "The workspace's agent window: the one claimed for it, else the leftmost."
  (let ((windows (goblins--main-windows)))
    (or (cl-find-if (lambda (w) (window-parameter w 'goblins-agent)) windows)
        (car (sort windows
                   (lambda (a b) (or (< (window-left-column a) (window-left-column b))
                                     (and (= (window-left-column a) (window-left-column b))
                                          (< (window-top-line a) (window-top-line b))))))))))

(defun goblins--window-children (window)
  (cl-loop for child = (window-child window) then (window-next-sibling child)
           while child collect child))

(defun goblins--area (agent)
  "The goblin's windows: the outermost combination around AGENT made for them,
or AGENT alone.  Windows outside it, such as popups another package split
off below everything, are never used, saved or deleted for a goblin."
  (let ((window agent) area)
    (while (setq window (window-parent window))
      (when (window-parameter window 'goblins-area) (setq area window)))
    (or area
        ;; Deleting other windows rebuilds the combination without its tag;
        ;; the agent's side by side partner is still its own.
        (let ((parent (window-parent agent)))
          (when (and parent (window-combined-p agent t)
                     (not (cl-some (lambda (w) (window-parameter w 'window-side))
                                   (goblins--window-children parent))))
            (set-window-parameter parent 'goblins-area t)
            parent))
        agent)))

(defun goblins--area-windows (agent)
  "The live windows of AGENT's area, AGENT included."
  (let (windows)
    (walk-window-subtree (lambda (w) (push w windows)) (goblins--area agent))
    windows))

(defun goblins--claim-area (agent)
  "Tag the combination holding AGENT that was just made for the goblin's windows."
  (let ((parent (window-parent agent)))
    (when (and parent (not (window-parameter parent 'goblins-area)))
      (set-window-parameter parent 'goblins-area t))))

(defun goblins--right-window ()
  "The most recently used window of the goblin's area other than the agent's."
  (let ((agent (goblins--agent-window)))
    (car (sort (remq agent (goblins--area-windows agent))
               (lambda (a b) (> (window-use-time a) (window-use-time b)))))))

(defun goblins--main-window ()
  "The agent window in the workspace, else the most recently used window."
  (if (goblins--in-workspace-p)
      (goblins--agent-window)
    (car (sort (goblins--main-windows)
               (lambda (a b) (> (window-use-time a) (window-use-time b)))))))

(defun goblins--refuse-agent-window-delete (_window)
  "The `delete-window' parameter of the agent window."
  (user-error "The agent window stays; select another goblin to change it"))

(defun goblins--split-agent-window-aside (window size side)
  "The `split-window' parameter of the agent window WINDOW.
Split it like `split-window', but with the new window right of or below it:
the agent window stays on the left, whichever command splits it."
  (let ((ignore-window-parameters t))
    (split-window window size (pcase side ('left 'right) ('above 'below) (_ side)))))

(defun goblins--release-agent-window (window)
  "Make WINDOW an ordinary window again."
  (set-window-dedicated-p window nil)
  (dolist (parameter '(goblins-agent no-delete-other-windows delete-window split-window))
    (set-window-parameter window parameter nil)))

(defun goblins--set-agent-buffer (window buffer)
  "Show BUFFER in WINDOW and dedicate WINDOW to the agent.
Deleting the other windows keeps it, deleting it is refused, and splitting it
puts the new window right of or below it.  WINDOW also
marks the frame as the workspace, while the sidebar is hidden too."
  (goblins--release-agent-window window)
  (set-window-buffer window buffer)
  (set-window-dedicated-p window t)
  (set-window-parameter window 'goblins-workspace t)
  (set-window-parameter window 'goblins-agent t)
  (set-window-parameter window 'no-delete-other-windows t)
  (set-window-parameter window 'delete-window #'goblins--refuse-agent-window-delete)
  (set-window-parameter window 'split-window #'goblins--split-agent-window-aside))

(defun goblins--agent-buffer-killed ()
  "Keep an agent window whose buffer dies, showing the status buffer instead.
Emacs would delete the dedicated window otherwise."
  (let ((dying (current-buffer)))
    (dolist (window (get-buffer-window-list dying nil t))
      (when (window-parameter window 'goblins-agent)
        (goblins--set-agent-buffer
         window
         (let ((source (and (get-buffer goblins--sidebar-buffer-name)
                            (buffer-local-value 'goblins--sidebar-source
                                                (get-buffer goblins--sidebar-buffer-name)))))
           (if (and (buffer-live-p source) (not (eq source dying)))
               source
             (get-scratch-buffer-create))))))))
(add-hook 'kill-buffer-hook #'goblins--agent-buffer-killed)

(defun goblins--only-agent-window ()
  "Delete the windows of the goblin's area other than the agent window.
Return the agent window."
  (let ((agent (goblins--agent-window)))
    (dolist (window (goblins--area-windows agent))
      (unless (eq window agent) (delete-window window)))
    agent))

(defun goblins--split-agent-window (agent)
  "Split a window off AGENT for the other buffers and return it, or nil.
Right of the agent when AGENT is at least `split-width-threshold' wide, else
below it when at least `split-height-threshold' high, else below it if it
fits at all.  In a frame too small for two windows, nil."
  ;; Always a new combination, never a sibling in one with other windows.
  (let* ((window-combination-limit t)
         (window (cond ((window-splittable-p agent t) (split-window agent nil 'right))
                       ((window-splittable-p agent) (split-window agent nil 'below))
                       ((let ((split-height-threshold 0)) (window-splittable-p agent))
                        (split-window agent nil 'below)))))
    (when window (goblins--claim-area agent))
    window))

;;;;; Saving and restoring a goblin's windows

(defun goblins--view-buffer-p (buffer)
  "Whether BUFFER is one of the views shared between goblins."
  (with-current-buffer buffer
    (derived-mode-p 'goblins-info-mode 'goblins-permissions-mode 'goblins-raid-mode
                    'goblins-messages-mode 'goblins-message-mode)))

(defun goblins--layout-leaf (window)
  "WINDOW's saved state, as a leaf of `goblins--layout-tree', or nil.
A view is saved as the buffer it replaced there, if any."
  (let ((buffer (window-buffer window)))
    (if (not (goblins--view-buffer-p buffer))
        (list :buffer buffer :start (window-start window) :point (window-point window))
      (let ((quit (window-parameter window 'quit-restore)))
        (when-let* (((eq (car quit) 'other))
                    (previous (nth 1 quit))
                    ((buffer-live-p (car previous))))
          (list :buffer (car previous) :start (nth 1 previous) :point (nth 2 previous)))))))

(defun goblins--layout-tree (window agent)
  "The saved form of WINDOW, a window tree with the agent window AGENT.
A leaf is (:agent t) or (:buffer B :start S :point P); a combination is
\(:horizontal H :children ((SHARE . TREE)...)), SHARE its children's sizes."
  (if (window-live-p window)
      (if (eq window agent) (list :agent t) (goblins--layout-leaf window))
    (let* ((horizontal (window-combined-p (window-child window) t))
           (children (cl-loop for child = (window-child window) then (window-next-sibling child)
                              while child
                              for tree = (goblins--layout-tree child agent)
                              when tree
                              collect (cons (window-total-size child horizontal) tree))))
      (if (cdr children)
          (list :horizontal horizontal :children children)
        (cdar children)))))

(defun goblins--layout-live (tree)
  "TREE without the windows whose buffer was killed."
  (cond ((plist-get tree :agent) tree)
        ((plist-get tree :buffer) (and (buffer-live-p (plist-get tree :buffer)) tree))
        (t (let ((children (cl-loop for (share . child) in (plist-get tree :children)
                                    for live = (goblins--layout-live child)
                                    when live collect (cons share live))))
             (if (cdr children)
                 (list :horizontal (plist-get tree :horizontal) :children children)
               (cdar children))))))

(defun goblins--layout-put (window tree)
  "Rebuild TREE in the live WINDOW.  Return the window for the agent, if placed."
  (cond
   ((plist-get tree :agent) window)
   ((plist-get tree :buffer)
    (set-window-buffer window (plist-get tree :buffer))
    (set-window-start window (plist-get tree :start) t)
    (set-window-point window (plist-get tree :point))
    nil)
   (t
    (let* ((horizontal (plist-get tree :horizontal))
           (children (plist-get tree :children))
           (total (float (apply #'+ (mapcar #'car children))))
           (size (window-total-size window horizontal))
           (current window)
           placed)
      ;; Split off each child's share in turn; one that doesn't fit is left out.
      (while (and children current)
        (let* ((child (pop children))
               (next (and children
                          (ignore-errors
                            (let ((window-combination-limit t))
                              (split-window current (max 1 (round (* size (/ (car child) total))))
                                            (if horizontal 'right 'below)))))))
          (push (cons current (cdr child)) placed)
          (setq current next)))
      (let (agent)
        (dolist (entry (nreverse placed) agent)
          (setq agent (or (goblins--layout-put (car entry) (cdr entry)) agent))))))))

(defun goblins--save-layout ()
  "Save the selected goblin's windows, if the workspace shows them."
  (when (and goblins--last-goblin (goblins--in-workspace-p))
    (let ((agent (goblins--agent-window)))
      (puthash goblins--last-goblin
               (goblins--layout-tree (goblins--area agent) agent)
               goblins--layouts))))

(defun goblins--restore-layout (key buffer)
  "Rebuild goblin KEY's saved windows, with BUFFER in the agent window.
Return the agent window."
  (let* ((window (goblins--only-agent-window))
         (outer (window-parent window))
         (tree (goblins--layout-live (gethash key goblins--layouts))))
    (goblins--release-agent-window window)
    (let ((agent (or (and tree (goblins--layout-put window tree))
                     window)))
      ;; Tag the combination built in WINDOW's place as the goblin's.
      (let ((root agent))
        (while (and (window-parent root) (not (eq (window-parent root) outer)))
          (setq root (window-parent root)))
        (unless (window-live-p root)
          (set-window-parameter root 'goblins-area t)))
      (goblins--set-agent-buffer agent buffer)
      agent)))

(defun goblins--forget-stopped-layouts ()
  "Forget the saved windows of this status buffer's goblins that stopped."
  (let ((directory goblins--directory)
        (sessions (append (plist-get goblins--snapshot :sessions) nil)))
    (maphash (lambda (key _)
               (when (and (equal (car key) directory)
                          (member (plist-get (cl-find (cdr key) sessions
                                                      :key (lambda (s) (plist-get s :id))
                                                      :test #'equal)
                                             :state)
                                  '(nil "stopped" "failed")))
                 (remhash key goblins--layouts)))
             goblins--layouts)))
(add-hook 'goblins-snapshot-hook #'goblins--forget-stopped-layouts)

;;;;; Showing buffers

(defun goblins--display-buffer-right (buffer alist)
  "A `display-buffer' action: BUFFER in the right window used last, else in
one split off the agent window."
  (if-let* ((window (goblins--right-window)))
      (window--display-buffer buffer window 'reuse alist)
    (when-let* ((window (goblins--split-agent-window (goblins--agent-window))))
      (window--display-buffer buffer window 'window alist))))

(defun goblins--display-right (buffer)
  "Show BUFFER beside the agent window and select it, splitting if needed.
In a frame too small for two windows it replaces the agent for now.
Outside the workspace, pop it up."
  (if (not (goblins--in-workspace-p))
      (pop-to-buffer buffer)
    (select-window
     (or (goblins--display-buffer-right buffer nil)
         (let ((agent (goblins--agent-window)))
           (goblins--release-agent-window agent)
           (set-window-buffer agent buffer)
           agent))))
  buffer)

(defun goblins--display-main (buffer)
  "Show BUFFER, a view such as info or permissions, beside the agent.
\\[quit-window] there puts back what the window showed before.  Outside the
workspace, pop it up."
  (goblins--display-right buffer))

(defun goblins--show-in-main (buffer)
  "Like `goblins--display-main'."
  (goblins--display-right buffer))

(defun goblins--display-new-agent (buffer)
  "Show BUFFER, a new agent terminal, alone beside the sidebar and select it.
That also hides the status buffer the workspace showed before any agent.
Outside the workspace, `goblins-display-agent-function' shows it."
  (if (goblins--in-workspace-p)
      (let ((window (goblins--only-agent-window)))
        (goblins--save-layout)
        (goblins--set-agent-buffer window buffer)
        (select-window window))
    (funcall goblins-display-agent-function buffer))
  buffer)

(defun goblins--exec-summary (session)
  "SESSION's live shells and commands, like \" · 1 shell · tramp\", or \"\"."
  (let ((shells (or (plist-get session :shells) 0))
        (execs (or (plist-get session :execs) 0)))
    (propertize
     (concat (if (> shells 0) (format " · %d shell%s" shells (if (= shells 1) "" "s")) "")
             (if (> execs 0) " · tramp" ""))
     'face 'goblins-dim)))

(defun goblins--enter-goblin (source id &optional attach)
  "Show goblin ID of SOURCE's server in the workspace: its agent terminal,
attached if ATTACH and needed, and its saved windows.  Without a terminal
the status buffer holds the agent's place."
  (let* ((key (cons (buffer-local-value 'goblins--directory source) id))
         (terminal (with-current-buffer source (goblins--terminal-buffer id))))
    (goblins--note-selected key)
    (let ((agent (goblins--restore-layout key (or terminal source))))
      (when (and attach (not terminal))
        (goblins--attach source id (lambda (b) (goblins--set-agent-buffer agent b))))
      (select-window agent))))

(defun goblins-select-goblin (source id &optional right attach)
  "Show goblin ID of SOURCE's daemon, and return the buffer shown for it.
In the workspace the windows of the goblin shown so far are saved, and this
goblin's agent terminal and saved windows come back; RIGHT then shows beside
the agent.  Without an Emacs terminal for the goblin, ATTACH attaches one.
Outside the workspace RIGHT is popped up, or the terminal is shown by
`goblins-display-agent-function'."
  (let* ((key (cons (buffer-local-value 'goblins--directory source) id))
         (terminal (with-current-buffer source (goblins--terminal-buffer id))))
    (cond
     ((not (goblins--in-workspace-p))
      (cond (right (pop-to-buffer right))
            (terminal (funcall goblins-display-agent-function terminal))
            (attach (goblins--attach source id goblins-display-agent-function))))
     (t
      (if (equal key goblins--last-goblin)
          (let ((agent (goblins--agent-window)))
            (cond ((and terminal (not (eq (window-buffer agent) terminal)))
                   (goblins--set-agent-buffer agent terminal))
                  ((and attach (not terminal))
                   (goblins--attach source id (lambda (b) (goblins--set-agent-buffer agent b)))))
            (select-window agent))
        (goblins--save-layout)
        (goblins--enter-goblin source id attach))
      (when right (goblins--display-right right))
      (goblins--popup-follow source id)
      (or right (window-buffer (goblins--agent-window)))))))

(defun goblins--enter-external (buffer)
  "Show BUFFER, an external agent, in the workspace's agent window, with its
saved windows."
  (goblins--note-selected (cons 'external buffer))
  (select-window (goblins--restore-layout (cons 'external buffer) buffer)))

(defun goblins-select-external (buffer)
  "Show BUFFER, an external agent, as `goblins-select-goblin' shows a goblin.
In the workspace the windows of the goblin shown so far are saved, and
BUFFER's saved windows come back; outside it,
`goblins-display-agent-function' shows BUFFER."
  (cond
   ((not (goblins--in-workspace-p)) (funcall goblins-display-agent-function buffer))
   ((equal (cons 'external buffer) goblins--last-goblin)
    (let ((agent (goblins--agent-window)))
      (unless (eq (window-buffer agent) buffer) (goblins--set-agent-buffer agent buffer))
      (select-window agent)))
   (t (goblins--save-layout)
      (goblins--enter-external buffer)))
  ;; No request waits for an external agent.
  (goblins--popup-close)
  buffer)

(defun goblins--attach (source id display)
  "Attach a new terminal to running goblin ID of SOURCE's server, shown by DISPLAY.
If attached elsewhere, offer to detach and return nil without attaching."
  (with-current-buffer source
    (let ((session (goblins--snapshot-session goblins--snapshot id)))
      (unless session (user-error "The daemon no longer retains this goblin"))
      (when (member (plist-get session :state) '("stopped" "failed"))
        (user-error "This goblin has finished"))
      (unless (goblins--detach-before-attach source id)
        (goblins--open-terminal
         id (plist-get session :agent_name)
         (if-let* ((directory (goblins--session-directory session)))
             (file-name-as-directory (goblins--host-file goblins--directory directory))
           default-directory)
         display)))))

(defun goblins-open-session (source id)
  "Show the terminal of session ID of SOURCE's server, attaching if needed.
In the workspace the goblin's saved windows come back beside it."
  (goblins-select-goblin source id nil t))

(defun goblins--describe-keys (title groups)
  "Show TITLE and GROUPS of (HEADING (KEY . DESCRIPTION)...) in a help window."
  (with-help-window "*Goblins Keys*"
    (with-current-buffer standard-output
      (insert (propertize title 'face 'bold) "\n")
      (dolist (group groups)
        (insert "\n" (propertize (car group) 'face 'goblins-heading) "\n")
        (dolist (key (cdr group))
          (insert "  " (propertize (format "%-8s" (car key)) 'face 'help-key-binding)
                  " " (cdr key) "\n"))))))

(defun goblins--view-goto (position)
  "Move point, and the point of every window showing this buffer, to POSITION."
  (goto-char position)
  (dolist (window (get-buffer-window-list (current-buffer) nil t))
    (set-window-point window position)))

(defun goblins--view-buffer (name mode render source session)
  "Return buffer NAME in MODE, rendered by RENDER, for SESSION on SOURCE."
  (let ((buffer (get-buffer-create name)))
    (with-current-buffer buffer
      (unless (derived-mode-p mode) (funcall mode))
      (unless (and (eq goblins--view-source source)
                   (equal goblins--view-session session))
        (setq goblins--view-source source goblins--view-session session)
        (setq-local goblins--view-fresh t))
      (setq goblins--view-render render)
      (setq goblins--directory (buffer-local-value 'goblins--directory source))
      ;; Never a /goblins: directory inherited from where it was opened.
      (setq default-directory (expand-file-name "~/"))
      (funcall render))
    buffer))

(defvar-local goblins--view-fresh nil
  "Non-nil until the view has rendered once for its current goblin.")

(defun goblins--views-after-snapshot ()
  "Re-render the views of the status buffer that just changed."
  (let ((source (current-buffer)))
    (dolist (buffer (buffer-list))
      (when (eq (buffer-local-value 'goblins--view-source buffer) source)
        (with-current-buffer buffer
          (when goblins--view-render
            (condition-case err (funcall goblins--view-render)
              (error (message "goblins view: %s" (error-message-string err))))))))))
(add-hook 'goblins-snapshot-hook #'goblins--views-after-snapshot)

;;;; Info

(defcustom goblins-info-section-functions
  '(goblins--info-packages goblins--info-grants goblins--info-permissions goblins--info-raid)
  "Functions that insert sections of the info view.
Each is called with the session record and the snapshot, with point at the
end of the buffer.  Add your own to show more."
  :type '(repeat function) :group 'goblins)

(defun goblins--info-heading (text)
  (insert "\n" (propertize text 'face 'goblins-heading) "\n"))

(defun goblins--info-row (label value)
  "Insert LABEL and VALUE unless VALUE is empty."
  (unless (or (null value) (equal value "") (eq value :null))
    (insert "  " (propertize (format "%-15s" label) 'face 'goblins-key)
            (goblins--safe value) "\n")))

(defun goblins--yes-no (value)
  (if (eq value t) "yes" "no"))

(defun goblins--info-terminal (session)
  (let ((flags (delq nil
                     (list (and (eq (plist-get session :terminal_attached) t) "attached")
                           (and (eq (plist-get session :terminal_detached) t) "launched detached")
                           (and (eq (plist-get session :terminal_complete) t) "output complete")
                           (and (eq (plist-get session :terminal_interrupted) t) "interrupted")
                           (and (eq (plist-get session :pty_eof) t) "pty closed")))))
    (if flags (string-join flags ", ") "idle")))

(defun goblins--info-packages (session _snapshot)
  (let ((startup (append (plist-get session :initial_packages) nil))
        (granted (append (plist-get session :packages) nil))
        (auto (append (plist-get session :auto_approve) nil)))
    (goblins--info-heading "Packages")
    (goblins--info-row "Startup" (string-join startup ", "))
    (goblins--info-row "Granted" (string-join granted ", "))
    ;; Granted on request without asking: copied from the goblin's creator.
    (goblins--info-row "Auto" (string-join auto ", "))
    (unless (or startup granted auto) (insert "  none\n"))))

(defun goblins--info-grants (session _snapshot)
  "Show the destination, access mode and kind of each grant in SESSION."
  (let ((grants (goblins-api-session-grants (goblins-api-session session))))
    (unless (seq-empty-p grants)
      (goblins--info-heading "Path grants")
      (seq-doseq (raw grants)
        (let ((grant (goblins-api-path-grant raw)))
          (goblins--info-row
           (if (eq (goblins-api-path-grant-readonly grant) t) "read-only" "read-write")
           (format "%s  %s" (goblins-api-path-grant-kind grant)
                   (goblins-api-path-grant-path grant))))))))

(defun goblins--info-permissions (session snapshot)
  (let ((records (cl-remove-if-not
                  (lambda (r) (equal (plist-get r :session) (plist-get session :id)))
                  (append (plist-get snapshot :permissions) nil))))
    (goblins--info-heading (format "Permission requests (%d)" (length records)))
    (if (null records)
        (insert "  none\n")
      (dolist (record (reverse records))
        (insert "  " (goblins--permission-glyph record) " "
                (propertize (format "%-18s" (goblins--request-subject record))
                            'face 'goblins-key)
                (goblins--request-state record)
                (let ((kind (plist-get record :kind)))
                  (if (member kind '(nil "package")) ""
                    (format "  (%s)" (goblins--safe kind))))
                "\n")))))

(defun goblins--info-raid (session snapshot)
  (when-let* ((raid (plist-get session :raid))
              ((listp raid))
              (id (plist-get raid :id)))
    (goblins--info-heading "Raid")
    (goblins--info-row "Name" (plist-get raid :name))
    (goblins--info-row "Role" (plist-get raid :role))
    (let ((record (cl-find id (append (plist-get snapshot :raids) nil)
                           :key (lambda (r) (plist-get r :id)) :test #'equal)))
      (if (or (eq (plist-get raid :paused) t) (eq (plist-get record :paused) t))
          (goblins--info-row "Owner"
                             (format "none: paused%s"
                                     (if-let* ((former (plist-get record :former_owner))
                                               ((stringp former)))
                                         (format " since %s left"
                                                 (goblins--session-label snapshot former))
                                       "")))
        (goblins--info-row "Owner" (goblins--session-label snapshot (plist-get raid :owner))))
      (when record
        (goblins--info-row "Members"
                           (string-join
                            (mapcar (lambda (m) (goblins--safe (plist-get m :agent_name)))
                                    (append (plist-get record :members) nil))
                            ", "))))))

(defun goblins--info-render ()
  (let* ((inhibit-read-only t)
         (line (line-number-at-pos))
         (snapshot (goblins--view-snapshot))
         (session (goblins--view-session-record)))
    (erase-buffer)
    (cond
     ((null snapshot)
      (insert (propertize "Not connected to the server\n" 'face 'goblins-dim)))
     ((null session)
      (insert (propertize "The daemon no longer retains this goblin\n" 'face 'goblins-dim)))
     (t
      (let ((state (plist-get session :state)))
        (insert (propertize (goblins--safe (plist-get session :agent_name)) 'face 'bold)
                "  " (goblins--state-glyph state) " " (goblins--safe state) "\n"))
      (when-let* ((description (plist-get session :description))
                  ((not (equal description ""))))
        (insert (propertize (goblins--safe description) 'face 'goblins-dim) "\n"))
      (insert "\n")
      (goblins--info-row "Activity" (or (plist-get session :agent_state) "unknown"))
      (goblins--info-row "" (goblins--activity-problem session))
      (goblins--info-row "Session" (plist-get session :id))
      (goblins--info-row "Directory" (let ((cwd (plist-get session :cwd)))
                                       (and (stringp cwd) (abbreviate-file-name cwd))))
      (goblins--info-row "Worktree" (when-let* ((worktree (goblins--session-worktree session)))
                                      (format "%s (%s)" (plist-get worktree :label)
                                              (abbreviate-file-name (plist-get worktree :path)))))
      (goblins--info-row "Configuration" (plist-get session :name))
      (goblins--info-row "Manifest" (plist-get session :configuration))
      (goblins--info-row "Created by" (goblins--created-by session))
      (goblins--info-row "Dev shell" (plist-get session :dev_shell))
      (goblins--info-row "Docker" (if (eq (plist-get session :docker_enabled) t)
                                      (format "enabled%s" (if-let* ((scope (plist-get session :scope)))
                                                              (format " (scope %s)" scope) ""))
                                    "disabled"))
      (goblins--info-row "Resumed from" (plist-get session :recreated_from))
      (goblins--info-row "Skipped"
                         (mapconcat (lambda (s) (format "%s (%s)" (plist-get s :name) (plist-get s :reason)))
                                    (plist-get session :skipped) "; "))
      (goblins--info-row "Terminal" (goblins--info-terminal session))
      (goblins--info-row "Emacs buffer"
                         (when-let* ((buffer (with-current-buffer goblins--view-source
                                               (goblins--terminal-buffer goblins--view-session))))
                           (buffer-name buffer)))
      (goblins--info-row "Exit code" (and (integerp (plist-get session :exit_code))
                                          (number-to-string (plist-get session :exit_code))))
      (goblins--info-row "Stop reason" (plist-get session :stop_reason))
      (goblins--info-row "Detail" (plist-get session :detail))
      (dolist (function goblins-info-section-functions)
        (funcall function session snapshot))))
    (goto-char (point-min))
    (forward-line (1- line))))

(defvar goblins-info-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "g") #'goblins-info-refresh)
    (define-key map (kbd "q") #'quit-window)
    map))

(with-eval-after-load 'evil
  (evil-set-initial-state 'goblins-info-mode 'motion)
  (evil-define-key* 'motion goblins-info-mode-map (kbd "q") #'quit-window))

(define-derived-mode goblins-info-mode special-mode "Goblins-Info"
  "Everything the daemon knows about one goblin."
  (setq-local header-line-format " Goblin info   q back")
  (visual-line-mode 1)
  (setq-local revert-buffer-function (lambda (&rest _) (goblins-info-refresh))))

(defun goblins-info-refresh ()
  "Redraw the info view from the current snapshot."
  (interactive)
  (goblins--info-render))

(defun goblins-info-buffer (source session)
  "Return the info buffer for SESSION, an ID in SOURCE's snapshot."
  (goblins--view-buffer goblins--info-buffer-name #'goblins-info-mode
                        #'goblins--info-render source session))

;;;; Permissions

(defun goblins--permission-glyph (record)
  (pcase (plist-get record :state)
    ("pending" (propertize "?" 'face 'goblins-attention))
    ("ready" (propertize "✓" 'face 'goblins-state-running))
    ((or "denied" "failed") (propertize "✗" 'face 'goblins-state-failed))
    ((or "cancelled" "withdrawn") (propertize "⊘" 'face 'goblins-dim))
    (_ (propertize "…" 'face 'goblins-dim))))

(defun goblins--permission-outcome (record)
  (pcase (plist-get record :state)
    ("ready" "accepted, ready")
    ("realizing" "accepted, provisioning")
    (_ (goblins--request-state record))))

(defun goblins--permission-heading (record)
  (format "  %s %s  %s%s"
          (goblins--permission-glyph record)
          (propertize (goblins--request-subject record) 'font-lock-face 'goblins-key)
          (propertize (goblins--permission-outcome record) 'font-lock-face 'goblins-dim)
          (let ((kind (plist-get record :kind)))
            (if (member kind '(nil "package")) ""
              (propertize (format "  (%s)" (goblins--safe kind)) 'font-lock-face 'goblins-dim)))))

(defun goblins--find-request-section (id)
  (cl-labels ((walk (section)
                (or (and (object-of-class-p section 'goblins-request-section)
                         (equal (oref section value) id)
                         section)
                    (cl-some #'walk (oref section children)))))
    (and magit-root-section (walk magit-root-section))))

(defvar-local goblins--permissions-seen nil
  "IDs of the pending requests this view has already focused.")

(defun goblins--permissions-render ()
  "Redraw the permissions view, focusing a new or the first pending request."
  (let* ((inhibit-read-only t)
         (snapshot (goblins--view-snapshot))
         (session (goblins--view-session-record))
         (section (and magit-root-section (magit-current-section)))
         (ident (and section (magit-section-ident section)))
         (offset (and section (- (point) (oref section start))))
         (records (cl-remove-if-not
                   (lambda (r) (equal (plist-get r :session) goblins--view-session))
                   (append (plist-get snapshot :permissions) nil)))
         (pending (cl-remove-if-not (lambda (r) (equal (plist-get r :state) "pending")) records))
         (history (reverse (cl-remove-if (lambda (r) (equal (plist-get r :state) "pending"))
                                         records)))
         (arrived (cl-find-if-not (lambda (r) (member (plist-get r :id) goblins--permissions-seen))
                                  pending)))
    (erase-buffer)
    (magit-insert-section (goblins-section 'permissions)
      (insert (propertize (if session (goblins--safe (plist-get session :agent_name))
                            (if snapshot "Goblin no longer retained" "Not connected to the server"))
                          'font-lock-face 'bold)
              (if session
                  (concat "  " (goblins--state-glyph (plist-get session :state))
                          " " (goblins--safe (plist-get session :state)))
                "")
              "\n\n")
      (magit-insert-section (goblins-section 'current)
        (magit-insert-heading
          (propertize (if (> (length pending) 1)
                          (format "Current requests (%d)" (length pending))
                        "Current request")
                      'font-lock-face 'magit-section-heading))
        (if (null pending)
            (insert (propertize "  Nothing waiting for a decision\n" 'font-lock-face 'goblins-dim))
          (dolist (record pending)
            (goblins--insert-request record t nil (goblins--permission-heading record)))
          (insert (propertize "  a accept   d deny\n" 'font-lock-face 'goblins-dim)))
        (insert "\n"))
      (magit-insert-section (goblins-section 'history)
        (magit-insert-heading
          (propertize (format "History (%d)" (length history))
                      'font-lock-face 'magit-section-heading))
        (if (null history)
            (insert (propertize "  No earlier requests\n" 'font-lock-face 'goblins-dim))
          (dolist (record history)
            (goblins--insert-request record t t (goblins--permission-heading record))))))
    ;; Apply the folded flags of the history entries to display overlays.
    (magit-section-show magit-root-section)
    (goto-char (point-min))
    (let ((focus (or (and arrived (goblins--find-request-section (plist-get arrived :id)))
                     (and goblins--view-fresh pending
                          (goblins--find-request-section (plist-get (car pending) :id))))))
      (cond
       (focus (goblins--view-goto (oref focus start)))
       ((and ident (magit-get-section ident))
        (let ((restored (magit-get-section ident)))
          (goblins--view-goto (min (+ (oref restored start) offset)
                                   (max (point-min) (1- (oref restored end))))))))
      ;; Settled requests never become pending again, so only pending IDs matter.
      (setq goblins--permissions-seen (mapcar (lambda (r) (plist-get r :id)) pending)
            goblins--view-fresh nil))))

(defun goblins--review-request (source record)
  "Show RECORD, a pending request of SOURCE's server, with all its details,
for a decision there."
  (let ((buffer (goblins-permissions-buffer source (plist-get record :session))))
    (goblins--display-main buffer)
    (with-current-buffer buffer
      (when-let* ((section (goblins--find-request-section (plist-get record :id))))
        (magit-section-show section)
        (goblins--view-goto (oref section start))))))

(defun goblins-permissions-decide (approved)
  "Decide the request at point, else the only pending one.
Accept it when APPROVED is non-nil, otherwise deny it."
  (let* ((section (magit-current-section))
         (at-point (and section (object-of-class-p section 'goblins-request-section)
                        (equal (plist-get (oref section record) :state) "pending")
                        section))
         (record (or (and at-point (oref at-point record))
                     (let ((pending (cl-remove-if-not
                                     (lambda (r)
                                       (and (equal (plist-get r :session) goblins--view-session)
                                            (equal (plist-get r :state) "pending")))
                                     (append (plist-get (goblins--view-snapshot) :permissions) nil))))
                       (if (cdr pending)
                           (user-error "Place point on the request to decide")
                         (car pending))))))
    (unless record (user-error "No pending request for this goblin"))
    (with-current-buffer goblins--view-source
      (goblins--decide-record record approved
                              (and at-point (goblins--section-shows-p at-point))))))

(defun goblins-permissions-accept ()
  "Accept the current request."
  (interactive)
  (goblins-permissions-decide t))

(defun goblins-permissions-deny ()
  "Deny the current request."
  (interactive)
  (goblins-permissions-decide nil))

(defun goblins-permissions-toggle ()
  "Fold or unfold the section at point."
  (interactive)
  (when-let* ((section (magit-current-section)))
    (magit-section-toggle section)))

(defvar goblins-permissions-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map magit-section-mode-map)
    (define-key map (kbd "a") #'goblins-permissions-accept)
    (define-key map (kbd "d") #'goblins-permissions-deny)
    (define-key map (kbd "RET") #'goblins-permissions-toggle)
    (define-key map (kbd "g") #'goblins-permissions-refresh)
    (define-key map (kbd "q") #'quit-window)
    map))

(with-eval-after-load 'evil
  (evil-set-initial-state 'goblins-permissions-mode 'motion)
  (evil-define-key* 'motion goblins-permissions-mode-map
    (kbd "j") #'magit-section-forward
    (kbd "k") #'magit-section-backward
    (kbd "a") #'goblins-permissions-accept
    (kbd "d") #'goblins-permissions-deny
    (kbd "RET") #'goblins-permissions-toggle
    (kbd "TAB") #'goblins-permissions-toggle
    (kbd "<tab>") #'goblins-permissions-toggle
    (kbd "gr") #'goblins-permissions-refresh
    (kbd "q") #'quit-window))

(define-derived-mode goblins-permissions-mode magit-section-mode "Goblins-Permissions"
  "Requests of one goblin: the current one focused, then the history.
\\<goblins-permissions-mode-map>
\\[goblins-permissions-accept] accepts and \\[goblins-permissions-deny] denies the request at point.
\\[goblins-permissions-toggle] folds a request, \\[quit-window] goes back."
  (setq-local header-line-format " Permissions   a accept   d deny   RET fold   q back")
  (setq-local revert-buffer-function (lambda (&rest _) (goblins-permissions-refresh))))

(defun goblins-permissions-refresh ()
  "Redraw the permissions view from the current snapshot."
  (interactive)
  (goblins--permissions-render))

(defun goblins-permissions-buffer (source session)
  "Return the permissions buffer for SESSION, an ID in SOURCE's snapshot."
  (goblins--view-buffer goblins--permissions-buffer-name #'goblins-permissions-mode
                        #'goblins--permissions-render source session))

;;;; Request popup
;;
;; A small window at the bottom with what waits for your decision.  First
;; files a goblin's editor asks to open here (see `goblins-editor-approval'),
;; from any goblin, wherever you are.  Then the selected goblin's pending
;; permission request: what it asks for and why, which opens when you select a
;; goblin that is waiting and when the goblin on the left asks for something.
;; It never takes the focus, isn't remembered, and closes once nothing waits.

(defcustom goblins-request-popups t
  "Whether the workspace pops up the selected goblin's pending request."
  :type 'boolean :group 'goblins)

(defconst goblins--popup-buffer-name "*Goblins Request*")

(defvar goblins--pending-edits nil
  "Files goblins' editors asked to open, waiting for approval, oldest first.
Each is a plist: :goblin (a label), :files (file names), :approve and :deny
\(functions that settle it) and :live (a function, nil once the requester
has gone).")

(defun goblins--live-edits ()
  "`goblins--pending-edits' without those whose requester has gone."
  (setq goblins--pending-edits
        (cl-remove-if-not (lambda (edit) (funcall (plist-get edit :live)))
                          goblins--pending-edits)))

(defun goblins--pending-requests (snapshot id)
  "The pending permission requests of session ID in SNAPSHOT, oldest first."
  (cl-remove-if-not (lambda (r) (and (equal (plist-get r :session) id)
                                     (equal (plist-get r :state) "pending")))
                    (append (plist-get snapshot :permissions) nil)))

(defun goblins--popup-preview (record)
  "One line about RECORD's preview, or nil."
  (cond
   ((goblins--awaiting-preview-p record) "evaluating the refresh; its preview follows")
   ((when-let* ((preview (plist-get record :preview))
                (text (or (plist-get preview :description) (plist-get preview :error))))
      (car (split-string text "\n"))))))

(defun goblins--waiting (count)
  (if (> count 1)
      (propertize (format "   1 of %d waiting" count) 'face 'goblins-attention)
    ""))

(defun goblins--popup-insert-edit (edit count)
  (insert (propertize (goblins--safe (plist-get edit :goblin)) 'face 'bold)
          " wants to open in Emacs" (goblins--waiting count) "\n")
  (dolist (file (plist-get edit :files))
    (insert "    " (propertize (goblins--safe file) 'face 'goblins-key) "\n"))
  (insert (propertize "a open   d refuse   q later" 'face 'goblins-dim)))

(defun goblins--popup-insert-host-command (session pending)
  "The popup for a host command: each part on its own field, the command
wrapped instead of one long heading.  The fields come from the preview's
structured values, which the daemon escaped: no request text can add a
line or a field."
  (let* ((record (car pending))
         (preview (plist-get record :preview))
         (description (or (plist-get preview :description) "")))
    (insert (propertize (goblins--safe (or (plist-get session :agent_name)
                                           (plist-get record :agent_name)))
                        'face 'bold)
            " asks to run a command on the host"
            (goblins--waiting (length pending))
            "\n")
    (when-let* ((name (plist-get preview :name)))
      (goblins--wrapped-field "Name:" name))
    (goblins--wrapped-field "Command:" (plist-get preview :command))
    (goblins--wrapped-field "Directory:" (plist-get preview :directory))
    (seq-doseq (variable (plist-get preview :environment))
      (goblins--wrapped-field "Variable:" variable))
    (goblins--wrapped-field "Time limit:" (plist-get preview :time_limit))
    (goblins--wrapped-field "Reason:" (plist-get record :reason))
    ;; The daemon's warning, its first line.
    (insert "    " (propertize (goblins--safe (car (split-string description "\n")))
                               'face 'goblins-dim)
            "\n")
    (insert (propertize "a accept   d deny   p all requests   q close" 'face 'goblins-dim))))

(defun goblins--popup-insert-raid-owner (pending)
  "The popup for a paused raid: the raid, its former owner and its members,
from the daemon's preview, and the keys that resume or dissolve it."
  (let* ((record (car pending))
         (preview (plist-get record :preview)))
    (insert (propertize (format "raid %s" (goblins--safe (plist-get preview :name)))
                        'face 'bold)
            " is paused"
            (goblins--waiting (length pending))
            "\n")
    (goblins--field "Reason:" (plist-get record :reason))
    (goblins--insert-raid-owner-fields preview)
    (insert (propertize "o new owner   x dissolve   k dissolve and stop members   q close"
                        'face 'goblins-dim))))

(defun goblins--popup-insert-request (session pending)
  (let ((record (car pending)))
    (cond ((equal (plist-get record :kind) "raid-owner")
           (goblins--popup-insert-raid-owner pending))
          ((and (equal (plist-get record :kind) "host-command")
                (plist-get (plist-get record :preview) :command))
           (goblins--popup-insert-host-command session pending))
          ((equal (plist-get record :kind) "port")
           (goblins--popup-insert-port session pending))
          (t (goblins--popup-insert-permission session pending)))))

(defvar-local goblins--popup-listeners nil
  "(SOURCE REQUEST-ID . LISTING): what listens in the network of the port
request the popup shows, a `ports.list' result, `reading' while it is read,
or why it could not be read.")

(defun goblins--popup-port-listeners (record)
  "What listens in the network of RECORD's goblin: a `ports.list' result, the
symbol `reading' while it is read, or why it could not be read.  It is read
once per request and daemon, in the background, and the popup redraws when
it arrives."
  (let ((key (list goblins--view-source (plist-get record :id)))
        (popup (current-buffer)))
    (if (and (consp goblins--popup-listeners)
             (eq (nth 0 goblins--popup-listeners) (nth 0 key))
             (equal (nth 1 goblins--popup-listeners) (nth 1 key)))
        (nthcdr 2 goblins--popup-listeners)
      (setq goblins--popup-listeners (append key 'reading))
      (if (not (buffer-live-p goblins--view-source))
          (setq goblins--popup-listeners (append key "disconnected"))
        (goblins--ports-scan-start
         goblins--view-source (cons 'session (plist-get record :session))
         (lambda (result)
           (when (buffer-live-p popup)
             (with-current-buffer popup
               (when (and (eq (nth 0 goblins--popup-listeners) (nth 0 key))
                          (equal (nth 1 goblins--popup-listeners) (nth 1 key)))
                 (setq goblins--popup-listeners (append key result))
                 (goblins--popup-render)))))))
      (nthcdr 2 goblins--popup-listeners))))

(defun goblins--popup-insert-port (session pending)
  "The popup for a port request: what it asks for and why, what listens on
the goblin's port now, and whether a Goblins forward holds its host side."
  (let* ((record (car pending))
         (snapshot (goblins--view-snapshot))
         (conflict (goblins--port-conflict snapshot record))
         (listeners (goblins--popup-port-listeners record)))
    (pcase-let ((`(,address ,port ,goblin) (goblins--port-request-sides record)))
      (insert (propertize (goblins--safe (or (plist-get session :agent_name)
                                             (plist-get record :agent_name)))
                          'face 'bold)
              " asks to forward a port"
              (goblins--waiting (length pending))
              "\n")
      (goblins--field "Wants:" (format "%s → %s" (goblins--port-endpoint (or address "127.0.0.1") port)
                                       goblin))
      (goblins--field "Reason:" (plist-get record :reason))
      (insert (format "    %-12s" "Right now:")
              (cond ((eq listeners 'reading) (propertize "reading…" 'face 'goblins-dim))
                    ((stringp listeners)
                     (propertize (concat "not read: " listeners) 'face 'goblins-dim))
                    (t (let ((state (goblins--ports-listening listeners goblin)))
                         (pcase (car state)
                           ('live (propertize (format "● %s is listening: %s" goblin
                                                      (goblins--ports-program (cdr state)))
                                              'face 'goblins-port-live))
                           ('idle (propertize (format "◌ nothing listens on %s yet" goblin)
                                              'face 'goblins-port-idle))
                           (_ (propertize (format "%s is not among the listeners shown" goblin)
                                          'face 'goblins-dim))))))
              "\n")
      (insert (format "    %-12s" "Host side:")
              (if conflict
                  (concat (propertize (concat "✕ " conflict) 'face 'goblins-port-exposed)
                          (if-let* ((free (and port (goblins--port-free-after snapshot address port))))
                              (propertize (format "; %s had no Goblins forward" free) 'face 'goblins-dim)
                            ""))
                (propertize (format "no Goblins forward holds %s"
                                    (goblins--port-endpoint (or address "127.0.0.1") port))
                            'face 'goblins-port-live))
              "\n")
      (insert (propertize (concat (if conflict "" "a forward as asked   ")
                                  "h other host side   0 any free host port   d deny   p all requests   q close")
                          'face 'goblins-dim)))))

(defun goblins--popup-insert-permission (session pending)
  (let ((record (car pending)))
    (insert (propertize (goblins--safe (or (plist-get session :agent_name)
                                           (plist-get record :agent_name)))
                        'face 'bold)
            " asks for "
            (propertize (goblins--safe (plist-get record :package)) 'face 'goblins-key)
            (let ((kind (plist-get record :kind)))
              (if (member kind '(nil "package")) ""
                (propertize (format " (%s)" (goblins--safe kind)) 'face 'goblins-dim)))
            (goblins--waiting (length pending))
            "\n")
    (goblins--field "Reason:" (plist-get record :reason))
    (when-let* ((preview (goblins--popup-preview record)))
      (goblins--field "Preview:" preview))
    (when-let* ((message (plist-get record :message)))
      (goblins--field "Message:" message))
    (insert (propertize "a accept   d deny   p all requests   q close" 'face 'goblins-dim))))

(defun goblins--popup-requests ()
  "The selected goblin's pending requests the popup shows, or nil."
  (and goblins-request-popups
       (goblins--pending-requests (goblins--view-snapshot) goblins--view-session)))

(defun goblins--popup-render ()
  "Redraw the popup: an edit waiting for approval first, else the goblin's
request.  Close it once nothing waits."
  (let ((inhibit-read-only t)
        (edits (goblins--live-edits))
        (pending (goblins--popup-requests)))
    (erase-buffer)
    (cond (edits (goblins--popup-insert-edit (car edits) (length edits)))
          (pending (goblins--popup-insert-request (goblins--view-session-record) pending)))
    (goto-char (point-min))
    (when-let* ((window (get-buffer-window (current-buffer) t)))
      (if (or edits pending)
          (fit-window-to-buffer window 12 2)
        (delete-window window)))))

(defun goblins--popup-buffer ()
  "The popup buffer, created if needed."
  (let ((buffer (get-buffer-create goblins--popup-buffer-name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'goblins-request-popup-mode)
        (goblins-request-popup-mode)
        (setq default-directory (expand-file-name "~/")))
      (setq goblins--view-render #'goblins--popup-render))
    buffer))

(defun goblins--popup-display (buffer)
  "Render BUFFER and pop it up at the bottom, without selecting it.
Return BUFFER, or nil and close the popup when nothing waits."
  (with-current-buffer buffer (goblins--popup-render))
  (if (zerop (buffer-size buffer))
      (progn (goblins--popup-close) nil)
    (display-buffer buffer
                    '((display-buffer-in-side-window)
                      (side . bottom) (slot . 0)
                      (window-height . (lambda (w) (fit-window-to-buffer w 12 2)))
                      (window-parameters (no-delete-other-windows . t))))
    buffer))

(defun goblins--popup-show (source id)
  "Pop up what waits, with goblin ID of SOURCE's daemon as the selected goblin."
  (goblins--view-buffer goblins--popup-buffer-name #'goblins-request-popup-mode
                        #'goblins--popup-render source id)
  (goblins--popup-display (goblins--popup-buffer)))

(defun goblins--popup-edits-changed ()
  "Pop up an edit that arrived, or move on after one was settled."
  (goblins--popup-display (goblins--popup-buffer)))

(defun goblins--popup-close ()
  "Close the request popup if it is shown."
  (when-let* ((window (get-buffer-window goblins--popup-buffer-name t)))
    (delete-window window)))

(defun goblins--popup-follow (source id)
  "Show what waits after goblin ID was selected, or close the popup."
  (goblins--popup-show source id))

(defun goblins--popup-on-request (record)
  "Pop up RECORD, a request that became pending, if the selected goblin asks."
  (when (and goblins-request-popups (goblins--in-workspace-p)
             (equal goblins--last-goblin (cons goblins--directory (plist-get record :session))))
    (goblins--popup-show (current-buffer) (plist-get record :session))))
(add-hook 'goblins-request-hook #'goblins--popup-on-request)

(defun goblins-request-popup ()
  "Pop up what waits for your decision: files a goblin's editor wants to open,
else the pending request of this goblin terminal's goblin, or of the goblin
selected in the workspace."
  (interactive)
  (let ((goblin (cond (goblins--session-key
                       (cons (goblins--status-buffer (car goblins--session-key))
                             (nth 2 goblins--session-key)))
                      ((goblins--selected-directory)
                       (cons (goblins--status-buffer (goblins--selected-directory))
                             (cdr goblins--last-goblin))))))
    (unless (if goblin
                (goblins--popup-show (car goblin) (cdr goblin))
              (goblins--popup-edits-changed))
      (message "Nothing waiting for a decision"))))

(defun goblins--shown-popup ()
  "The request popup: this buffer, else the shown one; or a user error."
  (cond ((derived-mode-p 'goblins-request-popup-mode) (current-buffer))
        ((get-buffer-window goblins--popup-buffer-name) (get-buffer goblins--popup-buffer-name))
        (t (user-error "Nothing waiting for a decision"))))

(defun goblins--popup-decide (approved)
  (with-current-buffer (goblins--shown-popup)
    (if-let* ((edit (car (goblins--live-edits))))
        (funcall (plist-get edit (if approved :approve :deny)))
      (let ((record (car (goblins--popup-requests))))
        (unless record (user-error "Nothing waiting for a decision"))
        (with-current-buffer goblins--view-source
          ;; The popup shows a host command whole from its structured fields.
          (let ((side (and approved (goblins--port-approval-side record nil))))
            (apply #'goblins--decide-record record approved
                   (and (plist-get (plist-get record :preview) :command) t)
                   (and side (list side)))))))))

(defun goblins--popup-port-decide (side)
  "Approve the shown popup's port request with SIDE, a function of the
request that returns the host side to forward."
  (with-current-buffer (goblins--shown-popup)
    (let ((record (and (not (goblins--live-edits)) (car (goblins--popup-requests)))))
      (unless (equal (plist-get record :kind) "port")
        (user-error "The popup shows no port request"))
      (with-current-buffer goblins--view-source
        (goblins--decide-record record t nil (funcall side record))))))

(defun goblins-request-popup-host-side ()
  "Approve the popup's port request with a host side you type."
  (interactive)
  (goblins--popup-port-decide
   (lambda (record)
     (or (goblins--port-approval-side record t) (user-error "Give a host side")))))

(defun goblins-request-popup-any-port ()
  "Approve the popup's port request on any free host port."
  (interactive)
  (goblins--popup-port-decide (lambda (record) (goblins--port-side-spec record "0"))))

(defun goblins-request-popup-accept ()
  "Open the files in the popup, or accept its request.
Elsewhere, decide what the shown popup asks."
  (interactive)
  (goblins--popup-decide t))

(defun goblins-request-popup-deny ()
  "Refuse the files in the popup, or deny its request.
Elsewhere, decide what the shown popup asks."
  (interactive)
  (goblins--popup-decide nil))

(defun goblins--popup-raid-owner ()
  "(SOURCE . RECORD) for the paused raid the shown popup asks about, or a
user error."
  (with-current-buffer (goblins--shown-popup)
    (let ((record (and (not (goblins--live-edits)) (car (goblins--popup-requests)))))
      (unless (equal (plist-get record :kind) "raid-owner")
        (user-error "The popup shows no paused raid"))
      (cons goblins--view-source record))))

(defun goblins-raid-owner-pick (source record)
  "Resume the paused raid of RECORD, a pending raid-owner request of
SOURCE's server, with a member you choose as its owner.  The daemon refuses
it if the raid changed since the prompt it answers."
  (let* ((preview (plist-get record :preview))
         (members (cl-remove-if
                   (lambda (m) (member (plist-get m :state) '("stopped" "failed")))
                   (append (plist-get preview :members) nil)))
         (choices (mapcar (lambda (m) (cons (goblins--raid-owner-member-line m) m)) members))
         (name (goblins--safe (plist-get preview :name))))
    (unless choices (user-error "Raid %s has no running member to own it" name))
    (let ((member (cdr (assoc (completing-read (format "New owner of raid %s: " name)
                                               choices nil t)
                              choices))))
      (unless member (user-error "Select a member"))
      (goblins--host-call source 'raids.set_owner
                          (list :raid (plist-get preview :name)
                                :session (plist-get member :id)
                                :id (plist-get preview :raid)
                                :generation (plist-get preview :generation)))
      (message "Raid %s resumed with owner %s" name
               (goblins--safe (plist-get member :agent_name))))))

(defun goblins-raid-owner-dissolve (source record &optional stop)
  "Dissolve the paused raid of RECORD, a pending raid-owner request of
SOURCE's server, after confirming.  STOP also stops each of its members."
  (let* ((preview (plist-get record :preview))
         (name (goblins--safe (plist-get preview :name)))
         (count (length (append (plist-get preview :members) nil))))
    (when (y-or-n-p (if stop
                        (format "Dissolve raid %s and stop its %d member%s? "
                                name count (if (= count 1) "" "s"))
                      (format "Dissolve raid %s?  Its goblins keep running. " name)))
      (goblins--host-call source 'raids.destroy
                          (append (list :raid (plist-get preview :name)
                                        :id (plist-get preview :raid)
                                        :generation (plist-get preview :generation))
                                  (and stop (list :stop_members t))))
      (message "Dissolved raid %s%s" name (if stop " and stopped its members" "")))))

(defun goblins-request-popup-owner ()
  "Resume the popup's paused raid with a member you choose as its owner."
  (interactive)
  (let ((request (goblins--popup-raid-owner)))
    (goblins-raid-owner-pick (car request) (cdr request))))

(defun goblins-request-popup-dissolve ()
  "Dissolve the popup's paused raid after confirming; its goblins keep running."
  (interactive)
  (let ((request (goblins--popup-raid-owner)))
    (goblins-raid-owner-dissolve (car request) (cdr request))))

(defun goblins-request-popup-dissolve-stop ()
  "Dissolve the popup's paused raid and stop its members, after confirming."
  (interactive)
  (let ((request (goblins--popup-raid-owner)))
    (goblins-raid-owner-dissolve (car request) (cdr request) t)))

(defun goblins-request-popup-all ()
  "Show all of the popup's goblin's requests, then close the popup."
  (interactive)
  (let* ((popup (goblins--shown-popup))
         (source (buffer-local-value 'goblins--view-source popup))
         (id (buffer-local-value 'goblins--view-session popup)))
    (unless (and (buffer-live-p source) id) (user-error "No goblin selected"))
    (goblins--popup-close)
    (goblins--display-main (goblins-permissions-buffer source id))))

(defvar goblins-request-popup-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map "a" #'goblins-request-popup-accept)
    (define-key map "d" #'goblins-request-popup-deny)
    (define-key map "p" #'goblins-request-popup-all)
    (define-key map "o" #'goblins-request-popup-owner)
    (define-key map "x" #'goblins-request-popup-dissolve)
    (define-key map "k" #'goblins-request-popup-dissolve-stop)
    (define-key map "h" #'goblins-request-popup-host-side)
    (define-key map "0" #'goblins-request-popup-any-port)
    (define-key map (kbd "RET") #'goblins-request-popup-all)
    (define-key map "q" #'goblins--popup-close)
    map))

(with-eval-after-load 'evil
  (evil-set-initial-state 'goblins-request-popup-mode 'motion)
  (evil-define-key* 'motion goblins-request-popup-mode-map
    "a" #'goblins-request-popup-accept
    "d" #'goblins-request-popup-deny
    "p" #'goblins-request-popup-all
    "o" #'goblins-request-popup-owner
    "x" #'goblins-request-popup-dissolve
    "k" #'goblins-request-popup-dissolve-stop
    "h" #'goblins-request-popup-host-side
    "0" #'goblins-request-popup-any-port
    (kbd "RET") #'goblins-request-popup-all
    "q" #'goblins--popup-close)
  (evil-make-intercept-map goblins-request-popup-mode-map 'motion t))

(define-derived-mode goblins-request-popup-mode special-mode "Goblins-Request"
  "What waits for your decision: files to open, or the goblin's request.
\\<goblins-request-popup-mode-map>\\[goblins-request-popup-accept] opens or accepts, \\[goblins-request-popup-deny] refuses or denies, \\[goblins-request-popup-all] shows all requests, \\[goblins--popup-close] closes.
A paused raid takes a new owner with \\[goblins-request-popup-owner], or
dissolves with \\[goblins-request-popup-dissolve]; \\[goblins-request-popup-dissolve-stop] also stops its members.
A port request is forwarded with another host side by \\[goblins-request-popup-host-side], or on any free
host port by \\[goblins-request-popup-any-port]."
  (setq-local mode-line-format nil
              truncate-lines nil))

;;;; Switching

(defun goblins--goblin-description (source session)
  "Describe SESSION of SOURCE's server for completion: its type, activity,
raid and directory, its pending requests and queued messages, and whether
it has a terminal here."
  (let* ((snapshot (buffer-local-value 'goblins--snapshot source))
         (id (plist-get session :id))
         (pending (cl-count-if (lambda (r) (and (equal (plist-get r :session) id)
                                                (equal (plist-get r :state) "pending")))
                               (append (plist-get snapshot :permissions) nil)))
         (inbox (or (plist-get session :inbox) 0))
         (raid (plist-get session :raid))
         (raid-name (and (listp raid) (plist-get raid :name)))
         (cwd (plist-get session :cwd)))
    (concat (propertize " " 'display '(space :align-to 32))
            (propertize (format "%-8s" (goblins--safe (plist-get session :name))) 'face 'goblins-dim)
            " " (truncate-string-to-width (or (goblins--sidebar-status session) "") 20 nil ?\s)
            (if raid-name (propertize (format " raid %-10s" (goblins--safe raid-name)) 'face 'goblins-key)
              (make-string 16 ?\s))
            (if (stringp cwd) (propertize (concat " " (abbreviate-file-name cwd)) 'face 'goblins-dim) "")
            (if (> pending 0) (propertize (format " !%d" pending) 'face 'goblins-attention) "")
            (if (> inbox 0) (propertize (format " ✉%d" inbox) 'face 'goblins-inbox) "")
            (if (with-current-buffer source (goblins--terminal-buffer id))
                (propertize " [term]" 'face 'goblins-dim)
              ""))))

(defun goblins--default-source ()
  "The status buffer, connected, of the server at hand: this goblin buffer's,
the workspace's, else that of `goblins--resolve-directory'."
  (goblins--connect (or (car goblins--session-key)
                        (and (goblins--in-workspace-p) (goblins--selected-directory)))))

(defun goblins--running-sessions (snapshot)
  "The sessions of SNAPSHOT that have not finished."
  (cl-remove-if (lambda (s) (member (plist-get s :state) '("stopped" "failed")))
                (append (plist-get snapshot :sessions) nil)))

(defun goblins--goblin-candidate (source session)
  "SESSION of SOURCE's server as a completion candidate: its name, with its
identity as the `goblins-goblin' property, (DIRECTORY . SESSION-ID)."
  (propertize (goblins--safe (plist-get session :agent_name))
              'goblins-goblin (cons (buffer-local-value 'goblins--directory source)
                                    (plist-get session :id))))

(defun goblins--goblin-annotation (source)
  "An annotation function for goblin candidates of SOURCE's server."
  (lambda (candidate)
    (when-let* ((id (cdr (get-text-property 0 'goblins-goblin candidate)))
                (session (goblins--snapshot-session
                          (buffer-local-value 'goblins--snapshot source) id)))
      (goblins--goblin-description source session))))

(defun goblins--terminal-session-named (source name ids)
  "The session ID of IDS whose agent terminal of SOURCE's server is the
buffer called NAME, or nil."
  (when-let* ((buffer (get-buffer name))
              (key (buffer-local-value 'goblins--session-key buffer))
              ((equal (car key) (buffer-local-value 'goblins--directory source))))
    (car (member (nth 2 key) ids))))

(defun goblins--goblin-table (source candidates)
  "A completion table of goblin CANDIDATES of SOURCE's server, in the
`goblins-goblin' category.  The name of a candidate's agent terminal buffer
matches too, unlisted, so an Embark action on that buffer can choose its
goblin."
  (let ((annotate (goblins--goblin-annotation source))
        (ids (mapcar (lambda (c) (cdr (get-text-property 0 'goblins-goblin c))) candidates)))
    (lambda (string predicate action)
      (cond ((eq action 'metadata)
             `(metadata (category . goblins-goblin)
                        (annotation-function . ,annotate)))
            ((and (memq action '(nil lambda))
                  (goblins--terminal-session-named source string ids))
             t)
            (t (complete-with-action action candidates string predicate))))))

(defun goblins--read-goblin (prompt source &optional sessions)
  "Choose one of SESSIONS of SOURCE's server, by default the running ones.
Return (SOURCE . SESSION-ID)."
  (let* ((sessions (or sessions (goblins--running-sessions
                                 (buffer-local-value 'goblins--snapshot source))))
         (candidates (mapcar (lambda (s) (goblins--goblin-candidate source s)) sessions)))
    (unless candidates (user-error "No running goblins"))
    (let* ((choice (completing-read prompt (goblins--goblin-table source candidates) nil t))
           (found (car (member choice candidates))))
      (cons source
            (or (and found (cdr (get-text-property 0 'goblins-goblin found)))
                (goblins--terminal-session-named
                 source choice (mapcar (lambda (s) (plist-get s :id)) sessions))
                (user-error "Select a goblin"))))))

;;;; Attention

(defcustom goblins-attention-notify-function #'goblins-notify-request
  "Function called with a permission request record when it becomes pending,
while `goblins-attention-mode' is on.  It runs in the server's status buffer.
`goblins-notify-message' announces in the echo area only."
  :type 'function :group 'goblins)

(defcustom goblins-attention-approval-function #'goblins-notify-approval
  "Function called with a goblin's session record when its agent begins
waiting at its own permission prompt, while `goblins-attention-mode' is on.
It runs in the server's status buffer.  nil announces nothing."
  :type '(choice function (const :tag "Nothing" nil)) :group 'goblins)

(defvar goblins--mode-line-string ""
  "Mode line text of `goblins-attention-mode'.")
(put 'goblins--mode-line-string 'risky-local-variable t)

(defun goblins--raid-owner-notice (record)
  "(TITLE . BODY) announcing RECORD, a paused raid's prompt."
  (let ((reason (goblins--safe (let ((reason (plist-get record :reason)))
                                 (if (and (stringp reason) (not (string-empty-p reason)))
                                     reason "the owner left")))))
    (cons (format "Goblins: raid %s is paused" (goblins--safe (plist-get record :package)))
          (format "%s%s; pick a new owner or dissolve the raid."
                  (upcase (substring reason 0 1)) (substring reason 1)))))

(defun goblins-notify-message (record)
  "Announce the permission request RECORD in the echo area."
  (if (equal (plist-get record :kind) "raid-owner")
      (let ((notice (goblins--raid-owner-notice record)))
        (message "%s — %s" (car notice) (cdr notice)))
    (message "Goblins: %s asks for %s — %s"
             (goblins--safe (plist-get record :agent_name))
             (goblins--request-subject record)
             (goblins--safe (plist-get record :reason)))))

(defun goblins--notify (title body action)
  "Show TITLE and BODY as a desktop notification that calls ACTION when
clicked, or in the echo area when Emacs has no notification service.
Both are shown as plain text."
  (unless (condition-case nil
              (and (require 'notifications)
                   (notifications-notify
                    :title title
                    ;; A server with body markup would read the goblin's text
                    ;; as markup; the title is never markup.
                    :body (if (memq :body-markup (notifications-get-capabilities))
                              (replace-regexp-in-string
                               "[&<>]" (lambda (c) (pcase c ("&" "&amp;") ("<" "&lt;") (_ "&gt;")))
                               body t t)
                            body)
                    :app-name "Goblins" :actions '("default" "Show")
                    :on-action (lambda (_id _key)
                                 (ignore-errors (select-frame-set-input-focus (selected-frame)))
                                 (funcall action))))
            (error nil))
    (message "%s — %s" title body)))

(defun goblins-notify-request (record)
  "Announce the permission request RECORD with `goblins--notify'; clicking
it shows the request."
  (let ((source (current-buffer)))
    (if (equal (plist-get record :kind) "raid-owner")
        ;; Its popup has the keys that resume or dissolve the raid.
        (let ((notice (goblins--raid-owner-notice record)))
          (goblins--notify (car notice) (cdr notice)
                           (lambda () (when (buffer-live-p source)
                                        (goblins--popup-show source (plist-get record :session))))))
      (goblins--notify (format "Goblins: %s asks for %s"
                               (goblins--safe (plist-get record :agent_name))
                               (goblins--request-subject record))
                       (goblins--safe (plist-get record :reason))
                       (lambda () (when (buffer-live-p source) (goblins-requests source record)))))))

(defun goblins-notify-approval (session)
  "Announce that SESSION's agent waits at its own permission prompt with
`goblins--notify'; clicking it shows the goblin's terminal."
  (let ((source (current-buffer))
        (id (plist-get session :id)))
    (goblins--notify (format "Goblins: %s needs your approval"
                             (goblins--safe (plist-get session :agent_name)))
                     "It is waiting at its own permission prompt."
                     (lambda () (when (buffer-live-p source) (goblins-open-session source id))))))

(defun goblins--attention-total ()
  "What waits for your approval over every connected server: pending
requests and goblins at their agent's own permission prompt."
  (let ((total 0))
    (dolist (buffer (buffer-list))
      (when (eq (buffer-local-value 'major-mode buffer) 'goblins-status-mode)
        (let ((snapshot (buffer-local-value 'goblins--snapshot buffer)))
          (setq total (+ total
                         (cl-count-if (lambda (r) (equal (plist-get r :state) "pending"))
                                      (append (plist-get snapshot :permissions) nil))
                         (length (goblins--waiting-approval snapshot)))))))
    total))

(defun goblins--update-mode-line ()
  (let ((total (goblins--attention-total)))
    (setq goblins--mode-line-string
          (if (= total 0) ""
            (propertize (format " Goblins!%d" total)
                        'face 'goblins-attention
                        'help-echo "Goblins waiting for your approval; mouse-1: open the workspace"
                        'mouse-face 'mode-line-highlight
                        'local-map (make-mode-line-mouse-map 'mouse-1 #'goblins-workspace))))
    (force-mode-line-update t)))

(defun goblins--attention-request (record)
  (funcall goblins-attention-notify-function record))

(defun goblins--attention-approval (session)
  (when goblins-attention-approval-function
    (funcall goblins-attention-approval-function session)))

;;;###autoload
(define-minor-mode goblins-attention-mode
  "Show in the mode line how much waits for your approval, and announce it.
Counts pending requests and goblins waiting at their agent's own permission
prompt.  New ones are passed to `goblins-attention-notify-function' and
`goblins-attention-approval-function', which show desktop notifications."
  :global t :group 'goblins
  (if goblins-attention-mode
      (progn
        (unless (memq 'goblins--mode-line-string global-mode-string)
          (setq global-mode-string (append global-mode-string '(goblins--mode-line-string))))
        (add-hook 'goblins-snapshot-hook #'goblins--update-mode-line)
        (add-hook 'goblins-request-hook #'goblins--attention-request)
        (add-hook 'goblins-approval-hook #'goblins--attention-approval)
        (goblins--update-mode-line))
    (setq global-mode-string (delq 'goblins--mode-line-string global-mode-string))
    (remove-hook 'goblins-snapshot-hook #'goblins--update-mode-line)
    (remove-hook 'goblins-request-hook #'goblins--attention-request)
    (remove-hook 'goblins-approval-hook #'goblins--attention-approval)))

(declare-function notifications-notify "notifications" (&rest params))
(declare-function notifications-get-capabilities "notifications" (&optional bus))
(declare-function goblins-requests "goblins-completion" (source record))
(declare-function goblins-workspace "goblins-workspace" (&optional directory))

;;;; Ports (ADR 0023): one network's forwards, requests and listeners

(defcustom goblins-ports-refresh-interval 5
  "Seconds between reads of what listens in a shown ports buffer's network,
or nil to read it only when you refresh.  The server reports no change in
listeners; forwards and requests follow the snapshot without this."
  :type '(choice (const :tag "Only on refresh" nil) number) :group 'goblins)

(defclass goblins-port-section (goblins-section)
  ((kind :initarg :kind :initform nil)
   (item :initarg :item :initform nil))
  "A line of a ports buffer: a request, forward or listener, its KIND, and
the record it shows, its ITEM.")

(defvar-local goblins--ports-source nil
  "The status buffer whose server this ports buffer shows.")
(defvar-local goblins--ports-target nil
  "Whose network the ports buffer shows: (session . ID) or (scope . NAME).")
(defvar-local goblins--ports-list nil
  "The last `ports.list' result, for the network's listeners, or nil while
none was read or the last read failed.")
(defvar-local goblins--ports-error nil
  "Why the last read of the listeners failed, or nil.")
(defvar-local goblins--ports-scan nil
  "The read of the listeners in progress, a process, or nil.")
(defvar-local goblins--ports-generation 0
  "Counts the reads started, so a read that was overtaken is dropped.")
(defvar-local goblins--ports-timer nil
  "Reads the listeners again while the buffer is shown.")

(defvar goblins-ports-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map magit-section-mode-map)
    (define-key map (kbd "RET") #'goblins-ports-dwim)
    (define-key map "f" #'goblins-ports-forward)
    (define-key map "r" #'goblins-ports-reverse)
    (define-key map "a" #'goblins-ports-approve)
    (define-key map "h" #'goblins-ports-host-side)
    (define-key map "d" #'goblins-ports-remove)
    (define-key map "w" #'goblins-ports-copy-url)
    (define-key map "o" #'goblins-ports-browse)
    (define-key map "g" #'goblins-ports-refresh)
    (define-key map "q" #'quit-window)
    map))

(with-eval-after-load 'evil
  (evil-set-initial-state 'goblins-ports-mode 'motion)
  (evil-define-key* 'motion goblins-ports-mode-map
    (kbd "RET") #'goblins-ports-dwim
    "j" #'magit-section-forward "k" #'magit-section-backward
    (kbd "TAB") #'magit-section-toggle (kbd "<tab>") #'magit-section-toggle
    "f" #'goblins-ports-forward "r" #'goblins-ports-reverse "a" #'goblins-ports-approve
    "h" #'goblins-ports-host-side "d" #'goblins-ports-remove
    "w" #'goblins-ports-copy-url "o" #'goblins-ports-browse
    "gr" #'goblins-ports-refresh "q" #'quit-window)
  ;; As in the sidebar: no minor mode's motion keys, such as evil-snipe's f,
  ;; shadow these; gg, / and a leader still reach Evil.
  (evil-make-intercept-map goblins-ports-mode-map 'motion t))

(define-derived-mode goblins-ports-mode magit-section-mode "Goblins-Ports"
  "The forwards of a goblin's or scope's network, the goblins asking for one,
and what listens in it without one.
\\<goblins-ports-mode-map>\\[goblins-ports-dwim] opens a forward in the browser, forwards a listener's port or
approves a request.  \\[goblins-ports-forward] forwards with a spec you type, \\[goblins-ports-reverse] makes a reverse to the host
with one, \\[goblins-ports-approve] approves and
\\[goblins-ports-host-side] approves with another host side, \\[goblins-ports-remove] removes a forward or reverse or denies a request,
\\[goblins-ports-copy-url] copies a forward's URL, \\[goblins-ports-refresh] reads the listeners again."
  (setq-local revert-buffer-function (lambda (&rest _) (goblins-ports-refresh)))
  (add-hook 'kill-buffer-hook #'goblins--ports-stop nil t))

(defun goblins--ports-snapshot ()
  (and (buffer-live-p goblins--ports-source)
       (buffer-local-value 'goblins--snapshot goblins--ports-source)))

(defun goblins--ports-network (snapshot target)
  "(SCOPE . MEMBERS) of TARGET's network in SNAPSHOT: its scope, or nil for
a goblin outside one, and the running goblins that share it."
  (let* ((running (goblins--running-sessions snapshot))
         (scope (pcase target
                  (`(scope . ,name) name)
                  (`(session . ,id) (plist-get (goblins--snapshot-session snapshot id) :scope)))))
    (cons scope
          (if scope
              (cl-remove-if-not (lambda (s) (equal (plist-get s :scope) scope)) running)
            (cl-remove-if-not (lambda (s) (equal (plist-get s :id) (cdr target))) running)))))

(defun goblins--ports-mappings (snapshot network)
  "The forwards and reverses of NETWORK, (SCOPE . MEMBERS), by host port."
  (goblins--port-sort
   (append (goblins--scope-forwards snapshot (car network))
           (cl-mapcan #'goblins--session-forwards (cdr network)))))

(defun goblins--ports-requests (snapshot network)
  "The pending port requests of NETWORK's goblins, oldest first."
  (let ((ids (mapcar (lambda (s) (plist-get s :id)) (cdr network))))
    (cl-remove-if-not (lambda (r) (and (equal (plist-get r :kind) "port")
                                       (equal (plist-get r :state) "pending")
                                       (member (plist-get r :session) ids)))
                      (append (plist-get snapshot :permissions) nil))))

(defun goblins--ports-listener (listeners port)
  "The listener of LISTENERS that a forward to PORT reaches, or nil.  The
forward connects to 127.0.0.1, and to ::1 only when nothing listens on IPv4
loopback, so a socket bound to another single address is never reached; a
wildcard bind is."
  (let ((on (lambda (addresses)
              (cl-find-if (lambda (l) (and (eql (plist-get l :port) port)
                                           (member (plist-get l :address) addresses)))
                          listeners))))
    (or (funcall on '("127.0.0.1" "0.0.0.0"))
        (funcall on '("::1" "::")))))

(defun goblins--ports-complete-p (listing)
  "Whether LISTING, a `ports.list' result, lists every listener."
  (not (and (integerp (plist-get listing :omitted)) (> (plist-get listing :omitted) 0))))

(defun goblins--ports-listening (listing port)
  "What LISTING says about PORT: (live . LISTENER), (idle), or (unknown)
when the listing omitted listeners and none it shows is reached."
  (if-let* ((listener (goblins--ports-listener (append (plist-get listing :listeners) nil) port)))
      (cons 'live listener)
    (list (if (goblins--ports-complete-p listing) 'idle 'unknown))))

(defun goblins--ports-scan-start (source target callback)
  "Read what listens in TARGET's network on SOURCE's daemon and call
CALLBACK with the `ports.list' result, or with a string saying why it
failed.  The read is `goblins port list --json' on a connection of its own:
the daemon serves one call at a time per connection, so a read on the status
buffer's would disconnect it if a decision were sent meanwhile.  Return the
process; deleting it calls CALLBACK with nothing."
  (let* ((directory (buffer-local-value 'goblins--directory source))
         (output (generate-new-buffer " *goblins ports scan*"))
         (errors (generate-new-buffer " *goblins ports scan errors*"))
         (default-directory (expand-file-name "~/"))
         (command (cons goblins-executable
                        (append (goblins--daemon-arguments directory)
                                (list "port" "list" "--json")
                                (pcase target
                                  (`(scope . ,name) (list "--scope" name))
                                  (`(session . ,id) (list id))))))
         (process
          (condition-case err
              (make-process
               :name "goblins-ports-scan" :buffer output :stderr errors :command command
               :connection-type 'pipe :noquery t
               :sentinel
               (lambda (process _event)
                 (when (memq (process-status process) '(exit signal))
                   (let ((result
                          (cond ((process-get process 'goblins-cancelled) nil)
                                ((and (eq (process-status process) 'exit)
                                      (= (process-exit-status process) 0))
                                 (condition-case nil
                                     (with-current-buffer output
                                       (json-parse-string (buffer-string) :object-type 'plist
                                                          :array-type 'list :null-object nil
                                                          :false-object :json-false))
                                   (error "unreadable reply")))
                                ((process-get process 'goblins-timed-out) "timed out")
                                (t (let ((text (with-current-buffer errors
                                                 (string-trim (buffer-string)))))
                                     (goblins--safe
                                      (car (last (split-string
                                                  (if (string-empty-p text)
                                                      (format "exit %s" (process-exit-status process))
                                                    text)
                                                  "\n" t)))))))))
                     (kill-buffer output)
                     (when (buffer-live-p errors) (kill-buffer errors))
                     (when result (funcall callback result))))))
            ;; Reported after the caller has its answer, as a read would be.
            (error (kill-buffer output) (kill-buffer errors)
                   (run-at-time 0 nil callback (error-message-string err))
                   nil))))
    (when-let* ((pipe (get-buffer-process errors)))
      (set-process-sentinel pipe #'ignore)
      (set-process-query-on-exit-flag pipe nil))
    (when process
      (run-with-timer 15 nil (lambda ()
                               (when (process-live-p process)
                                 (process-put process 'goblins-timed-out t)
                                 (delete-process process)))))
    process))

(defun goblins--ports-scan-cancel (process)
  "Stop PROCESS, a read of listeners, without reporting it."
  (when (process-live-p process)
    (process-put process 'goblins-cancelled t)
    (delete-process process)))

(defun goblins--ports-program (listener)
  "Who holds LISTENER: \"node (moggle, pid 41)\", or unattributed."
  (if (plist-get listener :pid)
      (format "%s (%s, pid %s)" (goblins--safe (plist-get listener :program))
              (goblins--safe (plist-get listener :agent_name)) (plist-get listener :pid))
    "unattributed"))

(defun goblins--ports-insert-row (kind item text)
  (magit-insert-section section (goblins-port-section
                                 (list kind (pcase kind
                                              ('request (plist-get item :id))
                                              ('forward (list (plist-get item :host_address)
                                                              (plist-get item :host_port)))
                                              ('reverse (plist-get item :goblin_port))
                                              (_ (list (plist-get item :address)
                                                       (plist-get item :port))))))
    (oset section kind kind)
    (oset section item item)
    (insert text)))

(defun goblins--ports-state-text (state goblin)
  "STATE, from `goblins--ports-listening' or nil while not read, of GOBLIN's port."
  (pcase (car state)
    ('live (goblins--face (concat "● listening: " (goblins--ports-program (cdr state)))
                          'goblins-port-live))
    ('idle (goblins--face (format "◌ nothing listens on %s yet" goblin) 'goblins-port-idle))
    ('unknown (goblins--face (format "· %s is not among the listeners shown" goblin) 'goblins-dim))
    (_ (goblins--face "· listeners not read" 'goblins-dim))))

(defun goblins--ports-insert-request (snapshot record listing)
  "Insert RECORD with whether anything listens on its port, per LISTING when
it was read, and whether its host side is free of Goblins forwards."
  (pcase-let ((`(,address ,port ,goblin) (goblins--port-request-sides record)))
    (let ((state (and listing (goblins--ports-listening listing goblin)))
          (conflict (goblins--port-conflict snapshot record)))
      (goblins--ports-insert-row
       'request record
       (concat "  " (goblins--face "◆ " 'goblins-port-request)
               (format "%-10s " (goblins--request-agent-label-in snapshot record))
               (goblins--face "wants " 'goblins-dim)
               (format "%-8s " (goblins--safe (plist-get record :package)))
               (goblins--face (format "\"%s\"" (goblins--safe (or (plist-get record :reason) "")))
                              'goblins-dim)
               "\n      "
               (goblins--ports-state-text state goblin)
               "  "
               (if conflict
                   (goblins--face (concat "✕ " conflict) 'goblins-port-exposed)
                 (goblins--face (format "· no Goblins forward holds %s"
                                        (goblins--port-endpoint (or address "127.0.0.1") port))
                                'goblins-dim))
               "\n")))))

(defun goblins--request-agent-label-in (snapshot record)
  (let ((goblins--snapshot snapshot)) (goblins--request-agent-label record)))

(defun goblins--ports-insert-forward (mapping listing)
  (let* ((state (and listing (goblins--ports-listening listing (plist-get mapping :goblin_port))))
         (exposed (goblins--port-exposure (plist-get mapping :host_address))))
    (goblins--ports-insert-row
     'forward mapping
     (concat "  "
             (pcase (car state)
               ('live (goblins--face "● " 'goblins-port-live))
               ('idle (goblins--face "◌ " 'goblins-port-idle))
               (_ (goblins--face "· " 'goblins-dim)))
             (goblins--face (format "%-22s" (goblins--port-endpoint (plist-get mapping :host_address)
                                                                    (plist-get mapping :host_port)))
                            (if exposed 'goblins-port-exposed 'default))
             (format " → %-6s " (plist-get mapping :goblin_port))
             (pcase (car state)
               ('live (format "%-30s" (goblins--ports-program (cdr state))))
               ('idle (goblins--face (format "%-30s" "nothing listening") 'goblins-port-idle))
               ('unknown (goblins--face (format "%-30s" "not among those shown") 'goblins-dim))
               (_ (format "%-30s" "")))
             (format " %-14s %-5s " (goblins--port-holder mapping) (goblins--port-tag mapping))
             (if exposed
                 (goblins--face (concat "⚠ " exposed) 'goblins-port-exposed)
               (if (string-prefix-p "0:" (or (plist-get mapping :spec) ""))
                   (goblins--face (plist-get mapping :spec) 'goblins-dim)
                 ""))
             "\n"))))

(defun goblins--ports-insert-reverse (mapping)
  "Insert MAPPING, a reverse: its host target, the goblin port that leads
there, who holds it and its source.  Its listener is its own socket."
  (goblins--ports-insert-row
   'reverse mapping
   (concat "  " (goblins--face "← " 'goblins-dim)
           (format "%-22s" (goblins--port-endpoint (plist-get mapping :host_address)
                                                   (plist-get mapping :host_port)))
           (format " ← %-6s " (plist-get mapping :goblin_port))
           (format "%-30s" (concat "reverse" (goblins--port-ipv4-note mapping)))
           (format " %-14s %-5s" (goblins--port-holder mapping) (goblins--port-tag mapping))
           "\n")))

(defun goblins--ports-insert-listener (listener)
  (goblins--ports-insert-row
   'listener listener
   (concat "  " (goblins--face "○ " 'goblins-port-unforwarded)
           (format "%-7s " (plist-get listener :port))
           (goblins--face (format "%-16s " (goblins--safe (plist-get listener :address))) 'goblins-dim)
           (goblins--ports-program listener)
           "\n")))

(defvar goblins--ports-folded nil
  "The groups folded before a ports buffer redraws, bound while it does.")

(defun goblins--ports-group (key title items insert empty)
  "Insert group KEY, TITLE and the count of ITEMS, each by INSERT, or EMPTY."
  (magit-insert-section (goblins-section key (memq key goblins--ports-folded))
    (magit-insert-heading (format "%s (%d)" title (length items)))
    (if items (mapc insert items) (insert "  " (goblins--face empty 'goblins-dim) "\n"))
    (insert "\n")))

(defun goblins--ports-render ()
  "Show the network's requests, forwards and unforwarded listeners, keeping
point on the line it was on."
  (let* ((inhibit-read-only t)
         (section (magit-current-section))
         (ident (and section (magit-section-ident section)))
         (goblins--ports-folded
          (and magit-root-section
               (delq nil (mapcar (lambda (s) (and (oref s hidden) (oref s value)))
                                 (oref magit-root-section children)))))
         (snapshot (goblins--ports-snapshot))
         (network (goblins--ports-network snapshot goblins--ports-target))
         (mappings (goblins--ports-mappings snapshot network))
         (forwards (cl-remove-if #'goblins--port-reverse-p mappings))
         (reverses (sort (cl-remove-if-not #'goblins--port-reverse-p mappings)
                         (lambda (a b) (< (plist-get a :goblin_port) (plist-get b :goblin_port)))))
         (requests (goblins--ports-requests snapshot network))
         (listing goblins--ports-list)
         (listeners (append (plist-get listing :listeners) nil))
         ;; A listener is forwarded when a forward reaches it; a reverse's
         ;; goblin port is its own sockets, mapped as the host CLI counts it.
         (unforwarded (cl-remove-if
                       (lambda (l) (or (cl-find (plist-get l :port) reverses
                                                :key (lambda (m) (plist-get m :goblin_port)))
                                       (and (cl-find (plist-get l :port) forwards
                                                     :key (lambda (m) (plist-get m :goblin_port)))
                                            (eq l (goblins--ports-listener listeners (plist-get l :port))))))
                       listeners)))
    (erase-buffer)
    (magit-insert-section (goblins-section 'root)
      (insert (propertize (format "Ports of %s %s" (car goblins--ports-target)
                                  (goblins--safe (if (eq (car goblins--ports-target) 'session)
                                                     (goblins--session-label snapshot (cdr goblins--ports-target))
                                                   (cdr goblins--ports-target))))
                          'font-lock-face 'magit-section-heading)
              "  "
              (goblins--face (format "%d forwarded · %d to the host · %s listening only · %d request%s"
                                     (length forwards) (length reverses)
                                     (if listing (length unforwarded) "?")
                                     (length requests) (if (= (length requests) 1) "" "s"))
                             'goblins-dim)
              "\n"
              (goblins--face
               (concat (if (cdr network)
                           (concat "members " (mapconcat (lambda (s) (goblins--safe (plist-get s :agent_name)))
                                                         (cdr network) ", "))
                         "not running")
                       (cond (goblins--ports-error (concat " · listeners not read: " goblins--ports-error))
                             ((not listing) " · reading listeners…")
                             ((not (goblins--ports-complete-p listing))
                              (format " · %d listeners omitted" (plist-get listing :omitted)))
                             (t ""))
                       (if (goblins--port-remote-host goblins--ports-source)
                           (format " · on %s" (goblins--port-remote-host goblins--ports-source))
                         ""))
               'goblins-dim)
              "\n\n")
      (goblins--ports-group 'requests "Requests" requests
                            (lambda (r) (goblins--ports-insert-request snapshot r listing))
                            "No goblin is waiting for a port")
      (goblins--ports-group 'forwards "Forwarded" forwards
                            (lambda (m) (goblins--ports-insert-forward m listing))
                            "Nothing is forwarded")
      (goblins--ports-group 'reverses "To the host" reverses
                            #'goblins--ports-insert-reverse
                            "No goblin port leads to the host")
      (goblins--ports-group 'listeners "Listening, not forwarded" unforwarded
                            #'goblins--ports-insert-listener
                            (cond (listing "Every listening port is forwarded")
                                  (goblins--ports-error "Not read")
                                  (t "Reading…")))
      (insert (goblins--face "RET act · f forward… · a approve · h host side… · d remove/deny · w copy URL · g refresh"
                             'goblins-dim)
              "\n"))
    (magit-section-show magit-root-section)
    (goto-char (point-min))
    (when-let* ((ident)
                (found (magit-get-section ident)))
      (goto-char (oref found start)))))

(defun goblins-ports-refresh ()
  "Read what listens in the network again, in the background."
  (interactive)
  (goblins--ports-fetch (current-buffer) t))

(defun goblins--ports-fetch (buffer &optional restart)
  "Read BUFFER's listeners in the background and show them when they arrive.
A read in progress goes on, or with RESTART makes way for a new one.  Only
the newest read's result is shown, and only for the target it was made for;
a failed read clears the listeners it would replace."
  (with-current-buffer buffer
    (when (and restart goblins--ports-scan)
      (goblins--ports-scan-cancel goblins--ports-scan)
      (setq goblins--ports-scan nil))
    (unless (process-live-p goblins--ports-scan)
      (let ((generation (cl-incf goblins--ports-generation))
            (target goblins--ports-target)
            (source goblins--ports-source))
        (setq goblins--ports-scan
              (goblins--ports-scan-start
               source target
               (lambda (result)
                 (when (buffer-live-p buffer)
                   (with-current-buffer buffer
                     (when (and (= generation goblins--ports-generation)
                                (eq source goblins--ports-source)
                                (equal target goblins--ports-target))
                       (setq goblins--ports-scan nil)
                       (if (stringp result)
                           (setq goblins--ports-list nil goblins--ports-error result)
                         (setq goblins--ports-list result goblins--ports-error nil))
                       (goblins--ports-render)))))))))))

(defun goblins--ports-tick (buffer)
  "Read BUFFER's listeners again while it is shown.  Killing the buffer
cancels its timer."
  (when (and (buffer-live-p buffer)
             (get-buffer-window buffer t)
             (buffer-live-p (buffer-local-value 'goblins--ports-source buffer)))
    (goblins--ports-fetch buffer)))

(defun goblins--ports-stop ()
  "Stop reading listeners for this buffer."
  (when goblins--ports-timer
    (cancel-timer goblins--ports-timer)
    (setq goblins--ports-timer nil))
  (goblins--ports-scan-cancel goblins--ports-scan)
  (setq goblins--ports-scan nil))

(defun goblins--ports-at-point (&rest kinds)
  "The record of the ports buffer line at point, if it is one of KINDS."
  (let ((section (magit-current-section)))
    (while (and section (not (object-of-class-p section 'goblins-port-section)))
      (setq section (oref section parent)))
    (and section (memq (oref section kind) kinds) (oref section item))))

(defun goblins--ports-member (listener &optional what)
  "The running goblin of this network to hold a forward to LISTENER, or WHAT
it names instead of \"forward\": the member that holds LISTENER, else the only
member, else one you choose.  Never a goblin of another network."
  ;; Only a running goblin can hold one: not one starting or stopping.
  (let ((members (cl-remove-if-not
                  (lambda (s) (equal (plist-get s :state) "running"))
                  (cdr (goblins--ports-network (goblins--ports-snapshot) goblins--ports-target)))))
    (unless members (user-error "No goblin runs in this network to hold a %s" (or what "forward")))
    (or (and (plist-get listener :agent_name)
             (plist-get (cl-find (plist-get listener :agent_name) members
                                 :key (lambda (s) (plist-get s :agent_name)) :test #'equal)
                        :id))
        (and (null (cdr members)) (plist-get (car members) :id))
        (cdr (goblins--read-goblin (format "%s for goblin: " (capitalize (or what "forward")))
                                   goblins--ports-source members)))))

(defun goblins--ports-forward-spec (session spec)
  "Forward SPEC for SESSION and report the endpoint it got."
  (let* ((result (goblins--host-call goblins--ports-source 'ports.forward
                                     (list :session session :specs (vector spec))))
         (made (aref (plist-get result :mappings) 0)))
    (message "Forwarded %s to port %s" (goblins--port-endpoint (plist-get made :host_address)
                                                               (plist-get made :host_port))
             (plist-get made :goblin_port))
    (goblins-ports-refresh)))

(defun goblins--ports-check-reachable (listener)
  "Refuse LISTENER unless a forward to its port would reach it: the forward
connects to 127.0.0.1, and to ::1 only when nothing listens on IPv4."
  (let ((listeners (append (plist-get goblins--ports-list :listeners) nil)))
    (unless (eq listener (goblins--ports-listener listeners (plist-get listener :port)))
      (user-error "A forward to %s would not reach %s: it connects to 127.0.0.1, else ::1; f forwards a spec you choose"
                  (plist-get listener :port)
                  (goblins--port-endpoint (plist-get listener :address) (plist-get listener :port))))))

(defun goblins-ports-forward (&optional listener)
  "Forward a port of this network with a spec you type, [[ADDR:]HOST:]GOBLIN.
On a LISTENER it offers its port, or 0:PORT for any free host port when a
forward holds that port on the host already."
  (interactive (list (goblins--ports-at-point 'listener)))
  (let* ((port (and listener (plist-get listener :port)))
         (taken (and port (goblins--port-holding (goblins--ports-snapshot) "127.0.0.1" port)))
         (spec (string-trim (read-string "Forward [[ADDR:]HOST:]GOBLIN: "
                                         (and port (format (if taken "0:%s" "%s") port))))))
    (when (string-empty-p spec) (user-error "Give a spec, such as 3000 or 0:3000"))
    (goblins--ports-forward-spec (goblins--ports-member listener) spec)))

(defun goblins-ports-reverse ()
  "Make a reverse with a spec you type, [HOST:]GOBLIN: a goblin program that
connects to localhost:GOBLIN reaches the host's 127.0.0.1:HOST."
  (interactive)
  (let ((spec (string-trim (read-string "Reverse [HOST:]GOBLIN: "))))
    (when (string-empty-p spec) (user-error "Give a spec, such as 5432 or 15432:5432"))
    (let* ((result (goblins--host-call goblins--ports-source 'ports.reverse
                                       (list :session (goblins--ports-member nil "reverse")
                                             :specs (vector spec))))
           (made (aref (plist-get result :mappings) 0)))
      (message "localhost:%s -> host 127.0.0.1:%s%s" (plist-get made :goblin_port)
               (plist-get made :host_port) (goblins--port-ipv4-note made))
      (goblins-ports-refresh))))

(defun goblins--ports-decide (record approved &optional side)
  "Send the decision on RECORD from the status buffer, with host SIDE."
  (with-current-buffer goblins--ports-source
    (goblins--decide-record record approved nil side)))

(defun goblins-ports-approve (&optional ask)
  "Approve the port request at point.  When its host side is taken, or with
a prefix argument ASK, ask for another."
  (interactive "P")
  (let ((record (goblins--ports-at-point 'request)))
    (unless record (user-error "Place point on a port request"))
    (goblins--ports-decide record t (with-current-buffer goblins--ports-source
                                      (goblins--port-approval-side record ask)))))

(defun goblins-ports-host-side ()
  "Approve the port request at point with a host side you type."
  (interactive)
  (goblins-ports-approve t))

(defun goblins-ports-dwim ()
  "Open the forward at point in the browser, forward the listener's port as the
same port, or approve the request as asked."
  (interactive)
  (if-let* ((forward (goblins--ports-at-point 'forward)))
      (goblins-ports-browse)
    (if-let* ((listener (goblins--ports-at-point 'listener)))
        (progn
          (goblins--ports-check-reachable listener)
          (goblins--ports-forward-spec (goblins--ports-member listener)
                                       (format "%s" (plist-get listener :port))))
      (if (goblins--ports-at-point 'request)
          (goblins-ports-approve)
        (magit-section-toggle (magit-current-section))))))

(defun goblins-ports-remove ()
  "Remove the forward or reverse at point after confirming, or deny the
request at point."
  (interactive)
  (if-let* ((record (goblins--ports-at-point 'request)))
      (goblins--ports-decide record nil)
    (let ((mapping (goblins--ports-at-point 'forward 'reverse)))
      (unless mapping (user-error "Place point on a forward, a reverse or a request"))
      (goblins--remove-mapping goblins--ports-source mapping)
      (goblins-ports-refresh))))

(defun goblins--remove-mapping (source mapping)
  "Remove MAPPING, a forward or reverse of SOURCE's server, after confirming.
A forward is selected by its host endpoint, a reverse by its goblin port."
  (let* ((reverse (goblins--port-reverse-p mapping))
         (endpoint (goblins--port-endpoint (plist-get mapping :host_address)
                                           (plist-get mapping :host_port)))
         (what (format (if reverse "reverse %s ← %s" "forward %s → %s")
                       endpoint (plist-get mapping :goblin_port))))
    (when (y-or-n-p (format "Remove %s%s? " what
                            (if (equal (plist-get mapping :source) "configuration")
                                (format " until %s starts again"
                                        (if (plist-get mapping :session)
                                            (goblins--safe (plist-get mapping :agent_name))
                                          (format "scope %s" (goblins--safe (plist-get mapping :scope)))))
                              "")))
      (goblins--host-call source 'ports.remove
                          (append (if (plist-get mapping :session)
                                      (list :session (plist-get mapping :session))
                                    (list :scope (plist-get mapping :scope)))
                                  (list :selectors (vector (if reverse
                                                               (format "%s" (plist-get mapping :goblin_port))
                                                             endpoint)))
                                  (and reverse (list :direction "reverse"))))
      (message "Removed %s" what))))

(defun goblins-ports-copy-url ()
  "Copy the URL of the forward at point."
  (interactive)
  (let ((mapping (goblins--ports-at-point 'forward)))
    (unless mapping (user-error "Place point on a forward"))
    (goblins--copy-forward-url goblins--ports-source mapping)))

(defun goblins-ports-browse ()
  "Open the forward at point in the browser."
  (interactive)
  (let ((mapping (goblins--ports-at-point 'forward)))
    (unless mapping (user-error "Place point on a forward"))
    (goblins--browse-forward goblins--ports-source mapping)))

(defun goblins-ports (source target)
  "Show a goblin's network, or with a prefix argument a scope's: its
forwards, the goblins asking for one and what listens in it without one.
TARGET is (session . ID) or (scope . NAME)."
  (interactive
   (let ((source (goblins--default-source)))
     (list source
           (if current-prefix-arg
               (cons 'scope
                     (completing-read
                      "Scope: "
                      (delete-dups
                       (delq nil (mapcar (lambda (s) (plist-get s :scope))
                                         (goblins--running-sessions
                                          (buffer-local-value 'goblins--snapshot source)))))
                      nil t))
             (cons 'session (cdr (goblins--read-goblin "Ports of goblin: " source)))))))
  (pop-to-buffer (goblins--ports-buffer source target)))

(defun goblins--ports-buffer (source target)
  "The ports buffer of TARGET's network on SOURCE's server, read afresh.
TARGET is (session . ID) or (scope . NAME)."
  ;; A goblin in a scope shares the scope's network.
  (let* ((snapshot (buffer-local-value 'goblins--snapshot source))
         (scope (and (eq (car target) 'session)
                     (plist-get (goblins--snapshot-session snapshot (cdr target)) :scope)))
         (target (if scope (cons 'scope scope) target))
         ;; One buffer per daemon and network: two daemons may each have a
         ;; scope of the same name.
         (buffer (or (cl-find-if (lambda (b)
                                   (with-current-buffer b
                                     (and (derived-mode-p 'goblins-ports-mode)
                                          (eq goblins--ports-source source)
                                          (equal goblins--ports-target target))))
                                 (buffer-list))
                     (generate-new-buffer
                      (format "*Goblins ports: %s %s%s*" (car target)
                              (if (eq (car target) 'session)
                                  (goblins--session-label snapshot (cdr target))
                                (goblins--safe (cdr target)))
                              (if-let* ((host (goblins--port-remote-host source)))
                                  (format " on %s" host) ""))))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'goblins-ports-mode) (goblins-ports-mode))
      (setq goblins--ports-source source
            goblins--ports-target target
            ;; Forwards and requests follow the snapshot.
            goblins--view-source source
            goblins--view-render #'goblins--ports-render)
      ;; The snapshot shows at once; the listeners follow.
      (goblins--ports-render)
      (goblins--ports-stop)
      (goblins--ports-fetch buffer t)
      (when goblins-ports-refresh-interval
        (setq goblins--ports-timer
              (run-with-timer goblins-ports-refresh-interval goblins-ports-refresh-interval
                              #'goblins--ports-tick buffer))))
    buffer))

(provide 'goblins-views)
;;; goblins-views.el ends here
