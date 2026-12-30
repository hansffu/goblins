;;; goblins-acp.el --- Attach to an agent chat -*- lexical-binding: t; -*-

;; Package-Requires: ((emacs "29.1") (shell-maker "0.1") (agent-shell "0.1"))

;;; Commentary:
;; The sandbox owns ACP and all agent operations.  This buffer speaks only
;; the viewer protocol.  Keep the relay separate from shell-maker's process
;; so even inherited comint commands cannot write to the protocol stream.

;;; Code:
(require 'goblins)
(require 'goblins-acp-generated)
(require 'goblins-terminal)
(require 'shell-maker)
(require 'agent-shell-ui)
(require 'agent-shell-markdown)
(require 'button)
(require 'diff-mode)

(declare-function evil-set-initial-state "evil-core" (mode state))
(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))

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
(defvar-local goblins-acp--folds nil)
(defvar-local goblins-acp--timer nil)
(defvar-local goblins-acp--submitting nil)
(defvar-local goblins-acp--prompt nil)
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
  (clrhash goblins-acp--folds)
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

(defun goblins-acp--forget (turn)
  (let ((id (goblins-acp--id turn)))
    (mapc #'goblins-acp--forget (cdr (gethash id goblins-acp--activities)))
    (goblins-acp--collapse id)
    (mapc (lambda (block)
            (remhash (goblins-acp--id block) goblins-acp--folds)
            (goblins-acp--collapse (goblins-acp--id block)))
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
                         (gethash id goblins-acp--folds t)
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
                                                      (plist-get goblins-acp--state :pending)))))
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
       (when (gethash id goblins-acp--details) (goblins-acp--fetch id)))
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
                 (goblins-acp--fetch id)
               (goblins-acp--follow-reply turn)))
            (old (goblins-acp--fetch id))
            (t (goblins-acp--snapshot) (throw 'resync nil))))))
      (_ (goblins-acp--snapshot) (throw 'resync nil)))))

;;; Input lives after shell-maker's process mark.

(defun goblins-acp--input-start ()
  (marker-position (process-mark (get-buffer-process (current-buffer)))))

(defun goblins-acp--draft ()
  (buffer-substring-no-properties (goblins-acp--input-start) (point-max)))

(defun goblins-acp--restore (items)
  (when (length> items 0)
    (goto-char (point-max))
    (unless (string-empty-p (goblins-acp--draft)) (insert "\n\n"))
    (insert (string-join (append items nil) "\n\n"))))

(defun goblins-acp--mutate (method &optional params restore)
  (unless goblins-acp--seq (user-error "Waiting for viewer snapshot"))
  (setq goblins-acp--error nil)
  (goblins-acp--request
   method params
   (lambda (result)
     (goblins-acp-read-accepted result)
     (when restore (goblins-acp--restore (plist-get result :returned))))))

(defun goblins-acp-submit (&optional steer)
  "Submit the draft or activate the control at point.
With STEER, redirect the current turn using queued input and the draft."
  (interactive)
  (cond
   ((and (not steer) (button-at (point))) (push-button))
   ((< (point) (goblins-acp--input-start)) (goblins-acp-toggle))
   (goblins-acp--submitting (user-error "Still waiting for acceptance"))
   ((not goblins-acp--seq) (user-error "Waiting for viewer snapshot"))
   (t
    (let ((draft (goblins-acp--draft)))
      (when (and (string-blank-p draft)
                 (not (and steer (length> (plist-get goblins-acp--state :queue) 0))))
        (user-error "Empty prompt"))
      (setq goblins-acp--error nil)
      (goblins-acp--request
       (if steer "steer" "submit") (list :text draft)
       (lambda (result)
         (setq goblins-acp--submitting nil)
         (goblins-acp-read-accepted result)
         ;; Don't erase text typed after RET, even on a slow connection.
         (when (string-prefix-p draft (goblins-acp--draft))
           (let ((start (goblins-acp--input-start)))
             (delete-region start (+ start (length draft)))
             (unless (eq buffer-undo-list t) (setq buffer-undo-list nil)))))
       (lambda (err)
         (setq goblins-acp--submitting nil)
         (goblins-acp--report err)))
      (setq goblins-acp--submitting t)))))

(defun goblins-acp-steer ()
  "Steer with queued input followed by the draft."
  (interactive)
  (goblins-acp-submit t))

(defun goblins-acp-interrupt ()
  "Interrupt and recover queued input into this buffer."
  (interactive)
  (goblins-acp--mutate "interrupt" nil t))

(defun goblins-acp-continue ()
  "Resume a paused queue."
  (interactive)
  (goblins-acp--mutate "continue"))

(defun goblins-acp--choose (prompt options)
  (unless (length> options 0) (user-error "No choices available"))
  (let ((choices (mapcar (lambda (option)
                           (cons (format "%s (%s)" (goblins--safe (plist-get option :label))
                                         (goblins--safe (goblins-acp--id option)))
                                 option))
                         options)))
    (cdr (assoc (completing-read prompt choices nil t) choices))))

(defun goblins-acp-configure ()
  "Choose a setting and one of its advertised values."
  (interactive)
  (let* ((control (goblins-acp--choose "Setting: " (plist-get goblins-acp--state :controls)))
         (choice (goblins-acp--choose "Value: " (plist-get control :options))))
    (goblins-acp--mutate "configure" (list :id (goblins-acp--id control)
                                          :value (goblins-acp--id choice)))))

(defun goblins-acp--commands ()
  (let ((start (goblins-acp--input-start)))
    (when (and (> (point) start) (eq (char-after start) ?/))
      (list start (point)
            (mapcar (lambda (command) (concat "/" (string-remove-prefix "/" (plist-get command :name))))
                    (plist-get goblins-acp--state :commands))
            :exclusive 'no))))

(defun goblins-acp-find-file (path)
  "Visit an explicitly chosen absolute PATH through this session's TRAMP pin."
  (interactive (list (read-string "Absolute sandbox path: "
                                  (get-text-property (point) 'goblins-acp-path))))
  (unless (and (string-prefix-p "/" path) (not (string-match-p "[[:cntrl:]]" path)))
    (user-error "Expected an absolute sandbox path"))
  (require 'goblins-tramp)
  (let ((host (apply #'goblins-pin-host (nth 2 goblins--session-key) goblins--session-key)))
    (find-file (concat "/goblins:" host ":" path))))

;;; Rendering

(defvar agent-shell-markdown-render-function)
(defvar agent-shell-thought-process-expand-by-default)
(defvar agent-shell-thought-process-icon)

(defun goblins-acp--markdown (text complete)
  "Render TEXT with inert links and no external resource or mode loading."
  (if (and (boundp 'agent-shell-markdown-render-function)
           (null agent-shell-markdown-render-function))
      text
    (with-temp-buffer
      (insert text)
      (let ((agent-shell-markdown-render-functions nil))
        (agent-shell-markdown-replace-markup :render-images nil :highlight-blocks nil
                                             :complete complete))
      ;; Preserve destinations as ordinary text even when the label is styled.
      (goto-char (point-min))
      (while-let ((match (text-property-search-forward 'agent-shell-markdown-url)))
        (let ((url (prop-match-value match)))
          (when (and (string-match-p "\\`https?://" url)
                     (not (equal url (buffer-substring-no-properties
                                      (prop-match-beginning match) (prop-match-end match)))))
            (insert " (" (goblins--safe url) ")"))))
      ;; Copy only presentation, never renderer commands or widgets.
      (let ((pos (point-min)) (clean (buffer-substring-no-properties (point-min) (point-max))))
        (while (< pos (point-max))
          (let ((end (next-property-change pos nil (point-max)))
                (face (get-text-property pos 'face))
                (url (get-text-property pos 'agent-shell-markdown-url)))
            (when face (put-text-property (1- pos) (1- end) 'face face clean))
            (when (and (stringp url) (string-prefix-p "/" url))
              (put-text-property (1- pos) (1- end) 'goblins-acp-path url clean))
            (setq pos end)))
        clean))))

(defun goblins-acp--button (label action)
  (insert-text-button (goblins--safe label) 'follow-link t 'action (lambda (_) (funcall action)))
  (insert " "))

(defun goblins-acp--footer ()
  (let ((state goblins-acp--state))
    (insert (propertize (or (plist-get state :status) "Connecting") 'face 'bold))
    (mapc (lambda (c)
            (insert "  " (goblins--safe (plist-get c :label)) " "
                    (goblins--safe (plist-get c :value))))
          (plist-get state :controls))
    (when-let* ((usage (plist-get state :usage))
                (used (plist-get usage :used))
                (size (plist-get usage :size)))
      (insert (format "  Context %s/%s" (goblins--safe used) (goblins--safe size))))
    (insert "\n")
    (mapc (lambda (sub)
            (unless (member (plist-get sub :status)
                            '("idle" "completed" "failed" "cancelled" "stopped" "unknown"))
              (insert "Subagent  " (goblins--safe (or (plist-get sub :title) (plist-get sub :name)
                                                      (plist-get sub :sessionId)))
                      "  " (goblins--safe (plist-get sub :status)) "\n")
              (when-let* ((description (plist-get sub :description)))
                (insert "  " (goblins--safe description) "\n"))))
          (plist-get state :subagents))
    (dolist (err (list (plist-get state :error) goblins-acp--error))
      (when err (insert (propertize (goblins--safe err) 'face 'error) "\n")))
    (when (equal (plist-get state :status) "paused")
      (goblins-acp--button "Continue" #'goblins-acp-continue)
      (insert "\n"))
    (mapc (lambda (pending)
            (insert (propertize (goblins--safe (plist-get pending :title)) 'face 'warning) "\n")
            (when-let* ((key (plist-get pending :block)))
              (let ((detail (gethash key goblins-acp--details)))
                (goblins-acp--button
                 (if detail "Hide tool" "Inspect tool")
                 (lambda ()
                   (if detail (goblins-acp--collapse key) (goblins-acp--fetch key))
                   (goblins-acp--render)))
                (when (consp detail) (goblins-acp--fragment detail t t))))
            (mapc (lambda (option)
                    (goblins-acp--button
                     (plist-get option :label)
                     (lambda () (goblins-acp--mutate
                                 "answer" (list :id (goblins-acp--id pending)
                                                :option (goblins-acp--id option))))))
                  (plist-get pending :options))
            (insert "\n"))
          (plist-get state :pending))
    (mapc (lambda (queued)
            (let ((params (list :id (goblins-acp--id queued))))
              (goblins-acp--button "Edit" (lambda () (goblins-acp--mutate "remove" params t)))
              (goblins-acp--button "Remove" (lambda () (goblins-acp--mutate "remove" params)))
              (insert (plist-get queued :text) "\n")))
          (plist-get state :queue))))

(defun goblins-acp--literal (value)
  "Show untrusted VALUE as inert text, retaining unknown structured data."
  (if (stringp value) value
    (decode-coding-string (json-serialize value) 'utf-8)))

(defun goblins-acp--section (label text)
  (concat (propertize label 'face 'bold) "\n" text))

(defun goblins-acp--diff-lines (text prefix face)
  (propertize (mapconcat (lambda (line) (concat prefix line))
                         (split-string (string-remove-suffix "\n" text) "\n") "\n")
              'face face))

(defun goblins-acp--tool-content (item)
  (pcase (and (listp item) (plist-get item :type))
    ("diff"
     (let ((old (plist-get item :oldText))
           (new (plist-get item :newText)))
       (if (and (or (null old) (stringp old)) (stringp new))
           (goblins-acp--section
            (concat "Diff  " (goblins--safe (plist-get item :path)))
            (concat (when old
                      (concat (goblins-acp--diff-lines old "- " 'diff-removed) "\n"))
                    (goblins-acp--diff-lines new "+ " 'diff-added)))
         (goblins-acp--literal item))))
    ("content"
     (let ((content (plist-get item :content)))
       (or (and (listp content) (stringp (plist-get content :text)) (plist-get content :text))
           (goblins-acp--literal item))))
    (_ (goblins-acp--literal item))))

(defun goblins-acp--tool-body (text detail)
  "Show command, arguments and output once, including any file changes."
  (let* ((input (plist-get detail :rawInput))
         (command (and (listp input) (plist-get input :command)))
         (output (plist-get detail :rawOutput))
         (content (plist-get detail :content))
         (parts (when (vectorp content) (mapcar #'goblins-acp--tool-content content)))
         (raw (when output (goblins-acp--literal output)))
         (sections nil))
    (when command
      (push (goblins-acp--section
             "Command" (if (and (vectorp command) (cl-every #'stringp command))
                           (mapconcat #'shell-quote-argument command " ")
                         (goblins-acp--literal command)))
            sections)
      (setq input (copy-sequence input))
      (cl-remf input :command))
    (when input (push (goblins-acp--section "Input" (goblins-acp--literal input)) sections))
    (when (and raw (not (member raw parts))) (push raw parts))
    (when (and (not (string-empty-p text)) (not (member text parts))) (push text parts))
    (when parts (push (goblins-acp--section "Output" (string-join parts "\n\n")) sections))
    (unless (or (plist-get detail :rawInput) output (vectorp content))
      (push (goblins-acp--literal detail) sections))
    (string-join (nreverse sections) "\n\n")))

(defun goblins-acp--block-body (kind text detail complete)
  (cond
   ((and (equal kind "tool") (consp detail))
    (goblins-acp--tool-body text detail))
   ((and (equal kind "plan") (consp detail) (vectorp (plist-get detail :entries)))
    (mapconcat (lambda (entry)
                 (if (and (listp entry) (stringp (plist-get entry :content)))
                     (format "• [%s] %s" (goblins--safe (plist-get entry :status))
                             (plist-get entry :content))
                   (goblins-acp--literal entry)))
               (plist-get detail :entries) "\n"))
   ((and (equal kind "subagent") (consp detail) (plist-get detail :sessionId))
    (goblins-acp--markdown text complete))
   (t
    (concat (if (member kind '("assistant" "thought" "plan" "subagent"))
                (goblins-acp--markdown text complete) text)
            (when detail (concat "\n" (goblins-acp--literal detail)))))))

(defun goblins-acp--fragment (block expanded complete)
  (let* ((kind (plist-get block :kind))
         (label (or (plist-get block :title)
                    (pcase kind
                      ("user" "You")
                      ("thought" (concat (or (bound-and-true-p agent-shell-thought-process-icon)
                                             "✶") " Thought"))
                      (_ (capitalize kind)))))
         (body (plist-get block :text))
         (detail (plist-get block :detail))
         (model (agent-shell-ui-make-fragment-model
                 :block-id (goblins-acp--id block)
                 :label-left (propertize (goblins--safe label) 'face 'bold)
                 :label-right (when-let* ((status (plist-get block :status))) (goblins--safe status))
                 :body (goblins-acp--block-body kind body detail complete))))
    (insert (with-temp-buffer
              (agent-shell-ui-update-fragment model :expanded expanded :navigation 'always)
              (remove-list-of-text-properties (point-min) (point-max)
                                              '(keymap cursor-sensor-functions help-echo))
              (goto-char (point-min))
              (skip-chars-forward "\n")
              (buffer-substring (point) (point-max))))))

(defun goblins-acp--lazy-p (block)
  (or (equal (plist-get block :kind) "tool") (eq (plist-get block :truncated) t)))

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

(defun goblins-acp--rows (turn)
  (let ((before (plist-get turn :before))
        (id (goblins-acp--id turn))
        (rows (goblins-acp--content-rows turn)))
    (if before (cons (list (cons 'older id) id 'older before nil) rows) rows)))

(defun goblins-acp--content-rows (turn)
  (let* ((id (goblins-acp--id turn))
         (summary (plist-get turn :summary))
         (group (gethash id goblins-acp--activities)))
    (if summary
        (cons (list id id 'activity summary (and group t) (car group))
              (mapcan #'goblins-acp--rows (cdr group)))
      (mapcar
       (lambda (block)
         (let* ((key (goblins-acp--id block))
                (detail (gethash key goblins-acp--details))
                (expanded
                 (pcase (plist-get block :kind)
                   ("tool" (and detail t))
                   ("thought" (gethash key goblins-acp--folds
                                       (bound-and-true-p agent-shell-thought-process-expand-by-default)))
                   (_ (gethash key goblins-acp--folds t)))))
           (list key id 'block block expanded detail
                 (not (eq (plist-get turn :active) t)))))
       (plist-get turn :blocks)))))

(defun goblins-acp--insert-row (row)
  (cl-destructuring-bind (id _turn type model expanded &optional extra complete) row
    (pcase type
      ('footer (goblins-acp--footer))
      ('older
       (goblins-acp--button "Earlier blocks in this turn"
                            (lambda () (goblins-acp--older-blocks (cdr id) model)))
       (insert "\n"))
      ('block
       (goblins-acp--fragment (if (consp extra) extra model) expanded complete)
       (when (and expanded (not (consp extra)) (eq t (plist-get model :truncated)))
         (if extra
             (insert "Loading…")
           (goblins-acp--button "Load full text" (lambda ()
                                                   (goblins-acp--fetch id)
                                                   (goblins-acp--render))))
         (insert "\n")))
      ('activity
       (goblins-acp--button
        (format "%s Activity%s  %s" (if expanded "▼" "▶")
                (if-let* ((n (plist-get model :count))) (format " (%d messages)" n) "")
                (string-join (append (plist-get model :participants) nil) ", "))
        (lambda () (goblins-acp--toggle-activity id)))
       (when extra
         (goblins-acp--button "Older activity"
                              (lambda () (goblins-acp--activity
                                          id (gethash id goblins-acp--activities) extra))))
       (insert "\n" (goblins-acp--markdown (plist-get model :assessment) t) "\n\n")))))

(defun goblins-acp--toggle-activity (id)
  (if-let* ((group (gethash id goblins-acp--activities)))
      (progn (mapc #'goblins-acp--forget (cdr group)) (goblins-acp--collapse id))
    (goblins-acp--activity id (puthash id (list nil) goblins-acp--activities)))
  (goblins-acp--render))

(defun goblins-acp-toggle ()
  "Expand or collapse the block at point, or complete a slash command."
  (interactive)
  (pcase (get-text-property (point) 'goblins-acp-row)
    (`(,id ,_ activity . ,_) (goblins-acp--toggle-activity id))
    (`(,id ,_ block ,block ,expanded . ,_)
     (puthash id (not expanded) goblins-acp--folds)
     (when (goblins-acp--lazy-p block)
       (if expanded (goblins-acp--collapse id) (goblins-acp--fetch id)))
     (goblins-acp--render))
    (_ (completion-at-point))))

(defun goblins-acp--evict ()
  ;; Drop only an older prefix.  Newly prepended history gets at least one
  ;; display cycle, and remains available until the reader scrolls past it.
  (when (and goblins-acp--seq goblins-acp-max-loaded-turns (not goblins-acp--paging))
    (let ((count (cl-count "human" goblins-acp--turns
                           :key (lambda (turn) (plist-get turn :kind)) :test #'equal))
          (before (apply #'min (point) (mapcar #'window-start (get-buffer-window-list nil nil t)))))
      (save-excursion
        (goto-char (point-min))
        (while (and (> count (max 1 goblins-acp-max-loaded-turns))
                    (cdr goblins-acp--turns)
                    (equal (goblins-acp--id (car goblins-acp--turns))
                           (get-text-property (point) 'goblins-acp-turn))
                    (<= (next-single-property-change (point) 'goblins-acp-turn nil (point-max))
                        before))
          (goto-char (next-single-property-change (point) 'goblins-acp-turn nil (point-max)))
          (let ((turn (pop goblins-acp--turns)))
            (when (equal "human" (plist-get turn :kind)) (cl-decf count))
            (goblins-acp--forget turn)
            (setq goblins-acp--cursor (goblins-acp--id (car goblins-acp--turns)))))))))

(defun goblins-acp--render ()
  "Reconcile rows in transcript order, skipping unchanged fragments."
  (let ((start (goblins-acp--input-start)))
    (goblins-acp--evict)
    (goblins-acp--reconcile)
    ;; Undo positions are absolute.  As in agent-shell, keep the draft as
    ;; one undoable insertion when streamed output moved the prompt.
    (unless (or (= start (goblins-acp--input-start)) (eq buffer-undo-list t))
      (setq buffer-undo-list
            (when (< (goblins-acp--input-start) (point-max))
              (list (cons (goblins-acp--input-start) (point-max))))))))

(defun goblins-acp--reconcile ()
  (let* ((inhibit-read-only t)
         (buffer-undo-list t)
         (windows (cl-loop for w in (get-buffer-window-list nil nil t)
                           when (< (window-start w) goblins-acp--prompt)
                           collect (cons w (copy-marker (window-start w) t))))
         (saved (copy-marker (point) t))
         (rows (append (mapcan #'goblins-acp--rows goblins-acp--turns)
                       (list (list 'footer nil 'footer goblins-acp--state goblins-acp--error
                                   (mapcar (lambda (p) (gethash (plist-get p :block) goblins-acp--details))
                                           (plist-get goblins-acp--state :pending))))))
         (keys (make-hash-table :test #'equal)))
    (dolist (row rows) (puthash (car row) t keys))
    (goto-char (point-min))
    (dolist (row rows)
      (while (and (< (point) goblins-acp--prompt)
                  (not (gethash (car (get-text-property (point) 'goblins-acp-row)) keys)))
        (delete-region (point) (next-single-property-change (point) 'goblins-acp-row nil
                                                            goblins-acp--prompt)))
      (let* ((old (get-text-property (point) 'goblins-acp-row))
             (end (next-single-property-change (point) 'goblins-acp-row nil goblins-acp--prompt))
             (start (point)))
        (if (equal old row)
            (goto-char end)
          (let* ((replace (equal (car old) (car row)))
                 (offsets (when replace
                            (cl-loop for marker in (cons saved (mapcar #'cdr windows))
                                     when (and (<= start marker) (< marker end))
                                     collect (cons marker (- marker start))))))
            (when replace (delete-region start end))
            (goblins-acp--insert-row row)
            (add-text-properties start (point)
                                 (list 'goblins-acp-row row 'goblins-acp-turn (nth 1 row)
                                       'read-only t 'rear-nonsticky t 'field 'output))
            (dolist (anchor offsets)
              (set-marker (car anchor) (min (+ start (cdr anchor)) (1- (point)))))))))
    (delete-region (point) goblins-acp--prompt)
    (goto-char saved)
    (dolist (entry windows)
      (unless (= (window-start (car entry)) (cdr entry))
        (set-window-start (car entry) (cdr entry) t)))))

(defun goblins-acp--schedule ()
  (unless goblins-acp--timer
    (setq goblins-acp--timer
          (run-at-time
           goblins-acp-render-interval nil
           (lambda (buffer)
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (setq goblins-acp--timer nil)
                 (goblins-acp--render))))
           (current-buffer)))))

(defun goblins-acp--scroll (_window start)
  (when (and goblins-acp--seq (process-live-p goblins--bridge))
    (cond
     ((and goblins-acp-auto-load-history goblins-acp--cursor
           (save-excursion (goto-char start) (forward-line -3) (bobp)))
      (goblins-acp-load-history))
     (goblins-acp-max-loaded-turns (goblins-acp--schedule)))))

(defvar-keymap goblins-acp-mode-map
  :parent comint-mode-map
  ;; The shell-maker process anchors the prompt for the viewer's lifetime.
  "<remap> <comint-delchar-or-maybe-eof>" #'delete-char
  "<remap> <comint-send-eof>" #'ignore
  "<remap> <comint-quit-subjob>" #'ignore
  "<remap> <comint-kill-subjob>" #'ignore
  "<remap> <comint-stop-subjob>" #'ignore
  "C-c g" (let ((commands (copy-keymap goblins-goblin-mode-command-map)))
            (keymap-unset commands "v")
            commands)
  "RET" #'goblins-acp-submit
  "<return>" #'goblins-acp-submit
  "S-<return>" #'goblins-acp-steer
  "C-c C-c" #'goblins-acp-interrupt
  "C-c C-l" #'goblins-acp-load-history
  "C-c C-r" #'goblins-acp-continue
  "C-c C-s" #'goblins-acp-configure
  "C-c C-f" #'goblins-acp-find-file
  "TAB" #'goblins-acp-toggle
  "M-n" #'agent-shell-ui-forward-block
  "M-p" #'agent-shell-ui-backward-block)

(with-eval-after-load 'evil
  (evil-set-initial-state 'goblins-acp-mode 'insert)
  (evil-define-key* '(normal insert) goblins-acp-mode-map
    (kbd "RET") #'goblins-acp-submit
    (kbd "<return>") #'goblins-acp-submit
    (kbd "S-<return>") #'goblins-acp-steer
    (kbd "TAB") #'goblins-acp-toggle
    (kbd "C-c C-c") #'goblins-acp-interrupt))

(defun goblins-acp--close ()
  (when goblins-acp--timer (cancel-timer goblins-acp--timer))
  (when (process-live-p goblins--bridge)
    (set-process-sentinel goblins--bridge #'ignore)
    (delete-process goblins--bridge))
  (when (buffer-live-p goblins-acp--stderr) (kill-buffer goblins-acp--stderr))
  (when goblins--session-key (goblins--forget-terminal)))

(put 'goblins-acp-mode 'derived-mode-parent 'comint-mode)
(defun goblins-acp-mode ()
  "Start a shell-maker prompt for a Goblins viewer in an empty buffer."
  (interactive)
  (unless (and (zerop (buffer-size)) (not (get-buffer-process (current-buffer))))
    (user-error "The viewer needs an empty buffer"))
  ;; shell-maker defines its own derived mode and initializes comint.  Keep
  ;; its command remappings private and use our own submission protocol.
  (let ((kill-buffer-query-functions kill-buffer-query-functions)
        (shell-maker-mode-map (copy-keymap shell-maker-mode-map)))
    (shell-maker-start-v2
     :config (make-shell-maker-config :name "Goblins-ACP" :prompt "You> ")
     :buffer-name (buffer-name) :no-focus t :alias-commands nil))
  (setq major-mode 'goblins-acp-mode mode-name "Goblins ACP")
  (use-local-map goblins-acp-mode-map)
  (setq goblins-acp--prompt (copy-marker (point-min) t)
        goblins-acp--requests (make-hash-table :test #'eql)
        goblins-acp--details (make-hash-table :test #'equal)
        goblins-acp--fetches (make-hash-table :test #'equal)
        goblins-acp--activities (make-hash-table :test #'equal)
        goblins-acp--folds (make-hash-table :test #'equal))
  (setq-local completion-at-point-functions '(goblins-acp--commands))
  (add-hook 'window-scroll-functions #'goblins-acp--scroll nil t)
  (add-hook 'kill-buffer-hook #'goblins-acp--close nil t)
  (add-hook 'change-major-mode-hook #'goblins-acp--close nil t)
  (run-mode-hooks 'goblins-acp-mode-hook))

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
    (when (and loss goblins-acp--submitting)
      (setq goblins-acp--error
            (concat goblins-acp--error
                    ". Submission outcome unknown. Reattach and check the chat and queue before resending.")))
    (goblins--forget-terminal)
    (goblins-acp--schedule)
    (when (and (not loss) (get-buffer-process (current-buffer)))
      (delete-region (goblins-acp--input-start) (point-max))
      (setq buffer-undo-list nil))
    ;; On loss, only a confirmed kill can close an empty viewer.  Never
    ;; let a successful relay exit look like a deliberate detach here.
    (when (or (not loss)
              (and (not goblins-acp--submitting)
                   (get-buffer-process (current-buffer))
                   (string-empty-p (goblins-acp--draft))))
      (goblins--terminal-exited (current-buffer) (if loss "lost\n" event)))))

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

(defun goblins-acp-open (session name cwd &optional display hidden)
  "Attach to SESSION named NAME at CWD using DISPLAY unless HIDDEN."
  (let* ((key (list goblins--directory goblins--instance session))
         (command (append (list goblins-executable) (goblins--daemon-arguments (car key))
                          (list "attach" session "--instance" (nth 1 key))))
         (buffer (generate-new-buffer (format "*Goblin: %s*" name))))
    (condition-case err
        (progn
          (with-current-buffer buffer
            (setq default-directory (expand-file-name "~/"))
            (goblins-acp-mode)
            (setq-local goblins--session-key key goblins--directory (car key))
            (goblins-acp--connect command)
            (setq default-directory cwd))
          (puthash key buffer goblins--terminal-buffers)
          (unless hidden
            (funcall (or display #'goblins--display-new-agent) buffer)
            (goblins--note-selected (cons (car key) session)))
          (goblins--render-status-buffers)
          buffer)
      (error (kill-buffer buffer) (signal (car err) (cdr err))))))

(provide 'goblins-acp)
;;; goblins-acp.el ends here
