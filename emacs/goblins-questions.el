;;; goblins-questions.el --- Host conversations -*- lexical-binding: t; -*-

;;; Commentary:
;; Load host conversations from the subscribed daemon's thread and message lists.
;; A discussion message is never a decision.

;;; Code:

(require 'goblins-chat)
(declare-function goblins--sidebar-ensure-source "goblins-workspace" ())
(declare-function goblins--sidebar-messages-goblin "goblins-workspace" ())
(declare-function goblins--sidebar-render-for "goblins-workspace" (source))

(defvar-local goblins--questions nil "Host threads newest first in this status buffer.")
(defvar-local goblins--questions-instance nil)
(defvar-local goblins--questions-loaded nil)
(defvar-local goblins--questions-fetching nil)
(defconst goblins--questions-list "*Goblins Inbox*")
(defconst goblins--question-reader "*Goblins Conversation*")

(defun goblins--find-thread (id)
  (cl-find id goblins--questions :key (lambda (r) (plist-get r :id)) :test #'equal))

(defun goblins--unread-p (m)
  (and (equal "host" (plist-get m :recipient)) (not (plist-get m :read_at))))

(defun goblins--thread-unread-p (q)
  (if (numberp (plist-get q :unread)) (> (plist-get q :unread) 0)
    (cl-some #'goblins--unread-p (plist-get q :messages))))

(defun goblins--questions-changed ()
  (when (fboundp 'goblins--sidebar-render-for)
    (goblins--sidebar-render-for (current-buffer)))
  (let ((source (current-buffer)))
    (dolist (buffer (goblins--inboxes source))
      (with-current-buffer buffer (goblins--questions-render)))
    (when-let* ((buffer (get-buffer goblins--question-reader)))
      (with-current-buffer buffer
        (when (eq source goblins--view-source)
          (when-let* ((shown goblins--question) (id (plist-get shown :id)))
            (if-let* ((q (with-current-buffer source (goblins--find-thread id))))
                ;; A conversation started here can get a new record.
                (unless (eq q shown)
                  (unless (eq (plist-get q :messages) (plist-get shown :messages))
                    (setf (plist-get q :rebuild) t))
                  (setq goblins--question q))
              (setf (plist-get goblins--question :messages) nil)))
          (if (derived-mode-p 'goblins-question-draft-mode)
              (force-mode-line-update)
            (goblins--question-render)))))))

(defun goblins--inboxes (source)
  "The inboxes that show SOURCE's conversations."
  (cl-remove-if-not (lambda (buffer)
                      (and (eq (buffer-local-value 'major-mode buffer) 'goblins-questions-mode)
                           (eq (buffer-local-value 'goblins--view-source buffer) source)))
                    (buffer-list)))

(defun goblins--questions-selection ()
  (when-let* ((reader (get-buffer goblins--question-reader))
              ((get-buffer-window reader t))
              ((eq (current-buffer) (buffer-local-value 'goblins--view-source reader))))
    (plist-get (buffer-local-value 'goblins--question reader) :id)))

(defun goblins--questions-pages (connection method params key done)
  "Read pages into a private list.  Publish only the complete result."
  (let ((source (current-buffer)) rows)
    (cl-labels
        ((page (after)
           (goblins--rpc-async
            connection method (append params (list :after after)) :timeout 10
            :success-fn
            (lambda (result)
              (when (and (buffer-live-p source)
                         (eq connection (buffer-local-value 'goblins--connection source)))
                (with-current-buffer source
                  (if (seq-empty-p (plist-get result key))
                      (funcall done rows)
                    (dolist (row (append (plist-get result key) nil)) (push row rows))
                    (page (plist-get result :cursor))))))
            :error-fn (lambda (err)
                        (if (and (eq method 'messages.list) (eql -32004 (plist-get err :code))
                                 (buffer-live-p source)
                                 (eq connection (buffer-local-value 'goblins--connection source)))
                            (with-current-buffer source (funcall done nil))
                          (goblins--messaging-read-failed source connection)))
            :timeout-fn (lambda () (goblins--messaging-read-failed source connection)))))
      (page 0))))

(defun goblins--question-update-transcript (q messages)
  "Keep row and receipt markers for messages retained in Q."
  (let ((old (make-hash-table :test #'equal)))
    (dolist (m (plist-get q :messages)) (puthash (plist-get m :id) m old))
    (setf (plist-get q :messages)
          (mapcar (lambda (m)
                    (let* ((id (plist-get m :id)) (record (gethash id old)))
                      (if record
                          (progn
                            (remhash id old)
                            (setf (plist-get record :read_at) (plist-get m :read_at))
                            record)
                        ;; Initialize mutable fields so all views share one plist.
                        (append (list :read-key nil :read-pending nil)
                                (plist-put m :read_at (plist-get m :read_at))))))
                  messages))
    (when (> (hash-table-count old) 0) (setf (plist-get q :rebuild) t))))

(defun goblins--questions-apply (threads selected messages)
  (let ((previous (make-hash-table :test #'equal)))
    (dolist (q goblins--questions) (puthash (plist-get q :id) q previous))
    (setq goblins--questions
          (mapcar
           (lambda (thread)
             (let* ((id (plist-get thread :id))
                    (q (or (gethash id previous) (list :id id :rebuild nil :messages nil)))
                    (sender (plist-get thread :session))
                    (session (goblins--snapshot-session goblins--snapshot sender)))
               (setf (plist-get q :sender) sender
                     (plist-get q :name) (or (plist-get session :agent_name) sender)
                     (plist-get q :raid) (plist-get (plist-get session :raid) :name)
                     (plist-get q :subject) (plist-get thread :subject)
                     (plist-get q :status) (plist-get thread :status)
                     (plist-get q :created) (plist-get thread :created_at)
                     (plist-get q :unread) (plist-get thread :unread))
               (goblins--question-update-transcript q (and (equal selected id) messages))
               q))
           threads)))
  (goblins--questions-changed))

(defun goblins--questions-fetch ()
  "Refresh visible conversation data from a single observed revision."
  (when (and goblins--connection goblins--subscription goblins--instance)
    (unless (equal goblins--questions-instance goblins--instance)
      (setq goblins--questions nil goblins--questions-instance goblins--instance
            goblins--questions-loaded nil))
    (let* ((connection goblins--connection)
           (selected (goblins--questions-selection))
           (target (list connection (goblins--messaging-revision) selected)))
      (unless (or (eq connection goblins--questions-fetching)
                  (equal target goblins--questions-loaded))
        (setq goblins--questions-fetching connection)
        (goblins--questions-pages
         connection 'threads.list nil :threads
         (lambda (threads)
           (let ((finish (lambda (messages)
                           (setq goblins--questions-loaded target goblins--questions-fetching nil)
                           (goblins--questions-apply threads selected messages)
                           (goblins--questions-watch))))
             (if (and selected (cl-find selected threads :test #'equal
                                         :key (lambda (thread) (plist-get thread :id))))
                 (goblins--questions-pages connection 'messages.list (list :conversation selected)
                                           :messages finish)
               (funcall finish nil)))))))))

(defun goblins--questions-watch ()
  (when (or (get-buffer-window goblins--sidebar-buffer-name t)
            (goblins--questions-selection)
            (cl-some (lambda (inbox) (get-buffer-window inbox t))
                     (goblins--inboxes (current-buffer))))
    (goblins--questions-fetch)))

(defun goblins--messaging-windows-changed (&rest _)
  (dolist (source (goblins--connected-sources))
    (with-current-buffer source (goblins--questions-watch)))
  (dolist (list (goblins--messages-lists))
    (with-current-buffer list (goblins--messages-refresh))))

(add-hook 'window-state-change-functions #'goblins--messaging-windows-changed)
(add-hook 'goblins-snapshot-hook #'goblins--questions-watch)

(defun goblins--questions-for (source &optional sender archive)
  "Return SOURCE's host threads, blocking first, oldest first within a group."
  (when (buffer-live-p source)
    (with-current-buffer source
      (when (and goblins--questions (equal goblins--questions-instance goblins--instance))
        (let ((live (mapcar (lambda (s) (plist-get s :id))
                            (goblins--running-sessions goblins--snapshot)))
              blocked open)
          (dolist (q goblins--questions)
            (let ((pending (or (goblins--thread-unread-p q)
                               (and (not (equal (plist-get q :status) "resolved"))
                                    (member (plist-get q :sender) live)))))
              (when (and (or (not sender) (equal sender (plist-get q :sender)))
                         (if archive (not pending) pending))
                (if (equal (plist-get q :status) "blocking") (push q blocked) (push q open)))))
          (append blocked open))))))

(defun goblins--question-status (q)
  (pcase (plist-get q :status)
    ("resolved" (propertize "Resolved" 'face 'success))
    ("blocking" (propertize "Blocking" 'face 'error))
    (_ (propertize "Open" 'face 'warning))))

(defvar-local goblins--question-sender nil)
(defvar-local goblins--questions-archive nil)
(defvar-local goblins--question nil)
(defvar-local goblins--question-rows nil "Message starts and records, newest first.")
(defvar-local goblins--question-receipts nil "Unread records and their receipt positions.")
(defvar-local goblins--question-draft-head nil)
(defvar-local goblins--question-start nil)
(defvar-local goblins--question-attempt nil)
(defvar-local goblins--question-parent nil)

(defun goblins--questions-render ()
  (let* ((inhibit-read-only t)
         (selected (get-text-property (line-beginning-position) 'question))
         (rows (goblins--questions-for goblins--view-source goblins--question-sender
                                       goblins--questions-archive)))
    (erase-buffer)
    (setq header-line-format
          (format " %-10s %-15s %-15s %-6s Subject     [a] %s   [w] All goblins"
                  "Status" "Raid" "Goblin" "Age" (if goblins--questions-archive "Pending" "Archive")))
    (dolist (q rows)
      (let ((start (point)))
        (insert (format " %-10s %-15s %-15s %5dm %s\n"
                        (goblins--question-status q)
                        (truncate-string-to-width (goblins--safe (plist-get q :raid)) 15)
                        (truncate-string-to-width (goblins--safe (plist-get q :name)) 15)
                        (max 0 (floor (- (float-time) (/ (plist-get q :created) 1000.0)) 60))
                        (concat (if (goblins--thread-unread-p q) "● " "  ")
                                (goblins--safe (plist-get q :subject)))))
        (put-text-property start (point) 'question q)))
    (when (bobp) (insert " No conversations"))
    (goto-char (or (and selected (text-property-any (point-min) (point-max) 'question selected))
                   (point-min)))))

(defun goblins--questions-show (source &optional sender)
  (with-current-buffer source
    (goblins--questions-watch)
    (goblins--questions-fetch))
  (goblins--display-right (goblins--inbox-buffer source sender nil t)))

(defun goblins--inbox-buffer (source &optional sender name reset)
  "Return the inbox NAME of SOURCE's server, for goblin SENDER or all goblins.
RESET, or another goblin or server than before, drops its filters."
  (let ((buffer (get-buffer-create (or name goblins--questions-list))))
    (with-current-buffer buffer
      (when (or reset (not (derived-mode-p 'goblins-questions-mode))
                (not (eq goblins--view-source source))
                (not (equal goblins--view-session sender)))
        (goblins-questions-mode)
        (setq goblins--view-source source goblins--view-session sender
              goblins--question-sender sender
              goblins--view-render #'goblins--questions-render))
      (goblins--questions-render))
    buffer))

;;;###autoload
(defun goblins-inbox-buffer (&optional goblin name)
  "The buffer with your conversations with GOBLIN, or with all goblins, not shown.
Nil for an external agent, which has none.  Without GOBLIN it covers the
workspace's server.  GOBLIN is what `goblins-workspace-buffer-alist' passes.
With NAME it is a buffer of that name, so that you can keep several; by
default it is the one \\[goblins-inbox] uses."
  (when-let* ((source (if goblin (goblins--goblin-source goblin) (goblins--workspace-source))))
    (goblins--inbox-buffer source (goblins-goblin-id goblin) name)))

;;;###autoload
(defun goblins-questions ()
  "Show open host conversations across raids on the current daemon."
  (interactive)
  (goblins--questions-show (goblins--default-source)))

;;;###autoload
(defun goblins-inbox ()
  "Open the user inbox for this daemon."
  (interactive)
  (goblins-questions))

;;;###autoload
(defun goblins-send-message (source session text)
  "Send TEXT to SESSION on SOURCE without visiting its terminal."
  (interactive
   (let* ((sidebar (derived-mode-p 'goblins-sidebar-mode))
          (source (if sidebar (goblins--sidebar-ensure-source) (goblins--default-source)))
          (target (if sidebar (goblins--sidebar-messages-goblin)
                    (cdr (goblins--read-goblin "Message goblin: " source)))))
     (list source target (read-string "Message: "))))
  (when (string-blank-p text) (user-error "Write a message first"))
  (let ((sent (goblins--host-call source 'messages.send
                                  (list :kind "host" :type "text" :key (goblins--launch-key)
                                        :to session :body text))))
    (with-current-buffer source (goblins--questions-fetch))
    (message "Queued for %s" (goblins--safe (plist-get sent :recipient_name)))
    sent))

;;;###autoload
(defun goblins-compose-message (source session)
  "Draft the first message of a new conversation with SESSION on SOURCE.
The conversation starts when it is sent; cancelling leaves nothing."
  (interactive
   (if (derived-mode-p 'goblins-sidebar-mode)
       (list (goblins--sidebar-ensure-source) (goblins--sidebar-messages-goblin))
     (let ((source (goblins--default-source)))
       (list source (cdr (goblins--read-goblin "Message goblin: " source))))))
  (let ((record (goblins--snapshot-session (buffer-local-value 'goblins--snapshot source) session)))
    (goblins--question-open
     source (list :id nil :sender session :rebuild nil :messages nil :status "open"
                  :name (or (plist-get record :agent_name) session)
                  :raid (plist-get (plist-get record :raid) :name)))
    (goblins-question-compose)))

(defun goblins--question-mark-read (messages &optional reopen)
  "Acknowledge displayed MESSAGES.  REOPEN allows retrying an uncertain receipt."
  (let ((source goblins--view-source))
    (when (and (buffer-live-p source) (buffer-local-value 'goblins--connection source))
      (dolist (m messages)
        (when (and (goblins--unread-p m)
                   (or (not (plist-get m :read-pending))
                       (and reopen (eq (plist-get m :read-pending) 'uncertain))))
          ;; Reuse the receipt key if the user reopens an uncertain read.
          (let* ((record m)
                 (failed (lambda (uncertain)
                           (setf (plist-get record :read-pending) (and uncertain 'uncertain))
                           (message "Could not mark message read"))))
            (unless (plist-get record :read-key)
              (setf (plist-get record :read-key) (goblins--launch-key)))
            (setf (plist-get record :read-pending) t)
            (goblins--rpc-async
             (buffer-local-value 'goblins--connection source) 'messages.read
             (list :key (plist-get record :read-key) :message (plist-get record :id))
             :timeout 10 :success-fn #'ignore
             :error-fn (lambda (err) (funcall failed (equal (plist-get err :code) -1)))
             :timeout-fn (lambda () (funcall failed t)))))))))

(defun goblins-question-set-status (status)
  "Change the current thread's STATUS without sending a message."
  (interactive (list (completing-read "Thread status: " '("open" "blocking" "resolved") nil t)))
  (let ((source goblins--view-source))
    (goblins--host-call source 'threads.set-status
                        (list :key (goblins--launch-key) :conversation (plist-get goblins--question :id)
                              :status status))
    (with-current-buffer source (goblins--questions-fetch))))

(defun goblins--chat-insert-message (m)
  "Append M and remember its position for navigation and replies."
  (push (cons (point) m) goblins--question-rows)
  (let ((question (plist-get m :question)) (mine (equal (plist-get m :sender) "host")))
    (insert (propertize (if mine "You" (goblins--safe (plist-get goblins--question :name)))
                        'face (if mine 'font-lock-type-face 'font-lock-function-name-face))
            (propertize (concat "   " (goblins--messages-time (plist-get m :created_at) t))
                        'face 'shadow))
    (unless (plist-get m :read_at)
      (push (cons m (point)) goblins--question-receipts))
    (insert (propertize (if (plist-get m :read_at) "  Read" "      ") 'face 'shadow))
    (when (equal (plist-get m :delivery) "direct")
      (insert (propertize "  Direct" 'face 'shadow 'help-echo "Sent to the agent's own chat")))
    (insert "\n")
    (let ((begin (point)))
      (insert (goblins--chat-text (plist-get m :body)))
      (when question (add-face-text-property begin (point) 'bold t)))
    (insert "\n\n")
    (when question
      (insert (goblins--chat-text (plist-get question :context)) "\n\n")
      (when-let* ((rec (plist-get question :recommendation)) ((stringp rec)))
        (insert (propertize "Recommendation\n" 'face 'success)
                (goblins--chat-text rec) "\n\n"))
      (cl-loop for option across (vconcat (plist-get question :options)) do
               (let ((start (point)))
                 (insert "  • " (goblins--chat-text option) "\n")
                 (add-text-properties start (point)
                                      (list 'goblins-answer option 'mouse-face 'highlight
                                            'help-echo "RET to edit this answer"))))
      (insert "\n"))))

(defun goblins--question-render (&optional reset)
  "Append new messages without moving marks.  RESET rebuilds the full chat."
  (let* ((q goblins--question)
         (inhibit-read-only t)
         (deactivate-mark nil)
         (opening reset)
         (win (get-buffer-window (current-buffer) t))
         (pos (if win (window-point win) (point)))
         (follow (or reset (and (not mark-active) (= pos (point-max)))))
         (top (and win (window-start win))))
    (when (or (plist-get q :rebuild)
              (and goblins--question-rows (null (plist-get q :messages))))
      (setf (plist-get q :rebuild) nil)
      (setq reset t goblins--chat-cache nil))
    (when reset
      (erase-buffer)
      (setq goblins--question-rows nil goblins--question-receipts nil))
    (setq header-line-format
          (list " " (goblins--safe (plist-get q :name))
                (when (plist-get q :raid) (concat " / " (goblins--safe (plist-get q :raid))))
                "    " (goblins--question-status q)
                "    RET Reply here   r Reply to latest"))
    ;; Only read receipts can change in an already displayed message.
    (setq goblins--question-receipts
          (cl-delete-if
           (lambda (entry)
             (when (plist-get (car entry) :read_at)
               (goto-char (cdr entry))
               (delete-char 6)
               (insert (propertize "  Read" 'face 'shadow))
               t))
           goblins--question-receipts))
    (goto-char (point-max))
    (let ((new nil))
      (cl-loop for m in (plist-get q :messages)
               until (eq m (cdar goblins--question-rows)) do (push m new))
      (dolist (m new) (goblins--chat-insert-message m))
      ;; Opening the reader marks the full transcript after display.
      (when (and new (not opening) follow (eq win (selected-window)))
        (goblins--question-mark-read new)))
    (goto-char (if follow (point-max) pos))
    (when win
      (set-window-point win (point))
      (unless follow (set-window-start win top t)))))

(defun goblins--question-row ()
  "Return the message at point, including its preceding header."
  (cl-find-if (lambda (row) (<= (car row) (point))) goblins--question-rows))

(defun goblins-question-next ()
  "Move to the next message."
  (interactive)
  (let (next)
    (cl-loop for (start . _) in goblins--question-rows
             while (> start (point)) do (setq next start))
    (if next (goto-char next) (user-error "Last message"))))

(defun goblins-question-previous ()
  "Move to the previous message."
  (interactive)
  (let ((previous (cl-loop for (row older) on goblins--question-rows
                           when (<= (car row) (point)) return older)))
    (if previous (goto-char (car previous)) (user-error "First message"))))

(defun goblins--question-open (source q)
  (let ((buffer (get-buffer-create goblins--question-reader)))
    (with-current-buffer buffer
      (when (derived-mode-p 'goblins-question-draft-mode)
        (user-error "Send or cancel the current draft first"))
      (goblins-question-mode)
      (setq goblins--view-source source goblins--question q goblins--chat-cache nil)
      (goblins--question-render t))
    ;; The workspace keeps the inbox in view; elsewhere the conversation
    ;; takes its place.
    (unless (goblins--in-workspace-p)
      (when-let* ((window (get-buffer-window goblins--questions-list)))
        (quit-window nil window)))
    (goblins--display-right buffer '((inhibit-same-window . t)))
    (with-current-buffer source (goblins--questions-fetch))
    (goblins--question-mark-read (plist-get q :messages) t)))

(defun goblins-question-reply-here ()
  "Reply to the message at point, prefilling a suggested answer if selected."
  (interactive)
  (goblins-question-compose (cdr (goblins--question-row))
                            (get-text-property (point) 'goblins-answer)))

(defun goblins--question-switch-mode (mode)
  "Switch between reading and drafting without losing the transcript index."
  (let ((source goblins--view-source) (q goblins--question)
        (rows goblins--question-rows) (receipts goblins--question-receipts))
    (funcall mode)
    (setq goblins--view-source source goblins--question q
          goblins--question-rows rows goblins--question-receipts receipts)))

(defun goblins-question-compose (&optional parent option)
  "Draft a reply to PARENT or the latest message, optionally starting with OPTION."
  (interactive)
  (let ((latest (car (plist-get goblins--question :messages)))
        (inhibit-read-only t))
    (goto-char (point-max))
    (insert (propertize "❯  " 'face 'success))
    (goblins--question-switch-mode #'goblins-question-draft-mode)
    (setq goblins--question-draft-head latest
          goblins--question-parent (plist-get (or parent latest) :id) goblins--question-start (point))
    (add-text-properties (point-min) (point) '(read-only t rear-nonsticky t front-sticky (read-only)))
    (when option (insert option))
    (buffer-disable-undo)
    (buffer-enable-undo)))

(defun goblins--question-end-draft ()
  "Drop the draft and show the conversation as it is now."
  (let ((inhibit-read-only t))
    (goto-char goblins--question-start)
    (delete-region (line-beginning-position) (point-max))
    (remove-text-properties (point-min) (point-max)
                            '(read-only nil rear-nonsticky nil front-sticky nil)))
  (deactivate-mark t)
  (goblins--question-switch-mode #'goblins-question-mode)
  (goblins--question-render))

(defun goblins-question-cancel ()
  "Return to the question or its discussion.
Without a conversation yet, leave nothing behind."
  (interactive)
  (goblins--question-end-draft)
  (unless (or (plist-get goblins--question :id) (plist-get goblins--question :messages))
    (quit-window t)))

(defun goblins--question-draft ()
  "The parameters that send this draft, without its operation key."
  (let ((q goblins--question)
        (body (buffer-substring-no-properties goblins--question-start (point-max))))
    (when (string-blank-p body) (user-error "Write a message first"))
    (when (plist-get q :id)
      (unless (or (memq q (goblins--questions-for goblins--view-source))
                  (memq q (goblins--questions-for goblins--view-source nil t)))
        (user-error "Conversation is no longer available")))
    `(:to ,(plist-get q :sender) :kind "host" :type "text"
      ,@(when (plist-get q :id)
          (list :in_reply_to goblins--question-parent :conversation (plist-get q :id)))
      :body ,body)))

(defun goblins--question-submit (params)
  "Send PARAMS, then show the conversation the message is in."
  (let* ((source goblins--view-source)
         (sent (with-current-buffer source
                 (goblins--rpc-sync goblins--connection 'messages.send params :timeout 15))))
    ;; The first message makes the conversation.
    (unless (plist-get goblins--question :id)
      (setf (plist-get goblins--question :id) (plist-get sent :conversation)
            (plist-get goblins--question :subject) (plist-get sent :subject)
            (plist-get goblins--question :created) (plist-get sent :created_at)
            (plist-get goblins--question :messages)
            (list (append (list :read-key nil :read-pending nil)
                          (plist-put (copy-sequence sent) :read_at (plist-get sent :read_at)))))
      (let ((q goblins--question))
        (with-current-buffer source (push q goblins--questions))))
    (goblins--question-end-draft)
    (with-current-buffer source
      (goblins--questions-changed)
      (goblins--questions-fetch))))

(defun goblins-question-send ()
  "Submit this draft to the original session, keeping uncertain retries identical."
  (interactive)
  (let ((draft (goblins--question-draft)))
    (when (and goblins--question-attempt
               (not (equal (plist-get draft :body) (plist-get goblins--question-attempt :body))))
      (user-error "Delivery uncertain. Retry unchanged or cancel and check the discussion"))
    (unless goblins--question-attempt
      (setq goblins--question-attempt (append (list :key (goblins--launch-key)) draft)))
    (condition-case err
        (goblins--question-submit goblins--question-attempt)
      (jsonrpc-error
       (unless (goblins--uncertain-p err) (setq goblins--question-attempt nil))
       (signal (car err) (cdr err))))
    (message "Queued for %s" (goblins--safe (plist-get goblins--question :name)))))

(defun goblins-question-send-direct ()
  "Submit this draft to the agent's own chat, as if you typed it there.
The agent gets exactly this text, for example a slash command, and answers
in its chat, not here.  A refused or unconfirmed draft stays; nothing sends
it again but you."
  (interactive)
  (unless (derived-mode-p 'goblins-question-draft-mode) (user-error "Write a draft first"))
  (when goblins--question-attempt
    (user-error "Delivery uncertain. Retry unchanged or cancel and check the discussion"))
  (condition-case err
      (goblins--question-submit
       (append (list :key (goblins--launch-key) :delivery "direct") (goblins--question-draft)))
    (jsonrpc-error
     (if (or (goblins--uncertain-p err)
             (eql -32011 (alist-get 'jsonrpc-error-code (cdr err))))
         (user-error "Unconfirmed: %s may have received it. Check its chat before sending again"
                     (goblins--safe (plist-get goblins--question :name)))
       (user-error "Not delivered: %s"
                   (goblins--safe (or (alist-get 'jsonrpc-error-message (cdr err))
                                      "request failed"))))))
  (message "Delivered to the chat of %s" (goblins--safe (plist-get goblins--question :name))))

(defun goblins--chat-without-padding (text)
  "Remove table display padding from copied TEXT before it reaches the kill ring."
  (remove-text-properties 0 (length text) '(display nil) text)
  text)

(define-derived-mode goblins-question-draft-mode text-mode "Reply draft"
  (add-function :filter-return (local 'filter-buffer-substring-function)
                #'goblins--chat-without-padding)
  (setq buffer-read-only nil)
  (setq header-line-format
        '(:eval
          (cond ((not (eq goblins--question-draft-head (car (plist-get goblins--question :messages))))
                 " New message · replying to earlier message")
                ((not (equal goblins--question-parent (plist-get goblins--question-draft-head :id)))
                 " Replying to earlier message   RET Send   C-c C-k Cancel")
                (t " RET Send   S-RET / C-j Newline   C-c C-k Cancel"))))
  (visual-line-mode 1))
(define-key goblins-question-draft-mode-map (kbd "RET") #'goblins-question-send)
(dolist (key '("C-j" "S-<return>" "S-RET"))
  (define-key goblins-question-draft-mode-map (kbd key) #'newline))
(define-key goblins-question-draft-mode-map (kbd "C-c C-c") #'goblins-question-send)
(define-key goblins-question-draft-mode-map (kbd "C-c C-k") #'goblins-question-cancel)

(define-derived-mode goblins-question-mode special-mode "Conversation"
  (add-function :filter-return (local 'filter-buffer-substring-function)
                #'goblins--chat-without-padding)
  (visual-line-mode 1))
(defun goblins-question-toggle-markup ()
  "Show or hide formatting delimiters in the conversation."
  (interactive)
  (setq-local buffer-invisibility-spec (unless buffer-invisibility-spec t))
  (force-window-update (current-buffer)))

(defun goblins-question-inbox ()
  "Return to the inbox for this conversation's daemon."
  (interactive)
  (let ((source goblins--view-source))
    (quit-window)
    (goblins--questions-show source)))

(define-key goblins-question-mode-map (kbd "RET") #'goblins-question-reply-here)
(define-key goblins-question-mode-map "r" #'goblins-question-compose)
(define-key goblins-question-mode-map "i" #'goblins-question-inbox)
(define-key goblins-question-mode-map "s"
            '(menu-item "" goblins-question-set-status
                        :filter (lambda (command)
                                  (unless (eq (bound-and-true-p evil-state) 'motion) command))))
(define-key goblins-question-mode-map "u" #'goblins-question-toggle-markup)
(define-key goblins-question-mode-map (kbd "M-n") #'goblins-question-next)
(define-key goblins-question-mode-map (kbd "M-p") #'goblins-question-previous)

(define-derived-mode goblins-questions-mode special-mode "Inbox"
  (setq truncate-lines t))
(define-key goblins-questions-mode-map "j" #'goblins-messages-next)
(define-key goblins-questions-mode-map "k" #'goblins-messages-previous)
(define-key goblins-questions-mode-map "a"
            (lambda () (interactive)
              (setq goblins--questions-archive (not goblins--questions-archive))
              (goblins--questions-render)))
(define-key goblins-questions-mode-map "w"
            (lambda () (interactive)
              (setq goblins--question-sender nil)
              (goblins--questions-render)))
(define-key goblins-questions-mode-map (kbd "RET")
            (lambda () (interactive)
              (goblins--question-open goblins--view-source
                                      (or (get-text-property (line-beginning-position) 'question)
                                          (user-error "Select a question")))))

(declare-function evil-set-marker "evil-commands")
(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))
(declare-function evil-set-initial-state "evil-core" (mode state))
(with-eval-after-load 'evil
  (evil-set-initial-state 'goblins-questions-mode 'emacs)
  (evil-set-initial-state 'goblins-question-mode 'motion)
  (evil-set-initial-state 'goblins-question-draft-mode 'insert)
  (evil-define-key* 'motion goblins-question-mode-map
    (kbd "RET") #'goblins-question-reply-here
    "i" #'goblins-question-compose
    "gi" #'goblins-question-inbox
    (kbd "C-c s") #'goblins-question-set-status
    "gj" #'goblins-question-next
    "gk" #'goblins-question-previous
    "m" #'evil-set-marker))

(provide 'goblins-questions)
;;; goblins-questions.el ends here
