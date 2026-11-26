;;; goblins-dashboard.el --- The status buffer's overview -*- lexical-binding: t; -*-

;; Version: 0.1.0
;; Package-Requires: ((emacs "28.1") (magit-section "4.0.0"))
;; Keywords: tools, processes

;;; Commentary:
;; The overview of `goblins-status-mode': what needs you, what each goblin
;; is doing, and the server it talks to.  See
;; docs/specs/EMACS-DASHBOARD.org.

;;; Code:

(require 'cl-lib)
(require 'jsonrpc)
(require 'magit-section)
(require 'subr-x)
(require 'goblins)
(require 'goblins-views)

(defface goblins-status-working '((t :inherit font-lock-function-name-face))
  "A goblin at work." :group 'goblins)
(defface goblins-status-input '((t :inherit warning))
  "A goblin waiting for input, and a paused raid." :group 'goblins)
(defface goblins-status-approval '((t :inherit font-lock-constant-face))
  "A goblin waiting for approval, and a pending request." :group 'goblins)
(defface goblins-status-transition '((t :inherit font-lock-builtin-face))
  "A goblin starting or stopping." :group 'goblins)
(defface goblins-status-failed '((t :inherit error))
  "A failed goblin, and a server that is not running." :group 'goblins)
(defface goblins-status-quiet '((t :inherit goblins-dim))
  "An idle or stopped goblin, and one whose activity is unknown." :group 'goblins)
(defface goblins-status-group '((t :inherit goblins-heading))
  "A raid's or a directory's heading." :group 'goblins)
(defface goblins-status-role '((t :inherit font-lock-keyword-face))
  "A goblin's role in its raid." :group 'goblins)
(defface goblins-status-branch '((t :inherit success))
  "The branch of a goblin's worktree." :group 'goblins)

(defvar-local goblins--server-status nil
  "The last `server.status' result of this buffer's server, or nil.")
(defvar-local goblins--name-overlay nil
  "Overlay making the name of the goblin at point bold.")

;;;; Activity

