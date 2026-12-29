;;; goblins-dashboard.el --- The status buffer's overview -*- lexical-binding: t; -*-

;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (magit-section "4.0.0"))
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
(require 'transient)
(require 'goblins)
(require 'goblins-views)

(defmacro goblins--status-defface (name dark light inherit doc)
  "Define face NAME: One Dark's DARK or One Light's LIGHT, else INHERIT."
  `(defface ,name
     '((((class color) (min-colors 88) (background dark)) :foreground ,dark)
       (((class color) (min-colors 88) (background light)) :foreground ,light)
       (t :inherit ,inherit))
     ,doc :group 'goblins))

(goblins--status-defface goblins-status-working "#61afef" "#4078f2"
                         font-lock-function-name-face "A goblin at work.")
(goblins--status-defface goblins-status-input "#e5c07b" "#c18401"
                         warning "A goblin waiting for input, and a paused raid.")
(goblins--status-defface goblins-status-approval "#d19a66" "#986801"
                         font-lock-constant-face
                         "A goblin waiting for approval, and a pending request.")
(goblins--status-defface goblins-status-transition "#56b6c2" "#0184bc"
                         font-lock-builtin-face "A goblin starting or stopping.")
(goblins--status-defface goblins-status-failed "#e06c75" "#e45649"
                         error "A failed goblin, and a server that is not running.")
(goblins--status-defface goblins-status-dim "#959dab" "#696c77"
                         shadow "Secondary text in the status buffer, readable on its background.")
(goblins--status-defface goblins-status-role "#c678dd" "#a626a4"
                         font-lock-keyword-face "A goblin's role in its raid.")
(goblins--status-defface goblins-status-branch "#98c379" "#50a14f"
                         success "The branch of a goblin's worktree.")
(goblins--status-defface goblins-status-scope "#56b6c2" "#0184bc"
                         font-lock-type-face "A goblin's scope.")
(defface goblins-status-quiet '((t :inherit goblins-status-dim))
  "An idle or stopped goblin, and one whose activity is unknown." :group 'goblins)
(defface goblins-status-group '((t :inherit goblins-status-working :weight bold))
  "A section's, a raid's or a directory's heading." :group 'goblins)
(defface goblins-status-title '((t :inherit goblins-status-role :weight bold))
  "The name Goblins in the header line and the ? menu." :group 'goblins)
(defface goblins-status-key '((t :inherit goblins-status-role :weight bold))
  "A key offered in the status buffer." :group 'goblins)
(defface goblins-status-needs-you '((t :inherit goblins-status-approval :weight bold))
  "The heading of the requests and paused raids that need you." :group 'goblins)
(defface goblins-status-menu-group '((t :inherit goblins-status-input :weight bold))
  "A group heading of the ? menu." :group 'goblins)

(defvar-local goblins--server-status nil
  "The last `server.status' result of this buffer's server, or nil.")
(defvar-local goblins--name-overlay nil
  "Overlay making the name of the goblin at point bold.")

;;;; Activity

(defun goblins--activity (session)
  "SESSION's lifecycle state and agent activity as (WORD GLYPH FACE).
A running goblin whose activity the daemon says cannot be known, with
`activity_problem', is \"unknown\" with a warning glyph; its details say why."
  (let ((state (plist-get session :state)))
    (pcase state
      ((and "running" (guard (goblins--activity-problem session)))
       '("unknown" "⚠" goblins-status-input))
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
  (let* ((left (concat " " (propertize "Goblins" 'face 'goblins-status-title)
                       "  " (goblins--safe (goblins--status-daemon-label))
                       "  " (propertize "state" 'face 'goblins-status-dim)
                       " " (goblins--status-path (if (file-remote-p goblins--directory)
                                                     (file-local-name goblins--directory)
                                                   goblins--directory))))
         (counts (and goblins--subscription (goblins--status-counts goblins--snapshot)))
         (right (cond ((not goblins--subscription)
                       (propertize "✖ server not running" 'face 'goblins-status-failed))
                      (counts (string-join counts "   "))
                      ((cl-every #'goblins--finished-p
                                 (append (plist-get goblins--snapshot :sessions) nil))
                       (propertize "no goblins running" 'face 'goblins-status-dim))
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
      "? all actions   L launch   R run   RET open   = details   t terminal   a/d decide   TAB fold   gr refresh   q quit"
    "? all actions   L launch   R run   RET open   = details   t terminal   a/d decide   TAB fold   g refresh   q quit"))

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
            (goblins--rpc-async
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
Other snapshot changes leave those fields alone."
  (let ((ids (lambda (snapshot)
               (mapcar (lambda (s) (plist-get s :id))
                       (append (plist-get snapshot :sessions) nil)))))
    (when (cl-set-difference (funcall ids after) (funcall ids before) :test #'equal)
      (goblins--fetch-server-status))))

(defun goblins--status-server-line (label value &optional note)
  (insert "    " (goblins--face (format "%-11s" label) 'goblins-status-dim)
          (goblins--safe value) (or note "") "\n"))

(defun goblins--insert-server (status)
  "Insert what STATUS, a `server.status' result, says about the server."
  (goblins--status-server-line "state" (goblins--status-path
                                        (if (file-remote-p goblins--directory)
                                            (file-local-name goblins--directory)
                                          goblins--directory)))
  (cond
   ((not status)
    (insert "    " (goblins--face "asking the server…" 'goblins-status-dim) "\n"))
   ((plist-get status :error)
    (insert "    " (goblins--face (concat "server.status failed: "
                                          (goblins--safe (plist-get status :error)))
                                  'goblins-status-dim)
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
       (concat "  " (if (eq (plist-get history :recording) t)
                        (goblins--face "recording" 'goblins-status-branch)
                      (goblins--face "not recording" 'goblins-status-dim))))
      ;; Why this server does not own the store, such as which process does,
      ;; is too long to follow the directory.
      (unless (eq (plist-get history :owner) t)
        (dolist (line (goblins--status-wrap
                       (goblins--safe (or (plist-get history :reason) "another process owns it"))
                       15))
          (goblins--status-server-line "" (goblins--face line 'goblins-status-dim))))))))

(defun goblins--status-wrap (text indent)
  "TEXT as lines that fit this buffer's window after INDENT columns, broken
at spaces where they can be and inside a word too long for a line, as the
status buffer truncates long lines.  No character of TEXT is dropped."
  (let* ((window (get-buffer-window (current-buffer) t))
         (width (max 20 (- (if window (window-body-width window) 100) indent 1)))
         lines)
    (while (not (string-empty-p text))
      (let ((cut (if (<= (length text) width)
                     (length text)
                   (let ((space (cl-position ?\s text :end width :from-end t)))
                     (if (and space (> space 0)) (1+ space) width)))))
        (push (string-trim-right (substring text 0 cut)) lines)
        (setq text (substring text cut))))
    (nreverse lines)))

;;;; Rows

(defun goblins--pad (string width)
  "STRING followed by spaces up to WIDTH columns."
  (concat string (make-string (max 0 (- width (string-width string))) ?\s)))

(defun goblins--columns (cells widths)
  "CELLS joined by two spaces, each but the last padded to its WIDTHS."
  (let ((n (length cells)))
    (mapconcat #'identity
               (cl-loop for cell in cells
                        for width in widths
                        for i from 1
                        collect (if (= i n) cell (goblins--pad cell width)))
               "  ")))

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
    (concat (goblins--face (if directory (goblins--status-path directory) "—") 'goblins-status-dim)
            (if worktree
                (concat " " (goblins--face (concat "⎇ " (plist-get worktree :label))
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
          (if (stringp role) (goblins--face role 'goblins-status-role) (goblins--face "—" 'goblins-status-dim))
          (goblins--safe (plist-get session :name))
          (goblins--face (string-join choices " · ") 'goblins-status-dim)
          (goblins--face (nth 0 activity) (nth 2 activity))
          (if (stringp scope) (goblins--face scope 'goblins-status-scope) (goblins--face "—" 'goblins-status-dim))
          (goblins--status-location session)
          (goblins--status-badges session))))

(defun goblins--icon-width (icon)
  "The columns ICON, from `goblins--icon', takes: an image up to two."
  (if (get-text-property 0 'display icon) 2 (string-width icon)))

(defconst goblins--status-min-widths '(1 2 7 9 14 12 12 8 0 0)
  "The narrowest each goblin row column is in a wide window, so that rows
line up in columns even when every value in one is short or empty.")

(defconst goblins--status-wide-columns 120
  "How wide the status window must be for `goblins--status-min-widths'.
A narrower one sizes columns to their values, which leaves more room for
the location and badges; long values can still push them past the edge.")

(defvar-local goblins--status-wide nil
  "Whether the last overview rendered used the wide columns.")

(defun goblins--status-wide-p ()
  "Whether this buffer's window, else the frame, is wide."
  (>= (if-let* ((window (get-buffer-window (current-buffer) t)))
          (window-width window)
        (frame-width))
      goblins--status-wide-columns))

(defun goblins--status-resized (window)
  "Render the overview in WINDOW again when it became wide or narrow."
  (with-current-buffer (window-buffer window)
    (unless (eq (goblins--status-wide-p) goblins--status-wide)
      (goblins--render))))

(defun goblins--status-widths (rows &optional minimums)
  "The width of each column of ROWS, lists of cells, at least MINIMUMS."
  (let ((widths (seq-take (append minimums (make-list (length (car rows)) 0))
                          (length (car rows)))))
    (dolist (row rows widths)
      (setq widths (cl-loop for w in widths
                            for cell in row
                            for i from 0
                            ;; A goblin row's icon may be an image.
                            collect (max w (if (= i 1)
                                               (goblins--icon-width cell)
                                             (string-width cell))))))))

(defun goblins--insert-goblin (session cells widths)
  "Insert SESSION's row of CELLS, padded to WIDTHS, as a Magit section."
  (magit-insert-section (goblins-agent-section (plist-get session :id))
    (magit-insert-heading
      ;; The glyph is one column; the icon is padded to the widest.
      (concat "  " (nth 0 cells) " " (nth 1 cells)
              (make-string (max 0 (- (nth 1 widths) (goblins--icon-width (nth 1 cells)))) ?\s)
              "  "
              (string-trim-right (goblins--columns (nthcdr 2 cells) (nthcdr 2 widths)))))))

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
  (add-hook 'post-command-hook #'goblins--status-highlight-name nil t)
  (add-hook 'window-size-change-functions #'goblins--status-resized nil t))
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
                           'goblins-status-dim))))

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
                      (concat "  " (goblins--face (goblins--status-directory dir) 'goblins-status-dim)))
                    (mapc row members))))
              (insert "\n")))
        (pcase-dolist (`(,dir . ,members) dirs)
          (magit-insert-section (goblins-section (cons 'directory dir))
            (magit-insert-heading
              (concat (goblins--face (goblins--status-directory dir) 'goblins-status-group)
                      "  " (goblins--face "no raid" 'goblins-status-dim)))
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
                                          (goblins--face "o choose owner" 'goblins-status-dim))
                                (goblins--request-subject r))))
         (who-width (apply #'max (mapcar (lambda (r) (string-width (funcall who r))) pending)))
         (kind-width (apply #'max (mapcar (lambda (r) (string-width (goblins--status-kind r))) pending)))
         (subject-width (apply #'max (mapcar (lambda (r) (string-width (funcall subject r))) pending))))
    (magit-insert-section (goblins-section 'pending)
      (magit-insert-heading
        (concat (goblins--face (format "Needs you (%d)" (length pending)) 'goblins-status-needs-you)
                "   " (goblins--face "a accept  d deny  RET review" 'goblins-status-dim)))
      (dolist (r pending)
        (goblins--insert-request
         r nil nil
         (concat "  "
                 (if (funcall raid-p r)
                     (goblins--face "⏸" 'goblins-status-input)
                   (goblins--face "◆" 'goblins-status-approval))
                 " " (goblins--pad (funcall who r) who-width)
                 "  " (goblins--pad (goblins--face (goblins--status-kind r) 'goblins-status-dim) kind-width)
                 "  " (if-let* ((age (goblins--status-age r)))
                          (concat (goblins--pad (funcall subject r) subject-width)
                                  "  " (goblins--face age 'goblins-status-dim))
                        (funcall subject r))
                 (goblins--port-request-note r))))
      (insert "\n"))))

(defvar-local goblins--dashboard-view nil
  "Which view the overview shows: `connected', `empty' or `disconnected'.")
(defvar-local goblins--dashboard-configs nil
  "This server's configurations as `goblins configurations' lists them, or
\(:error MESSAGE), or nil until they are read.")
(defvar-local goblins--dashboard-history nil
  "Recent conversations as (:records RECORDS) or (:error MESSAGE), or nil
until they are read.")
(defvar-local goblins--dashboard-fetched nil
  "(VIEW) for the latest reading of the configurations and history VIEW
shows, a new cons each time: a reply stores only while it is the latest.")

(defconst goblins--dashboard-history-rows 5
  "How many recent conversations the empty and disconnected views show.")

(defun goblins--dashboard-cli (arguments callback)
  "Run the client for this buffer's server with ARGUMENTS, without a server
connection; call CALLBACK in this buffer with whether it succeeded and its
standard output, or its standard error when it failed."
  (let ((buffer (current-buffer))
        (output (generate-new-buffer " *goblins dashboard*"))
        (errors (generate-new-buffer " *goblins dashboard stderr*"))
        (default-directory (expand-file-name "~/")))
    (condition-case err
        (make-process
         :name "goblins-dashboard" :buffer output :stderr errors :noquery t
         :connection-type 'pipe
         :command (cons goblins-executable
                        (append (goblins--daemon-arguments goblins--directory) arguments))
         :sentinel
         (lambda (process _change)
           (unless (process-live-p process)
             ;; Standard error has its own pipe, which may lag the exit.
             (when-let* ((pipe (get-buffer-process errors)))
               (accept-process-output pipe 0.1))
             (let ((ok (eq (process-exit-status process) 0))
                   (out (with-current-buffer output (buffer-string)))
                   (err (string-trim (with-current-buffer errors (buffer-string)))))
               (kill-buffer output)
               (kill-buffer errors)
               (when (buffer-live-p buffer)
                 (with-current-buffer buffer
                   (funcall callback ok (if ok out (replace-regexp-in-string
                                                    "\\`goblins: " "" err)))))))))
      (error (kill-buffer output)
             (kill-buffer errors)
             (funcall callback nil (error-message-string err))))))

(defun goblins--dashboard-history-of (records)
  "RECORDS, history records newest first, as the views keep them."
  (list :records (seq-take (append records nil) goblins--dashboard-history-rows)))

(defun goblins--dashboard-fetch (view)
  "Read what VIEW shows beyond the snapshot: the configurations, and the
recent conversations from the server when connected or else from its
history store."
  (let* ((fetch (list view))
         (connection goblins--connection)
         (buffer (current-buffer))
         (current (lambda (callback)
                    ;; RPC callbacks can run in another buffer or after reconnect.
                    (when (buffer-live-p buffer)
                      (with-current-buffer buffer
                        (when (and (eq goblins--dashboard-fetched fetch)
                                   (eq goblins--connection connection))
                          (funcall callback))))))
         (store (lambda (variable value)
                  (funcall current (lambda ()
                                     (set variable value)
                                     (goblins--render)))))
         (parse (lambda (ok text what &rest options)
                 (or (and ok (ignore-errors (apply #'json-parse-string text options)))
                     (list :error (if ok (concat "invalid " what) text))))))
    (setq goblins--dashboard-fetched fetch
          goblins--dashboard-configs nil
          goblins--dashboard-history nil)
    (let ((fallback
           (lambda ()
             (goblins--dashboard-cli
              '("configurations")
              (lambda (ok text)
                (funcall store 'goblins--dashboard-configs
                         (funcall parse ok text "configuration list"
                                  :object-type 'plist :array-type 'list :null-object :null))))))
          (fail (lambda (reason)
                  (funcall store 'goblins--dashboard-configs (list :error reason)))))
      (if (not (and (memq view '(connected empty)) connection
                    (member "configurations-list" goblins--features)))
          (funcall fallback)
        (goblins--rpc-async
         connection 'configurations.list (make-hash-table)
         :success-fn (lambda (result)
                       (condition-case err
                           (funcall store 'goblins--dashboard-configs
                                    (goblins--configuration-result result))
                         (error (funcall fail (error-message-string err)))))
         :error-fn (lambda (err)
                     (if (equal (plist-get err :code) -32601)
                         (funcall current fallback)
                       (funcall fail (or (plist-get err :message) "Cannot list configurations"))))
         :timeout-fn (lambda () (funcall fail "timed out")))))
    (pcase view
      ('connected)
      ('empty
          (condition-case err
              (goblins--rpc-async
               connection 'history.list (make-hash-table)
               :success-fn (lambda (result)
                             (funcall store 'goblins--dashboard-history
                                      (goblins--dashboard-history-of
                                       (goblins-api-history-list-records
                                        (goblins-api-history-list result)))))
               :error-fn (lambda (error)
                           (funcall store 'goblins--dashboard-history
                                    (list :error (format "%s (%s)"
                                                         (or (plist-get error :message) "failed")
                                                         (plist-get error :code)))))
               :timeout-fn (lambda () (funcall store 'goblins--dashboard-history
                                               '(:error "timed out"))))
            (error (setq goblins--dashboard-history
                         (list :error (error-message-string err))))))
      ;; Without a server the client reads the history store itself.
      (_
       (goblins--dashboard-cli
       '("history" "--json")
       (lambda (ok text)
         (let ((records (funcall parse ok text "history"
                                 :object-type 'plist :null-object nil :false-object :json-false)))
           (funcall store 'goblins--dashboard-history
                    (if (vectorp records) (goblins--dashboard-history-of records)
                      (or (and (plist-get records :error) records)
                          '(:error "invalid history")))))))))))

(defun goblins--dashboard-view-of ()
  "The view this buffer's state calls for."
  (cond ((not goblins--subscription) 'disconnected)
        ((cl-every #'goblins--finished-p (append (plist-get goblins--snapshot :sessions) nil))
         'empty)
        (t 'connected)))

(defun goblins--insert-action (key label command)
  "Insert a line offering COMMAND under KEY, which RET at it runs too."
  (magit-insert-section (goblins-section (cons 'action command))
    (insert (propertize (concat "    " (goblins--face key 'goblins-status-key)
                                (make-string (max 1 (- 7 (string-width key))) ?\s)
                                label "\n")
                        'goblins-action command))))

(defun goblins--insert-heading-with-hint (heading hint)
  (magit-insert-heading
    (concat (goblins--face heading 'goblins-status-group)
            (if hint (concat "   " (goblins--face hint 'goblins-status-dim)) ""))))

(defun goblins--insert-configurations (configs)
  "Insert CONFIGS, the configurations, each to run with RET."
  (magit-insert-section (goblins-section 'configurations)
    (let ((names (and (listp configs) (plist-get configs :names))))
      (goblins--insert-heading-with-hint
       (if names (format "Configurations (%d)" (length names)) "Configurations")
       (and names "RET run"))
      (cond
       ((null configs) (insert "  " (goblins--face "reading…" 'goblins-status-dim) "\n"))
       ((plist-get configs :error)
        (insert "  " (goblins--face (goblins--safe (plist-get configs :error)) 'goblins-status-dim) "\n"))
       (t
        (let ((width (apply #'max 15 (mapcar #'string-width names))))
          (dolist (name names)
            (let ((description (goblins--configuration-field configs :descriptions name)))
              (magit-insert-section (goblins-section (cons 'configuration name))
                (insert (propertize
                         (concat "    " (goblins--agent-icon
                                         (list :configuration (plist-get configs :configuration)
                                               :name name))
                                 " " (if (stringp description)
                                         (concat (goblins--pad (goblins--safe name) width)
                                                 "  " (goblins--face description 'goblins-status-dim))
                                       (goblins--safe name))
                                 "\n")
                         'goblins-action (lambda () (interactive) (goblins-run-configuration name)))))))))))
    (insert "\n")))

(defun goblins--insert-history (history resume)
  "Insert HISTORY, the recent conversations; RESUME says whether RET resumes."
  (magit-insert-section (goblins-section 'history)
    (goblins--insert-heading-with-hint
     "Recent conversations" (if resume "RET resume   H all history" "connect to resume"))
    (cond
     ((null history) (insert "  " (goblins--face "reading…" 'goblins-status-dim) "\n"))
     ((plist-get history :error)
      (insert "  " (goblins--face (concat "No history: " (goblins--safe (plist-get history :error)))
                                  'goblins-status-dim)
              "\n"))
     ((null (plist-get history :records))
      (insert "  " (goblins--face "None recorded" 'goblins-status-dim) "\n"))
     (t
      (let* ((records (plist-get history :records))
             (rows (mapcar
                    (lambda (record)
                      (let* ((view (goblins-api-history-record record))
                             (cwd (goblins-api-history-record-cwd view))
                             (worktree (goblins-api-history-record-selected-directory view)))
                        (list (goblins--safe (goblins-api-history-record-agent-name view))
                              (goblins--safe (goblins-api-history-record-configuration view))
                              (concat (goblins--face (if (stringp cwd) (goblins--status-path cwd) "—")
                                                     'goblins-status-dim)
                                      (if (and (listp worktree) (stringp (plist-get worktree :label)))
                                          (concat " " (goblins--face
                                                       (concat "⎇ " (plist-get worktree :label))
                                                       'goblins-status-branch))
                                        ""))
                              (concat (goblins--face (or (goblins--sidebar-duration
                                                          (goblins-api-history-record-updated view))
                                                         "—")
                                                     'goblins-status-dim)
                                      ;; Unknown (null) offline is not running.
                                      (if (eq (goblins-api-history-record-running view) t)
                                          (concat "  " (goblins--face "running" 'goblins-status-working))
                                        "")))))
                    records))
             (widths (goblins--status-widths rows '(7 14)))
             (manifest (and (listp goblins--dashboard-configs)
                            (plist-get goblins--dashboard-configs :configuration))))
        (cl-loop for record in records
                 for row in rows
                 do (magit-insert-section (goblins-section
                                           (cons 'record (goblins-api-history-record-id
                                                          (goblins-api-history-record record))))
                      (insert (propertize
                               (concat "    "
                                       (goblins--agent-icon
                                        (list :configuration manifest
                                              :name (goblins-api-history-record-configuration
                                                     (goblins-api-history-record record))))
                                       " "
                                       (goblins--columns row widths)
                                       "\n")
                               'goblins-action
                               (if resume
                                   (lambda () (interactive) (goblins-resume (current-buffer) record))
                                 #'ignore))))))))
    (insert "\n")))

(defun goblins--insert-stopped (stopped cells widths)
  (when stopped
    (magit-insert-section (goblins-section 'stopped t)
      (magit-insert-heading
        (goblins--face (format "Stopped (%d)" (length stopped)) 'goblins-status-group))
      (dolist (s stopped)
        (goblins--insert-goblin s (gethash (plist-get s :id) cells) widths))
      (insert "\n"))))

(defun goblins--insert-disconnected ()
  "Insert the view without a server."
  (insert (goblins--face "Server not running" 'goblins-status-failed) "\n"
          (goblins--face (format "No server answers at %s"
                                 (goblins--status-path
                                  (expand-file-name "host.sock"
                                                    (if (file-remote-p goblins--directory)
                                                        (file-local-name goblins--directory)
                                                      goblins--directory))))
                         'goblins-status-dim)
          "\n")
  (unless (member goblins--notice '("Disconnected" "Disconnected; r to reconnect"))
    (insert (goblins--face (goblins--safe goblins--notice) 'goblins-status-dim) "\n"))
  (insert "\n")
  (goblins--insert-action "S" "start server" #'goblins-start-server)
  (goblins--insert-action (if (bound-and-true-p evil-local-mode) "gr" "g") "reconnect"
                          #'goblins-refresh)
  (insert "\n")
  (goblins--insert-history goblins--dashboard-history nil)
  (magit-insert-section (goblins-section 'server-disconnected)
    (goblins--insert-heading-with-hint "Server" nil)
    (goblins--status-server-line "state" (goblins--status-path
                                          (if (file-remote-p goblins--directory)
                                              (file-local-name goblins--directory)
                                            goblins--directory)))
    (goblins--status-server-line "client" (or (executable-find goblins-executable)
                                              goblins-executable))
    (let ((configs goblins--dashboard-configs))
      (goblins--status-server-line "manifest"
                                   (cond ((null configs) "reading…")
                                         ((plist-get configs :error)
                                          (concat "unknown: " (plist-get configs :error)))
                                         (t (plist-get configs :configuration)))))
    (insert "\n")))

(defun goblins--insert-empty (stopped cells widths)
  "Insert the connected view without live goblins: ways to start one."
  (insert (goblins--face "No goblins running" 'bold) "\n\n")
  (magit-insert-section (goblins-section 'launch)
    (goblins--insert-heading-with-hint "Launch" nil)
    (goblins--insert-action "L" "launch preset" #'goblins-launch)
    (goblins--insert-action "R" "run a goblin" #'goblins-run)
    (insert "\n"))
  (goblins--insert-configurations goblins--dashboard-configs)
  (goblins--insert-history goblins--dashboard-history t)
  (magit-insert-section (goblins-section 'server-empty)
    (goblins--insert-heading-with-hint "Server" "manifest, worktrees, history")
    (goblins--insert-server goblins--server-status)
    (insert "\n"))
  (goblins--insert-stopped stopped cells widths))

(defun goblins--insert-connected (active stopped requests pending cells widths)
  "Insert the connected view with live goblins."
  (when pending (goblins--insert-needs-you pending))
  (goblins--insert-goblins active widths cells)
  (goblins--insert-configurations goblins--dashboard-configs)
  (when-let* ((forwards (goblins--snapshot-forwards goblins--snapshot)))
    (magit-insert-section (goblins-section 'forwards t)
      (let ((exposed (cl-count-if-not
                      (lambda (m) (goblins--port-loopback-p (plist-get m :host_address)))
                      forwards)))
        (magit-insert-heading
          (concat (goblins--face (format "Port mappings (%d)" (length forwards)) 'goblins-status-group)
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
  (goblins--insert-stopped stopped cells widths)
  (magit-insert-section (goblins-section 'server t)
    (goblins--insert-heading-with-hint "Server" "manifest, worktrees, history")
    (goblins--insert-server goblins--server-status)))

(defun goblins--status-hints-for (view)
  "The key hints at the end of VIEW."
  (pcase view
    ('disconnected (if (bound-and-true-p evil-local-mode)
                       "? all actions   S start   gr reconnect   q quit"
                     "? all actions   S start   g reconnect   q quit"))
    ('empty (if (bound-and-true-p evil-local-mode)
                "? all actions   L launch   R run   H history   gr refresh   q quit"
              "? all actions   L launch   R run   H history   g refresh   q quit"))
    (_ (goblins--status-hints))))

(defun goblins--render-overview ()
  "Render state, preserving section identity and folding across updates.
Entering another view puts point on its first action."
  (let* ((view (goblins--dashboard-view-of))
         (changed (not (eq view goblins--dashboard-view)))
         (section (magit-current-section))
         (ident (and section (not changed) (magit-section-ident section)))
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
                         (mapcar (lambda (s) (gethash (plist-get s :id) cells)) sessions)
                         (and (setq goblins--status-wide (goblins--status-wide-p))
                              goblins--status-min-widths))))))
    (setq goblins--dashboard-view view)
    ;; A disconnected view waits for a connection attempt to end first.
    (when (and (not (eq (car goblins--dashboard-fetched) view))
               (not (and (eq view 'disconnected) goblins--connection)))
      (goblins--dashboard-fetch view))
    (erase-buffer)
    (magit-insert-section (goblins-section 'root)
      ;; Without a connection the last snapshot is out of date.
      (unless (eq view 'disconnected)
        (goblins--insert-messaging-warning goblins--snapshot))
      (unless (or (eq view 'disconnected) (equal goblins--notice "Connected"))
        (insert (goblins--safe goblins--notice) "\n"))
      (unless (or (eq view 'disconnected) (bobp)) (insert "\n"))
      (pcase view
        ('disconnected (goblins--insert-disconnected))
        ('empty (when pending (goblins--insert-needs-you pending))
                (goblins--insert-empty stopped cells widths))
        (_ (goblins--insert-connected active stopped requests pending cells widths)))
      ;; The other views end their last section with a blank line.
      (when (eq view 'connected) (insert "\n"))
      (insert (goblins--face (goblins--status-hints-for view) 'goblins-status-dim) "\n"))
    ;; Apply the saved hidden flags to display overlays after insertion.
    (magit-section-show magit-root-section)
    ;; Never fall back to the row now occupying a vanished request's position.
    (goto-char (point-min))
    (if changed
        (when-let* ((first (text-property-not-all (point-min) (point-max) 'goblins-action nil)))
          (goto-char first)
          (skip-chars-forward " "))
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
                        (1- (oref successor end))))))
    (goblins--status-highlight-name))
  (set-buffer-modified-p nil))

;;;; Commands

(defun goblins-run-configuration (name)
  "Run configuration NAME as `goblins-run' from the status buffer does."
  (let ((goblins--run-configuration name))
    (goblins-run)))

(defun goblins-history ()
  "Choose a recorded conversation of this buffer's server to resume."
  (interactive)
  (goblins-resume (current-buffer)
                  (goblins--read-record "Resume conversation: " (current-buffer))))

(defun goblins--agent-section (id)
  "The section of goblin ID's row in this buffer, or nil."
  (cl-labels ((find (section)
                (if (and (object-of-class-p section 'goblins-agent-section)
                         (equal (oref section value) id))
                    section
                  (cl-some #'find (oref section children)))))
    (and magit-root-section (find magit-root-section))))

(defun goblins-choose-owner ()
  "Choose a new owner for the paused raid at point: its row in Needs you,
its heading or one of its goblins."
  (interactive)
  (let* ((request (goblins--status-request-at-point))
         (raid (and (not (equal (plist-get request :kind) "raid-owner"))
                    (goblins--status-raid-at-point)))
         (record (if raid
                     (cl-find-if (lambda (r) (and (equal (plist-get r :kind) "raid-owner")
                                                  (equal (plist-get r :state) "pending")
                                                  (equal (plist-get (plist-get r :preview) :raid)
                                                         (plist-get raid :id))))
                                 (append (plist-get goblins--snapshot :permissions) nil))
                   request)))
    (unless (equal (plist-get record :kind) "raid-owner")
      (user-error "Place point on a paused raid"))
    (goblins-raid-owner-pick (current-buffer) record)))

;;;; The ? menu

(declare-function goblins-eshell "goblins-tramp" (&optional session display source))
(declare-function goblins-shell "goblins-tramp" (&optional session display source))
(declare-function goblins-dired "goblins-tramp" (&optional session display source))
(declare-function goblins-find-file "goblins-tramp" (&optional session source))
(declare-function goblins--messages-open "goblins-messages" (source filters &optional keep))
(declare-function goblins-messages "goblins-messages" (&optional directory))
(declare-function goblins-workspace "goblins-workspace" (&optional directory))

(defun goblins--status-request-at-point ()
  "The request of the line at point, or nil."
  (when-let* ((section (magit-current-section))
              ((object-of-class-p section 'goblins-request-section)))
    (oref section record)))

(defun goblins--status-session-at-point ()
  "The goblin of the line at point: its row's, or its request's, or nil.
A paused raid's request is the raid's, not its former owner's."
  (when-let* ((section (magit-current-section))
              (id (cond ((object-of-class-p section 'goblins-agent-section) (oref section value))
                        ((object-of-class-p section 'goblins-request-section)
                         (let ((record (oref section record)))
                           (unless (equal (plist-get record :kind) "raid-owner")
                             (plist-get record :session)))))))
    (goblins--snapshot-session goblins--snapshot id)))

(defun goblins--status-raid-at-point ()
  "The raid of the line at point, as a snapshot record, or nil: the raid
heading's, or that of the goblin at point."
  (let* ((section (magit-current-section))
         (raids (append (plist-get goblins--snapshot :raids) nil))
         (request (goblins--status-request-at-point))
         (id (or (and (equal (plist-get request :kind) "raid-owner")
                      (plist-get (plist-get request :preview) :raid))
                 (cl-loop for s = section then (oref s parent)
                          while s
                          for value = (oref s value)
                          when (and (consp value) (eq (car value) 'raid))
                          return (if (consp (cdr value)) (cadr value) (cdr value)))
                 (let ((raid (plist-get (goblins--status-session-at-point) :raid)))
                   (and (listp raid) (plist-get raid :id))))))
    (and id (cl-find id raids :key (lambda (r) (plist-get r :id)) :test #'equal))))

(defun goblins--status-goblin ()
  "The goblin at point, or an error saying to select one."
  (or (goblins--status-session-at-point) (user-error "Place point on a goblin")))

(defun goblins-status-dwim ()
  "Act on the line at point.
On a running goblin open its agent as `goblins-sidebar-dwim' does, attaching
if necessary; if it is attached elsewhere, only offer to detach it.  On a
request or a finished goblin show its details, and on a line that offers an
action, such as a configuration to run, run it."
  (interactive)
  (let* ((section (magit-current-section))
         (session (and (not goblins--details) section
                       (object-of-class-p section 'goblins-agent-section)
                       (goblins--snapshot-session goblins--snapshot (oref section value)))))
    (cond
     ((and session (not (goblins--finished-p session)))
      (goblins--open-session-from-line (current-buffer) (plist-get session :id)))
     ((and (not goblins--details)
           (get-text-property (line-beginning-position) 'goblins-action))
      (call-interactively (get-text-property (line-beginning-position) 'goblins-action)))
     (t (goblins-details)))))

(defun goblins--status-raid ()
  "The raid at point, or an error saying to select one."
  (or (goblins--status-raid-at-point) (user-error "Place point on a raid or one of its goblins")))

(defun goblins--menu-connected-p ()
  "Whether the status buffer the ? menu is for has a server."
  (buffer-local-value 'goblins--subscription
                      (or (and (buffer-live-p transient--original-buffer)
                               transient--original-buffer)
                          (current-buffer))))

(defun goblins--menu-group (name)
  "NAME, a group heading of the ? menu."
  (propertize name 'face 'goblins-status-menu-group))

(defun goblins--menu-heading ()
  "What the ? menu acts on: the goblin and the raid at point."
  (let ((session (goblins--status-session-at-point))
        (raid (goblins--status-raid-at-point)))
    (concat (propertize "Goblins" 'face 'goblins-status-dim) "  "
            (cond ((not goblins--subscription) "server not running")
                  ((or session raid)
                   (string-join
                    (delq nil (list (and session (concat (goblins--safe (plist-get session :agent_name))
                                                         " at point"))
                                    (and raid (concat "raid " (goblins--safe (plist-get raid :name))))))
                    " · "))
                  (t "nothing at point")))))

(defun goblins-status-eshell ()
  "Open Eshell inside the goblin at point."
  (interactive)
  (goblins-eshell (goblins--status-goblin) nil (current-buffer)))

(defun goblins-status-dired ()
  "Open Dired inside the goblin at point."
  (interactive)
  (goblins-dired (goblins--status-goblin) nil (current-buffer)))

(defun goblins-status-find-file ()
  "Visit a file inside the goblin at point."
  (interactive)
  (goblins-find-file (goblins--status-goblin) (current-buffer)))

(defun goblins-status-shell ()
  "Open a new shell terminal inside the goblin at point."
  (interactive)
  (goblins-shell (goblins--status-goblin) nil (current-buffer)))

(defun goblins-status-permissions ()
  "Show the requests of the goblin at point, the current one first."
  (interactive)
  (goblins--display-right (goblins--permissions-buffer (current-buffer)
                                             (plist-get (goblins--status-goblin) :id))))

(defun goblins-status-messages ()
  "Show the messages of the goblin at point."
  (interactive)
  (goblins--messages-open (current-buffer)
                          (list :goblin (plist-get (goblins--status-goblin) :id))))

(defun goblins-status-info ()
  "Show what the daemon knows about the goblin at point."
  (interactive)
  (goblins--display-right (goblins--info-buffer (current-buffer) (plist-get (goblins--status-goblin) :id))))

(defun goblins-status-stop ()
  "Stop the goblin at point, after confirming."
  (interactive)
  (goblins-stop-goblin (current-buffer) (plist-get (goblins--status-goblin) :id)))

(defun goblins-status-kill-execs ()
  "Kill every shell and command inside the goblin at point, after confirming."
  (interactive)
  (goblins-kill-goblin-execs (current-buffer) (plist-get (goblins--status-goblin) :id)))

(defun goblins-status-invite ()
  "Put the goblin at point in a raid: a new one you name, or one you choose.
On a raid heading, invite a goblin you choose into that raid."
  (interactive)
  (let ((session (goblins--status-session-at-point)))
    (if session
        (goblins--raid-around (current-buffer) session)
      (let ((raid (plist-get (goblins--status-raid) :name)))
        (goblins--raid-invite
         (current-buffer) raid
         (plist-get (goblins--read-session (current-buffer)
                                           (goblins--raid-candidates goblins--snapshot)
                                           (format "Invite to %s: " raid))
                    :id))))))

(defun goblins-status-raid-page ()
  "Show the page of the raid at point: its members, to kick, make owner or
give a role."
  (interactive)
  (goblins--display-right (goblins--raid-buffer (current-buffer) (plist-get (goblins--status-raid) :name))))

(defun goblins-status-dissolve (&optional stop)
  "Dissolve the raid at point after confirming; its goblins keep running.
With a prefix argument STOP, they are stopped too."
  (interactive "P")
  (goblins-destroy-raid (current-buffer) (plist-get (goblins--status-raid) :name) stop))

(transient-define-prefix goblins-status-dispatch ()
  "Every action of the Goblins status buffer.
Goblin actions act on the goblin at point; Raid actions on the raid at
point or the raid of the goblin at point."
  [:description goblins--menu-heading
   [:description (lambda () (goblins--menu-group "Launch"))
    ("L" "launch preset" goblins-launch :if goblins--menu-connected-p)
    ("R" "run a goblin" goblins-run :if goblins--menu-connected-p)
    ("H" "resume a conversation" goblins-history :if goblins--menu-connected-p)
    ("S" "start server" goblins-start-server)]
   [:description (lambda () (goblins--menu-group "Goblin"))
    ("RET" "open, or details" goblins-status-dwim)
    ("=" "details" goblins-details)
    ("t" "terminal" goblins-visit)
    ("n" "new shell" goblins-status-shell)
    ("p" "requests" goblins-status-permissions)
    ("e" "eshell" goblins-status-eshell)
    ("/" "dired" goblins-status-dired)
    ("f" "find file" goblins-status-find-file)
    ("m" "messages" goblins-status-messages)
    ("I" "info" goblins-status-info)
    ("s" "stop" goblins-status-stop)
    ("x" "kill shells and commands" goblins-status-kill-execs)]
   [:description (lambda () (goblins--menu-group "Raid"))
    ("i" "create, join or invite" goblins-status-invite)
    ("v" "raid page" goblins-status-raid-page)
    ("o" "choose owner (paused)" goblins-choose-owner)
    ("D" "dissolve" goblins-status-dissolve)]
   [:description (lambda () (goblins--menu-group "Requests"))
    ("a" "accept" goblins-accept)
    ("d" "deny" goblins-deny)]
   [:description (lambda () (goblins--menu-group "Views"))
    ("P" "ports" goblins-status-ports)
    ("M" "all messages" goblins-status-all-messages)
    ("w" "workspace" goblins-status-workspace)
    ("TAB" "fold" goblins-toggle-section)
    ("g" "refresh" goblins-refresh)
    ("Q" "stop server" goblins-stop-server)
    ("q" "quit" goblins-quit)]])

(defun goblins-status-all-messages ()
  "Show the messages goblins of this buffer's server sent each other."
  (interactive)
  (goblins-messages goblins--directory))

(defun goblins-status-workspace ()
  "Open the workspace of this buffer's server."
  (interactive)
  (goblins-workspace goblins--directory))

;;;; For the workspace

(defun goblins-dashboard-buffer (&optional goblin)
  "The dashboard of GOBLIN's server, or of the workspace's, not shown.
Each server has one dashboard, which holds the connection to it."
  (or (goblins--goblin-source goblin) (goblins--workspace-source)))

(provide 'goblins-dashboard)
;;; goblins-dashboard.el ends here
