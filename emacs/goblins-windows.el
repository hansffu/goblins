;;; goblins-windows.el --- Windows of the Goblins workspace -*- lexical-binding: t; -*-

;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: tools, processes

;;; Commentary:
;; The workspace shows the buffers `goblins-workspace-buffer-alist' returns for
;; the selected goblin, in the windows `goblins-workspace-display-buffer-alist'
;; chooses.  Buffers Goblins opens on demand follow the same rules.
;;
;; A window opened for an entry of the first option carries the entry's key in
;; its `goblins-key' parameter, and is reused for the entry's next buffer.  Side
;; windows without a key are other packages'.  Every other window belongs to
;; the selected goblin: leaving the goblin remembers its buffer and closes it.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defvar goblins--snapshot)
(defvar goblins--directory)
(defvar goblins--session-key)
(defvar goblins--sidebar-source)
(defvar goblins-display-agent-function)
(declare-function goblins--status-buffer "goblins" (&optional directory))
(declare-function goblins--terminal-buffer "goblins" (session))
(declare-function goblins--snapshot-session "goblins-views" (snapshot id))
(declare-function goblins--external-agent-p "goblins-workspace" (buffer))
(declare-function goblins-workspace-sidebar-buffer "goblins-workspace" (goblin))
(declare-function goblins-workspace-request-buffer "goblins-views" (goblin))
(declare-function goblins--live-edits "goblins-views" ())

(defconst goblins--sidebar-buffer-name "*Goblins Sidebar*")

;;;; Options

(defcustom goblins-workspace-buffer-alist
  '((sidebar . goblins-workspace-sidebar-buffer)
    (agent . goblins-workspace-agent-buffer)
    (request . goblins-workspace-request-buffer)
    (restore . goblins-workspace-restored-buffers))
  "What the workspace shows, as an alist from a key to a function.
Each function is called with the selected goblin, or nil when none is
selected, and returns a buffer, a list of buffers or nil.  It may create the
buffers but does not show them: `goblins-workspace-display-buffer-alist' says
where they go, in the order of this list.  See `goblins-goblin-id',
`goblins-goblin-session' and `goblins-goblin-snapshot' for what is known about
the goblin.

The functions are called when the workspace opens, when another goblin is
selected and by \\[goblins-workspace-refresh].  The first entry of a key
counts, so an entry put before a default one replaces it.

These keys have a meaning of their own:
`sidebar'  the list of goblins, which `goblins-sidebar-toggle' hides.
`agent'    the goblin's terminal, a single buffer, in the agent window.
`request'  also shown when the selected goblin asks for something.
`restore'  the buffers you left beside the goblin.  A buffer that another
           entry returns too is shown for that entry instead."
  :type '(alist :key-type symbol :value-type function) :group 'goblins)

(defun goblins-fit-request-window (window)
  "Fit WINDOW, which shows a request, to its text."
  (fit-window-to-buffer window 12 2))

(defconst goblins--request-display-action
  '((display-buffer-in-side-window)
    (side . bottom) (slot . 0)
    (window-height . goblins-fit-request-window)
    (window-parameters (no-delete-other-windows . t)))
  "How a request pops up, in the workspace by default and always outside it.")

(defcustom goblins-workspace-display-buffer-alist
  `(((category . sidebar)
     (display-buffer-in-side-window)
     (side . left) (slot . 0)
     (window-width . goblins-sidebar-fit-width)
     ;; Other windows' splits and balancing leave its width alone; you may
     ;; resize it.
     (preserve-size . (t . nil))
     (dedicated . t)
     (window-parameters (no-delete-other-windows . t)))
    ((category . agent) (goblins-display-buffer-in-agent-window))
    ((category . request) ,@goblins--request-display-action)
    (t (goblins-display-buffer-beside-agent)))
  "Where the workspace shows buffers, in the format of `display-buffer-alist'.
The first rule whose condition matches a buffer decides.  A condition of the
form (category . KEY) matches the buffers of the entry KEY of
`goblins-workspace-buffer-alist'; it works on Emacs 29 too.

The rules cover every buffer Goblins shows in the workspace, also those you
open yourself, which have no category.  There they come instead of
`display-buffer-alist', which still applies outside the workspace and to what
other commands show.  \\[goblins-workspace-refresh] applies changed rules.