(defun goblins--activity (session)
  "SESSION's lifecycle state and agent activity as (WORD GLYPH FACE)."
  (let ((state (plist-get session :state)))
    (pcase state
      ("running"
       (pcase (plist-get session :agent_state)
         ("working" '("working" "●" goblins-status-working))
         ("waiting-input" '("needs input" "◐" goblins-status-input))
         ("waiting-approval" '("needs approval" "◆" goblins-status-approval))
         ("idle" '("idle" "○" goblins-status-quiet))
         (_ '("running" "·" goblins-status-quiet))))
      ("failed" '("failed" "✖" goblins-status-failed))
      ("stopped" '("stopped" "■" goblins-status-quiet))
      (_ (list (goblins--safe (or state "unknown")) "◌" 'goblins-status-transition)))))

;;;; Header line

(defun goblins--status-path (path)
  "PATH, a directory of this buffer's server, for display: with ~ for the
home directory when the server runs on this machine."
  (goblins--safe (if (file-remote-p goblins--directory)
                     path
                   (abbreviate-file-name path))))

(defun goblins--status-daemon-label ()
  "This buffer's server by name: its endpoint's, else local."
  (if (file-remote-p goblins--directory)
      (goblins--daemon-name goblins--directory)
    (or (car (goblins--endpoint goblins--directory)) "local")))

(defun goblins--status-counts (snapshot)
  "The live counts of SNAPSHOT, each a propertized string; zeros left out."
  (let* ((sessions (append (plist-get snapshot :sessions) nil))
         (activity (lambda (state)
                     (cl-count-if (lambda (s) (and (equal (plist-get s :state) "running")
                                                   (member (plist-get s :agent_state) state)))
                                  sessions)))
         (working (funcall activity '("working")))
         (input (funcall activity '("waiting-input" "waiting-approval")))
         (requests (cl-count-if (lambda (r) (equal (plist-get r :state) "pending"))
                                (append (plist-get snapshot :permissions) nil)))
         (exposed (cl-count-if-not (lambda (m) (goblins--port-loopback-p (plist-get m :host_address)))
                                   (goblins--snapshot-forwards snapshot)))
         (plural (lambda (n) (if (= n 1) "" "s"))))
    (delq nil
          (list (and (> working 0)
                     (propertize (format "● %d working" working) 'face 'goblins-status-working))
                (and (> input 0)
                     (propertize (format "◐ %d need%s input" input (if (= input 1) "s" ""))
                                 'face 'goblins-status-input))
                (and (> requests 0)
                     (propertize (format "◆ %d request%s" requests (funcall plural requests))
                                 'face 'goblins-status-approval))
                (and (> exposed 0)
                     (propertize (format "⚠ %d exposed port%s" exposed (funcall plural exposed))
                                 'face 'goblins-port-exposed))))))

(defun goblins--status-header ()
  "The status buffer's header line: the server, then live counts on the right."
  (let* ((left (concat " " (propertize "Goblins" 'face 'goblins-heading)
                       "  " (goblins--safe (goblins--status-daemon-label))
                       "  " (propertize "state" 'face 'goblins-dim)
                       " " (goblins--status-path (if (file-remote-p goblins--directory)
                                                     (file-local-name goblins--directory)
                                                   goblins--directory))))
         (counts (and goblins--subscription (goblins--status-counts goblins--snapshot)))
         (right (cond ((not goblins--subscription)
                       (propertize "✖ server not running" 'face 'goblins-status-failed))
                      (counts (string-join counts "   "))
                      ((cl-every #'goblins--finished-p
                                 (append (plist-get goblins--snapshot :sessions) nil))
                       (propertize "no goblins running" 'face 'goblins-dim))
                      (t ""))))
    ;; The mode line constructs would read a % in a name or path.
    (string-replace
     "%" "%%"
     (concat left
             (propertize " " 'display `(space :align-to (- right ,(1+ (string-width right)))))
             right))))

(defun goblins--update-header ()
  (setq-local header-line-format (and goblins--directory (goblins--status-header))))

(defun goblins--status-hints ()
  "The key hints at the end of the overview."
  (if (bound-and-true-p evil-local-mode)
      "R run   RET details   t terminal   a/d decide   TAB fold   j/k navigate   gr refresh   q quit"
    "R run   RET details   t terminal   a/d decide   TAB fold   n/p navigate   g refresh   q quit"))

;;;; Server

(defvar-local goblins--server-status-pending nil
  "Whether a `server.status' request of this buffer is unanswered.")

(defun goblins--fetch-server-status ()
  "Ask this buffer's server for `server.status' and show what it answers.
One request runs at a time.  It only adds to the Server
section: a failure shows there as (:error MESSAGE) and leaves the
connection alone."
  (let ((buffer (current-buffer))
        (connection goblins--connection))
    (when (and connection (not goblins--server-status-pending))
      (setq goblins--server-status-pending t)
      (let ((answer
             (lambda (status)
               (when (buffer-live-p buffer)
                 (with-current-buffer buffer
                   (when (eq connection goblins--connection)
                     (setq goblins--server-status-pending nil)
                     (unless (equal status goblins--server-status)
                       (setq goblins--server-status status)
                       (goblins--render))))))))
        (condition-case err
            (jsonrpc-async-request
             connection 'server.status (make-hash-table)
             :success-fn answer
             :error-fn (lambda (error)
                         (funcall answer (list :error (or (plist-get error :message)
                                                          "request failed"))))
             :timeout-fn (lambda () (funcall answer '(:error "timed out"))))
          (error (setq goblins--server-status-pending nil
                       goblins--server-status (list :error (error-message-string err)))))))))

(defun goblins--refresh-server-status (before after)
  "Ask for `server.status' again when snapshot AFTER has a goblin BEFORE did
not: a launch can change the server's manifest and worktrees directory.
Not on every change, as a host connection may make only so many calls."
  (let ((ids (lambda (snapshot)
               (mapcar (lambda (s) (plist-get s :id))
                       (append (plist-get snapshot :sessions) nil)))))
    (when (cl-set-difference (funcall ids after) (funcall ids before) :test #'equal)
      (goblins--fetch-server-status))))

(defun goblins--status-server-line (label value &optional note)
  (insert "    " (goblins--face (format "%-11s" label) 'goblins-dim)
          (goblins--safe value) (or note "") "\n"))

(defun goblins--insert-server (status)
  "Insert what STATUS, a `server.status' result, says about the server."
  (goblins--status-server-line "state" (goblins--status-path
                                        (if (file-remote-p goblins--directory)
                                            (file-local-name goblins--directory)
                                          goblins--directory)))
  (cond
   ((not status)
    (insert "    " (goblins--face "asking the server…" 'goblins-dim) "\n"))
   ((plist-get status :error)
    (insert "    " (goblins--face (concat "server.status failed: "
                                          (goblins--safe (plist-get status :error)))
                                  'goblins-dim)
            "\n"))
   (t
    (goblins--status-server-line "manifest" (or (plist-get status :manifest) "none"))
    (goblins--status-server-line "worktrees"
                                 (if-let* ((dir (plist-get status :worktrees_directory)))
                                     (goblins--status-path dir)
                                   "off"))
    (when-let* ((history (plist-get status :history)))
      (goblins--status-server-line
       "history" (goblins--status-path (or (plist-get history :directory) "—"))
       (cond ((not (eq (plist-get history :owner) t))
              (concat "  " (goblins--face (or (plist-get history :reason) "not owned")
                                          'goblins-dim)))
             ((eq (plist-get history :recording) t)
              (concat "  " (goblins--face "recording" 'goblins-status-branch)))
             (t (concat "  " (goblins--face "not recording" 'goblins-dim)))))))))

;;;; Rows

(defun goblins--pad (string width)
  "STRING followed by spaces up to WIDTH columns."
  (concat string (make-string (max 0 (- width (string-width string))) ?\s)))

(defun goblins--status-kind (record)
  "The kind of RECORD, a request, in a word."
  (pcase (plist-get record :kind)
    ((or "package" 'nil) "packages")
    ("host-command" "host")
    ("raid-owner" "raid")
    (kind (goblins--safe kind))))

(defun goblins--status-age (record)
  "How long RECORD, a request, has waited, or nil when it does not say."
  (let ((created (plist-get record :created_at)))
    (and (numberp created) (goblins--sidebar-duration (* 1000 created)))))

(defun goblins--status-badges (session)
  "SESSION's badges: queued messages, forwards and pending requests."
  (let ((inbox (or (plist-get session :inbox) 0))
        (forwards (and (not (goblins--finished-p session))
                       (goblins--session-forwards session)))
        (requests (cl-remove-if-not
                   (lambda (r) (and (equal (plist-get r :session) (plist-get session :id))
                                    (equal (plist-get r :state) "pending")
                                    (not (equal (plist-get r :kind) "raid-owner"))))
                   (append (plist-get goblins--snapshot :permissions) nil))))
    (string-join
     (delq nil
           (append
            (list (and (integerp inbox) (> inbox 0)
                       (goblins--face (format "✉ %d" inbox) 'goblins-inbox))
                  (and forwards
                       (goblins--face
                        (concat "⇄ " (if (> (length forwards) 3)
                                         (format "%d ports" (length forwards))
                                       (mapconcat (lambda (m) (goblins--port-label m t))
                                                  forwards " ")))
                        'goblins-port-live)))
            (mapcar (lambda (r) (goblins--face (concat "◆ " (goblins--status-kind r))
                                               'goblins-status-approval))
                    requests)))
     "  ")))

(defun goblins--status-location (session)
  "Where SESSION works: the directory it is grouped under, then its branch."
  (let ((directory (goblins--session-directory session))
        (worktree (goblins--session-worktree session)))
    (concat (goblins--face (if directory (goblins--status-path directory) "—") 'goblins-dim)
            (if worktree
                (concat " " (goblins--face (concat "⎇ " (plist-get worktree :name))
                                           'goblins-status-branch))
              ""))))

(defun goblins--status-cells (session)
  "SESSION's row as a list of column strings."
  (let* ((activity (goblins--activity session))
         (raid (plist-get session :raid))
         (role (and (listp raid) (plist-get raid :role)))
         (options (plist-get session :options))
         (choices (and (listp options)
                       (cl-loop for (_key value) on options by #'cddr
                                when value collect (goblins--safe value))))
         (scope (plist-get session :scope)))
    (list (goblins--face (nth 1 activity) (nth 2 activity))
          (goblins--agent-icon session)
          (propertize (goblins--safe (plist-get session :agent_name)) 'goblins-name t)
          (if (stringp role) (goblins--face role 'goblins-status-role) (goblins--face "—" 'goblins-dim))
          (goblins--safe (plist-get session :name))
          (goblins--face (string-join choices " · ") 'goblins-dim)
          (goblins--face (nth 0 activity) (nth 2 activity))
          (if (stringp scope) (goblins--safe scope) (goblins--face "—" 'goblins-dim))
          (goblins--status-location session)
          (goblins--status-badges session))))

(defun goblins--icon-width (icon)
  "The columns ICON, from `goblins--icon', takes: an image up to two."
  (if (get-text-property 0 'display icon) 2 (string-width icon)))

(defun goblins--status-widths (rows)
  "The width of each column of ROWS, lists of cells."
  (let ((widths (make-list (length (car rows)) 0)))
    (dolist (row rows widths)
      (setq widths (cl-mapcar (lambda (w cell) (max w (if (eq cell (nth 1 row))
                                                         (goblins--icon-width cell)
                                                       (string-width cell))))
                              widths row)))))

(defun goblins--insert-goblin (session cells widths)
  "Insert SESSION's row of CELLS, padded to WIDTHS, as a Magit section."
  (magit-insert-section (goblins-agent-section (plist-get session :id))
    (magit-insert-heading
      ;; The glyph is one column; the icon is padded to the widest.
      (concat "  " (nth 0 cells) " " (nth 1 cells)
              (make-string (max 0 (- (nth 1 widths) (goblins--icon-width (nth 1 cells)))) ?\s)
              "  "
              (string-trim-right
               (mapconcat #'identity
                          (cl-mapcar (lambda (cell width)
                                       (if (eq cell (car (last cells))) cell (goblins--pad cell width)))
                                     (nthcdr 2 cells) (nthcdr 2 widths))
                          "  "))))))

(defun goblins--status-highlight-name ()
  "Make the name of the goblin at point bold."
  (when (derived-mode-p 'goblins-status-mode)
    (let* ((section (magit-current-section))
           (start (and section (object-of-class-p section 'goblins-agent-section)
                       (text-property-any (oref section start)
                                          (or (oref section content) (oref section end))
                                          'goblins-name t))))
      (if (not start)
          (when goblins--name-overlay (delete-overlay goblins--name-overlay))
        (unless goblins--name-overlay
          (setq goblins--name-overlay (make-overlay start start))
          (overlay-put goblins--name-overlay 'face 'bold))
        (move-overlay goblins--name-overlay start
                      (next-single-property-change start 'goblins-name nil (point-max)))))))

(defun goblins--status-mode-setup ()
  (add-hook 'post-command-hook #'goblins--status-highlight-name nil t))
(add-hook 'goblins-status-mode-hook #'goblins--status-mode-setup)

;;;; Sections

(defun goblins--status-raid-heading (raid-id raid sessions directory)
  "The heading of raid RAID-ID: RAID is its snapshot record, SESSIONS its
running members here and DIRECTORY the one they all work in, or nil."
  (let* ((member-raid (plist-get (car sessions) :raid))
         (name (or (plist-get raid :name) (plist-get member-raid :name) raid-id))
         (owner-id (plist-get raid :owner))
         (owner (and owner-id
                     (plist-get (cl-find owner-id (append (plist-get goblins--snapshot :sessions) nil)
                                         :key (lambda (s) (plist-get s :id)) :test #'equal)
                                :agent_name)))
         (members (length (or (append (plist-get raid :members) nil) sessions)))
         (paused (eq (or (plist-get raid :paused) (plist-get member-raid :paused)) t)))
    (concat (goblins--face (concat "Raid " (goblins--safe name)) 'goblins-status-group)
            (if paused (concat "  " (goblins--face "⏸ paused" 'goblins-status-input)) "")
            "  "
            (goblins--face (string-join
                            (delq nil (list (and owner (concat "owner " (goblins--safe owner)))
                                            (format "%d member%s" members (if (= members 1) "" "s"))
                                            (and directory (goblins--status-directory directory))))
                            " · ")
                           'goblins-dim))))

(defun goblins--status-directory (directory)
  "DIRECTORY, a group's, for display."
  (if (string-empty-p directory) "no directory" (goblins--status-path directory)))

(defun goblins--insert-goblins (sessions widths cells)
  "Insert SESSIONS grouped by raid and directory, as the sidebar groups them.
CELLS maps a session ID to its row, padded to WIDTHS."
  (let ((raids (append (plist-get goblins--snapshot :raids) nil))
        (row (lambda (session)
               (goblins--insert-goblin session (gethash (plist-get session :id) cells) widths))))
    (pcase-dolist (`(,raid-id ,_name . ,dirs) (goblins--sidebar-groups sessions))
      (if raid-id
          (let ((raid (cl-find raid-id raids :key (lambda (r) (plist-get r :id)) :test #'equal))
                (single (null (cdr dirs))))
            (magit-insert-section (goblins-section (cons 'raid raid-id))
              (magit-insert-heading
                (goblins--status-raid-heading raid-id raid (apply #'append (mapcar #'cdr dirs))
                                              (and single (caar dirs))))
              (if single
                  (mapc row (cdar dirs))
                (pcase-dolist (`(,dir . ,members) dirs)
                  (magit-insert-section (goblins-section (list 'raid raid-id dir))
                    (magit-insert-heading
                      (concat "  " (goblins--face (goblins--status-directory dir) 'goblins-dim)))
                    (mapc row members))))
              (insert "\n")))
        (pcase-dolist (`(,dir . ,members) dirs)
          (magit-insert-section (goblins-section (cons 'directory dir))
            (magit-insert-heading
              (concat (goblins--face (goblins--status-directory dir) 'goblins-status-group)
                      "  " (goblins--face "no raid" 'goblins-dim)))
            (mapc row members)
            (insert "\n")))))))

(defun goblins--status-paused-reason (record)
  "Why the raid of RECORD, a raid-owner request, is paused: its reason, which
the daemon words as \"the owner stopped\", with the owner's name."
  (let ((former (plist-get (plist-get record :preview) :former_owner))
        (reason (goblins--safe (or (plist-get record :reason) "no owner"))))
    (concat "paused: "
            (if (and (listp former) (plist-get former :agent_name)
                     (string-prefix-p "the owner " reason))
                (concat "owner " (goblins--safe (plist-get former :agent_name))
                        (substring reason (length "the owner")))
              reason))))

(defun goblins--insert-needs-you (pending)
  "Insert PENDING, the pending requests and paused raids, as one list."
  (let* ((raid-p (lambda (r) (equal (plist-get r :kind) "raid-owner")))
         (who (lambda (r) (if (funcall raid-p r)
                              (goblins--safe (plist-get r :package))
                            (goblins--request-agent-label r))))
         (subject (lambda (r) (if (funcall raid-p r)
                                  (concat (goblins--status-paused-reason r) "  "
                                          (goblins--face "o choose owner" 'goblins-dim))
                                (goblins--request-subject r))))
         (who-width (apply #'max (mapcar (lambda (r) (string-width (funcall who r))) pending)))
         (kind-width (apply #'max (mapcar (lambda (r) (string-width (goblins--status-kind r))) pending)))
         (subject-width (apply #'max (mapcar (lambda (r) (string-width (funcall subject r))) pending))))
    (magit-insert-section (goblins-section 'pending)
      (magit-insert-heading
        (concat (goblins--face (format "Needs you (%d)" (length pending)) 'goblins-status-approval)
                "   " (goblins--face "a accept  d deny  RET review" 'goblins-dim)))
      (dolist (r pending)
        (goblins--insert-request
         r nil nil
         (concat "  "
                 (if (funcall raid-p r)
                     (goblins--face "⏸" 'goblins-status-input)
                   (goblins--face "◆" 'goblins-status-approval))
                 " " (goblins--pad (funcall who r) who-width)
                 "  " (goblins--pad (goblins--face (goblins--status-kind r) 'goblins-dim) kind-width)
                 "  " (if-let* ((age (goblins--status-age r)))
                          (concat (goblins--pad (funcall subject r) subject-width)
                                  "  " (goblins--face age 'goblins-dim))
                        (funcall subject r))
                 (goblins--port-request-note r))))
      (insert "\n"))))

(defun goblins--render-overview ()
  "Render state, preserving section identity and folding across updates."
  (let* ((section (magit-current-section))
         (ident (and section (magit-section-ident section)))
         (offset (and section (- (point) (oref section start))))
         (inhibit-read-only t)
         (sessions (append (plist-get goblins--snapshot :sessions) nil))
         (active (cl-remove-if #'goblins--finished-p sessions))
         (stopped (cl-remove-if-not #'goblins--finished-p sessions))
         (requests (append (plist-get goblins--snapshot :permissions) nil))
         (pending (cl-remove-if-not
                   (lambda (r) (equal (plist-get r :state) "pending")) requests))
         (cells (make-hash-table :test #'equal))
         (widths (progn
                   (dolist (s sessions)
                     (puthash (plist-get s :id) (goblins--status-cells s) cells))
                   (and sessions
                        (goblins--status-widths
                         (mapcar (lambda (s) (gethash (plist-get s :id) cells)) sessions))))))
    (erase-buffer)
    (magit-insert-section (goblins-section 'root)
      (goblins--insert-messaging-warning goblins--snapshot)
      (unless (equal goblins--notice "Connected")
        (insert (goblins--safe goblins--notice) "\n"))
      (insert "\n")
      (when pending (goblins--insert-needs-you pending))
      (magit-insert-section (goblins-section 'agents)
        (magit-insert-heading
          (goblins--face (format "Goblins (%d)" (length active)) 'goblins-status-group))
        (if active
            (goblins--insert-goblins active widths cells)
          (insert "  " (goblins--face "No goblins running" 'goblins-dim) "\n\n")))
      (when-let* ((forwards (goblins--snapshot-forwards goblins--snapshot)))
        (magit-insert-section (goblins-section 'forwards t)
          (let ((exposed (cl-count-if-not
                          (lambda (m) (goblins--port-loopback-p (plist-get m :host_address)))
                          forwards)))
            (magit-insert-heading
              (concat (goblins--face (format "Forwards (%d)" (length forwards)) 'goblins-status-group)
                      (if (> exposed 0)
                          (concat "  " (goblins--face (format "⚠ %d exposed" exposed)
                                                      'goblins-port-exposed))
                        ""))))
          (goblins--insert-forwards forwards)
          (insert "\n")))
      (when-let* ((recent (cl-set-difference requests pending)))
        (magit-insert-section (goblins-section 'recent t)
          (magit-insert-heading
            (goblins--face (format "Recent requests (%d)" (length recent)) 'goblins-status-group))
          (mapc #'goblins--insert-request recent)
          (insert "\n")))
      (when stopped
        (magit-insert-section (goblins-section 'stopped t)
          (magit-insert-heading
            (goblins--face (format "Stopped (%d)" (length stopped)) 'goblins-status-group))
          (dolist (s stopped)
            (goblins--insert-goblin s (gethash (plist-get s :id) cells) widths))
          (insert "\n")))
      (magit-insert-section (goblins-section 'server t)
        (magit-insert-heading
          (concat (goblins--face "Server" 'goblins-status-group)
                  "  " (goblins--face "manifest, worktrees, history" 'goblins-dim)))
        (goblins--insert-server goblins--server-status))
      (insert "\n" (goblins--face (goblins--status-hints) 'goblins-dim) "\n"))
    ;; Apply the saved hidden flags to display overlays after insertion.
    (magit-section-show magit-root-section)
    ;; Never fall back to the row now occupying a vanished request's position.
    (goto-char (point-min))
    (when-let* ((successor (and ident
                                (or (magit-get-section ident)
                                    ;; A goblin that moved to another raid or
                                    ;; directory keeps point, unless it went
                                    ;; into a folded section such as Stopped.
                                    (when-let* (((object-of-class-p section 'goblins-agent-section))
                                                (moved (goblins--agent-section (oref section value))))
                                      (and (cl-loop for s = (oref moved parent) then (oref s parent)
                                                    while s never (oref s hidden))
                                           moved))))))
      (goto-char (min (+ (oref successor start) offset)
                      (1- (oref successor end)))))
    (goblins--status-highlight-name))
  (set-buffer-modified-p nil))

;;;; Commands

(defun goblins--agent-section (id)
  "The section of goblin ID's row in this buffer, or nil."
  (cl-labels ((find (section)
                (if (and (object-of-class-p section 'goblins-agent-section)
                         (equal (oref section value) id))
                    section
                  (cl-some #'find (oref section children)))))
    (and magit-root-section (find magit-root-section))))

(defun goblins-choose-owner ()
  "Choose a new owner for the paused raid at point, in the Needs you list."
  (interactive)
  (let* ((section (magit-current-section))
         (record (and section (object-of-class-p section 'goblins-request-section)
                      (oref section record))))
    (unless (equal (plist-get record :kind) "raid-owner")
      (user-error "Place point on a paused raid"))
    (goblins-raid-owner-pick (current-buffer) record)))

(provide 'goblins-dashboard)
;;; goblins-dashboard.el ends here
