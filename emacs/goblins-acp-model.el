;;; goblins-acp-model.el --- Conversation state for Goblins viewers -*- lexical-binding: t; no-byte-compile: t; -*-

;; One conversation per buffer.  The viewer supplies request dispatch,
;; fold visibility and scheduling.  Neither renderer owns the wire records.

(require 'goblins)
(require 'goblins-acp-generated)

(defgroup goblins-acp nil "View agent chats." :group 'goblins)
(defcustom goblins-acp-initial-turns 10
  "Number of human turns to request at attachment." :type 'natnum)
(defcustom goblins-acp-page-size 20
  "Number of human turns to request per older page." :type 'natnum)
(defcustom goblins-acp-auto-load-history t
  "Request older turns when scrolling near the top." :type 'boolean)
(defcustom goblins-acp-max-loaded-turns nil
  "Target number of human turns to retain.  Never evict visible turns."
  :type '(choice (const nil) natnum))
(defcustom goblins-acp-render-interval 0.05
  "Seconds to batch changes before updating the display." :type 'number)

(defcustom goblins-acp-auto-connect-tramp t
  "Open a TRAMP connection for image previews in a Goblins chat.
Keep it open while attached so the viewer can preview remote images
on the first render.  Set to nil to leave connection setup to file visits."
  :type 'boolean)

(defun goblins-acp--host ()
  "Return the TRAMP prefix of this goblin's files."
  (format "/goblins:%s:"
          (apply #'goblins-pin-host (nth 2 goblins--session-key) goblins--session-key)))

(defun goblins-acp--link-target (url)
  "Return the sandbox path and line in the local link URL as (PATH . LINE)."
  (string-match "\\`\\(?:file://\\)?\\(.*?\\)\\(?:\\(?::\\|#L\\)\\([0-9]+\\)[-:0-9L]*\\)?\\'" url)
  (let ((path (match-string 1 url)) (line (match-string 2 url)))
    (cons (let ((base (file-local-name default-directory))
                (file-name-handler-alist nil))
            (expand-file-name path base))
          (and line (string-to-number line)))))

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
(defvar-local goblins-acp--error nil)

(defvar-local goblins-acp-model-request-function #'goblins-acp--request)
(defvar-local goblins-acp-model-folded-function #'goblins-acp--folded-p)
(defvar-local goblins-acp-model-schedule-function #'goblins-acp--schedule)

(defvar goblins-acp--deferred-renders nil
  "Chats awaiting a render while TRAMP temporarily binds the timer list.")

(defun goblins-acp-model-defer-renders (function &optional rendering)
  "Run FUNCTION and schedule affected chats after TRAMP restores timers.
When RENDERING, this chat already has a render in progress."
  (let ((pending (list (and rendering (current-buffer)))))
    (unwind-protect
        (let ((goblins-acp--deferred-renders pending))
          (funcall function))
      (dolist (buffer (cdr pending))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (funcall goblins-acp-model-schedule-function)))))))

(defun goblins-acp-model-init ()
  "Initialize the current buffer's conversation caches."
  (setq goblins-acp--details (make-hash-table :test #'equal)
        goblins-acp--fetches (make-hash-table :test #'equal)
        goblins-acp--activities (make-hash-table :test #'equal)
        goblins-acp--blocks (make-hash-table :test #'equal)))

(defun goblins-acp-model-events (params)
  "Apply the next batch in order or request a fresh snapshot on a gap."
  (when goblins-acp--seq
    (goblins-acp-read-events params)
    (let ((seq (plist-get params :seq)))
      (cond
       ((= seq (1+ goblins-acp--seq))
        (setq goblins-acp--seq seq)
        (catch 'resync
          (mapc #'goblins-acp--change (plist-get params :changes))))
       ((> seq goblins-acp--seq) (goblins-acp--snapshot))))))

(defun goblins-acp--json (text)
  (json-parse-string text :object-type 'plist :null-object nil :false-object :false))

(defun goblins-acp--report (err)
  (setq goblins-acp--error (goblins--safe (plist-get err :message)))
  (message "Goblins ACP: %s" goblins-acp--error))

(defun goblins-acp--snapshot ()
  (setq goblins-acp--seq nil goblins-acp--paging nil)
  (clrhash goblins-acp--activities)
  (clrhash goblins-acp--details)
  (clrhash goblins-acp--fetches)
  (funcall goblins-acp-model-request-function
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
      (funcall goblins-acp-model-request-function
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

(defun goblins-acp-activity-label (summary)
  "Describe the message count and participants in SUMMARY."
  (let ((count (plist-get summary :count))
        (participants (plist-get summary :participants)))
    (string-join
     (delq nil (list (when count (format "%d message%s" count (if (= count 1) "" "s")))
                     (when (length> participants 0)
                       (mapconcat #'goblins--safe participants ", "))))
     " · ")))

(defun goblins-acp--activity (id token &optional cursor)
  (funcall goblins-acp-model-request-function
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
  (unless goblins-acp--seq (user-error "Wait for a connected viewer"))
  (if-let* ((pending (gethash id goblins-acp--fetches)))
      (setf (goblins-acp--fetch-dirty pending) t)
    (unless (gethash id goblins-acp--details)
      (puthash id 'loading goblins-acp--details))
    (let ((token (make-goblins-acp--fetch)))
      (puthash id token goblins-acp--fetches)
      (goblins-acp--chunk id token nil 0 nil))))

(defun goblins-acp--chunk (id token revision offset parts)
  (funcall goblins-acp-model-request-function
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
          ((and next (gethash id goblins-acp--blocks) (funcall goblins-acp-model-folded-function id))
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
    (funcall goblins-acp-model-request-function "collapse" (list :id id) #'ignore)))

(defun goblins-acp--refresh (id)
  "Fetch the followed block ID again, or stop following it once folded."
  (if (funcall goblins-acp-model-folded-function id) (goblins-acp--collapse id) (goblins-acp--fetch id)))

(defun goblins-acp--forget (turn)
  (let ((id (goblins-acp--id turn)))
    (mapc #'goblins-acp--forget (cdr (gethash id goblins-acp--activities)))
    (goblins-acp--collapse id)
    (mapc (lambda (block) (goblins-acp--collapse (goblins-acp--id block)))
          (plist-get turn :blocks))))

(defun goblins-acp-model-evict (turn-start)
  "Drop the oldest turns above `goblins-acp-max-loaded-turns'.
Call at the prompt.  TURN-START maps a turn ID to its displayed position."
  (when-let* ((limit goblins-acp-max-loaded-turns)
              ((not goblins-acp--paging))
              (windows (get-buffer-window-list nil nil t))
              (seen (apply #'min (mapcar #'window-start windows))))
    (let ((count (cl-count "human" goblins-acp--turns
                           :key (lambda (turn) (plist-get turn :kind)) :test #'equal)))
      (while (and (> count (max 1 limit))
                  (when-let* ((next (cadr goblins-acp--turns))
                              (pos (funcall turn-start (goblins-acp--id next))))
                    (<= pos seen)))
        (let ((turn (pop goblins-acp--turns)))
          (when (equal "human" (plist-get turn :kind)) (cl-decf count))
          (goblins-acp--forget turn)
          (setq goblins-acp--cursor (goblins-acp--id (car goblins-acp--turns))))))))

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
                             ((funcall goblins-acp-model-folded-function key)))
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
  (funcall goblins-acp-model-request-function
   "blocks" (list :id id :before before)
   (lambda (page)
     (when-let* ((turn (goblins-acp--turn id))
                 ((equal before (plist-get turn :before)))
                 ((equal id (goblins-acp--id (goblins-acp-read-turn page)))))
       (setf (plist-get turn :blocks) (append (plist-get page :blocks) (plist-get turn :blocks) nil)
             (plist-get turn :before) (plist-get page :before))))))

(defun goblins-acp--toggle-activity (id)
  "Show or hide the background turns that activity ID summarizes."
  (unless goblins-acp--seq (user-error "Wait for a connected viewer"))
  (if-let* ((group (gethash id goblins-acp--activities)))
      (progn (mapc #'goblins-acp--forget (cdr group)) (goblins-acp--collapse id))
    (goblins-acp--activity id (puthash id (list nil) goblins-acp--activities)))
  (funcall goblins-acp-model-schedule-function))

(provide 'goblins-acp-model)
;;; goblins-acp-model.el ends here