The agent window cannot be a side window."
  :type `(alist :key-type (choice :tag "Condition" (const t) regexp
                                  (cons :tag "Entry" (const category) symbol)
                                  sexp)
                :value-type ,display-buffer--action-custom-type)
  :group 'goblins)

;;;; The selected goblin
;;
;; A goblin is (DIRECTORY . SESSION-ID), DIRECTORY its daemon's key, or
;; (external . BUFFER) for an external agent, see `goblins-external-agent-mode'.

(defvar goblins--last-goblin nil
  "The selected goblin, whose windows show, or nil.")

(defvar goblins--previous-goblin nil
  "The goblin selected before `goblins--last-goblin', or nil.")

(defvar goblins--remembered-buffers (make-hash-table :test #'equal)
  "Goblin to the buffers left beside it, in the order of their windows.")

(defun goblins--selected-directory ()
  "The server state directory of the selected goblin; nil when none, or an
external agent, is selected."
  (and (stringp (car goblins--last-goblin)) (car goblins--last-goblin)))

(defun goblins--note-selected (key)
  "Make KEY, (DIRECTORY . SESSION-ID), the selected goblin."
  (unless (equal key goblins--last-goblin)
    (setq goblins--previous-goblin goblins--last-goblin
          goblins--last-goblin key)))

(defun goblins-selected-goblin ()
  "The goblin or external agent selected in the workspace, or nil.
`goblins-workspace-buffer-alist' passes its functions the same value.  Pass
it to `goblins-goblin-id' and the like; its form may change."
  goblins--last-goblin)

(defun goblins-goblin-id (goblin)
  "The session ID of GOBLIN, or the buffer of an external agent."
  (cdr goblin))

(defun goblins--goblin-source (goblin)
  "The status buffer of GOBLIN's server, or nil; always nil for an external
agent."
  (and (stringp (car goblin)) (get-buffer (format "*Goblins: %s*" (car goblin)))))

(defun goblins-goblin-snapshot (goblin)
  "The last snapshot of GOBLIN's server, a plist, or nil when there is none.
It is the `state.snapshot' of docs/API.org, with the server's :sessions, :raids
and :permissions.  An external agent has none."
  (when-let* ((source (goblins--goblin-source goblin)))
    (buffer-local-value 'goblins--snapshot source)))

(defun goblins-goblin-session (goblin)
  "GOBLIN's session record, a plist with its :agent_name, :state, :cwd and more.
Nil when its server no longer lists it, and for an external agent."
  (goblins--snapshot-session (goblins-goblin-snapshot goblin) (goblins-goblin-id goblin)))

(defun goblins--workspace-source ()
  "The status buffer of the workspace's server: the sidebar's, else that of
the goblin selected last, else the default server's."
  (let ((sidebar (get-buffer goblins--sidebar-buffer-name)))
    (if (and sidebar (buffer-live-p (buffer-local-value 'goblins--sidebar-source sidebar)))
        (buffer-local-value 'goblins--sidebar-source sidebar)
      (goblins--status-buffer (goblins--selected-directory)))))

;;;; Finding windows

(defvar goblins--placing nil
  "The key of the entry whose buffer is being placed; nil for other buffers.")
(defvar goblins--vacant-window nil
  "A main window that shows nothing the workspace wants, free for an entry.")
(defvar goblins--agent-coming nil
  "Whether the agent has a buffer but no window yet, while entries are placed.")
(defvar goblins--by-rule nil
  "Non-nil while a rule places a buffer: it may split the agent window anywhere.")

(defun goblins--window-key (window)
  "The key of the entry WINDOW shows, or nil."
  (window-parameter window 'goblins-key))

(defun goblins--in-workspace-p ()
  "Whether this frame shows the workspace: its sidebar or a window of its own.
Window parameters belong to the window configuration, so another tab of the
frame is not in the workspace."
  (and (or (get-buffer-window goblins--sidebar-buffer-name)
           (cl-some (lambda (w) (or (window-parameter w 'goblins-workspace)
                                    (goblins--window-key w)))
                    (window-list nil 'no-minibuf)))
       t))

(defun goblins--windows-in-order (windows)
  "WINDOWS from left to right, then top to bottom."
  (sort (copy-sequence windows)
        (lambda (a b) (or (< (window-left-column a) (window-left-column b))
                          (and (= (window-left-column a) (window-left-column b))
                               (< (window-top-line a) (window-top-line b)))))))

(defun goblins--main-windows ()
  "This frame's windows other than side windows and the minibuffer."
  (cl-remove-if (lambda (w) (window-parameter w 'window-side)) (window-list nil 'no-minibuf)))

(defun goblins--agent-window ()
  "The workspace's agent window, else the main window it would take."
  (let ((windows (goblins--main-windows)))
    (or (cl-find 'agent windows :key #'goblins--window-key)
        (car (memq goblins--vacant-window windows))
        (car (goblins--windows-in-order windows)))))

(defun goblins--main-window ()
  "The agent window in the workspace, else the most recently used window."
  (if (goblins--in-workspace-p)
      (goblins--agent-window)
    (goblins--latest-window (goblins--main-windows))))

(defun goblins--latest-window (windows)
  "The most recently used of WINDOWS, or nil."
  (car (sort (copy-sequence windows)
             (lambda (a b) (> (window-use-time a) (window-use-time b))))))

(defun goblins--goblin-window-p (window)
  "Whether WINDOW belongs to the selected goblin: its buffer is remembered."
  (let ((key (goblins--window-key window)))
    (or (eq key 'restore)
        (not (or key (window-parameter window 'window-side))))))

(defun goblins--beside-windows ()
  "The main windows beside the agent that `goblins-display-buffer-beside-agent'
made or may use, in order."
  (cl-remove-if-not (lambda (w) (or (window-parameter w 'goblins-beside)
                                    (goblins--goblin-window-p w)))
                    (goblins--windows-in-order
                     (remq (goblins--agent-window) (goblins--main-windows)))))

(defun goblins--right-window ()
  "The most recently used of the goblin's windows beside the agent, or nil."
  (goblins--latest-window (cl-remove-if-not #'goblins--goblin-window-p
                                            (goblins--beside-windows))))

;;;; The agent window

(defun goblins--refuse-agent-window-delete (_window)
  "The `delete-window' parameter of the agent window."
  (user-error "The agent window stays; select another goblin to change it"))

(defun goblins--split-agent-window-aside (window size side)
  "The `split-window' parameter of the agent window WINDOW.
Split it like `split-window', but with the new window right of or below it:
the agent window stays on the left, whichever command splits it.  Only a
rule of `goblins-workspace-display-buffer-alist' may do otherwise."
  (let ((ignore-window-parameters t))
    (split-window window size (if goblins--by-rule side
                                (pcase side ('left 'right) ('above 'below) (_ side))))))

(defun goblins--release-window (window)
  "Make WINDOW an ordinary window again."
  (set-window-dedicated-p window nil)
  (dolist (parameter '(goblins-key goblins-beside no-delete-other-windows
                                   delete-window split-window))
    (set-window-parameter window parameter nil)))

(defun goblins--set-agent-buffer (window buffer)
  "Show BUFFER in WINDOW and dedicate WINDOW to the agent.
Deleting the other windows keeps it, deleting it is refused, and splitting it
puts the new window right of or below it.  WINDOW also
marks the frame as the workspace, while the sidebar is hidden too."
  (goblins--release-window window)
  (set-window-buffer window buffer)
  (set-window-dedicated-p window t)
  (set-window-parameter window 'goblins-workspace t)
  (set-window-parameter window 'goblins-key 'agent)
  (set-window-parameter window 'no-delete-other-windows t)
  (set-window-parameter window 'delete-window #'goblins--refuse-agent-window-delete)
  (set-window-parameter window 'split-window #'goblins--split-agent-window-aside))

(defun goblins--agent-buffer-killed ()
  "Keep an agent window whose buffer dies, showing the status buffer instead.
Emacs would delete the dedicated window otherwise."
  (let ((dying (current-buffer)))
    (dolist (window (get-buffer-window-list dying nil t))
      (when (eq (goblins--window-key window) 'agent)
        (goblins--set-agent-buffer
         window
         (let ((source (and (get-buffer goblins--sidebar-buffer-name)
                            (buffer-local-value 'goblins--sidebar-source
                                                (get-buffer goblins--sidebar-buffer-name)))))
           (if (and (buffer-live-p source) (not (eq source dying)))
               source
             (get-scratch-buffer-create))))))))
(add-hook 'kill-buffer-hook #'goblins--agent-buffer-killed)

;;;; Placing a buffer by the rules

(defun goblins--resolve-category (condition key)
  "CONDITION of a rule with each (category . KEY) replaced by whether it holds.
`buffer-match-p' knows categories only since Emacs 30."
  (pcase condition
    (`(category . ,category) (and key (eq category key)))
    (`(,(and operator (or 'and 'or 'not)) . ,conditions)
     (cons operator (mapcar (lambda (c) (goblins--resolve-category c key)) conditions)))
    (_ condition)))

(defun goblins--display-rule (buffer key)
  "The action of the first rule for BUFFER of the entry KEY, or nil."
  (let ((action (and key `(nil (category . ,key)))))
    (cdr (cl-find-if (lambda (rule)
                       (buffer-match-p (goblins--resolve-category (car rule) key) buffer action))
                     goblins-workspace-display-buffer-alist))))

