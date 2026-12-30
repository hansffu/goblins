;;; goblins-acp.el --- Show an agent chat in agent-shell -*- lexical-binding: t; no-byte-compile: t; -*-

;; Package-Requires: ((emacs "29.1") (shell-maker "0.98.2") (agent-shell "0.89.2") (acp "0.17.1"))

;;; Commentary:
;; Package builders compile every .el file, including both test suites that
;; load this one.  Keep all three as source so only opening an ACP viewer
;; or running its tests requires the user's agent-shell installation.
;; The sandbox owns ACP and all agent operations.  This file speaks only the
;; viewer protocol and shows the chat in a real agent-shell buffer, so its
;; look, keys and commands are agent-shell's own.
;;
;; agent-shell talks to an agent through an acp.el client.  Here that client
;; has no process and speaks no ACP: its senders translate what agent-shell
;; asks for into viewer requests.  In the other direction, the chat kept from
;; the viewer protocol is handed to agent-shell as the updates it would get
;; from an agent, one turn's region of the buffer at a time.

;;; Code:
(require 'goblins)
(require 'goblins-acp-generated)
(require 'goblins-terminal)
(require 'goblins-tramp)
(require 'map)
(require 'agent-shell)
(require 'agent-shell-anthropic)
(require 'agent-shell-openai)
(require 'agent-shell-elicitation nil t)
;; Some versions have forms but do not offer them to agents by themselves.
(defvar agent-shell-elicitation--experimental-feature-enabled)
(declare-function agent-shell-elicitation-act "agent-shell-elicitation")
(declare-function agent-shell-elicitation-jump-to-latest-form "agent-shell-elicitation")
(declare-function agent-shell-elicitation--assoc-put "agent-shell-elicitation")
(declare-function agent-shell-elicitation--control-at-point "agent-shell-elicitation")
(declare-function agent-shell-elicitation--put "agent-shell-elicitation")
(declare-function agent-shell-elicitation--render "agent-shell-elicitation")
(declare-function agent-shell-elicitation--respond "agent-shell-elicitation")
;; Newer versions offer to restore earlier chats when one starts.
(defvar agent-shell--restoring-sessions)

(defgroup goblins-acp nil "View agent chats." :group 'goblins)
(defcustom goblins-acp-initial-turns 10
  "Number of human turns to request at attachment." :type 'natnum)
(defcustom goblins-acp-page-size 20
  "Number of human turns to request per older page." :type 'natnum)
(defcustom goblins-acp-auto-load-history t
  "Request older turns when scrolling near the top." :type 'boolean)
(defcustom goblins-acp-auto-connect-tramp t
  "Open a TRAMP connection when loading a Goblins chat in agent-shell.
Keep it open while attached so agent-shell can preview remote images
on the first render.  Set to nil to leave connection setup to file visits."
  :type 'boolean)
(defcustom goblins-acp-max-loaded-turns nil
  "Target number of human turns to retain.  Never evict visible turns."
  :type '(choice (const nil) natnum))
(defcustom goblins-acp-render-interval 0.05
  "Seconds to batch changes before updating the display." :type 'number)

(defvar-local goblins-acp--partial "")
(defvar-local goblins-acp--serial 0)
(defvar-local goblins-acp--requests nil)
(defvar-local goblins-acp--seq nil)
(defvar-local goblins-acp--state nil)
(defvar-local goblins-acp--cursor nil)
(defvar-local goblins-acp--paging nil)
(defvar-local goblins-acp--turns nil "Ordered top-level turns.")
(defvar-local goblins-acp--activities nil "Expanded activity ID to background turns.")
(defvar-local goblins-acp--details nil "Followed block ID to full block or the symbol loading.")
(defvar-local goblins-acp--fetches nil "Block ID to current fetch token.")
(defvar-local goblins-acp--blocks nil "Block ID to `goblins-acp--drawn'.")
(defvar-local goblins-acp--timer nil)
(defvar goblins-acp--deferred-renders nil
  "Chats awaiting a render during TRAMP setup, starting with the loading chat.")
(defvar-local goblins-acp--unacknowledged nil
  "Alist of texts sent to the sandbox, newest first, to whether it refused.")
(defvar-local goblins-acp--error nil)
(defvar-local goblins-acp--stderr nil)
(defvar-local goblins-acp--loss nil "Reason the relay ended before a clean detach.")

(defun goblins-acp--json (text)
  (json-parse-string text :object-type 'plist :null-object nil :false-object :false))

(defun goblins-acp--request (method params success &optional failure)
  (unless (process-live-p goblins--bridge) (user-error "Viewer disconnected"))
  (let* ((id (cl-incf goblins-acp--serial))
         (frame (concat (json-serialize
                         (list :jsonrpc "2.0" :id id :method method
                               :params (or params (make-hash-table)))) "\n")))
    (when (> (string-bytes frame) (* 1024 1024))
      (user-error "Viewer request exceeds 1 MiB"))
    (puthash id (cons success failure) goblins-acp--requests)
    (process-send-string goblins--bridge frame)))

(defun goblins-acp--receive (frame)
  (let ((params (plist-get frame :params))
        (id (plist-get frame :id)))
    (pcase (plist-get frame :method)
      ("ready"
       (unless (= 1 (plist-get (goblins-acp-read-ready params) :version))
         (error "Unsupported viewer version"))
       (goblins-acp--snapshot))
      ("disconnected"
       (goblins-acp-read-disconnected params)
       (setq goblins-acp--seq nil
             goblins-acp--loss (goblins--safe (plist-get params :reason))))
      ("events"
       (when goblins-acp--seq
         (goblins-acp-read-events params)
         (let ((seq (plist-get params :seq)))
           (cond
            ((= seq (1+ goblins-acp--seq))
             (setq goblins-acp--seq seq)
             (catch 'resync
               (mapc #'goblins-acp--change (plist-get params :changes))))
            ((> seq goblins-acp--seq) (goblins-acp--snapshot))))))
      ('nil
       (when-let* ((callbacks (gethash id goblins-acp--requests)))
         (remhash id goblins-acp--requests)
         (if-let* ((err (plist-get frame :error)))
             (if (cdr callbacks) (funcall (cdr callbacks) err)
               (goblins-acp--report err))
           (funcall (car callbacks) (plist-get frame :result)))))))
  (goblins-acp--schedule))

(defun goblins-acp--report (err)
  (setq goblins-acp--error (goblins--safe (plist-get err :message)))
  (message "Goblins ACP: %s" goblins-acp--error))

(defun goblins-acp--filter (bytes)
  ;; Split before decoding so even an incomplete UTF-8 character at EOF
  ;; remains visible to the sentinel.
  (setq goblins-acp--partial (concat goblins-acp--partial bytes))
  (while-let ((end (string-search "\n" goblins-acp--partial)))
    (let ((line (substring goblins-acp--partial 0 end)))
      (setq goblins-acp--partial (substring goblins-acp--partial (1+ end)))
      (goblins-acp--receive (goblins-acp--json (decode-coding-string line 'utf-8-unix))))))

(defun goblins-acp--snapshot ()
  (setq goblins-acp--seq nil goblins-acp--paging nil)
  (clrhash goblins-acp--activities)
  (clrhash goblins-acp--details)
  (clrhash goblins-acp--fetches)
  (goblins-acp--request
   "attach" (list :version 1 :limit (min 100 goblins-acp-initial-turns))
   (lambda (snapshot)
     (goblins-acp-read-snapshot snapshot)
     (setq goblins-acp--seq (plist-get snapshot :seq)
           goblins-acp--turns (append (plist-get snapshot :turns) nil)
           goblins-acp--cursor (plist-get snapshot :cursor)
           goblins-acp--state (plist-get snapshot :state))
     (mapc #'goblins-acp--follow-reply goblins-acp--turns))))

(defun goblins-acp--id (item) (plist-get item :id))

(defun goblins-acp--lazy-p (block)
  "Return non-nil when BLOCK is only a preview."
  (or (equal (plist-get block :kind) "tool") (eq (plist-get block :truncated) t)))

(defun goblins-acp--active-p (turn) (eq t (plist-get turn :active)))

(defun goblins-acp--find (id items)
  (cl-find id items :key #'goblins-acp--id :test #'equal))

(defun goblins-acp--upsert (item items)
  "Replace ITEM at its original position or append it to ITEMS."
  (let ((old (goblins-acp--find (goblins-acp--id item) items)))
    (if old (cl-substitute item old items) (append items (list item)))))

(defun goblins-acp--prepend (page turns)
  "Keep newer versions of overlapping TURNS."
  (append (cl-remove-if (lambda (turn) (goblins-acp--find (goblins-acp--id turn) turns))
                        (append (plist-get page :turns) nil))
          turns))

(defun goblins-acp-load-history ()
  "Fetch the next page of older turns."
  (interactive)
  (when (and goblins-acp--seq (not goblins-acp--cursor) (called-interactively-p 'interactive))
    (message "This is the start of the chat"))
  (when (and goblins-acp--seq goblins-acp--cursor (not goblins-acp--paging))
    (let ((token (setq goblins-acp--paging (list goblins-acp--cursor))))
      (goblins-acp--request
       "history" (list :cursor goblins-acp--cursor :limit (min 100 (max 1 goblins-acp-page-size)))
       (lambda (page)
         (when (eq token goblins-acp--paging)
           (goblins-acp-read-page page)
           (setq goblins-acp--paging nil
                 goblins-acp--turns (goblins-acp--prepend page goblins-acp--turns)
                 goblins-acp--cursor (plist-get page :cursor))))
       (lambda (err)
         (when (eq token goblins-acp--paging)
           (setq goblins-acp--paging nil)
           (goblins-acp--report err)))))))

(defun goblins-acp--activity (id token &optional cursor)
  (goblins-acp--request
   "activity" (append (list :id id :limit (min 100 (max 1 goblins-acp-page-size)))
                      (and cursor (list :cursor cursor)))
   (lambda (page)
     (when (eq token (gethash id goblins-acp--activities))
       (goblins-acp-read-page page)
       (setcar token (plist-get page :cursor))
       (setcdr token (goblins-acp--prepend page (cdr token)))))
   (lambda (err)
     (when (eq token (gethash id goblins-acp--activities))
       (remhash id goblins-acp--activities)
       (goblins-acp--report err)))))

(cl-defstruct goblins-acp--fetch dirty)

(defun goblins-acp--fetch (id)
  "Follow ID with at most one outstanding request, even on a slow link."
  (if-let* ((pending (gethash id goblins-acp--fetches)))
      (setf (goblins-acp--fetch-dirty pending) t)
    (unless (gethash id goblins-acp--details)
      (puthash id 'loading goblins-acp--details))
    (let ((token (make-goblins-acp--fetch)))
      (puthash id token goblins-acp--fetches)
      (goblins-acp--chunk id token nil 0 nil))))

(defun goblins-acp--chunk (id token revision offset parts)
  (goblins-acp--request
   "block" (append (list :id id :follow t)
                   (when revision (list :revision revision :offset offset)))
   (lambda (chunk)
     (when (eq token (gethash id goblins-acp--fetches))
       (goblins-acp-read-chunk chunk)
       (let* ((rev (plist-get chunk :revision))
              (next (plist-get chunk :next))
              (data (plist-get chunk :data))
              (chunks (cons data parts)))
         (cond
          ((or (not (equal (goblins-acp--id chunk) id))
               (/= offset (plist-get chunk :offset))
               (and revision (/= revision rev))
               (and next (/= next (+ offset (string-bytes data)))))
           (remhash id goblins-acp--fetches)
           (goblins-acp--fetch id))
          ;; Someone folded it before all of it was here.
          ((and next (gethash id goblins-acp--blocks) (goblins-acp--folded-p id))
           (goblins-acp--collapse id))
          (next (goblins-acp--chunk id token rev next chunks))
          (t
           (let ((block (goblins-acp-read-block
                         (goblins-acp--json (apply #'concat (nreverse chunks))))))
             (unless (and (equal id (goblins-acp--id block))
                          (= rev (plist-get block :revision)))
               (error "Inconsistent block response"))
             (remhash id goblins-acp--fetches)
             (puthash id block goblins-acp--details)
             ;; Repair the stream base too, without replacing a lazy preview.
             (dolist (turn (append goblins-acp--turns
                                   (cl-loop for group being the hash-values of goblins-acp--activities
                                            append (cdr group))))
               (when-let* ((old (goblins-acp--find id (plist-get turn :blocks)))
                           ((not (goblins-acp--lazy-p old)))
                           ((<= (plist-get old :revision) rev)))
                 (setf (plist-get turn :blocks)
                       (goblins-acp--upsert block (plist-get turn :blocks)))))
             ;; Show the completed revision while catching up on changes.
             (when (goblins-acp--fetch-dirty token)
               (goblins-acp--fetch id))))))))
   (lambda (err)
     (when (eq token (gethash id goblins-acp--fetches))
       (remhash id goblins-acp--fetches)
       (if (and revision (eq -32002 (plist-get err :code)))
           (goblins-acp--fetch id)
         (when (eq 'loading (gethash id goblins-acp--details))
           (remhash id goblins-acp--details))
         (goblins-acp--report err))))))

(defun goblins-acp--collapse (id)
  (when (or (gethash id goblins-acp--details) (gethash id goblins-acp--activities))
    (remhash id goblins-acp--details)
    (remhash id goblins-acp--fetches)
    (remhash id goblins-acp--activities)
    (goblins-acp--request "collapse" (list :id id) #'ignore)))

(defun goblins-acp--refresh (id)
  "Fetch the followed block ID again, or stop following it once folded."
  (if (goblins-acp--folded-p id) (goblins-acp--collapse id) (goblins-acp--fetch id)))

(defun goblins-acp--forget (turn)
  (let ((id (goblins-acp--id turn)))
    (mapc #'goblins-acp--forget (cdr (gethash id goblins-acp--activities)))
    (goblins-acp--collapse id)
    (mapc (lambda (block) (goblins-acp--collapse (goblins-acp--id block)))
          (plist-get turn :blocks))))

(defun goblins-acp--turn (id)
  (or (goblins-acp--find id goblins-acp--turns)
      (cl-loop for group being the hash-values of goblins-acp--activities
               thereis (goblins-acp--find id (cdr group)))))

(defun goblins-acp--follow-reply (turn)
  "Keep streaming an open assistant reply when its preview stops growing."
  (when (eq t (plist-get turn :active))
    (mapc (lambda (block)
            (let ((id (goblins-acp--id block)))
              (when (and (equal "assistant" (plist-get block :kind))
                         (eq t (plist-get block :truncated))
                         (not (gethash id goblins-acp--details)))
                (goblins-acp--fetch id))))
          (plist-get turn :blocks))))

(defun goblins-acp--change (change)
  (let ((id (goblins-acp--id change)))
    (pcase (plist-get change :type)
      ("state"
       (let ((pending (plist-get goblins-acp--state :pending)))
         (setq goblins-acp--state (plist-get change :state))
         (mapc (lambda (old)
                 (when-let* ((key (plist-get old :block))
                             ((not (goblins-acp--find (goblins-acp--id old)
                                                      (plist-get goblins-acp--state :pending))))
                             ((goblins-acp--folded-p key)))
                   (goblins-acp--collapse key)))
               pending)))
      ("turn"
       (let* ((turn (plist-get change :turn))
              (parent (plist-get turn :parent)))
         ;; A completion can repeat only the tail of a large live turn.
         (when-let* ((before (plist-get turn :before))
                     (old (goblins-acp--turn (goblins-acp--id turn)))
                     (blocks (plist-get old :blocks))
                     (index (cl-position before blocks :key #'goblins-acp--id :test #'equal)))
           (setf (plist-get turn :blocks) (append (cl-subseq blocks 0 index)
                                                   (plist-get turn :blocks) nil)
                 (plist-get turn :before) (plist-get old :before)))
         (if parent
             (when-let* ((group (gethash parent goblins-acp--activities)))
               (setcdr group (goblins-acp--upsert turn (cdr group))))
           ;; Steering promotes a background turn without changing its ID.
           (maphash (lambda (_ group)
                      (setcdr group (cl-remove (goblins-acp--id turn) (cdr group)
                                               :key #'goblins-acp--id :test #'equal)))
                    goblins-acp--activities)
           (setq goblins-acp--turns (goblins-acp--upsert turn goblins-acp--turns))
           (goblins-acp--follow-reply turn))))
      ("remove"
       (when-let* ((turn (goblins-acp--turn id)))
         (goblins-acp--forget turn)
         (setq goblins-acp--turns (delq turn goblins-acp--turns))
         (maphash (lambda (_ group) (setcdr group (delq turn (cdr group))))
                  goblins-acp--activities)))
      ("invalidate"
       (when (gethash id goblins-acp--details) (goblins-acp--refresh id)))
      ((or "block" "append")
       (when-let* ((turn (goblins-acp--turn (plist-get change :turnId))))
         (let* ((blocks (plist-get turn :blocks))
                (update (or (plist-get change :block) change))
                (id (goblins-acp--id update))
                (old (goblins-acp--find id blocks))
                (block
                 (or (plist-get change :block)
                     (when (and old (equal (plist-get change :field) "text")
                                (= (plist-get change :revision) (1+ (plist-get old :revision)))
                                (= (plist-get change :offset) (string-bytes (plist-get old :text))))
                       (let ((new (copy-sequence old)))
                         (setf (plist-get new :revision) (plist-get change :revision)
                               (plist-get new :text) (concat (plist-get old :text)
                                                            (plist-get change :text)))
                         new)))))
           (cond
            ;; Later revisions of unknown blocks belong to the unloaded
            ;; prefix.  Its page will supply them in chronological order.
            ((and (plist-get turn :before) (not old) (> (plist-get update :revision) 1)) nil)
            (block
             (setf (plist-get turn :blocks) (goblins-acp--upsert block blocks))
             (if (gethash id goblins-acp--details)
                 (goblins-acp--refresh id)
               (goblins-acp--follow-reply turn)))
            (old (goblins-acp--fetch id))
            (t (goblins-acp--snapshot) (throw 'resync nil))))))
      (_ (goblins-acp--snapshot) (throw 'resync nil)))))

(defun goblins-acp--older-blocks (id before)
  "Prepend blocks of turn ID preceding BEFORE if the window still matches."
  (goblins-acp--request
   "blocks" (list :id id :before before)
   (lambda (page)
     (when-let* ((turn (goblins-acp--turn id))
                 ((equal before (plist-get turn :before)))
                 ((equal id (goblins-acp--id (goblins-acp-read-turn page)))))
       (setf (plist-get turn :blocks) (append (plist-get page :blocks) (plist-get turn :blocks) nil)
             (plist-get turn :before) (plist-get page :before))))))

(defun goblins-acp--toggle-activity (id)
  "Show or hide the background turns that activity ID summarizes."
  (if-let* ((group (gethash id goblins-acp--activities)))
      (progn (mapc #'goblins-acp--forget (cdr group)) (goblins-acp--collapse id))
    (goblins-acp--activity id (puthash id (list nil) goblins-acp--activities)))
  (goblins-acp--schedule))

;;; Input: the draft is agent-shell's prompt

(defun goblins-acp--draft ()
  (substring-no-properties (or (agent-shell--prompt-input) "")))

(defun goblins-acp--restore (texts &optional first)
  "Append TEXTS to the draft, or put them FIRST."
  ;; Steering with the queue alone sends an empty text.
  (when-let* ((texts (remove "" (append texts nil))))
    (let ((text (string-join texts "\n\n"))
          (empty (string-empty-p (goblins-acp--draft))))
      (cond
       ((and first (not empty))
        (save-excursion
          (goto-char (agent-shell--prompt-input-start))
          (insert text "\n\n")))
       (t
        (unless empty (setq text (concat "\n\n" text)))
        ;; Leave a reader further up where they are.
        (if (eobp) (insert text)
          (save-excursion (goto-char (point-max)) (insert text))))))))

(defun goblins-acp--later (function &rest arguments)
  "Call FUNCTION with ARGUMENTS in this buffer from the event loop.
agent-shell must not run inside the relay's filter, where an error would
drop the connection."
  (let ((buffer (current-buffer)))
    (run-at-time 0 nil (lambda ()
                         (when (buffer-live-p buffer)
                           (with-current-buffer buffer (apply function arguments)))))))

(defun goblins-acp--settle ()
  "Return refused texts to the draft, in order, once no answer is awaited."
  (unless (rassq nil goblins-acp--unacknowledged)
    (goblins-acp--restore (nreverse (mapcar #'car goblins-acp--unacknowledged)) t)
    (setq goblins-acp--unacknowledged nil)))

(defun goblins-acp--send (method text accepted &optional refused)
  "Send TEXT with METHOD, then call ACCEPTED, or REFUSED with the error.
A refused TEXT goes back before what was typed since.  One that was never
acknowledged does when the connection is lost."
  (let* ((entry (list text))
         (refuse (lambda (err)
                   (setcdr entry t)
                   (goblins-acp--later (lambda ()
                                         (when refused (funcall refused err))
                                         (goblins-acp--settle)))
                   (goblins-acp--report err))))
    (setq goblins-acp--error nil)
    (push entry goblins-acp--unacknowledged)
    (condition-case err
        (progn
          (unless goblins-acp--seq (user-error "The goblin is not connected"))
          (goblins-acp--request
           method (list :text text)
           (lambda (result)
             (setq goblins-acp--unacknowledged (delq entry goblins-acp--unacknowledged))
             (goblins-acp--later #'goblins-acp--settle)
             (goblins-acp-read-accepted result)
             (funcall accepted))
           refuse))
      (user-error (funcall refuse (list :message (error-message-string err)))))))

(defun goblins-acp--mutate (method &optional params restore)
  "Send METHOD with PARAMS.  With RESTORE, put returned input into the draft."
  (unless goblins-acp--seq (user-error "The goblin is not connected"))
  (setq goblins-acp--error nil)
  (goblins-acp--request
   method params
   (lambda (result)
     (goblins-acp-read-accepted result)
     (when restore (goblins-acp--later #'goblins-acp--restore (plist-get result :returned))))))

(defun goblins-acp--plain (prompt)
  "Return PROMPT as typed, with the pastes agent-shell shortened in full."
  (string-trim (substring-no-properties (agent-shell--expand-truncated-regions prompt))))

(defun goblins-acp--queue (prompt)
  "Queue PROMPT in the sandbox, where it survives closing Emacs."
  (goblins-acp--send "submit" (goblins-acp--plain prompt) #'ignore))

(defun goblins-acp--redirect (prompt)
  "Steer the running turn with the queue followed by PROMPT."
  (goblins-acp--send "steer" (goblins-acp--plain prompt) #'ignore))

(defun goblins-acp--queued () (append (plist-get goblins-acp--state :queue) nil))

(defun goblins-acp-steer ()
  "Steer the running turn with the queued prompts followed by the draft.
Without a running turn, submit the draft."
  (interactive)
  (cond ((not (shell-maker-busy)) (call-interactively #'agent-shell-submit))
        ((or (goblins-acp--queued) (agent-shell--prompt-input))
         (goblins-acp--redirect (or (agent-shell--take-prompt-input) "")))
        (t (user-error "Nothing to steer with"))))

(defun goblins-acp-queue (prompt)
  "Queue PROMPT, or submit it when the agent is idle."
  (interactive (list (agent-shell--prompt-queue-read)))
  (if (shell-maker-busy) (goblins-acp--queue prompt)
    (agent-shell--insert-to-shell-buffer :text prompt :submit t :no-focus t)))

(defun goblins-acp--choose (prompt options)
  (unless (length> options 0) (user-error "No choices available"))
  (let ((choices (seq-map-indexed
                  (lambda (option index)
                    (cons (format "%d: %s" (1+ index) (goblins--safe (plist-get option :text)))
                          option))
                  options)))
    (cdr (assoc (completing-read prompt choices nil t) choices))))

(defun goblins-acp-edit-queued (id)
  "Take the queued prompt ID back into the draft."
  (interactive (list (goblins-acp--id (goblins-acp--choose "Edit queued: " (goblins-acp--queued)))))
  (goblins-acp--mutate "remove" (list :id id) t))

(defun goblins-acp-remove-queued (id)
  "Remove the queued prompt ID."
  (interactive (list (goblins-acp--id (goblins-acp--choose "Remove queued: " (goblins-acp--queued)))))
  (goblins-acp--mutate "remove" (list :id id)))

(defun goblins-acp-continue ()
  "Resume the queue after a failed turn paused it."
  (interactive)
  (goblins-acp--mutate "continue"))

(defun goblins-acp-reload ()
  "Read the chat again from the sandbox.  The agent keeps running."
  (interactive)
  (unless (process-live-p goblins--bridge)
    (user-error "Disconnected.  Select the goblin in Goblins to attach again"))
  (goblins-acp--drop-regions)
  (goblins-acp--snapshot))

(defun goblins-acp-restart ()
  "Explain that Goblins owns the agent agent-shell would restart."
  (interactive)
  (user-error "This agent runs in a goblin.  Stop or resume the goblin instead"))

(defun goblins-acp-find-file (path &optional line)
  "Visit PATH in the sandbox, at LINE, through this session's TRAMP pin."
  (interactive (list (read-string "Absolute sandbox path: "
                                  (get-text-property (point) 'goblins-acp-path))))
  (unless (and (string-prefix-p "/" path) (not (string-match-p "[[:cntrl:]]" path)))
    (user-error "Expected an absolute sandbox path"))
  (find-file (concat (goblins-acp--host) path))
  (when line
    (goto-char (point-min))
    (forward-line (1- line))))

(defun goblins-acp--host ()
  "Return the TRAMP prefix of this goblin's files."
  (format "/goblins:%s:"
          (apply #'goblins-pin-host (nth 2 goblins--session-key) goblins--session-key)))

;;; What agent-shell asks for

(defvar goblins-acp--opening nil "Non-nil while Goblins starts an agent-shell buffer.")

(defvar-local goblins-acp--load nil
  "Callbacks (SUCCESS . FAILURE) of agent-shell's unanswered load request.")

(cl-defstruct goblins-acp--prompt
  "The prompt agent-shell waits on.
ECHO is where agent-shell left the submitted text, until the TURN it became
is drawn.  ACCEPTED is the last event before the sandbox accepted it."
  success failure text echo accepted turn)
(defvar-local goblins-acp--prompt nil)

(defun goblins-acp--client (buffer)
  "Return the client agent-shell uses in BUFFER in place of an ACP process."
  (unless goblins-acp--opening (goblins-acp-restart))
  ;; agent-shell checks that the command exists.  Nothing ever runs it.
  (acp-make-client :command "sh" :context-buffer buffer
                   :request-sender #'goblins-acp--on-request
                   :notification-sender #'goblins-acp--on-notification
                   :response-sender #'goblins-acp--on-response))

(defun goblins-acp--acp-error (err)
  (acp-make-error :code -32000 :message (goblins--safe (plist-get err :message))))

(cl-defun goblins-acp--on-request (&key client request on-success on-failure &allow-other-keys)
  "Answer REQUEST, which agent-shell sent through CLIENT."
  (with-current-buffer (map-elt client :context-buffer)
    (let ((params (map-elt request :params))
          (fail (lambda (err)
                  (goblins-acp--later on-failure (goblins-acp--acp-error err) nil))))
      (pcase (map-elt request :method)
        ("initialize"
         (goblins-acp--later on-success '((protocolVersion . 1)
                                          (agentCapabilities . ((loadSession . t))))))
        ("session/load"
         (setq goblins-acp--load (cons on-success on-failure))
         (goblins-acp--schedule))
        ("session/prompt"
         (goblins-acp--submit (goblins-acp--text (map-elt params 'prompt)) on-success on-failure))
        ("session/set_config_option"
         (goblins-acp--request
          "configure" (list :id (map-elt params 'configId) :value (map-elt params 'value))
          ;; A busy agent may defer the change, so show only confirmed values.
          (lambda (_) (goblins-acp--later
                       on-success `((configOptions . ,(goblins-acp--options)))))
          fail))
        (method (funcall fail (list :message (format "Goblins has no %s" method))))))))

(defun goblins-acp--submit (text success failure)
  "Send TEXT, which agent-shell already shows, for its SUCCESS and FAILURE."
  (let ((prompt (make-goblins-acp--prompt
                 :success success :failure failure :text text
                 :echo (save-excursion
                         (goto-char comint-last-input-start)
                         (copy-marker (pos-bol) t)))))
    (setq goblins-acp--prompt prompt)
    (goblins-acp--send "submit" text
                       (lambda () (setf (goblins-acp--prompt-accepted prompt) goblins-acp--seq))
                       (lambda (err) (goblins-acp--finish-prompt prompt err)))))

(defvar-local goblins-acp--asked nil
  "Alist of pending ID to (REGION TOOL . DETAIL) of the permission requests shown.")

(cl-defun goblins-acp--on-notification (&key client notification &allow-other-keys)
  "Handle NOTIFICATION, which agent-shell sent through CLIENT."
  (with-current-buffer (map-elt client :context-buffer)
    (when (equal (map-elt notification :method) "session/cancel")
      (goblins-acp--mutate "interrupt" nil t))))

(cl-defun goblins-acp--on-response (&key client response)
  "Send agent-shell's answer to a decision, RESPONSE, through CLIENT."
  (with-current-buffer (map-elt client :context-buffer)
    (when-let* ((action (map-nested-elt response '(:result action))))
      (goblins-acp--respond (map-elt response :request-id) action
                            (map-nested-elt response '(:result content))))
    ;; Interrupting withdraws every request in the sandbox by itself.
    (when-let* ((option (map-nested-elt response '(:result outcome optionId)))
                (id (map-elt response :request-id)))
      (goblins-acp--request
       "answer" (list :id id :option option) #'ignore
       (lambda (err)
         ;; agent-shell removed the question.  Ask again if it is still open.
         (setf (alist-get id goblins-acp--asked nil t #'equal) nil)
         (goblins-acp--report err))))))

(defun goblins-acp--text (blocks)
  "Return the prompt in content BLOCKS as plain text.
agent-shell reads files mentioned with @ on this computer.  Never send their
contents: name the file and let the agent read its own copy."
  (string-trim
   (mapconcat (lambda (block)
                (or (map-elt block 'text)
                    ;; agent-shell takes the space before a mention with it.
                    (concat " @" (file-local-name
                                  (string-remove-prefix
                                   "file://" (or (map-elt block 'uri)
                                                 (map-nested-elt block '(resource uri)) ""))))))
              blocks "")))

;;; What agent-shell shows

(defun goblins-acp--alist (value)
  "Return the plist VALUE as acp.el would have parsed it."
  (json-parse-string (json-serialize value) :object-type 'alist :null-object nil :false-object nil))

(defun goblins-acp--deliver (kind method params &optional id)
  "Hand agent-shell METHOD with PARAMS through its KIND of handlers.
ID identifies a request."
  (dolist (handler (map-nested-elt agent-shell--state (list :client kind)))
    (funcall handler `((jsonrpc . "2.0") ,@(when id `((id . ,id)))
                       (method . ,method)
                       (params . ((sessionId . ,(nth 2 goblins--session-key)) ,@params))))))

(defun goblins-acp--update (kind &rest fields)
  "Hand agent-shell a session update of KIND with alist FIELDS."
  (goblins-acp--deliver :notification-handlers "session/update"
                        `((update . ((sessionUpdate . ,kind) ,@fields)))))

(defun goblins-acp--options ()
  "Return the chat's settings as ACP options."
  (vconcat
   (mapcar (lambda (control)
             `((id . ,(goblins-acp--id control)) (name . ,(plist-get control :label))
               (type . "select") (category . ,(or (plist-get control :category) "other"))
               (currentValue . ,(plist-get control :value))
               (options . ,(vconcat (mapcar (lambda (choice)
                                              `((value . ,(goblins-acp--id choice))
                                                (name . ,(plist-get choice :label))))
                                            (plist-get control :options))))))
           (plist-get goblins-acp--state :controls))))

;; agent-shell appends.  A turn can also change after a later one began, have
;; older blocks loaded in front of it, or be a background turn shown under its
;; summary.  So each turn has a region of its own, and agent-shell draws into
;; it as if the buffer ended there.

(cl-defstruct goblins-acp--region
  "Where the turn ID, inside the activity PARENT, is drawn from START.
CONTEXT is what agent-shell keeps about the turn it draws.  SHOWN is the last
drawn cursor or summary."
  id parent active start context shown)
(defvar-local goblins-acp--regions nil "Drawn turns in buffer order.")
(defvar-local goblins-acp--root nil "Region holding agent-shell's state between turns.")
(defvar-local goblins-acp--entered nil "Region whose context agent-shell now has.")

(cl-defstruct goblins-acp--drawn
  "What REGION shows of a block, as agent-shell's FRAGMENT."
  region kind fragment count text revision detail)

(defconst goblins-acp--context
  '((:request-count) (:last-entry-type) (:last-agent-message-id) (:chunked-group-count . 0)
    (:activity-group-count . 0) (:activity-thoughts) (:expanded-activity-group) (:tool-calls))
  "The parts of agent-shell's state that belong to one turn.")

(defun goblins-acp--enter (region)
  "Give agent-shell the state it had when it last drew REGION."
  (unless (eq region goblins-acp--entered)
    (setf (goblins-acp--region-context goblins-acp--entered)
          (mapcar (lambda (entry) (cons (car entry) (map-elt agent-shell--state (car entry))))
                  goblins-acp--context))
    (pcase-dolist (`(,key . ,value) (or (goblins-acp--region-context region)
                                        `((:request-count . ,(goblins-acp--region-id region))
                                          ,@(cdr goblins-acp--context))))
      (setf (map-elt agent-shell--state key) value))
    (setq goblins-acp--entered region)))

(defun goblins-acp--live ()
  "Return the region of the running turn, or the root region."
  (or (cl-find-if #'goblins-acp--region-active goblins-acp--regions :from-end t)
      goblins-acp--root))

(defmacro goblins-acp--outside-turns (&rest body)
  "Run BODY, which calls into agent-shell, without touching a turn's state."
  (declare (indent 0))
  `(progn
     (goblins-acp--enter goblins-acp--root)
     (unwind-protect (progn ,@body)
       (goblins-acp--enter (goblins-acp--live)))))

(defvar-local goblins-acp--panel nil "Markers (START . END) around the lines above the prompt.")

(defun goblins-acp--prompt-start () (car comint-last-prompt))

(defun goblins-acp--at-prompt-p ()
  "Return non-nil when nobody reads further up."
  (cl-every (lambda (point) (>= point (goblins-acp--prompt-start)))
            (cons (point) (mapcar #'window-point (get-buffer-window-list nil nil t)))))

(defun goblins-acp--bottom ()
  "Return where the last turn ends."
  (apply #'min (delq nil (mapcar (lambda (marker) (and marker (marker-position marker)))
                                 (list (goblins-acp--prompt-start) (car goblins-acp--panel)
                                       (and goblins-acp--prompt
                                            (goblins-acp--prompt-echo goblins-acp--prompt)))))))

(defun goblins-acp--end (region)
  "Return where REGION ends."
  (if-let* ((next (cadr (memq region goblins-acp--regions))))
      (marker-position (goblins-acp--region-start next))
    (goblins-acp--bottom)))

(cl-defstruct (goblins-acp--form (:include goblins-acp--region))
  "A question, drawn as a region of its own that stays where it was asked.
HOST is the turn whose text it is part of, or nil above every turn.  SENT is
non-nil while an answer awaits the sandbox's acknowledgement."
  host sent)

(defvar goblins-acp--drawing nil "Non-nil inside `goblins-acp--draw-at'.")

(defun goblins-acp--draw-at (position region function &optional hold)
  "Call FUNCTION with the buffer ending at POSITION, for drawing in REGION.
Readers keep their place.  With HOLD, that is also so for those who see text
from both sides of POSITION, by moving their window past what is added."
  (save-restriction
    (widen)
    (let* ((goblins-acp--drawing t)
           (anchor (if (goblins-acp--form-p region) (goblins-acp--form-host region) region))
           (inhibit-read-only t)
           (buffer-undo-list t)
           (shell-maker-inhibit-auto-scroll t)
           (agent-shell--stream-render-interval nil)
           (requests (map-elt agent-shell--state :active-requests))
           (end (copy-marker position t))
           (saved (copy-marker (point) t))
           (windows (mapcar (lambda (window)
                              (let ((start (window-start window)) (point (window-point window)))
                                (list window
                                      ;; Keep the queue in view when the prompt is
                                      ;; at the top. Turn output still scrolls past.
                                      (copy-marker (if (and hold (<= start position point)) position start)
                                                   (not (eq region goblins-acp--root)))
                                      (copy-marker point t))))
                            (get-buffer-window-list nil nil t)))
           (after (null anchor)))
      ;; What precedes the new text at POSITION stays, the rest moves on.
      (dolist (other goblins-acp--regions)
        (set-marker-insertion-type (goblins-acp--region-start other) after)
        (when (eq other anchor) (setq after t)))
      (set-marker-insertion-type (goblins-acp--prompt-start) t)
      (goblins-acp--enter region)
      ;; Let agent-shell draw everything, including what the user said.
      (map-put! agent-shell--state :active-requests '(((:method . "session/load"))))
      (unwind-protect
          (save-restriction
            (narrow-to-region (point-min) end)
            (funcall function))
        (map-put! agent-shell--state :active-requests requests)
        (set-marker-insertion-type (goblins-acp--prompt-start) nil)
        (goto-char saved)
        (pcase-dolist (`(,window ,start ,point) windows)
          (set-window-point window point)
          (unless (= (window-start window) start) (set-window-start window start t))
          (set-marker start nil)
          (set-marker point nil))
        (set-marker end nil)
        (set-marker saved nil)))
    ;; Undo entries hold positions, and the draft may have moved.
    (agent-shell--reset-undo-history)))

(defun goblins-acp--announce (start end)
  "Tell what decorates agent-shell of text we inserted from START to END."
  (run-hook-with-args 'agent-shell-section-functions
                      `((:block . ((:start . ,start) (:end . ,end))))))

(defun goblins-acp--outline ()
  "Return the turns to show, each activity followed by its loaded turns."
  (mapcan (lambda (turn)
            (cons turn (copy-sequence (cdr (gethash (goblins-acp--id turn) goblins-acp--activities)))))
          goblins-acp--turns))

(defun goblins-acp--drop-region (region)
  "Remove REGION from the buffer."
  (let ((inhibit-read-only t) (buffer-undo-list t))
    (when (eq region goblins-acp--entered) (goblins-acp--enter goblins-acp--root))
    (save-restriction
      (widen)
      (delete-region (goblins-acp--region-start region) (goblins-acp--end region)))
    (setq goblins-acp--regions (delq region goblins-acp--regions))
    (maphash (lambda (id drawn)
               (when (eq region (goblins-acp--drawn-region drawn)) (remhash id goblins-acp--blocks)))
             goblins-acp--blocks)))

(defun goblins-acp--drop-regions ()
  (mapc #'goblins-acp--drop-region (copy-sequence goblins-acp--regions)))

(defun goblins-acp--draw-turns ()
  "Bring every turn up to date, drawing only what changed."
  (let* ((turns (goblins-acp--outline))
         (rest goblins-acp--regions))
    ;; Steering moves a turn out of its activity to the end of the chat.
    (dolist (region (copy-sequence rest))
      (let ((turn (goblins-acp--find (goblins-acp--region-id region) turns)))
        (unless (and turn (equal (plist-get turn :parent) (goblins-acp--region-parent region)))
          (goblins-acp--drop-region region))))
    (setq rest goblins-acp--regions)
    (while turns
      (let* ((turn (pop turns)) (region (car rest)) new)
        (if (and region (equal (goblins-acp--id turn) (goblins-acp--region-id region)))
            (pop rest)
          (unless region
            (goblins-acp--remove-panel)
            (goblins-acp--claim turn))
          (setq new region
                region (make-goblins-acp--region
                        :id (goblins-acp--id turn) :parent (plist-get turn :parent)
                        :start (copy-marker (if new (goblins-acp--region-start new)
                                              (goblins-acp--bottom))))
                goblins-acp--regions (append (butlast goblins-acp--regions (length rest))
                                             (list region) rest)))
        (if (plist-get turn :summary)
            (goblins-acp--draw-activity region turn)
          (goblins-acp--draw-turn region turn))
        (setf (goblins-acp--region-active region) (goblins-acp--active-p turn))))
    (goblins-acp--enter (goblins-acp--live))))

(defun goblins-acp--draw-turn (region turn)
  "Draw the blocks of TURN that changed in REGION."
  (let* ((blocks (append (plist-get turn :blocks) nil))
         (before (plist-get turn :before))
         ;; Blocks in front of the first one shown are an older page.
         (known (cl-position-if (lambda (block) (gethash (goblins-acp--id block) goblins-acp--blocks))
                                blocks))
         (older (cl-subseq blocks 0 known))
         (changed (cl-remove-if #'goblins-acp--current-p (when known (nthcdr known blocks))))
         (moved (not (equal before (goblins-acp--region-shown region)))))
    (when moved
      (goblins-acp--draw-at (goblins-acp--end region) region
                            (lambda () (goblins-acp--draw-buttons region "earlier" nil))))
    (when (or older moved)
      (goblins-acp--draw-at
       (goblins-acp--region-start region) region
       (lambda ()
         (let ((entry (map-elt agent-shell--state :last-entry-type)))
           (setf (goblins-acp--region-shown region) before)
           (when (and moved before)
             (goblins-acp--draw-buttons
              region "earlier" `(("Earlier blocks in this turn"
                                  ,(lambda () (goblins-acp--older-blocks
                                               (goblins-acp--region-id region) before))))))
           (when known (map-put! agent-shell--state :last-entry-type nil))
           (mapc (lambda (block) (goblins-acp--draw-block region block)) older)
           ;; Later tools must not join the last group of the older page.
           (when known
             (map-put! agent-shell--state :last-entry-type
                       (unless (member entry agent-shell--activity-group-run-entry-types) entry)))))
       (or known (cdr (memq region goblins-acp--regions)))))
    (when changed
      (goblins-acp--draw-at
       (goblins-acp--end region) region
       (lambda () (mapc (lambda (block) (goblins-acp--draw-block region block)) changed))))
    (when (and (or older changed (goblins-acp--region-active region))
               (not (goblins-acp--active-p turn)))
      (goblins-acp--draw-at
       (goblins-acp--end region) region
       (lambda ()
         ;; Nothing more is coming, so settle as agent-shell does after a turn.
         (agent-shell--collapse-expanded-activity-group agent-shell--state)
         (narrow-to-region (goblins-acp--region-start region) (point-max))
         (agent-shell--render-deferred-markup))))))

(defun goblins-acp--draw-activity (region turn)
  "Draw the summary of the background turns that TURN stands for in REGION."
  (let* ((id (goblins-acp--id turn))
         (summary (plist-get turn :summary))
         (count (plist-get summary :count))
         (group (gethash id goblins-acp--activities))
         (shown (list summary (goblins-acp--active-p turn) (and group t) (car group))))
    (unless (equal shown (goblins-acp--region-shown region))
      (goblins-acp--draw-at
       ;; Its loaded turns follow.
       (goblins-acp--end region) region
       (lambda ()
         (agent-shell--update-fragment
          :state agent-shell--state :block-id "summary" :expanded t
          :label-left (propertize "Background activity" 'font-lock-face 'agent-shell-section-heading)
          :label-right (string-join
                        (delq nil (list (when count (format "%d message%s" count (if (= count 1) "" "s")))
                                        (when (length> (plist-get summary :participants) 0)
                                          (mapconcat #'goblins--safe
                                                     (plist-get summary :participants) ", "))))
                        " · ")
          :body (cond ((not (string-empty-p (plist-get summary :assessment)))
                       (plist-get summary :assessment))
                      ((goblins-acp--active-p turn) "Working…")
                      (t "No result")))
         (goblins-acp--draw-buttons
          region "work"
          `((,(if group "Hide the work" "Show the work")
             ,(lambda () (goblins-acp--toggle-activity id)))
            ,@(when (car group)
                `(("Older activity"
                   ,(lambda () (goblins-acp--activity id group (car group)))))))))
       (cdr (memq region goblins-acp--regions)))
      (setf (goblins-acp--region-shown region) shown))))

(defun goblins-acp--button (label function)
  "Return a button with LABEL that calls FUNCTION."
  (agent-shell--make-button
   :text label :help label
   :action (lambda () (interactive) (funcall function) (goblins-acp--schedule))
   ;; What agent-shell's item navigation stops at.
   :properties (list 'goblins-acp-button t
                     'agent-shell-markdown-url (concat "goblins:" label))))

(defun goblins-acp--draw-buttons (region id buttons)
  "Show BUTTONS, a list of (LABEL FUNCTION), as fragment ID of REGION, if any."
  (if buttons
      (agent-shell--update-fragment
       :state agent-shell--state :block-id id :expanded t :navigation 'never
       :body (mapconcat (lambda (button) (apply #'goblins-acp--button button)) buttons " "))
    (agent-shell-ui-delete-fragment :namespace-id (goblins-acp--region-id region)
                                    :block-id id :no-undo t)))

;;; Blocks

(defun goblins-acp--detail (id)
  "Return the full block ID when it is loaded."
  (let ((detail (gethash id goblins-acp--details))) (and (consp detail) detail)))

(defun goblins-acp--current-p (block)
  "Return non-nil when BLOCK is already shown as it is now."
  (when-let* ((drawn (gethash (goblins-acp--id block) goblins-acp--blocks)))
    (and (equal (plist-get block :revision) (goblins-acp--drawn-revision drawn))
         (eq (goblins-acp--detail (goblins-acp--id block)) (goblins-acp--drawn-detail drawn)))))

(defun goblins-acp--draw-block (region block)
  "Draw BLOCK in REGION, or what changed of it."
  (let* ((id (goblins-acp--id block))
         (kind (plist-get block :kind))
         (detail (goblins-acp--detail id))
         (old (gethash id goblins-acp--blocks))
         (drawn (or old (puthash id (make-goblins-acp--drawn :region region :kind kind :fragment id)
                                 goblins-acp--blocks)))
         (best (if (and detail (or (goblins-acp--lazy-p block)
                                   (>= (plist-get detail :revision) (plist-get block :revision))))
                   detail
                 block)))
    (setf (goblins-acp--drawn-revision drawn) (plist-get block :revision)
          (goblins-acp--drawn-detail drawn) detail)
    ;; One block agent-shell cannot draw must not hold up the chat.
    (with-demoted-errors "Goblins: could not show a block: %S"
      (pcase kind
        ((or "user" "assistant" "thought")
         (goblins-acp--draw-text id drawn (plist-get best :text) (eq t (plist-get best :truncated))))
        ("plan" (goblins-acp--update
                 "plan" (cons 'entries (map-elt (goblins-acp--alist (plist-get detail :detail)) 'entries))))
        (_ (let ((tool (goblins-acp--tool best)))
             (unless old (apply #'goblins-acp--update "tool_call" tool))
             (apply #'goblins-acp--update "tool_call_update" tool)))))
    ;; Folded text and tools are read when they are opened.
    (when (and (goblins-acp--lazy-p block) (not detail)
               (not (gethash id goblins-acp--details))
               (not (goblins-acp--folded-p id)))
      (goblins-acp--fetch id))))

(defun goblins-acp--say (kind id text)
  "Hand agent-shell TEXT of the message ID of KIND."
  (goblins-acp--update
   (pcase kind ("user" "user_message_chunk") ("thought" "agent_thought_chunk")
          (_ "agent_message_chunk"))
   (cons 'messageId id) `(content . ((type . "text") (text . ,text)))))

(defun goblins-acp--draw-text (id drawn text preview)
  "Bring the message ID in DRAWN up to TEXT, which may be only a PREVIEW."
  (let ((old (goblins-acp--drawn-text drawn))
        (kind (goblins-acp--drawn-kind drawn))
        (state agent-shell--state))
    (cond
     ((equal text (or old "")))
     ((null old)
      (goblins-acp--say kind id text)
      (let ((count (map-elt state :chunked-group-count)))
        (setf (goblins-acp--drawn-count drawn) count
              (goblins-acp--drawn-fragment drawn)
              (pcase kind
                ("user" (format "%s-user_message_chunk" count))
                ("thought" (format "%s-agent_thought_chunk" count))
                (_ (format "%s-agent_message_chunk" id)))))
      (when (equal kind "user")
        ;; Close it as agent-shell does for a restored prompt.
        (shell-maker-insert-end-of-prompt-marker)
        (goto-char (point-max))
        (insert (propertize "\n\n" 'field 'output 'read-only t 'front-sticky '(read-only)
                            'rear-nonsticky '(field read-only)))
        (goblins-acp--announce (goblins-acp--region-start (goblins-acp--drawn-region drawn)) (point))
        (map-put! state :last-entry-type nil)))
     ;; A preview of what is already shown in full.
     ((and preview (string-prefix-p text old)) (setq text old))
     ((equal kind "user")
      (agent-shell-ui-update-text
       :namespace-id (map-elt state :request-count) :block-id (goblins-acp--drawn-fragment drawn)
       :text (propertize text 'font-lock-face 'agent-shell-input) :no-undo t))
     ((string-prefix-p old text)
      ;; Other entries may have followed, so say where it left off.
      (let ((saved (mapcar (lambda (key) (cons key (map-elt state key)))
                           '(:last-entry-type :last-agent-message-id :chunked-group-count))))
        (map-put! state :last-entry-type
                  (if (equal kind "thought") "agent_thought_chunk" "agent_message_chunk"))
        (map-put! state :last-agent-message-id id)
        (map-put! state :chunked-group-count (goblins-acp--drawn-count drawn))
        (goblins-acp--say kind id (substring text (length old)))
        (pcase-dolist (`(,key . ,value) saved) (map-put! state key value))))
     (t
      (agent-shell--update-fragment
       :state state :block-id (goblins-acp--drawn-fragment drawn)
       :body (if (equal kind "thought")
                 (propertize text 'face 'agent-shell-thought-body
                             'font-lock-face 'agent-shell-thought-body)
               text))))
    (setf (goblins-acp--drawn-text drawn) text)))

(defun goblins-acp--inert (item)
  "Return ITEM of a tool's content, naming binary data instead of holding it.
agent-shell would write the data to a file on this computer."
  (let* ((content (map-elt item 'content))
         (resource (map-elt content 'resource)))
    (if (or (map-elt content 'data) (map-elt resource 'blob))
        `((type . "content")
          (content . ((type . "text")
                      (text . ,(format "[%s, not shown]"
                                       (or (map-elt content 'mimeType) (map-elt resource 'mimeType)
                                           (map-elt content 'type)))))))
      item)))

(defun goblins-acp--tool (block)
  "Return the tool call, subagent or unknown BLOCK as an ACP tool call."
  (let* ((kind (plist-get block :kind))
         (raw (when-let* ((detail (plist-get block :detail))) (goblins-acp--alist detail)))
         (text (plist-get block :text))
         (status (plist-get block :status))
         (output (map-elt raw 'rawOutput))
         (content (when (equal kind "tool")
                    (vconcat (mapcar #'goblins-acp--inert (map-elt raw 'content))))))
    ;; The first of two equal keys wins, so these override the agent's own.
    `((toolCallId . ,(goblins-acp--id block))
      (title . ,(concat (when (equal kind "subagent") "Subagent: ")
                        (or (plist-get block :title) (capitalize kind))))
      (kind . ,(if (equal kind "tool") (plist-get block :category) "other"))
      (status . ,(pcase status
                   ((or "pending" "in_progress" "completed" "failed") status)
                   ((or "running" "working") "in_progress")
                   ((or 'nil "") "pending")
                   (_ "completed")))
      (content . ,(cond
                   ;; Output the sandbox collected from a terminal is only in the text.
                   ((or (seq-some (lambda (item) (member (map-elt item 'type) '("content" "diff")))
                                  content)
                        (stringp (map-elt (and (listp output) output) 'formatted_output)))
                    content)
                   (t `[((type . "content")
                         (content . ((type . "text")
                                     (text . ,(cond ((not (string-empty-p (or text ""))) text)
                                                    ((stringp output) output)
                                                    (raw "")
                                                    (t "Loading…"))))))])))
      ,@(when (equal kind "tool") raw))))

(defun goblins-acp--fragment-state (region fragment)
  "Return agent-shell's state of FRAGMENT in REGION."
  (save-restriction
    (widen)
    (save-excursion
      (let ((id (format "%s-%s" (goblins-acp--region-id region) fragment)))
        (if-let* ((cached (agent-shell-ui--cached-block id)))
            (get-text-property (map-elt cached :start) 'agent-shell-ui-state)
          (goto-char (goblins-acp--end region))
          (when-let* ((match (text-property-search-backward
                              'agent-shell-ui-state nil
                              (lambda (_ state) (equal id (map-elt state :qualified-id))) t)))
            (prop-match-value match)))))))

(defun goblins-acp--folded-p (id)
  "Return non-nil when nobody can see the content of block ID."
  (let ((drawn (gethash id goblins-acp--blocks)))
    (cond ((cl-find id (plist-get goblins-acp--state :pending)
                    :key (lambda (pending) (plist-get pending :block)) :test #'equal)
           nil)
          ((null drawn) t)
          ((member (goblins-acp--drawn-kind drawn) '("user" "assistant" "plan")) nil)
          (t (map-elt (goblins-acp--fragment-state (goblins-acp--drawn-region drawn)
                                                   (goblins-acp--drawn-fragment drawn))
                      :collapsed)))))

(defun goblins-acp--unfolded ()
  "Read the rest of the block that was just opened at point."
  (when-let* ((opened (map-elt (get-text-property (point) 'agent-shell-ui-state) :qualified-id)))
    (maphash (lambda (id drawn)
               (when (and (equal opened (format "%s-%s"
                                                (goblins-acp--region-id (goblins-acp--drawn-region drawn))
                                                (goblins-acp--drawn-fragment drawn)))
                          (not (gethash id goblins-acp--details)))
                 (goblins-acp--fetch id)))
             goblins-acp--blocks)))

;;; Decisions

(defun goblins-acp--draw-pending ()
  "Ask for each outstanding decision at the end of the running turn."
  (let* ((region (goblins-acp--live))
         (all (append (plist-get goblins-acp--state :pending) nil))
         (pending (cl-remove-if (lambda (item) (plist-get item :form)) all))
         (asked (goblins-acp--draw-questions
                 (cl-remove-if-not (lambda (item) (plist-get item :form)) all)))
         new)
    (pcase-dolist (`(,id . (,where . ,tool)) (copy-sequence goblins-acp--asked))
      (unless (and (eq where region) (goblins-acp--find id pending))
        (setf (alist-get id goblins-acp--asked nil t #'equal) nil)
        (when (or (eq where goblins-acp--root) (memq where goblins-acp--regions))
          (goblins-acp--draw-at (goblins-acp--bottom) where
                                (lambda () (goblins-acp--withdraw (car tool)))))))
    (dolist (item pending)
      (let* ((id (goblins-acp--id item))
             (key (plist-get item :block))
             (detail (and key (goblins-acp--detail key)))
             (old (alist-get id goblins-acp--asked nil nil #'equal)))
        (when (and key (not old) (not (gethash key goblins-acp--details)))
          (goblins-acp--fetch key))
        (unless (and old (eq detail (cddr old)))
          (unless old (setq new t))
          (setf (alist-get id goblins-acp--asked nil nil #'equal)
                (cons region (cons (or key id) detail)))
          (goblins-acp--draw-at (goblins-acp--end region) region
                                (lambda () (goblins-acp--ask item detail))))))
    (goblins-acp--enter region)
    ;; As agent-shell does, but never under someone who is typing or reading.
    (when (and (or new asked) (null (agent-shell--prompt-input)) (goblins-acp--at-prompt-p))
      (if new (agent-shell-jump-to-latest-permission-button-row)
        (agent-shell-elicitation-jump-to-latest-form)))))

(defun goblins-acp--withdraw (tool)
  "Remove the question about TOOL."
  (agent-shell--delete-fragment :state agent-shell--state :block-id (concat "permission-" tool))
  (when-let* ((call (map-nested-elt agent-shell--state (list :tool-calls tool))))
    (setf (map-elt (map-elt agent-shell--state :tool-calls) tool)
          (map-delete call :permission-request-id))))

(defun goblins-acp--ask (pending detail)
  "Ask for the decision PENDING about the tool in DETAIL, which may be nil."
  (let* ((id (goblins-acp--id pending))
         (tool (or (plist-get pending :block) id))
         (options (plist-get pending :options)))
    (goblins-acp--deliver
     :request-handlers "session/request_permission"
     `((toolCall . ,(if detail (goblins-acp--tool detail)
                      `((toolCallId . ,tool) (title . ,(plist-get pending :title)))))
       (options . ,(mapcar (lambda (choice)
                             `((optionId . ,(goblins-acp--id choice))
                               (name . ,(plist-get choice :label))
                               ;; agent-shell would also interrupt the turn.
                               (kind . ,(unless (equal (plist-get choice :kind) "reject_once")
                                          (plist-get choice :kind)))))
                           options)))
     id)
    ;; agent-shell leaves out choices of a kind it does not know.  Offer them
    ;; by name, without a key that would suggest what they mean.  Its diff
    ;; viewer opens files, which are the sandbox's.
    (let* ((host (goblins-acp--host))
           (call (map-nested-elt agent-shell--state (list :tool-calls tool)))
           (actions (map-elt call :permission-actions))
           (diffs (mapcar (lambda (diff)
                            (let ((file (map-elt diff :file)))
                              (if (or (null file) (string-prefix-p host file)) diff
                                (map-insert diff :file (concat host file)))))
                          (map-elt call :diffs)))
           (others (cl-remove-if (lambda (choice)
                                   (cl-find (goblins-acp--id choice) actions :test #'equal
                                            :key (lambda (action) (map-elt action :option-id))))
                                 (append options nil))))
      (when (or others diffs)
        (agent-shell--save-tool-call
         agent-shell--state tool
         `((:diffs . ,diffs)
           (:permission-actions
            . ,(append actions
                       (mapcar (lambda (choice)
                                 (let ((label (goblins--safe (plist-get choice :label))))
                                   `((:label . ,label) (:option . ,label) (:char) (:kind)
                                     (:option-id . ,(goblins-acp--id choice)))))
                               others)))))
        (agent-shell--update-fragment
         :state agent-shell--state :block-id (concat "permission-" tool)
         :expanded t :navigation 'never
         :body (agent-shell--make-tool-call-permission-text
                :tool-call (map-nested-elt agent-shell--state (list :tool-calls tool))
                :tool-call-id tool :client (map-elt agent-shell--state :client)
                :state agent-shell--state))))))

;;; Questions: agent-shell's own forms

(defvar-local goblins-acp--forms nil
  "Alist of question ID to its `goblins-acp--form', or `waiting' for its tool.")

(defun goblins-acp--forms-p ()
  "Return non-nil when the installed agent-shell can show forms."
  (featurep 'agent-shell-elicitation))

(defun goblins-acp--entry (id)
  "Return agent-shell's state of the form for question ID."
  (map-nested-elt agent-shell--state (list :elicitations id)))

(defun goblins-acp--form-end (form)
  "Return where the text around FORM ends."
  (cond ((goblins-acp--form-host form) (goblins-acp--end (goblins-acp--form-host form)))
        (goblins-acp--regions
         (marker-position (goblins-acp--region-start (car goblins-acp--regions))))
        (t (goblins-acp--bottom))))

(defun goblins-acp--draw-in-form (form function)
  "Call FUNCTION to draw in FORM."
  (goblins-acp--draw-at (goblins-acp--form-end form) form function)
  (goblins-acp--enter (goblins-acp--live)))

(defun goblins-acp--around-form (draw &rest arguments)
  "Let agent-shell DRAW the form that ARGUMENTS name where the chat shows it.
By itself it would draw in the turn that runs now."
  (let ((buffer (map-elt (plist-get arguments :state) :buffer)))
    (if-let* (((not goblins-acp--drawing))
              (form (alist-get (plist-get arguments :id)
                               (buffer-local-value 'goblins-acp--forms buffer) nil nil #'equal))
              ((goblins-acp--form-p form)))
        (with-current-buffer buffer
          (goblins-acp--draw-in-form form (lambda () (apply draw arguments))))
      (apply draw arguments))))

(with-eval-after-load 'agent-shell-elicitation
  (advice-add 'agent-shell-elicitation--render :around #'goblins-acp--around-form)
  (advice-add 'agent-shell-elicitation--settle :around #'goblins-acp--around-form))

(defun goblins-acp--draw-questions (questions)
  "Show the open QUESTIONS once each and remove those no longer open.
Return non-nil when there is a new form."
  (let (new)
    (pcase-dolist (`(,id . ,form) (copy-sequence goblins-acp--forms))
      (unless (or (goblins-acp--find id questions)
                  ;; Its answer may still be refused.
                  (and (goblins-acp--form-p form) (goblins-acp--form-sent form) goblins-acp--seq))
        (when (goblins-acp--form-p form) (goblins-acp--remove-form id form))
        (setf (alist-get id goblins-acp--forms nil t #'equal) nil)))
    (dolist (question questions)
      (let* ((id (goblins-acp--id question))
             (key (plist-get question :block))
             (form (alist-get id goblins-acp--forms nil nil #'equal)))
        (cond
         ((goblins-acp--form-p form)
          (when-let* ((host (goblins-acp--form-host form))
                      ((not (memq host goblins-acp--regions)))
                      ((not (goblins-acp--form-sent form))))
            ;; Its turn was drawn anew elsewhere, or is no longer loaded.
            (goblins-acp--draw-question question (goblins-acp--entry id))))
         ;; The tool tells agent-shell which fields belong together.
         ((and key (not form) (not (goblins-acp--detail key)))
          (setf (alist-get id goblins-acp--forms nil nil #'equal) 'waiting)
          (unless (gethash key goblins-acp--details) (goblins-acp--fetch key)))
         ((and key (eq 'loading (gethash key goblins-acp--details))))
         (t (goblins-acp--draw-question question)
            (setq new (goblins-acp--forms-p))))))
    new))

(defun goblins-acp--draw-question (question &optional entry)
  "Ask QUESTION at the end of the running turn.
Keep what the human entered in ENTRY, agent-shell's state of an earlier form."
  (let* ((id (goblins-acp--id question))
         (key (plist-get question :block))
         (live (goblins-acp--live))
         (form (make-goblins-acp--form
                :id id :host (if (eq live goblins-acp--root) (car (last goblins-acp--regions)) live))))
    (goblins-acp--draw-in-form
     form
     (lambda ()
       (if (not (goblins-acp--forms-p))
           (goblins-acp--draw-plain-question form question)
         (when-let* ((detail (and key (goblins-acp--detail key)))
                     (input (map-elt (goblins-acp--alist (plist-get detail :detail)) 'rawInput)))
           (agent-shell--save-tool-call agent-shell--state key `((:raw-input . ,input))))
         (let ((agent-shell-elicitation--experimental-feature-enabled t))
           (goblins-acp--deliver
            :request-handlers "elicitation/create"
            `((mode . "form") (message . ,(plist-get question :title))
              ,@(when key `((toolCallId . ,key)))
              (requestedSchema . ,(goblins-acp--alist
                                   (plist-get (plist-get question :form) :schema))))
            id))
         (when entry (goblins-acp--change-form id :values (map-elt entry :values))))))
    (setf (alist-get id goblins-acp--forms nil nil #'equal) form)))

(defun goblins-acp--draw-plain-question (form question)
  "Show QUESTION in FORM without a way to answer it here."
  (let ((id (goblins-acp--id question)))
    (agent-shell--update-fragment
     :state agent-shell--state :block-id "question" :expanded t :navigation 'never
     :body (concat (plist-get question :title)
                   "\n\nAnswering needs a newer agent-shell, with support for forms."))
    (goblins-acp--draw-buttons
     form "decline"
     `(("Decline" ,(lambda ()
                     (unless (goblins-acp--form-sent form)
                       (goblins-acp--respond id "decline"))))))))

(defun goblins-acp--change-form (id key value)
  "Set KEY of agent-shell's form for question ID to VALUE and draw it."
  (when-let* ((entry (goblins-acp--entry id)))
    (agent-shell-elicitation--put
     agent-shell--state id (agent-shell-elicitation--assoc-put entry key value))
    (agent-shell-elicitation--render :state agent-shell--state :id id)))

(defun goblins-acp--remove-form (id form)
  "Forget FORM of question ID, and remove it unless it was answered."
  (let ((entry (goblins-acp--entry id)))
    (when (or (null entry) (eq (map-elt entry :status) 'pending) (goblins-acp--form-sent form))
      (goblins-acp--draw-in-form
       form
       (lambda ()
         (dolist (block (list (format "elicitation-%s" id) "question" "decline"))
           (agent-shell--delete-fragment :state agent-shell--state :block-id block)))))
    (when entry
      (map-put! agent-shell--state :elicitations
                (map-delete (copy-alist (map-elt agent-shell--state :elicitations)) id)))))

(defun goblins-acp--respond (id action &optional content)
  "Answer question ID with ACTION and the alist CONTENT."
  ;; Interrupting withdraws every question in the sandbox by itself.
  (unless (equal action "cancel")
    (let ((form (alist-get id goblins-acp--forms nil nil #'equal)))
      (goblins-acp--request
       "respond" (append (list :id id :action action)
                         (when (equal action "accept")
                           (list :content (or content (make-hash-table)))))
       (lambda (_) (setf (goblins-acp--form-sent form) nil))
       (lambda (err)
         ;; agent-shell already settled the form.  Ask again with the same
         ;; values.  If the question is gone, the next render removes it.
         (goblins-acp--later (lambda ()
                               (goblins-acp--change-form id :status 'pending)
                               (setf (goblins-acp--form-sent form) nil)
                               (goblins-acp--schedule)))
         (goblins-acp--report err)))
      (setf (goblins-acp--form-sent form) t))))

(defun goblins-acp-act ()
  "Act on the question control at point.
Unlike in agent-shell's own chats, declining lets the turn go on."
  (interactive)
  (let ((control (agent-shell-elicitation--control-at-point)))
    (if (not (eq (map-elt control :action) 'decline))
        (call-interactively #'agent-shell-elicitation-act)
      (agent-shell-elicitation--respond
       :state agent-shell--state :id (map-elt control :id) :action 'decline)
      (message "Declined"))))

;;; The lines above the prompt

(defvar-local goblins-acp--panel-shown nil "What those lines say.")

(defun goblins-acp--subagents ()
  "Return the subagents known to be running."
  (cl-remove-if (lambda (child)
                  (member (plist-get child :status)
                          '("idle" "completed" "failed" "cancelled" "stopped" "unknown")))
                (append (plist-get goblins-acp--state :subagents) nil)))

(defun goblins-acp--remove-panel ()
  (when goblins-acp--panel
    (let ((inhibit-read-only t) (buffer-undo-list t))
      (delete-region (car goblins-acp--panel) (cdr goblins-acp--panel)))
    (setq goblins-acp--panel nil goblins-acp--panel-shown nil)))

(defun goblins-acp--draw-panel ()
  "Show running subagents, trouble and the queue above the prompt."
  (let* ((state goblins-acp--state)
         (status (plist-get state :status))
         (errors (delete-dups (delq nil (list (plist-get state :error) goblins-acp--error))))
         (subagents (goblins-acp--subagents))
         (queue (goblins-acp--queued))
         (shown (list (car (member status '("paused" "Disconnected"))) errors subagents queue)))
    (unless (equal shown goblins-acp--panel-shown)
      (goblins-acp--remove-panel)
      (when (cl-some #'identity shown)
        (let ((start (copy-marker (goblins-acp--prompt-start))))
          (goblins-acp--draw-at
           start goblins-acp--root
           (lambda ()
             (goto-char (point-max))
             (dolist (child subagents)
               (insert (propertize "Subagent " 'font-lock-face 'agent-shell-section-heading)
                       (goblins--safe (or (plist-get child :title) (plist-get child :name)
                                          (plist-get child :sessionId)))
                       (propertize (concat " " (goblins--safe (plist-get child :status))
                                           (when-let* ((text (plist-get child :description)))
                                             (concat " · " (goblins--safe text))))
                                   'font-lock-face 'agent-shell-secondary)
                       "\n"))
             (when (equal status "Disconnected")
               (insert (propertize "Disconnected" 'font-lock-face 'error) "\n"))
             (dolist (err errors)
               (insert (propertize (goblins--safe err) 'font-lock-face 'error) "\n"))
             (dolist (item queue)
               (let ((id (goblins-acp--id item)))
                 (insert (propertize "Queued " 'font-lock-face 'agent-shell-section-heading)
                         (plist-get item :text) " "
                         (goblins-acp--button "Edit" (lambda () (goblins-acp-edit-queued id))) " "
                         (goblins-acp--button "Remove" (lambda () (goblins-acp-remove-queued id)))
                         "\n")))
             (when (equal status "paused")
               (insert (goblins-acp--button "Continue" #'goblins-acp-continue) "\n"))
             (insert "\n")
             (add-text-properties start (point-max)
                                  '(read-only t field output front-sticky (read-only)
                                              rear-nonsticky t line-prefix "  " wrap-prefix "  "))))
          (setq goblins-acp--panel (cons (copy-marker start t)
                                         (copy-marker (goblins-acp--prompt-start))))
          (goblins-acp--announce (marker-position start) (cdr goblins-acp--panel))))
      (setq goblins-acp--panel-shown shown))))

;;; Following the sandbox

(defvar-local goblins-acp--pushing nil "Non-nil while agent-shell is busy without a prompt.")
(defvar-local goblins-acp--told nil "Plist of the state fields last handed over.")

(defun goblins-acp--claim (turn)
  "Let TURN, about to be drawn, take the place of the prompt it began with."
  (when-let* ((prompt goblins-acp--prompt)
              ((not (goblins-acp--prompt-turn prompt)))
              ((equal (plist-get turn :kind) "human"))
              ;; It may have been queued behind others, or not be ours.
              (block (cl-find "user" (plist-get turn :blocks) :test #'equal
                              :key (lambda (block) (plist-get block :kind))))
              ((string-search (truncate-string-to-width (goblins-acp--prompt-text prompt) 200)
                              (plist-get block :text))))
    (setf (goblins-acp--prompt-turn prompt) (goblins-acp--id turn))
    (goblins-acp--remove-echo prompt)))

(defun goblins-acp--remove-echo (prompt)
  "Remove the text of PROMPT where agent-shell left it."
  (when-let* ((echo (goblins-acp--prompt-echo prompt)))
    (let ((inhibit-read-only t) (buffer-undo-list t))
      (delete-region echo (goblins-acp--prompt-start)))
    (setf (goblins-acp--prompt-echo prompt) nil)))

(defun goblins-acp--finish-prompt (prompt &optional err)
  "Tell agent-shell that PROMPT was answered, or refused with ERR."
  (goblins-acp--remove-echo prompt)
  (goblins-acp--remove-panel)
  (when (eq prompt goblins-acp--prompt) (setq goblins-acp--prompt nil))
  ;; agent-shell drops its forms with the turn, but a question can outlive it.
  (let ((forms (map-elt agent-shell--state :elicitations)))
    (goblins-acp--outside-turns
      (if err (funcall (goblins-acp--prompt-failure prompt) (goblins-acp--acp-error err) nil)
        (funcall (goblins-acp--prompt-success prompt) '((stopReason . "end_turn")))))
    (when forms (map-put! agent-shell--state :elicitations forms)))
  (goblins-acp--schedule))

(defun goblins-acp--answered-p (prompt)
  "Return non-nil when nothing more comes for PROMPT."
  (if-let* ((id (goblins-acp--prompt-turn prompt)))
      (not (goblins-acp--active-p (goblins-acp--find id goblins-acp--turns)))
    ;; It was interrupted before it became a turn, or waits in a paused queue.
    (when-let* ((accepted (goblins-acp--prompt-accepted prompt)))
      (and (> goblins-acp--seq accepted)
           (not (equal (plist-get goblins-acp--state :status) "working"))))))

(defun goblins-acp--follow-turn ()
  "Make agent-shell busy exactly while the agent is."
  (when (and goblins-acp--prompt (goblins-acp--answered-p goblins-acp--prompt))
    (goblins-acp--finish-prompt goblins-acp--prompt))
  (let ((working (and (not (equal (plist-get goblins-acp--state :status) "Disconnected"))
                      (cl-some #'goblins-acp--active-p goblins-acp--turns))))
    (cond
     ((and goblins-acp--pushing (not working))
      (setq goblins-acp--pushing nil)
      (goblins-acp--remove-panel)
      (goblins-acp--outside-turns (goblins-acp--update "session_push_end")))
     ((and working (not goblins-acp--pushing) (not goblins-acp--prompt))
      (setq goblins-acp--pushing t)
      (goblins-acp--outside-turns
        (let ((start (copy-marker (goblins-acp--prompt-start))))
          (goblins-acp--deliver :request-handlers "session/push" nil "goblins-push")
          ;; The turn has its own region, so drop the boundary this added.
          (let ((inhibit-read-only t) (buffer-undo-list t))
            (delete-region start (goblins-acp--prompt-start)))))))))

(defun goblins-acp--tell-state ()
  "Hand over the settings, usage and commands that changed."
  (cl-flet ((changed (key)
              (let ((value (plist-get goblins-acp--state key)))
                (unless (equal value (plist-get goblins-acp--told key))
                  (setq goblins-acp--told (plist-put goblins-acp--told key value))
                  value))))
    (goblins-acp--outside-turns
      (when (changed :controls)
        (goblins-acp--update "config_option_update" (cons 'configOptions (goblins-acp--options))))
      (when-let* ((usage (changed :usage)))
        (apply #'goblins-acp--update "usage_update" (goblins-acp--alist usage)))
      (when-let* ((before (or (plist-get goblins-acp--told :commands) []))
                  (commands (changed :commands))
                  ((not (equal before commands))))
        (goblins-acp--update "available_commands_update"
                             (cons 'availableCommands
                                   (vconcat (mapcar #'goblins-acp--alist commands))))
        (when (length= commands 0)
          (agent-shell-ui-delete-fragment
           :namespace-id "bootstrapping" :block-id "available_commands_update" :no-undo t))))))

(defun goblins-acp--loaded ()
  "Answer agent-shell's request to load the chat."
  (let ((success (car goblins-acp--load)))
    (setq goblins-acp--load nil
          goblins-acp--told (list :controls (plist-get goblins-acp--state :controls)))
    (funcall success `((configOptions . ,(goblins-acp--options))))
    ;; Without this agent-shell would offer to resume the chat by itself in
    ;; the next Emacs.
    (map-put! agent-shell--state :supports-session-load nil)))

(defun goblins-acp--lost ()
  "End what agent-shell waits for after the connection ended."
  ;; The relay sentinel may have run while TRAMP held its connection lock.
  (goblins-tramp--unhold)
  (let ((err (list :message (concat "Disconnected. " goblins-acp--error))))
    (when goblins-acp--load
      (funcall (cdr goblins-acp--load) (goblins-acp--acp-error err) nil)
      (setq goblins-acp--load nil))
    (when goblins-acp--prompt (goblins-acp--finish-prompt goblins-acp--prompt err))
    (goblins-acp--restore (nreverse (mapcar #'car goblins-acp--unacknowledged)) t)
    (setq goblins-acp--unacknowledged nil)))

(defun goblins-acp--evict ()
  "Drop the oldest turns above `goblins-acp-max-loaded-turns'.
Only while the reader is at the prompt, and never a turn they can see."
  (when-let* ((limit goblins-acp-max-loaded-turns)
              ((not goblins-acp--paging))
              (windows (get-buffer-window-list nil nil t))
              ((goblins-acp--at-prompt-p))
              (seen (apply #'min (mapcar #'window-start windows))))
    (let ((count (cl-count "human" goblins-acp--turns
                           :key (lambda (turn) (plist-get turn :kind)) :test #'equal)))
      (while (and (> count (max 1 limit))
                  (when-let* ((next (cl-find (goblins-acp--id (cadr goblins-acp--turns))
                                             goblins-acp--regions
                                             :key #'goblins-acp--region-id :test #'equal)))
                    (<= (goblins-acp--region-start next) seen)))
        (let ((turn (pop goblins-acp--turns)))
          (when (equal "human" (plist-get turn :kind)) (cl-decf count))
          (goblins-acp--forget turn)
          (setq goblins-acp--cursor (goblins-acp--id (car goblins-acp--turns))))))))

(defun goblins-acp--render ()
  "Bring agent-shell up to date with the chat."
  ;; TRAMP temporarily binds timer-list.  Timers scheduled by relay
  ;; sentinels during connection setup would disappear when it returns.
  (when (and goblins-acp-auto-connect-tramp goblins-acp--seq goblins-acp--load)
    (let ((pending (list (current-buffer))))
      (let ((goblins-acp--deferred-renders pending))
        (condition-case err
            (goblins-tramp--hold (concat (goblins-acp--host) "/"))
          ((error quit) (message "Goblins: opening TRAMP: %S" err))))
      (dolist (buffer (cdr pending))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (goblins-acp--schedule))))))
  (cond
   ((equal (plist-get goblins-acp--state :status) "Disconnected") (goblins-acp--lost))
   ((and goblins-acp--seq goblins-acp--load) (goblins-acp--loaded)))
  (when (and (map-nested-elt agent-shell--state '(:session :id)) (goblins-acp--prompt-start))
    (save-restriction
      (widen)
      (when goblins-acp--seq
        (goblins-acp--evict)
        (goblins-acp--draw-turns))
      (goblins-acp--follow-turn)
      (goblins-acp--draw-pending)
      (goblins-acp--tell-state)
      ;; Prompts that agent-shell queued itself, asked from another buffer.
      (when-let* (((shell-maker-busy)) (prompts (map-elt agent-shell--state :pending-prompts)))
        (map-put! agent-shell--state :pending-prompts nil)
        (mapc #'goblins-acp--queue prompts))
      (goblins-acp--draw-panel))))

(defun goblins-acp--schedule ()
  (if goblins-acp--deferred-renders
      (unless (memq (current-buffer) goblins-acp--deferred-renders)
        (nconc goblins-acp--deferred-renders (list (current-buffer))))
    (unless goblins-acp--timer
      (setq goblins-acp--timer
            (run-at-time
             goblins-acp-render-interval nil
             (lambda (buffer)
               (when (buffer-live-p buffer)
                 (with-current-buffer buffer
                   (setq goblins-acp--timer nil)
                   (goblins-acp--render))))
             (current-buffer))))))

(defun goblins-acp--scroll (_window start)
  "Load older turns when the window's START comes near the first one."
  (when (and goblins-acp--seq (process-live-p goblins--bridge))
    (cond
     ((and goblins-acp-auto-load-history goblins-acp--cursor goblins-acp--regions
           (<= (save-excursion (goto-char start) (forward-line -3) (point))
               (goblins-acp--region-start (car goblins-acp--regions))))
      (goblins-acp-load-history))
     (goblins-acp-max-loaded-turns (goblins-acp--schedule)))))

;;; Markdown

(defun goblins-acp--image-links (context)
  "Let agent-shell treat sandbox images as file links, outside code in CONTEXT."
  (let ((avoid (agent-shell-markdown-sort-ranges
                (agent-shell-markdown--source-block-ranges (map-elt context :source-blocks))
                (map-elt context :inline-code-ranges)))
        (regexp (agent-shell-markdown--link-markup-regexp :as-image? t)))
    (goto-char (point-min))
    (while (re-search-forward regexp nil t)
      (let ((start (match-beginning 0)) (end (match-end 0))
            (url (agent-shell-markdown--link-markup-url)))
        (unless (or (agent-shell-markdown-in-avoid-range-p start end avoid)
                    (eq (char-before start) ?\\)
                    (string-match-p "\\`\\(?:[[:alpha:]][[:alnum:]+.-]*:\\|//\\)"
                                    (string-remove-prefix "file://" url)))
          ;; Let the normal link pass handle the label.  Keep the original
          ;; markup for copying, including the exclamation mark.
          (let ((source (buffer-substring-no-properties start end)))
            (when (= (match-beginning 1) (match-end 1))
              (save-excursion
                (goto-char (match-beginning 1))
                (insert-and-inherit "Image"))
              (cl-incf end (length "Image")))
            (add-text-properties start end
                                 (list 'goblins-acp-image t 'agent-shell-markdown-source source))
            (delete-region start (1+ start))))))))

(declare-function agent-shell-markdown--show-file-preview "agent-shell-markdown")

(cl-defun goblins-acp--render-markdown (&rest arguments &key (render-images t)
                                           image-cache-directory &allow-other-keys)
  "Render sandbox file links through this goblin's TRAMP pin.
Only agent-shell's own remote image support may preview a linked image."
  (let ((agent-shell-markdown-render-functions '(goblins-acp--image-links))
        (file-name-handler-alist nil))
    (apply #'agent-shell-markdown-replace-markup
           (append '(:render-images nil :image-cache-directory nil) arguments)))
  (save-excursion
    (goto-char (point-min))
    (while-let ((match (text-property-search-forward 'agent-shell-markdown-url)))
      (let ((url (prop-match-value match)) (start (prop-match-beginning match))
            (end (prop-match-end match)))
        (unless (or (get-text-property start 'goblins-acp-path)
                    (get-text-property start 'goblins-acp-button)
                    (string-match-p "\\`\\(?:https?://\\|mailto:\\|www\\.\\)" url))
          (let* ((target (goblins-acp--link-target url))
                 (path (car target))
                 (file (concat (goblins-acp--host) path))
                 (open (lambda () (interactive) (goblins-acp-find-file path (cdr target)))))
            (add-text-properties
             start end
             (list 'keymap (define-keymap "RET" open "<mouse-1>" open)
                   'agent-shell-markdown-url (if (cdr target) (format "%s:%d" file (cdr target)) file)
                   'goblins-acp-path path 'help-echo (concat "Open in the goblin: " path)
                   'cursor-sensor-functions nil))
            ;; Let agent-shell decide whether the TRAMP file can be previewed.
            ;; Earlier releases only support local images.  Leave the link then.
            (when (and render-images
                       (fboundp 'agent-shell-markdown--show-file-preview)
                       (image-supported-file-p file)
                       (or (get-text-property start 'goblins-acp-image)
                           (and (not (text-property-not-all start end 'display nil))
                                (save-excursion
                                  (goto-char start)
                                  (skip-chars-backward " \t")
                                  (bolp))
                                (save-excursion
                                  (goto-char end)
                                  (skip-chars-forward " \t")
                                  (eolp))))
                       (agent-shell-markdown--resolve-image-url file)
                       (agent-shell-markdown--show-file-preview
                        :start start :end end :path file :image-cache-directory image-cache-directory))
              (remove-text-properties start end '(face nil font-lock-face nil)))))))))

(defun goblins-acp--link-target (url)
  "Return the sandbox path and line in the local link URL as (PATH . LINE)."
  (string-match "\\`\\(?:file://\\)?\\(.*?\\)\\(?:\\(?::\\|#L\\)\\([0-9]+\\)[-:0-9L]*\\)?\\'" url)
  (let ((path (match-string 1 url)) (line (match-string 2 url)))
    (cons (let ((base (file-local-name default-directory))
                (file-name-handler-alist nil))
            (expand-file-name path base))
          (and line (string-to-number line)))))

;;; Opening

(defvar-keymap goblins-acp-mode-map
  :doc "Keys of a goblin's chat, on top of agent-shell's own.
The remaps make agent-shell's commands act on the sandbox from any key,
including Evil's."
  "C-c g" (let ((commands (copy-keymap goblins-goblin-mode-command-map)))
            (keymap-unset commands "v")
            commands)
  "C-c C-r" #'goblins-acp-continue
  "C-c C-l" #'goblins-acp-load-history
  "C-c C-f" #'goblins-acp-find-file
  "<remap> <agent-shell-submit-override>" #'goblins-acp-steer
  "<remap> <agent-shell-prompt-steer>" #'goblins-acp-steer
  "<remap> <agent-shell-prompt-queue>" #'goblins-acp-queue
  "<remap> <agent-shell-prompt-queue-remove>" #'goblins-acp-remove-queued
  "<remap> <agent-shell-prompt-queue-resume>" #'goblins-acp-continue
  "<remap> <agent-shell-reload>" #'goblins-acp-reload
  "<remap> <agent-shell-restart>" #'goblins-acp-restart
  "<remap> <agent-shell-elicitation-act>" #'goblins-acp-act
  ;; shell-maker's process holds the prompt for the viewer's lifetime.
  "<remap> <comint-delchar-or-maybe-eof>" #'delete-char
  "<remap> <comint-send-eof>" #'ignore
  "<remap> <comint-quit-subjob>" #'ignore
  "<remap> <comint-kill-subjob>" #'ignore
  "<remap> <comint-stop-subjob>" #'ignore)

(define-minor-mode goblins-acp-mode
  "Mark an agent-shell buffer that shows a goblin's chat."
  :lighter " Goblin" :interactive nil)

(defun goblins-acp--config (integration)
  "Return agent-shell's setup for INTEGRATION with its ACP client replaced."
  (append (list (cons :client-maker #'goblins-acp--client)
                (cons :identifier 'goblins)
                ;; The sandbox owns these.
                (cons :needs-authentication nil)
                (cons :default-model-id nil)
                (cons :default-session-mode-id nil)
                (cons :default-config-options nil)
                (cons :welcome-function nil))
          (pcase integration
            ("claude" (agent-shell-anthropic-make-claude-code-config))
            ("codex" (agent-shell-openai-make-codex-config))
            (_ (agent-shell-make-agent-config
                :identifier 'goblins :mode-line-name "Agent" :buffer-name "Agent"
                :shell-prompt "Agent> " :shell-prompt-regexp "Agent> "
                :client-maker #'goblins-acp--client)))))

(defun goblins-acp--buffer (integration session name cwd)
  "Return an agent-shell buffer for SESSION, ready to be connected.
INTEGRATION picks the agent's look, NAME names the buffer and CWD is the
goblin's directory."
  (let ((buffer
         (let ((agent-shell-transcript-file-path-function nil)
               (agent-shell-show-welcome-message nil)
               ;; Don't offer to restore other chats first.
               (agent-shell--restoring-sessions t)
               (goblins-acp--opening t))
           (agent-shell--start
            :config (goblins-acp--config integration)
            :no-focus t :new-session t :session-strategy 'new :session-id session
            :cwd (expand-file-name "~/")))))
    (with-current-buffer buffer
      ;; agent-shell keeps a name given by hand.
      (shell-maker-set-buffer-name buffer (format "*Goblin: %s*" name))
      (setq goblins-acp--requests (make-hash-table :test #'eql)
            goblins-acp--details (make-hash-table :test #'equal)
            goblins-acp--fetches (make-hash-table :test #'equal)
            goblins-acp--activities (make-hash-table :test #'equal)
            goblins-acp--blocks (make-hash-table :test #'equal)
            goblins-acp--root (make-goblins-acp--region :id "goblins")
            goblins-acp--entered goblins-acp--root
            default-directory cwd)
      (setq-local agent-shell-transcript-file-path-function nil
                  agent-shell-persistent-prompt-enabled t
                  ;; Killing the buffer only detaches.
                  shell-maker-prompt-before-killing-buffer nil
                  ;; The sandbox decides how much of the chat to load.
                  agent-shell-session-restore-verbosity 'full
                  agent-shell-markdown-render-function #'goblins-acp--render-markdown
                  ;; Only the sandbox approves anything by itself.
                  agent-shell-permission-responder-function nil
                  agent-shell-busy-submit-default-function #'goblins-acp--queue
                  agent-shell-busy-submit-override-function #'goblins-acp--redirect)
      (add-hook 'agent-shell-ui-post-expand-fragment-at-point-hook #'goblins-acp--unfolded nil t)
      (add-hook 'window-scroll-functions #'goblins-acp--scroll nil t)
      (add-hook 'kill-buffer-hook #'goblins-acp--close nil t)
      (goblins-acp-mode))
    buffer))

(defun goblins-acp--close ()
  (goblins-tramp--unhold)
  (when goblins-acp--timer (cancel-timer goblins-acp--timer))
  (when (process-live-p goblins--bridge)
    (set-process-sentinel goblins--bridge #'ignore)
    (delete-process goblins--bridge))
  (when (buffer-live-p goblins-acp--stderr) (kill-buffer goblins-acp--stderr))
  (when goblins--session-key (goblins--forget-terminal)))

(defun goblins-acp--finish (event diagnostic)
  "Handle relay exit EVENT and stderr DIAGNOSTIC.
A dropped stream can exit successfully, either within a frame or after
the relay's final disconnected notification."
  (let ((loss (or goblins-acp--loss
                  (unless (string-empty-p goblins-acp--partial) "Incomplete viewer frame")
                  (unless (equal event "finished\n") (string-trim event)))))
    (setq goblins-acp--seq nil
          goblins-acp--partial ""
          goblins-acp--state '(:status "Disconnected")
          goblins-acp--error (if (and diagnostic (not (string-empty-p diagnostic)))
                                 (goblins--safe diagnostic)
                               loss))
    (when (and loss goblins-acp--unacknowledged)
      (setq goblins-acp--error
            (concat goblins-acp--error
                    ". Submission outcome unknown. Reattach and check the chat and queue before resending.")))
    (goblins--forget-terminal)
    (goblins-acp--schedule)
    ;; On loss, only a confirmed kill can close an empty viewer.  Never
    ;; let a successful relay exit look like a deliberate detach here.
    (if loss
        (unless (or goblins-acp--unacknowledged (agent-shell--prompt-input))
          (goblins--terminal-exited (current-buffer) "lost\n"))
      (agent-shell--clear-prompt-input)
      (goblins--terminal-exited (current-buffer) event))))

(defun goblins-acp--connect (command)
  (let ((process-environment (cons "GOBLINS_NEW_TERMINAL=1" process-environment))
        (buffer (current-buffer))
        (errors (setq goblins-acp--stderr (generate-new-buffer " *Goblins ACP errors*"))))
    (setq goblins--bridge
          (make-process
           :name "goblins-acp" :command command :connection-type 'pty
           :coding '(binary . utf-8-unix) :noquery t :stderr errors
           :filter (lambda (process text)
                     (when (buffer-live-p buffer)
                       (with-current-buffer buffer
                         (condition-case err
                             (goblins-acp--filter text)
                           (error
                            (setq goblins-acp--loss (error-message-string err))
                            (delete-process process))))))
           :sentinel
           (lambda (process event)
             (unless (process-live-p process)
               (let ((reason (when (buffer-live-p errors)
                               (with-current-buffer errors (string-trim (buffer-string))))))
                 (when (buffer-live-p errors) (kill-buffer errors))
                 (when (buffer-live-p buffer)
                   (with-current-buffer buffer
                     (goblins-acp--finish event reason))))))))
    (set-process-sentinel (get-buffer-process errors) #'ignore)))

(defun goblins-acp-open (integration session name cwd &optional display hidden)
  "Attach to SESSION named NAME at CWD using DISPLAY unless HIDDEN.
INTEGRATION, such as \"claude\" or nil, picks the agent's look."
  (let* ((key (list goblins--directory goblins--instance session))
         (command (append (list goblins-executable) (goblins--daemon-arguments (car key))
                          (list "attach" session "--instance" (nth 1 key))))
         (buffer (goblins-acp--buffer integration session name cwd)))
    (condition-case err
        (progn
          (with-current-buffer buffer
            (setq-local goblins--session-key key goblins--directory (car key))
            (let ((default-directory (expand-file-name "~/")))
              (goblins-acp--connect command)))
          (puthash key buffer goblins--terminal-buffers)
          (unless hidden
            (funcall (or display #'goblins--display-new-agent) buffer)
            (goblins--note-selected (cons (car key) session)))
          (goblins--render-status-buffers)
          buffer)
      (error (kill-buffer buffer) (signal (car err) (cdr err))))))

(provide 'goblins-acp)
;;; goblins-acp.el ends here
