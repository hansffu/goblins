;;; goblins-acp.el --- Independent live ACP viewer -*- lexical-binding: t; no-byte-compile: t; -*-

(require 'goblins-acp-model)
(require 'goblins-acp-client)
(require 'agent-shell-diff)
(require 'diff)
(require 'goblins-acp-comint)
(require 'goblins-acp-context)
(require 'goblins-acp-links)
(require 'goblins-acp-header)
(require 'goblins-acp-work)
(require 'goblins-acp-embed)
(require 'goblins-views)
(require 'goblins-terminal)

(defvar-local goblins-acp-view--client nil)
(defvar-local goblins-acp-view--rows nil "Rendered rows paired with start markers.")
(defvar-local goblins-acp-view--panel nil)
(defvar-local goblins-acp-view--attached nil)
(defvar-local goblins-acp-view--unread-page nil
  "Keep history loaded from the draft until the reader visits it or submits.")
(defvar-local goblins-acp-view--expanded nil)
(defvar-local goblins-acp-view--outbox nil "Unsettled submissions in send order.")
(defvar-local goblins-acp-view--returned nil)
(defvar-local goblins-acp-view--status "Connecting")
(defvar-local goblins-acp-view--closing nil)

(defun goblins-acp-view--callback (fn)
  "Deliver FN to this attachment, including when another buffer is selected."
  (let ((buffer (current-buffer)))
    (lambda (value)
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (unless goblins-acp-view--closing
            (funcall fn value)
            (goblins-acp-view--schedule)))))))

(defun goblins-acp-view--request (method params success &optional failure)
  ;; Method names come from the local model, never from display data.
  (unless (or goblins-acp--seq (equal method "attach"))
    (user-error "Wait for a connected viewer"))
  (let ((call (intern-soft (concat "goblins-acp-client-" method))))
    (apply call goblins-acp-view--client
           :on-success
           (goblins-acp-view--callback
            (lambda (result)
              (funcall success result)
              (when (equal method "history")
                (setq goblins-acp-view--unread-page (>= (point) (goblins-acp-comint--input))))
              (when (equal method "attach")
                ;; A new snapshot invalidates detail subscriptions even
                ;; when the rows and pending decisions are unchanged.
                (setq goblins-acp-view--panel nil)
                (dolist (turn goblins-acp--turns)
                  (mapc (lambda (block)
                          (let ((id (goblins-acp--id block)))
                            (when (member id goblins-acp-view--expanded)
                              (goblins-acp--fetch id))))
                        (plist-get turn :blocks))))))
           :on-error (goblins-acp-view--callback (or failure #'goblins-acp--report))
           params)))

(defun goblins-acp-view--snapshot ()
  (setq goblins-acp--error nil goblins-acp-view--status "Connecting")
  (goblins-acp--snapshot))

(defun goblins-acp-view--settle (entry err)
  (setcdr entry (if err 'refused 'accepted))
  (when err (goblins-acp--report err)))

(defun goblins-acp-view--send (method params restore)
  "Dispatch a draft or queue action without waiting in the command loop."
  (setq goblins-acp--error nil)
  (let* ((text (plist-get params :text))
         ;; Keep clickable attachments locally through a refused submission.
         (entry (and text (cons (buffer-substring (goblins-acp-comint--input) (point-max)) nil))))
    (goblins-acp-view--request
     method params
     (lambda (result)
       (when entry (goblins-acp-view--settle entry nil))
       (when restore
         (setq goblins-acp-view--returned
               (append goblins-acp-view--returned (plist-get result :returned) nil))))
     (lambda (err)
       (if entry (goblins-acp-view--settle entry err) (goblins-acp--report err))))
    ;; If dispatch itself signals, the editor still has the original draft.
    (when entry (setq goblins-acp-view--unread-page nil
                      goblins-acp-view--outbox (nconc goblins-acp-view--outbox (list entry))))))

(defun goblins-acp-view--restore ()
  ;; Do not edit while Evil or a mouse gesture is holding positions.
  (let ((before (unless (rassq nil goblins-acp-view--outbox)
                  (prog1 (cl-loop for (text . outcome) in goblins-acp-view--outbox
                                  when (eq outcome 'refused) collect text)
                    (setq goblins-acp-view--outbox nil)))))
    (when (or before goblins-acp-view--returned)
      (setq comint-input-ring-index nil comint-stored-incomplete-input nil)
      (let ((end (eobp)))
        (save-excursion
          (when-let* ((texts (remove "" before)))
            (goto-char (goblins-acp-comint--input))
            (insert (string-join texts "\n\n") (if (eobp) "" "\n\n")))
          (when goblins-acp-view--returned
            (goto-char (point-max))
            (unless (string-empty-p (goblins-acp-comint--draft)) (insert "\n\n"))
            (insert (goblins-acp-comint--with-thumbnails (string-join goblins-acp-view--returned "\n\n")))
            (setq goblins-acp-view--returned nil)))
        (when end (goto-char (point-max)))))))

(defun goblins-acp-view--disconnected (reason)
  (goblins-acp-embed--release)
  (goblins-acp-links-close)
  (setq goblins-acp--seq nil goblins-acp-view--status "Disconnected"
        goblins-acp--error
        (cond ((rassq 'refused goblins-acp-view--outbox)
               "Submission outcome unknown. Check the chat before resending.")
              (reason (goblins--safe reason))))
  (when goblins--session-key
    (goblins--forget-terminal)
    ;; A clean EOF can mean either detach or natural completion.  Let the
    ;; pinned daemon distinguish them.  Never discard work on relay loss.
    (unless (or (rassq 'refused goblins-acp-view--outbox) goblins-acp-view--returned
                (and reason (not (string-empty-p (goblins-acp-comint--draft)))))
      (goblins--terminal-exited (current-buffer) (if reason "lost\n" "finished\n")))))

(defun goblins-acp-view--close ()
  (goblins-acp-links-close)
  (setq goblins-acp-view--closing t)
  (goblins-acp-embed-close)
  (when goblins-acp-work--clock (cancel-timer goblins-acp-work--clock))
  (when (buffer-live-p goblins-acp-work--buffer) (kill-buffer goblins-acp-work--buffer))
  (when goblins-acp--timer (cancel-timer goblins-acp--timer))
  (when goblins-acp-view--client (goblins-acp-client-close goblins-acp-view--client))
  (when goblins--session-key (goblins--forget-terminal)))

(defun goblins-acp-view--folded-p (id)
  (and (not (member id goblins-acp-work--followed))
       (gethash id goblins-acp--blocks)
       (not (member id goblins-acp-view--expanded))
       (not (cl-find id (plist-get goblins-acp--state :pending)
                     :key (lambda (item) (plist-get item :block)) :test #'equal))))

(defun goblins-acp-view--visibility ()
  "Follow expanded tools using the visibility of our own body text."
  (when goblins-acp--seq
    (when (< (point) goblins-acp-comint--panel)
      (setq goblins-acp-view--unread-page nil))
    (let (changed)
      (maphash
       (lambda (id pos)
         (when-let* ((at (marker-position pos)))
           (let ((open (member id goblins-acp-view--expanded)))
             (cond
              ((and open (invisible-p at))
               (setq changed t goblins-acp-view--expanded (delete id goblins-acp-view--expanded))
               (when (goblins-acp-view--folded-p id) (goblins-acp--collapse id)))
              ((and (not open) (not (invisible-p at)))
               (setq changed t)
               (push id goblins-acp-view--expanded)
               (unless (gethash id goblins-acp--details) (goblins-acp--fetch id)))))))
       goblins-acp--blocks)
      (when changed (goblins-acp-work--sync)))))

(defun goblins-acp-view--full (block)
  (let ((detail (gethash (goblins-acp--id block) goblins-acp--details)))
    (if (consp detail) detail block)))

(defun goblins-acp-view--action-p (block)
  (member (plist-get block :kind) '("thought" "tool")))

(defun goblins-acp-view--rows ()
  "Describe immutable display rows in transcript order."
  (let ((hidden (make-hash-table :test #'equal))
        (children (plist-get goblins-acp--state :subagents))
        rows)
    (mapc (lambda (child)
            (mapc (lambda (part) (puthash (goblins-acp--id part) t hidden)) (plist-get child :parts))
            (puthash (goblins-acp--id child) (goblins-acp-work--running-p child) hidden))
          children)
    (when goblins-acp--cursor (push (list 'history goblins-acp--cursor) rows))
    (cl-labels
        ((turn (item)
           (let* ((id (plist-get item :id))
                  (group (gethash id goblins-acp--activities))
                  (active (goblins-acp--active-p item))
                  role replied from-app)
             (when (equal (plist-get item :kind) "activity")
               (push (list 'activity id (plist-get item :summary) active) rows)
               (push (list 'work id (and group t) (car group)) rows)
               (mapc #'turn (cdr group)))
             (when-let* ((before (plist-get item :before)))
               (push (list 'older id before) rows))
             (let ((blocks (cl-remove-if (lambda (b) (gethash (goblins-acp--id b) hidden))
                                         (append (plist-get item :blocks) nil))))
               (while blocks
                 (let* ((block (pop blocks))
                        (speaker (if (equal (plist-get block :kind) "user") 'user 'agent))
                        (source (plist-get block :source)))
                   (unless (and (eq speaker role) (eq speaker 'agent))
                     ;; Queued app messages and the user's own share a turn
                     ;; from its start, so those were not steered into it.
                     (push (list 'badge id speaker
                                 (and role (eq speaker 'user) (or replied (not (or source from-app))))
                                 source)
                           rows)
                     (setq role speaker from-app (or source from-app)))
                   (when (eq speaker 'agent) (setq replied t))
                   (if (and (goblins-acp-view--action-p block)
                            (goblins-acp-view--action-p (car blocks)))
                       (let ((members (list (goblins-acp-view--full block))))
                         (while (goblins-acp-view--action-p (car blocks))
                           (push (goblins-acp-view--full (pop blocks)) members))
                         (push (list 'group (goblins-acp--id block) (nreverse members)
                                     (and active (null blocks))) rows))
                     (let* ((id (goblins-acp--id block))
                            (child (goblins-acp--find id children))
                            (full (goblins-acp-view--full block)))
                       (when child
                         (setq full (append (list :work child :summary (goblins-acp-work--conversation child nil))
                                            full)))
                       (when (equal (plist-get block :kind) "embed")
                         (setq full (append (list :view (goblins-acp-embed-view block)) full)))
                       (push (list 'block full active) rows)))))))))
      (mapc #'turn goblins-acp--turns))
    (nreverse rows)))

(defun goblins-acp-view--hunks (old new)
  "Render unified hunks from OLD and NEW without reading the target file."
  (let* ((default-directory temporary-file-directory)
         (coding-system-for-write 'utf-8-unix)
         (coding-system-for-read 'utf-8-unix)
         (file (let ((inhibit-message t)) (make-temp-file "goblins-diff-" nil nil new))))
    (unwind-protect
        (with-temp-buffer
          (insert old)
          (pcase (call-process-region (point-min) (point-max) diff-command t t nil "-U3" "-" file)
            (0 "No changes")
            (1
             (goto-char (point-min))
             (unless (looking-at "--- ") (error "No text hunks"))
             (forward-line 2)
             (delete-region (point-min) (point))
             (while (not (eobp))
               (when-let* ((face (pcase (char-after)
                                   (?+ 'diff-added) (?- 'diff-removed) (?@ 'diff-hunk-header))))
                 (put-text-property (point) (line-end-position) 'face face))
               (forward-line 1))
             (string-trim-right (buffer-string) "\n"))
            (_ (error "Cannot generate diff"))))
      (delete-file file))))

(defun goblins-acp-view--diff (item)
  "Show ITEM inline and offer the Agent Shell diff viewer on demand."
  (let* ((path (plist-get item :path))
         (old (or (plist-get item :oldText) ""))
         (new (or (plist-get item :newText) ""))
         (label (goblins--safe path))
         (button
          (make-text-button
           " View diff " nil 'face '(:box (:line-width -1))
           'keymap goblins-acp-comint--button-map
           'action
           (lambda (_)
             (with-current-buffer (or goblins-acp-work--parent (current-buffer))
               (let* ((file (when (and goblins--session-key (stringp path)
                                       (not (string-match-p "[[:cntrl:]]" path)))
                              (concat (goblins-acp--host) (car (goblins-acp--link-target path)))))
                      (default-directory temporary-file-directory)
                      (buffer (agent-shell-diff
                               :diffs (list (list (cons :file file) (cons :old old) (cons :new new))))))
                 ;; Decisions belong to the live permission buttons in chat.
                 (with-current-buffer buffer
                   (setq header-line-format
                         (list "  " (string-replace "%" "%%" label)
                               "    RET open file    C-x k close")))))))))
    (concat (propertize label 'face 'diff-file-header) "  " button "\n"
            (condition-case nil
                (goblins-acp-view--hunks old new)
              (error (format "Before\n%s\nAfter\n%s" old new))))))

(defun goblins-acp-view--tool-text (block)
  "Show inert inputs, result text and file changes without opening files."
  (let* ((detail (plist-get block :detail))
         (input (plist-get detail :rawInput))
         (output (plist-get detail :rawOutput))
         (parts nil))
    (when input (push (decode-coding-string (json-serialize input) 'utf-8) parts))
    (unless (string-empty-p (plist-get block :text)) (push (plist-get block :text) parts))
    (mapc (lambda (item)
            (pcase (plist-get item :type)
              ("diff" (push (goblins-acp-view--diff item) parts))
              ("content"
               (when-let* ((text (plist-get (plist-get item :content) :text)))
                 (unless (member text parts) (push text parts))))))
          (plist-get detail :content))
    (when-let* ((value (if (stringp output) output (and (listp output) (plist-get output :formatted_output))))
                (text (if (stringp value) value (decode-coding-string (json-serialize value) 'utf-8))))
      (unless (member text parts) (push text parts)))
    (string-join (nreverse parts) "\n\n")))

(defun goblins-acp-view--fragment (block &optional group label)
  (let* ((id (plist-get block :id))
         (kind (plist-get block :kind))
         (work (plist-get block :work))
         (body (if work (goblins-acp-work--summary block) (goblins-acp-view--tool-text block)))
         (start (point)))
    (save-restriction
      (narrow-to-region (point-min) start)
      (agent-shell-ui-update-fragment
       (agent-shell-ui-make-fragment-model
        :block-id id :group-id group :group-label label
        :label-left
        (propertize
         (if work (goblins-acp-work--heading work)
           (pcase kind
             ("thought" "Thought")
             ("subagent"
              (concat "Subagent"
                      (when-let* ((title (plist-get block :title))) (concat ": " (goblins--safe title)))
                      (when-let* ((status (plist-get block :status))) (concat " · " (goblins--safe status)))))
             (_ (string-join (delq nil (list (goblins-acp-comint--tool-label block)
                                             (goblins--safe (or (plist-get block :title) "Tool")))) " "))))
         'goblins-action-heading id)
        :body (propertize (if (string-empty-p body)
                              (if (eq t (plist-get block :truncated)) "Loading…" "No output")
                            body)
                          'goblins-view-body id))
       :expanded (member id goblins-acp-view--expanded)
       :create-new t :navigation 'always :no-undo t)
      (goto-char (point-max)))
    (when-let* ((pos (text-property-any start (point) 'goblins-view-body id)))
      (puthash id (copy-marker pos) goblins-acp--blocks))))

(defun goblins-acp-view--reply-text (block)
  "Stop a shortened Markdown table preview at the last complete row.
Keep the original BLOCK intact for expansion and future stream updates."
  (let ((text (plist-get block :text)))
    (if (and (eq t (plist-get block :truncated))
             (not (string-suffix-p "\n" text))
             (string-match
              (rx line-start (* blank) (? "|") (* blank) (? ":") (+ "-") (? ":") (* blank)
                  "|" (* (any " \t:|-")) "\n"
                  (* (* (not (any "|\n"))) "|" (* nonl) "\n")
                  (group (* (not (any "|\n"))) "|" (* nonl)) string-end)
              text))
        (substring text 0 (match-beginning 1))
      text)))

(defconst goblins-acp-view--actions
  '(("execute" "run" "ran" "command" "commands")
    ("read" "read" "read" "file" "files")
    ("edit" "edit" "edited" "file" "files")
    ("delete" "delete" "deleted" "file" "files")
    ("move" "move" "moved" "file" "files")
    ("search" "run" "ran" "search" "searches")
    ("fetch" "fetch" "fetched" "resource" "resources")
    ("other" "run" "ran" "tool call" "tool calls"))
  "Viewer categories with present and past verbs and singular and plural nouns.")

(defun goblins-acp-view--group-label (members)
  "Summarize consecutive actions in first-seen order.
Agent Shell's own label formatter requires an Agent Shell session."
  (let (thought categories)
    (dolist (block members)
      (let ((kind (plist-get block :category)))
        (if (or (equal (plist-get block :kind) "thought") (equal kind "think"))
            (setq thought t)
          (unless (assoc kind goblins-acp-view--actions) (setq kind "other"))
          (push block (alist-get kind categories nil nil #'equal)))))
    (let* ((phrases
            (cl-loop for (kind . blocks) in (nreverse categories)
                     for (present past single plural) = (cdr (assoc kind goblins-acp-view--actions))
                     for running = (seq-some (lambda (b) (member (plist-get b :status)
                                                                 '("pending" "in_progress" "working" "running")))
                                             blocks)
                     collect (concat (if running present past) " "
                                     (if (cdr blocks) (format "%d %s" (length blocks) plural)
                                       (concat "a " single)))))
           (label (string-join (if thought (cons "thought" phrases) phrases) ", ")))
      (propertize (concat (upcase (substring label 0 1)) (substring label 1))
                  'face 'agent-shell-secondary))))

(defun goblins-acp-view--draw-row (row folded-activities groups)
  (pcase row
    (`(group ,id ,members ,current)
     (let* ((group (concat "actions-" id))
            (label (goblins-acp-view--group-label members))
            (saved (assoc id groups))
            (latest (eq agent-shell-activity-group-expand-by-default 'latest))
            (expanded (cond ((and latest (not current) (cadr saved)) nil)
                            (saved (nth 2 saved))
                            (latest current)
                            (t agent-shell-activity-group-expand-by-default))))
       (dolist (block members)
         (goblins-acp-view--fragment block group label))
       (unless expanded
         (save-excursion
           (agent-shell-ui-set-group-collapsed-by-id
            :namespace-id "global" :block-id group :collapsed t :no-undo t)))))
    (`(history ,_)
     (goblins-acp-comint--button "Earlier messages" (lambda (_) (goblins-acp-load-history)))
     (insert "\n\n"))
    (`(older ,id ,before)
     (goblins-acp-comint--button "Earlier blocks" (lambda (_) (goblins-acp--older-blocks id before)))
     (insert "\n\n"))
    (`(activity ,id ,summary ,active)
     (let* ((text (plist-get summary :assessment))
            (body (cond ((not (string-empty-p text))
                         ;; Size tables in the chat window.  An assessment
                         ;; is complete even while the next turn runs.
                         (let ((start (point)))
                           (goblins-acp-comint--markdown text t)
                           (delete-and-extract-region start (point))))
                        (active "Working…")
                        (t "No result"))))
       (save-restriction
         (narrow-to-region (point-min) (point))
         (agent-shell-ui-update-fragment
          (agent-shell-ui-make-fragment-model
           :block-id id
           :label-left (propertize "Background activity" 'face 'agent-shell-section-heading)
           :label-right (goblins-acp-activity-label summary)
           :body (propertize body 'goblins-activity-body id))
          :expanded (not (member id folded-activities))
          :create-new t :navigation 'always :no-undo t)
         (goto-char (point-max)))))
    (`(work ,id ,open ,cursor)
     (goblins-acp-comint--button
      (if open "Hide the work" "Show the work")
      (lambda (_) (goblins-acp--toggle-activity id)))
     (when cursor
       (insert " ")
       (goblins-acp-comint--button
        "Earlier activity" (lambda (_) (goblins-acp--activity id (gethash id goblins-acp--activities) cursor))))
     (insert "\n\n"))
    (`(badge ,_ ,speaker ,steered ,source) (goblins-acp-comint--badge speaker steered source))
    (`(block ,block ,active)
     (let ((text (plist-get block :text)) (id (plist-get block :id)))
       (pcase (plist-get block :kind)
         ((or "thought" "tool" "subagent") (goblins-acp-view--fragment block))
         ("embed" (goblins-acp-embed-draw block))
         ("user"
          (insert (propertize (goblins-acp-comint--with-thumbnails text)
                              'goblins-acp-comint-prompt t 'line-prefix "  " 'wrap-prefix "  ")
                  "\n\n"))
         ("assistant"
          (goblins-acp-comint--markdown (goblins-acp-view--reply-text block) (not active))
          (insert "\n\n"))
         (_ (insert text "\n\n")))
       (when (and (eq t (plist-get block :truncated))
                  (not (gethash id goblins-acp--blocks)))
         (goblins-acp-comint--button "Show full text" (lambda (_) (goblins-acp--fetch id)))
         (insert "\n\n"))))))

(defun goblins-acp-view--scroll (window start)
  "Load visible pages and request history near the first displayed turn."
  (goblins-acp-embed--schedule)
  (when (and goblins-acp--seq (not goblins-acp-view--closing)
             (process-live-p goblins--bridge))
    (let ((header (caar goblins-acp-view--rows))
          (first (cdadr goblins-acp-view--rows)))
      (cond
       ((and goblins-acp-auto-load-history first (eq (car header) 'history)
             (equal (cadr header) goblins-acp--cursor)
             ;; Redisplay can also run this hook at attachment or eviction.
             (< (window-point window) goblins-acp-comint--panel)
             (<= (save-excursion (goto-char start) (forward-line -3) (point)) first))
        (goblins-acp-load-history))
       (goblins-acp-max-loaded-turns (goblins-acp-view--schedule))))))

(defun goblins-acp-view--evict ()
  "Release off-screen turns when all readers have returned to the draft."
  (when (< (point) goblins-acp-comint--panel)
    (setq goblins-acp-view--unread-page nil))
  (when (and goblins-acp-max-loaded-turns goblins-acp--seq
             (>= (point) (goblins-acp-comint--input))
             (not goblins-acp-view--unread-page)
             (cl-every (lambda (w) (>= (window-point w) (goblins-acp-comint--input)))
                       (get-buffer-window-list nil nil t)))
    (let ((starts (make-hash-table :test #'equal)))
      ;; Older-block controls can precede the first badge of a turn.
      (pcase-dolist (`((,kind ,id . ,_) . ,pos) goblins-acp-view--rows)
        (when (and (memq kind '(badge activity older)) (not (gethash id starts)))
          (puthash id pos starts)))
      (when (gethash (goblins-acp--id (car goblins-acp--turns)) starts)
        (let ((before goblins-acp--turns))
          (goblins-acp-model-evict (lambda (id) (gethash id starts)))
          ;; Eviction ends detail subscriptions. Reload those tools folded.
          (unless (eq before goblins-acp--turns)
            ;; A pending question may still need an evicted tool's details.
            (setq goblins-acp-view--panel nil
                  goblins-acp-view--expanded
                  (cl-remove-if-not (lambda (id) (gethash id goblins-acp--details))
                                    goblins-acp-view--expanded))))))))

(defun goblins-acp-view--row-key (row)
  "Identify ROW across concurrent changes to its content and status."
  (pcase row
    (`(block ,block ,_) (list 'block (goblins-acp--id block)))
    (`(,(and kind (or 'activity 'work 'older 'group)) ,id . ,_) (list kind id))
    (_ row)))

(defun goblins-acp-view--member-anchor (entry pos)
  "Track POS relative to its tool heading as earlier group members change."
  (when (or (eq (caar entry) 'group)
            (and (eq (caar entry) 'block) (goblins-acp-view--action-p (cadar entry))))
    (save-excursion
      (goto-char pos)
      (end-of-line)
      (when-let* ((heading (text-property-search-backward 'goblins-action-heading))
                  (start (prop-match-beginning heading))
                  ((>= start (cdr entry)))
                  (id (prop-match-value heading))
                  (offset (- pos start)))
        (lambda ()
          (when-let* ((body (gethash id goblins-acp--blocks)))
            (save-excursion
              (goto-char body)
              (when-let* ((match (text-property-search-backward 'goblins-action-heading id t)))
                (+ (prop-match-beginning match) offset)))))))))

(defun goblins-acp-view--anchor (old pos new-rows)
  "Resolve POS from OLD rows once NEW-ROWS has been drawn."
  (let* ((entry (cl-loop with previous for item in old while (<= (cdr item) pos)
                         do (setq previous item) finally return previous))
         ;; The paging button itself is replaced.  Anchor its two lines
         ;; relative to the old first turn instead.
         (header (and (eq (caar entry) 'history) (cadr old)))
         (anchor (or header entry))
         (offset (and anchor (- pos (cdr anchor))))
         (member-anchor (goblins-acp-view--member-anchor entry pos)))
    (lambda ()
      (or (and member-anchor (funcall member-anchor))
          (if-let* ((key (goblins-acp-view--row-key (car anchor)))
                    (row (cl-find key (funcall new-rows) :test #'equal
                                  :key (lambda (pair) (goblins-acp-view--row-key (car pair))))))
              (if header
                  (save-excursion
                    (goto-char (cdr row))
                    (forward-line (if (= offset -1) -1 -2))
                    (point))
                (+ (cdr row) offset))
            pos)))))

(defun goblins-acp-view--transcript ()
  ;; Retain unchanged leading rows and their fold state. Usually only the
  ;; final Markdown block changes while the agent is writing.
  (let ((rows (goblins-acp-view--rows)) (old goblins-acp-view--rows) keep)
    (while (and old rows (equal (caar old) (car rows)))
      (push (pop old) keep)
      (pop rows))
    (when (or old rows)
      (let ((start (if old (marker-position (cdar old)) (marker-position goblins-acp-comint--panel)))
            folded-activities groups)
        ;; Preserve manual toggles while the same run grows or is redrawn.
        ;; When the agent moves on, apply the completed-group default.
        (pcase-dolist (`(,row . ,pos) old)
          (when (eq (car row) 'group)
            (when-let* ((child (text-property-not-all pos goblins-acp-comint--panel
                                                      'goblins-action-heading nil)))
              (push (list (cadr row) (nth 3 row) (not (invisible-p child))) groups)))
          (when (and (eq (car row) 'block)
                     (member (goblins-acp--id (cadr row)) goblins-acp-view--expanded))
            ;; An open standalone tool may become the first member of a run.
            (push (list (goblins-acp--id (cadr row)) t t) groups))
          (when-let* (((eq (car row) 'activity))
                      (id (cadr row))
                      (body (text-property-any pos goblins-acp-comint--panel 'goblins-activity-body id))
                      ((invisible-p body)))
            (push id folded-activities)))
        (maphash (lambda (id pos)
                   (when (>= pos start) (remhash id goblins-acp--blocks)))
                 goblins-acp--blocks)
        (goblins-acp-comint--output
         (lambda ()
           (let ((end (copy-marker (point) t)))
             (dolist (row rows)
               (push (cons row (point-marker)) keep)
               (condition-case err
                   (save-restriction (goblins-acp-view--draw-row row folded-activities groups))
                 (error
                  ;; A broken renderer must not hide later rows or decisions.
                  (delete-region (cdar keep) end)
                  (goto-char (cdar keep))
                  (insert (propertize "  Unable to display this row" 'face 'warning
                                      'help-echo (error-message-string err)) "\n\n"))))))
         start
         ;; Earlier rows may grow after point has moved to a later prompt.
         (lambda (pos) (goblins-acp-view--anchor old pos (lambda () keep))))
        (setq goblins-acp-view--rows (nreverse keep))))))

;;; Decisions and controls

(defvar-local goblins-acp-view--answers nil "Pending form ID to draft answers.")

(defun goblins-acp-view--choice (prompt choices)
  "Choose by label, preserving distinct IDs even for duplicate labels."
  (let ((items (cl-loop for choice across choices for i from 1
                        collect (cons (format "%d. %s" i (goblins--safe (plist-get choice :label)))
                                      (plist-get choice :id)))))
    (unless items (user-error "No choices available"))
    (or (cdr (assoc (completing-read prompt items nil t) items)) (user-error "No choice selected"))))

(defun goblins-acp-view--options (spec)
  "Return the choices of a single or multiple selection field."
  (pcase (plist-get spec :type)
    ("string" (or (plist-get spec :oneOf) (plist-get spec :enum)))
    ("array" (let ((items (plist-get spec :items)))
               (or (plist-get items :anyOf) (plist-get items :enum))))))

(defun goblins-acp-view--option-value (option)
  (if (stringp option) option (plist-get option :const)))

(defun goblins-acp-view--initial-answers (schema)
  "Seed defaults once, including the first radio option when unspecified."
  (let ((table (make-hash-table :test #'equal)))
    (cl-loop for (key spec) on (plist-get schema :properties) by #'cddr
             for name = (substring (symbol-name key) 1)
             for value = (or (plist-get spec :default)
                             (pcase (plist-get spec :type)
                               ("string"
                                (let ((options (goblins-acp-view--options spec)))
                                  (when (length> options 0)
                                    (goblins-acp-view--option-value (aref options 0)))))
                               ("boolean" (and (seq-contains-p (plist-get schema :required) name #'equal)
                                               :false))))
             when value do (puthash name value table))
    table))

(defun goblins-acp-view--field (name spec answers &optional option required)
  "Update NAME in ANSWERS, using OPTION for a radio button or checkbox."
  (let* ((prompt (format "%s: " (goblins--safe (or (plist-get spec :title) name))))
         (old (gethash name answers))
         (type (plist-get spec :type))
         (value
          (pcase type
            ("boolean" (if (eq old t)
                           (and (or required (plist-member spec :default)) :false)
                         t))
            ((or "integer" "number")
             (let ((number (read-number prompt old)))
               (when (and (equal type "integer") (not (integerp number)))
                 (user-error "Expected an integer"))
               number))
            ("string"
             (if option
                 (unless (equal option old) option)
               (let ((text (read-string prompt old)))
                 (unless (string-empty-p text) text))))
            ("array"
             (let* ((items (append old nil))
                    (next (if (member option items)
                              (remove option items)
                            (append items (list option)))))
               (when next (vconcat next)))))))
    (when (and required old (not value))
      (user-error "%s is required" (goblins--safe (or (plist-get spec :title) name))))
    (if value (puthash name value answers) (remhash name answers))
    (setq goblins-acp-view--panel nil)
    (goblins-acp-view--schedule)))

(defun goblins-acp-view--form-field (id name spec answers required)
  (let* ((title (goblins--safe (or (plist-get spec :title) name)))
         (help (plist-get spec :description))
         (type (plist-get spec :type))
         (multi (equal type "array"))
         (options (goblins-acp-view--options spec))
         (value (gethash name answers)))
    (cl-labels
        ((control (label &optional option)
           (insert-text-button
            label 'face 'default 'keymap goblins-acp-comint--button-map
            'goblins-action (list 'field id name option)
            'action (lambda (_) (goblins-acp-view--field name spec answers option required))))
         (hint (text)
           (when text
             (insert "          " (propertize (goblins--safe text) 'face 'shadow) "\n"))))
      (insert "    ")
      (cond
       ((length> options 0)
        (insert (propertize title 'face 'bold) "\n")
        (hint help)
        (insert "\n")
        (mapc
         (lambda (item)
           (let* ((key (goblins-acp-view--option-value item))
                  (label (or (and (listp item) (plist-get item :title)) key))
                  (mark (if multi
                            (if (seq-contains-p value key #'equal) "[x]" "[ ]")
                          (if (equal value key) "(*)" "( )"))))
             (insert "      ")
             (control (concat mark " " (goblins--safe label)) key)
             (insert "\n")
             (when (listp item) (hint (plist-get item :description)))))
         options))
       (t
        (cond ((equal type "boolean") (control (concat (if (eq value t) "[x] " "[ ] ") title)))
              ((or multi options (not (member type '("string" "number" "integer"))))
               (insert title " (unsupported)"))
              (t
               (control (concat title ": "
                                (if value (goblins--safe (decode-coding-string (json-serialize value) 'utf-8))
                                  "(empty)")))))
        (insert "\n")
        (hint help)))
      (insert "\n"))))

(defun goblins-acp-view--form (id schema &optional blocked)
  (let ((answers (or (gethash id goblins-acp-view--answers)
                     (puthash id (goblins-acp-view--initial-answers schema) goblins-acp-view--answers)))
        (required (plist-get schema :required)))
    (cl-loop for (key spec) on (unless blocked (plist-get schema :properties)) by #'cddr
             for name = (substring (symbol-name key) 1)
             do (goblins-acp-view--form-field id name spec answers (seq-contains-p required name #'equal)))
    (insert "  ")
    (dolist (action (if blocked '("decline" "cancel") '("accept" "decline" "cancel")))
      (let ((choice action))
        (insert "  ")
        (goblins-acp-comint--button
         (if (equal choice "accept") "Submit" (capitalize choice))
         (lambda (_)
           (let ((params (list :id id :action choice)))
             (when (equal choice "accept")
               (mapc (lambda (name)
                       (unless (gethash name answers)
                         (let* ((key (intern-soft (concat ":" name)))
                                (field (plist-get (plist-get schema :properties) key)))
                           (user-error "Answer %s first" (goblins--safe (or (plist-get field :title) name))))))
                     required)
               (setq params (plist-put params :content answers)))
             (goblins-acp-view--send "respond" params nil)))
         (list 'respond id choice))))))

(defun goblins-acp-continue ()
  "Resume the paused queue after a failed turn."
  (interactive)
  (unless (equal goblins-acp-view--status "paused")
    (user-error "The queue is not paused"))
  (goblins-acp-view--send "continue" nil nil))

(defun goblins-acp-view--panel-extra ()
  (when-let* ((err (or goblins-acp--error (plist-get goblins-acp--state :error))))
    (insert (propertize (concat "  " (goblins--safe err) "\n\n") 'face 'warning)))
  (when goblins-acp--seq
    (goblins-acp-work--panel)
    (when (equal goblins-acp-view--status "paused")
      (goblins-acp-comint--button "Continue" (lambda (_) (goblins-acp-continue)) 'continue)
      (insert "\n\n"))
    (mapc
     (lambda (item)
       (let* ((id (plist-get item :id)) (form (plist-get item :form))
              (key (plist-get item :block))
              (detail (gethash key goblins-acp--details))
              (blocked (and key (not (consp detail)))))
         (if form
             (insert "╭─\n\n    " (propertize (goblins--safe (plist-get item :title)) 'face 'bold) "\n\n")
           (insert "  " (propertize (goblins--safe (plist-get item :title)) 'face 'warning) "\n"))
         (when key
           (cond
            ((consp detail) (insert "  " (goblins-acp-view--tool-text detail) "\n"))
            (detail (insert "  Loading details…\n"))
            (t (goblins-acp-comint--button "Retry details" (lambda (_) (goblins-acp--fetch key)) (list 'retry id))
               (insert "\n"))))
         (if form
             (goblins-acp-view--form id (plist-get form :schema) blocked)
           ;; Never infer rejection from a label or an unfamiliar kind.
           (mapc (lambda (option)
                   (when (or (not blocked)
                             (member (plist-get option :kind) '("reject_once" "reject_always")))
                     (insert "  ")
                     (goblins-acp-comint--button
                      (goblins--safe (plist-get option :label))
                      (lambda (_)
                        (goblins-acp-view--send
                         "answer" (list :id id :option (plist-get option :id)) nil))
                      (list 'answer id (plist-get option :id)))))
                 (plist-get item :options)))
         (when form (insert "\n\n╰─"))
         (insert "\n\n")))
     (plist-get goblins-acp--state :pending))))

(defun goblins-acp-view-configure (&optional id)
  "Choose a setting and one of the values advertised by the agent."
  (interactive)
  (let* ((controls (plist-get goblins-acp--state :controls))
         (id (or id (goblins-acp-view--choice "Setting: " controls)))
         (control (or (goblins-acp--find id controls) (user-error "Setting unavailable")))
         (value (goblins-acp-view--choice
                 (format "Value (currently %s): " (goblins--safe (plist-get control :value)))
                 (plist-get control :options))))
    (goblins-acp-view--send "configure" (list :id id :value value) nil)))

(defun goblins-acp-view--layout (window)
  "Fit previews to WINDOW and show recent replies above the draft."
  (with-selected-window window
    (let ((restore-cell (goblins-acp-comint--cell-anchor)))
      (goblins-acp-links-resize-tables)
      (when restore-cell (funcall restore-cell)))
    (when goblins-acp-links--cache (agent-shell-markdown-rerender-images))
    (goblins-acp-embed-resize)
    (goblins-acp-view--show-draft)))

(defun goblins-acp-view--show-draft ()
  "Show recent replies above the draft in the selected window."
  ;; Leave readers in history and on question buttons where they are.
  (when (>= (point) (goblins-acp-comint--input))
    ;; Include draft lines below the cursor when they fit.
    (save-excursion
      (goto-char (point-max))
      (recenter -1))
    (when (< (point) (window-start))
      (recenter 0))))

(defun goblins-acp-view--render ()
  (goblins-acp-view--evict)
  (goblins-acp-work--sync)
  (goblins-acp-view--transcript)
  (goblins-acp-embed-sync)
  (when goblins-acp-links--cache (agent-shell-markdown-rerender-images))
  (goblins-acp-view--restore)
  (let ((pending (plist-get goblins-acp--state :pending)))
    (unless (or goblins-acp--seq (equal goblins-acp-view--status "Disconnected"))
      (setq goblins-acp-view--status "Connecting"))
    (when goblins-acp--seq
      (setq goblins-acp-view--status (plist-get goblins-acp--state :status))
      (maphash (lambda (id _)
                 (unless (goblins-acp--find id pending) (remhash id goblins-acp-view--answers)))
               goblins-acp-view--answers)
      (unless (equal pending (car goblins-acp-view--panel))
        (mapc (lambda (item)
                (when-let* ((id (plist-get item :block))
                            ((not (gethash id goblins-acp--details))))
                  (goblins-acp--fetch id)))
              pending)))
    (goblins-acp-work--start-clock)
    ;; Child transcript updates belong to the work buffer. Replacing the
    ;; decision panel on each new part would displace a reader's selection.
    (let ((panel (list pending (mapcar (lambda (item) (plist-put (copy-sequence item) :parts nil))
                                       (goblins-acp-work--running))
                       (plist-get goblins-acp--state :queue)
                       (plist-get goblins-acp--state :commands)
                       (plist-get goblins-acp--state :error)
                       goblins-acp--error goblins-acp-view--status (and goblins-acp--seq t)
                       (mapcar (lambda (item) (gethash (plist-get item :block) goblins-acp--details))
                               pending))))
      (unless (equal panel goblins-acp-view--panel)
        (if goblins-acp--seq
            (goblins-acp-comint--state goblins-acp--state)
          (setq goblins-acp-comint--working nil goblins-acp-comint--queue nil
                goblins-acp-comint--commands nil)
          (goblins-acp-comint--panel))
        (setq goblins-acp-view--panel panel))))
  (when (and goblins-acp--seq (not goblins-acp-view--attached))
    (setq goblins-acp-view--attached t)
    (mapc #'goblins-acp-view--layout (get-buffer-window-list nil nil t)))
  (force-mode-line-update))

(defun goblins-acp-view--schedule ()
  (when goblins-acp--deferred-renders
    (unless (memq (current-buffer) goblins-acp--deferred-renders)
      (nconc goblins-acp--deferred-renders (list (current-buffer)))))
  (unless (or goblins-acp--deferred-renders goblins-acp--timer goblins-acp-view--closing)
    (setq goblins-acp--timer
          (run-at-time
           goblins-acp-render-interval nil
           #'goblins-acp-view--flush (current-buffer)))))

(defun goblins-acp-view--flush (buffer)
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq goblins-acp--timer nil)
      (if (goblins-acp-comint--hold-p)
          (goblins-acp-view--schedule)
        (goblins-acp-view--render)))))

(defun goblins-acp-view--configure-category (category)
  (lambda ()
    (interactive)
    (if-let* ((control (goblins-acp-header-control category)))
        (goblins-acp-view-configure (plist-get control :id))
      (user-error "Agent does not offer %s" category))))

(defvar-keymap goblins-acp-view-mode-map
  "C-c g" (let ((commands (copy-keymap goblins-goblin-mode-command-map)))
            (keymap-set commands "v" #'goblins-acp-send-clipboard-image)
            commands)
  "C-c C-s" #'goblins-acp-view-configure
  "C-c C-v" (goblins-acp-view--configure-category "model")
  "C-c C-t" (goblins-acp-view--configure-category "thought_level")
  "C-c C-m" (goblins-acp-view--configure-category "mode")
  "C-c C-r" #'goblins-acp-continue
  "C-c C-l" #'goblins-acp-load-history
  "C-c C-f" #'goblins-acp-insert-file
  "C-c C-a" #'goblins-acp-attach-file
  "<remap> <agent-shell-send-file>" #'goblins-acp-send-file
  "<remap> <agent-shell-insert-file>" #'goblins-acp-insert-file
  "<remap> <agent-shell-send-other-file>" #'goblins-acp-send-other-file
  "<remap> <agent-shell-send-file-to>" #'goblins-acp-send-file-to
  "<remap> <agent-shell-send-clipboard-image>" #'goblins-acp-send-clipboard-image)

(define-derived-mode goblins-acp-view-mode goblins-acp-comint-mode "Goblin ACP"
  "Edit and navigate an independent live ACP conversation."
  (goblins-acp-model-init)
  (goblins-acp-embed-init)
  (yank-media-handler "image/.*" #'goblins-acp-context--yank)
  (setq-local completion-at-point-functions '(goblins-acp-context-complete)
              goblins-acp-model-request-function #'goblins-acp-view--request
              goblins-acp-model-folded-function #'goblins-acp-view--folded-p
              goblins-acp-model-schedule-function #'goblins-acp-view--schedule
              goblins-acp-view--answers (make-hash-table :test #'equal)
              goblins-acp-comint--render-markdown #'goblins-acp-links-render
              goblins-acp-comint--upload-preview #'goblins-acp-links-upload
              goblins-acp-comint--send #'goblins-acp-view--send
              goblins-acp-comint--panel-extra #'goblins-acp-view--panel-extra
              header-line-format (unless (memq agent-shell-header-style '(nil none))
                                   '(:eval (goblins-acp-header goblins-acp-view--status))))
  (add-hook 'window-size-change-functions #'goblins-acp-view--layout nil t)
  (add-hook 'window-size-change-functions #'goblins-acp-work--refit nil t)
  (add-hook 'window-buffer-change-functions #'goblins-acp-work--refit nil t)
  (add-hook 'window-scroll-functions #'goblins-acp-view--scroll nil t)
  (add-hook 'after-change-functions #'goblins-acp-context--after-edit nil t)
  (add-hook 'post-command-hook #'goblins-acp-view--visibility nil t)
  (add-hook 'kill-buffer-hook #'goblins-acp-view--close nil t)
  (add-hook 'change-major-mode-hook #'goblins-acp-view--close nil t)
  (goblins-acp-view--render))

(defun goblins-acp-view--connect (command)
  (let ((default-directory (expand-file-name "~/")))
    (setq goblins-acp-view--client
          (goblins-acp-client-open
           command
           :snapshot (and goblins--directory (goblins--daemon-destination goblins--directory))
           :on-ready (goblins-acp-view--callback
                      (lambda (client)
                        ;; Exec needs a running sandbox.  Wait for the relay,
                        ;; then connect before requesting the first snapshot.
                        (goblins-acp-links-connect)
                        (when (eq (goblins-acp-client-phase client) 'ready)
                          (goblins-acp-view--snapshot))))
           :on-events (goblins-acp-view--callback #'goblins-acp-model-events)
           :on-close (goblins-acp-view--callback #'goblins-acp-view--disconnected))
          goblins--bridge (goblins-acp-client-process goblins-acp-view--client))))

(defun goblins-acp-view-open (session name cwd &optional display hidden integration)
  "Open SESSION named NAME in an independent viewer for CWD."
  (let* ((source (current-buffer))
         (key (list goblins--directory goblins--instance session))
         (command (append (list goblins-executable) (goblins--daemon-arguments (car key))
                          (list "attach" session "--instance" (nth 1 key))))
         (buffer (generate-new-buffer (format "*Goblin: %s*" name))))
    (condition-case err
        (progn
          (with-current-buffer buffer
            (goblins-acp-view-mode)
            (setq-local default-directory cwd goblins--session-key key goblins--directory (car key)
                        goblins-acp-view--name name goblins-acp-view--source source)
            (goblins-acp-header-init integration)
            (goblins-acp-view--connect command))
          (puthash key buffer goblins--terminal-buffers)
          (unless hidden
            (funcall (or display #'goblins--display-new-agent) buffer)
            (goblins--note-selected (cons (car key) session)))
          (goblins--render-status-buffers)
          buffer)
      (error (kill-buffer buffer) (signal (car err) (cdr err))))))

(defun goblins-acp-open (integration session name cwd &optional display hidden)
  "Attach the ACP viewer for either agent, preserving the original call signature."
  (goblins-acp-view-open session name cwd display hidden integration))

(defun goblins-acp-view (source id)
  "Open an unattached ACP session ID from SOURCE with the independent viewer."
  (interactive
   (let* ((source (goblins--default-source))
          (sessions (cl-remove-if-not
                     (lambda (s) (equal (plist-get s :protocol) "acp"))
                     (goblins--running-sessions (buffer-local-value 'goblins--snapshot source)))))
     (unless sessions (user-error "No running ACP goblins"))
     (list source (cdr (goblins--read-goblin "ACP viewer: " source sessions)))))
  (when (with-current-buffer source (goblins--terminal-buffer id))
    (user-error "This session already has a viewer"))
  (goblins-open-session source id))

(provide 'goblins-acp)
;;; goblins-acp.el ends here