(defun goblins--fit-window (window)
  "Fit WINDOW to its buffer where the buffer's rule has a function for that."
  (let ((alist (cdr (goblins--display-rule (window-buffer window) (goblins--window-key window)))))
    (dolist (size '(window-height window-width))
      (when (functionp (alist-get size alist))
        (ignore-errors (funcall (alist-get size alist) window))))))

(defun goblins--taken-windows ()
  "The windows the buffer being placed must leave as they are.
A buffer of an entry gets a window of its own.  Any other buffer may use the
goblin's windows, and side windows, but no other entry's."
  (cl-remove-if (lambda (w)
                  (pcase goblins--placing
                    ('nil (memq (goblins--window-key w) '(nil restore)))
                    ('agent (and (eq w (goblins--agent-window))
                                 (memq (goblins--window-key w) '(nil agent))))
                    (_ (and (eq w goblins--vacant-window) (not goblins--agent-coming)))))
                (window-list nil 'no-minibuf)))

(defun goblins--free-slot (alist windows)
  "The slot of ALIST, or the next one none of WINDOWS has on its side."
  (let ((side (alist-get 'side alist 'bottom))
        (slot (or (alist-get 'slot alist) 0)))
    (while (cl-some (lambda (w) (and (eq (window-parameter w 'window-side) side)
                                     (eql (window-parameter w 'window-slot) slot)))
                    windows)
      (setq slot (1+ slot)))
    slot))

(defun goblins--display-by-rule (buffer key alist)
  "Show BUFFER of the entry KEY by its rule and return the window, or nil.
ALIST adds to the rule's action alist.  When the only window left is taken,
that window keeps its buffer and BUFFER is not shown."
  (let* ((goblins--placing key)
         (goblins--by-rule t)
         (rule (goblins--display-rule buffer key))
         (functions (if (functionp (car rule)) (list (car rule)) (car rule)))
         (alist (append (and key `((category . ,key))) (cdr rule) alist))
         (taken (mapcar (lambda (w) (list w (window-buffer w) (window-start w) (window-point w)
                                          (window-dedicated-p w) (window-parameter w 'window-slot)))
                        (goblins--taken-windows)))
         (display-buffer-alist nil)
         (display-buffer-overriding-action nil)
         (window (display-buffer
                  buffer `(,(append functions '(display-buffer-no-window))
                           (slot . ,(goblins--free-slot alist (mapcar #'car taken)))
                           (allow-no-window . t)
                           ,@alist))))
    (pcase (assq window taken)
      (`(,_ ,old ,start ,point ,dedicated ,slot)
       (set-window-dedicated-p window nil)
       (set-window-buffer window old)
       (set-window-start window start t)
       (set-window-point window point)
       (set-window-dedicated-p window dedicated)
       (set-window-parameter window 'window-slot slot)
       nil)
      (_ window))))

(defun goblins--show (buffer &optional key alist)
  "Show BUFFER by the workspace's rules and return its window, or nil if none
fits.  KEY is the entry it is shown for, if any, and ALIST adds to the action
alist.  A buffer already visible keeps its window."
  (or (and (not (eq key 'agent))
           (car (remq goblins--vacant-window (get-buffer-window-list buffer 'no-minibuf))))
      (let ((window (goblins--display-by-rule buffer key alist)))
        (when (and window (eq key 'agent) (window-parameter window 'window-side))
          (message "The agent window cannot be a side window")
          (delete-window window)
          (setq window nil))
        (cond ((eq key 'agent)
               (unless window
                 (setq window (goblins-display-buffer-in-agent-window buffer nil)))
               (when window (goblins--set-agent-buffer window buffer)))
              ((and window key) (set-window-parameter window 'goblins-key key)))
        (when (eq window goblins--vacant-window) (setq goblins--vacant-window nil))
        window)))

(defun goblins-display-buffer-in-agent-window (buffer alist)
  "A `display-buffer' action: BUFFER in the workspace's agent window.
Without one it becomes the window on the left.  ALIST is the action alist."
  (let ((window (goblins--agent-window)))
    (if (memq (goblins--window-key window) '(nil agent))
        (window--display-buffer buffer window 'reuse alist)
      ;; Another entry has the only main window.
      (when-let* ((new (split-window-no-error window nil 'left)))
        (window--display-buffer buffer new 'window alist)))))

(defun goblins--work-window ()
  (cl-find 'work (goblins--main-windows) :key #'goblins--window-key))

(defun goblins--close-work ()
  (when-let* ((window (goblins--work-window)))
    (let ((buffer (window-buffer window)))
      (delete-window window)
      (kill-buffer buffer))))

(defun goblins--show-work (buffer placement)
  "Display BUFFER in a dedicated split of the agent, leaving files alone."
  (let* ((agent (goblins--agent-window))
         (window-combination-limit t)
         (window (or (goblins--work-window)
                     (and (eq placement 'right) (>= (window-width agent) 100)
                          (split-window-no-error agent nil 'right))
                     (split-window-no-error agent nil 'below)
                     (user-error "No room for a work window"))))
    (set-window-dedicated-p window nil)
    (set-window-buffer window buffer)
    (set-window-parameter window 'goblins-key 'work)
    (set-window-dedicated-p window t)
    (select-window window)))

(defun goblins--split-agent-window (agent)
  "Split a window off AGENT for the other buffers and return it, or nil.
Right of the agent when AGENT is at least `split-width-threshold' wide, else
below it when at least `split-height-threshold' high, else below it if it
fits at all.  In a frame too small for two windows, nil."
  ;; Always a new combination, never a sibling in one with other windows.
  (let ((window-combination-limit t))
    (cond ((goblins--work-window)
           (split-window-no-error (window-parent agent) nil 'right))
          ((window-splittable-p agent t) (split-window agent nil 'right))
          ((window-splittable-p agent) (split-window agent nil 'below))
          (t (goblins--split-below agent)))))

(defun goblins--split-below (window)
  "Split a window off WINDOW below it and return it, or nil if it does not fit."
  (when (let ((split-height-threshold 0)) (window-splittable-p window))
    (split-window window nil 'below)))

(defun goblins--stack-below (window)
  "Add a window to the stack beside the agent, below WINDOW, its last one.
Return it, or nil if it does not fit."
  (let* ((agent (goblins--agent-window))
         ;; Keep the agent, above the stack in a narrow frame, out of it.
         (window-combination-limit (eq (window-parent window) (window-parent agent)))
         (new (goblins--split-below window)))
    (when new (balance-windows (window-parent new)))
    new))

(defun goblins-display-buffer-beside-agent (buffer alist)
  "A `display-buffer' action: BUFFER beside the workspace's agent window.
A buffer you open takes the goblin's window used last there.  Without one,
and for each buffer of `goblins-workspace-buffer-alist', a new window opens:
right of the agent, or below it in a narrow frame, and below the windows
already there.  A `direction' in ALIST opens it as
`display-buffer-in-direction' does instead."
  (if (assq 'direction alist)
      (display-buffer-in-direction buffer alist)
    (let* ((agent (goblins--agent-window))
           (beside (goblins--beside-windows))
           (usable (and (not goblins--placing)
                        (cl-remove-if-not #'goblins--goblin-window-p beside)))
           (others (if (alist-get 'inhibit-same-window alist)
                       (remq (selected-window) usable)
                     usable)))
      (cond
       (others (window--display-buffer buffer (goblins--latest-window others) 'reuse alist))
       ((and (eq agent goblins--vacant-window) (not goblins--agent-coming))
        (window--display-buffer buffer agent 'reuse alist))
       ((when-let* ((window (if beside
                                (goblins--stack-below (car (last beside)))
                              (goblins--split-agent-window agent))))
          (set-window-parameter window 'goblins-beside t)
          (window--display-buffer buffer window 'window alist)))
       (usable (window--display-buffer buffer (goblins--latest-window usable) 'reuse alist))))))

;;;; Showing the entries

(defun goblins--entry-p (key)
  "Whether `goblins-workspace-buffer-alist' has an entry KEY."
  (assq key goblins-workspace-buffer-alist))

(defun goblins--entry-buffers (key goblin)
  "The live buffers the entry KEY returns for GOBLIN.
If its function fails, say so and return none."
  (let ((buffers (condition-case err
                     (save-current-buffer
                       (ensure-list
                        (funcall (alist-get key goblins-workspace-buffer-alist) goblin)))
                   (error (message "Goblins workspace: %s failed: %s"
                                   key (error-message-string err))
                          nil))))
    (setq buffers (cl-remove-if-not #'buffer-live-p buffers))
    (if (eq key 'agent) (take 1 buffers) buffers)))

(defun goblins--wanted-buffers (goblin &optional agent)
  "What the workspace shows for GOBLIN, as ((KEY . BUFFERS)...), each buffer
once: for the first entry that returns it, and for `restore' only if no other
entry does.  The buffer AGENT shows for the `agent' entry instead of its own."
  (let ((wanted (mapcar (lambda (key)
                          (cons key (if (and agent (eq key 'agent)) (list agent)
                                      (goblins--entry-buffers key goblin))))
                        (delete-dups (mapcar #'car goblins-workspace-buffer-alist))))
        seen)
    ;; An editor waits for its approval, also without a `request' entry.
    (when (and (not (goblins--entry-p 'request)) (goblins--live-edits))
      (setq wanted (append wanted (list (list 'request (goblins-workspace-request-buffer
                                                        goblin))))))
    (dolist (entry (append (assq-delete-all 'restore (copy-sequence wanted))
                           (list (assq 'restore wanted))))
      (when entry
        (setcdr entry (cl-loop for buffer in (cdr entry)
                               when (and (buffer-live-p buffer) (not (memq buffer seen)))
                               collect buffer and do (push buffer seen)))))
    wanted))

(defun goblins--reuse-window (window buffer)
  "Show BUFFER in WINDOW, which showed another buffer of the same entry."
  (cond
   ((eq (window-buffer window) buffer))
   ((eq (goblins--window-key window) 'agent) (goblins--set-agent-buffer window buffer))
   (t (let ((dedicated (window-dedicated-p window)))
        (set-window-dedicated-p window nil)
        (set-window-buffer window buffer)
        (set-window-dedicated-p window dedicated)
        ;; Quitting closes the window, as if it were opened for BUFFER; it
        ;; never goes back to another goblin's buffer.
        (set-window-prev-buffers window nil)
        (set-window-parameter window 'quit-restore
                              (list 'window 'window (selected-window) buffer))
        (set-window-parameter window 'quit-restore-prev nil)
        (goblins--fit-window window)))))

(defun goblins--close-window (window)
  "Close WINDOW, or free it when it is the only main window."
  (if (or (window-parameter window 'window-side) (cdr (goblins--main-windows)))
      (delete-window window)
    (goblins--release-window window)))

(defun goblins--reuse-entry-windows (key buffers)
  "Show BUFFERS in the windows of the entry KEY and close the windows left over.
A window is only reused for a buffer of the same rule.  Return the buffers
without a window."
  (dolist (window (goblins--windows-in-order
                   (cl-remove key (window-list nil 'no-minibuf)
                              :key #'goblins--window-key :test-not #'eq)))
    (if (and buffers
             (or (eq key 'agent)
                 (eq (goblins--display-rule (window-buffer window) key)
                     (goblins--display-rule (car buffers) key))))
        (goblins--reuse-window window (pop buffers))
      (if (eq key 'agent) (goblins--release-window window) (goblins--close-window window))))
  buffers)

(defun goblins--show-entry (key &optional buffers)
  "Show BUFFERS, by default those it returns now, for the entry KEY alone."
  (dolist (buffer (goblins--reuse-entry-windows
                   key (or buffers (goblins--entry-buffers key goblins--last-goblin))))
    (goblins--show buffer key)))

(defun goblins--update-workspace (goblin &optional agent)
  "Show what `goblins-workspace-buffer-alist' returns for GOBLIN, and select
the agent window.  With the buffer AGENT, that shows for the `agent' entry.
The windows of the goblin shown so far are closed, see
`goblins--remember-buffers'."
  (goblins--close-work)
  (let ((wanted (goblins--wanted-buffers goblin agent)))
    ;; One main window always stays: the agent's, if there is one.
    (dolist (window (remq (goblins--agent-window) (window-list nil 'no-minibuf)))
      (let ((key (goblins--window-key window)))
        (when (if key (not (assq key wanted)) (not (window-parameter window 'window-side)))
          (goblins--close-window window))))
    (unless (assq (goblins--window-key (goblins--agent-window)) wanted)
      (goblins--release-window (goblins--agent-window)))
    ;; Reuse before opening, so that a buffer moves rather than disappears.
    (dolist (entry wanted)
      (setcdr entry (goblins--reuse-entry-windows (car entry) (cdr entry))))
    (let* ((left (goblins--agent-window))
           (goblins--vacant-window (and (not (goblins--window-key left)) left))
           (goblins--agent-coming (and (alist-get 'agent wanted) t)))
      ;; A rule may place a buffer relative to the selected window.
      (select-window left)
      (dolist (entry wanted)
        (dolist (buffer (cdr entry)) (goblins--show buffer (car entry)))
        (when (eq (car entry) 'agent) (setq goblins--agent-coming nil)))
      (when goblins--vacant-window
        (if (cdr (goblins--main-windows))
            (delete-window goblins--vacant-window)
          ;; Emacs needs a main window; the status buffer holds the place.
          (set-window-buffer goblins--vacant-window (goblins--workspace-source))
          (set-window-parameter goblins--vacant-window 'goblins-key 'vacant)))))
  (let ((agent (goblins--agent-window)))
    (set-window-parameter agent 'goblins-workspace t)
    (select-window agent))
  (when (and agent (not (goblins--entry-p 'agent))) (goblins--display-right agent)))

(defun goblins-workspace-refresh ()
  "Open the workspace's windows anew, for example on another screen.
This applies `goblins-workspace-buffer-alist' and
`goblins-workspace-display-buffer-alist' again, also after changing them."
  (interactive)
  (unless (goblins--in-workspace-p) (user-error "Not in the Goblins workspace"))
  (let ((buffer (window-buffer)))
    (goblins--remember-buffers)
    (goblins--release-window (goblins--agent-window))
    (dolist (window (window-list nil 'no-minibuf))
      (when (goblins--window-key window) (goblins--close-window window)))
    (goblins--update-workspace goblins--last-goblin)
    (when-let* ((window (get-buffer-window buffer))) (select-window window))))

;;;; The default entries

(defun goblins-workspace-agent-buffer (goblin)
  "GOBLIN's agent terminal, or the external agent it is.
Without a terminal here, the status buffer of its server holds its place."
  (if (goblins--external-agent-p (goblins-goblin-id goblin))
      (goblins-goblin-id goblin)
    (let ((source (or (goblins--goblin-source goblin) (goblins--workspace-source))))
      (or (and goblin (with-current-buffer source
                        (goblins--terminal-buffer (goblins-goblin-id goblin))))
          source))))

(defun goblins--view-buffer-p (buffer)
  "Whether BUFFER is one of the views shared between goblins."
  (with-current-buffer buffer
    (derived-mode-p 'goblins-info-mode 'goblins-permissions-mode 'goblins-raid-mode
                    'goblins-messages-mode 'goblins-message-mode
                    'goblins-questions-mode 'goblins-question-mode)))

(defun goblins--window-buffer-to-remember (window)
  "The buffer to remember for WINDOW, or nil.
For a view that is the buffer it replaced there, if any."
  (let ((buffer (window-buffer window)))
    (if (not (goblins--view-buffer-p buffer))
        buffer
      ;; Emacs 31 keeps what the window showed first in `quit-restore', and
      ;; what the buffer replaced later in `quit-restore-prev'.
      (cl-loop for parameter in '(quit-restore-prev quit-restore)
               for (type previous _selected for) = (window-parameter window parameter)
               when (and (eq type 'other) (eq for buffer)
                         (buffer-live-p (car previous))
                         (not (goblins--view-buffer-p (car previous))))
               return (car previous)))))

(defun goblins--remember-buffers ()
  "Remember the buffers beside the selected goblin, if the workspace shows them."
  (when (and goblins--last-goblin (goblins--in-workspace-p))
    (puthash goblins--last-goblin
             (delete-dups
              (delq nil (mapcar #'goblins--window-buffer-to-remember
                                (goblins--windows-in-order
                                 (cl-remove-if-not #'goblins--goblin-window-p
                                                   (window-list nil 'no-minibuf))))))
             goblins--remembered-buffers)))

(defun goblins-workspace-restored-buffers (goblin)
  "The buffers that were beside GOBLIN when you left it, in their order.
Views shared between goblins, such as info, are not remembered."
  (cl-remove-if-not #'buffer-live-p (gethash goblin goblins--remembered-buffers)))

(defun goblins--forget-stopped-goblins ()
  "Forget the buffers of this status buffer's goblins that stopped."
  (let ((directory goblins--directory))
    (maphash (lambda (goblin _)
               (when (and (equal (car goblin) directory)
                          (member (plist-get (goblins--snapshot-session goblins--snapshot (cdr goblin))
                                             :state)
                                  '(nil "stopped" "failed")))
                 (remhash goblin goblins--remembered-buffers)))
             goblins--remembered-buffers)))
(add-hook 'goblins-snapshot-hook #'goblins--forget-stopped-goblins)

;;;; Showing buffers on demand

(defun goblins--display-right (buffer &optional alist)
  "Show BUFFER by the workspace's rules, by default beside the agent.
Select its window.  ALIST adds to the action alist.  In a frame too small for it, it replaces the
agent for now.  Outside the workspace, pop it up."
  (if (not (goblins--in-workspace-p))
      (pop-to-buffer buffer)
    (select-window
     (or (goblins--show buffer nil alist)
         (goblins-display-buffer-beside-agent buffer nil)
         (let ((agent (goblins--agent-window)))
           (goblins--release-window agent)
           (set-window-buffer agent buffer)
           agent))))
  buffer)

(defun goblins--display-main (buffer)
  "Show BUFFER, a view such as info, as `goblins--display-right' does.
\\[quit-window] there puts back what the window showed before."
  (goblins--display-right buffer))

(defun goblins--display-buffer-by-rules (buffer alist)
  "A `display-buffer' action: BUFFER by the workspace's rules, ALIST added."
  (goblins--show buffer nil alist))

(defun goblins--display-new-agent (buffer)
  "Show BUFFER, a new agent terminal, in the agent window and select it.
Its goblin becomes the selected one.  That also hides the status buffer the
workspace showed before any agent.  Outside the workspace,
`goblins-display-agent-function' shows it."
  (if (goblins--in-workspace-p)
      (let ((key (buffer-local-value 'goblins--session-key buffer)))
        (goblins--remember-buffers)
        (when key (goblins--note-selected (cons (car key) (nth 2 key))))
        (goblins--update-workspace (and key goblins--last-goblin) buffer))
    (funcall goblins-display-agent-function buffer))
  buffer)

(provide 'goblins-windows)
;;; goblins-windows.el ends here
