;;; goblins-acp-work.el --- Child conversations and background commands -*- lexical-binding: t; no-byte-compile: t; -*-

(require 'goblins-acp-model)
(require 'goblins-acp-comint)
(require 'goblins-windows)

(defcustom goblins-acp-show-work-buttons nil
  "Show explicit Open and Stop buttons beside running work."
  :group 'goblins-acp :type 'boolean)
(defcustom goblins-acp-work-placement 'below
  "Where to split the workspace's agent window for a work buffer.
With `right', split below instead when the agent window is under 100 columns."
  :group 'goblins-acp :type '(choice (const below) (const right)))

(defvar-local goblins-acp-work--expanded nil)
(defvar-local goblins-acp-work--width nil "Width used for the visible running rows.")
(defvar-local goblins-acp-work--buffer nil)
(defvar-local goblins-acp-work--item nil)
(defvar-local goblins-acp-work--followed nil)
(defvar-local goblins-acp-work--clock nil)
(defvar-local goblins-acp-work--parent nil)
(defvar-local goblins-acp-work--last nil)
(defvar goblins-acp-view--expanded)
(defvar goblins-acp-view--panel)

(defun goblins-acp-work--running-p (item)
  (member (plist-get item :status) '("running" "working" "requires_action" "in_progress" "pending")))

(defun goblins-acp-work--running ()
  (append (seq-filter #'goblins-acp-work--running-p (plist-get goblins-acp--state :subagents))
          (append (plist-get goblins-acp--state :tasks) nil)))

(defun goblins-acp-work--label (item)
  (if (or (plist-get item :sessionId) (equal (plist-get item :kind) "subagent"))
      (propertize "Subagent" 'face 'font-lock-type-face)
    (propertize "Task" 'face 'font-lock-function-name-face)))

(defun goblins-acp-work--title (item)
  (goblins--safe (or (plist-get item :title) (plist-get item :sessionId) "Command")))

(defun goblins-acp-work--stop (&optional row)
  (interactive)
  (let ((item (or row (get-text-property (point) 'goblins-work))))
    (with-current-buffer (or goblins-acp-work--parent (current-buffer))
      (let* ((target (or item goblins-acp-work--item))
             (id (plist-get target :sessionId))
             (child (goblins-acp--find (goblins-acp--id target) (goblins-acp-work--running))))
        (cond
         ((not id) (user-error "This agent cannot stop background tasks"))
         ((not child) (user-error "This subagent has finished"))
         ((eq t (plist-get child :stopping)) (message "Already stopping"))
         ((not (eq t (plist-get child :cancel))) (user-error "This subagent cannot be stopped"))
         ((y-or-n-p (format "Stop %s? " (goblins-acp-work--title child)))
          (goblins-acp-view--send "stop" (list :id id) nil)))))))

(defvar-keymap goblins-acp-work--map
  :parent goblins-acp-comint--button-map
  "x" #'goblins-acp-work--stop)

(defun goblins-acp-work--toggle (_button)
  (setq goblins-acp-work--expanded (not goblins-acp-work--expanded)
        goblins-acp-view--panel nil)
  (goblins-acp-view--render))

(defun goblins-acp-work--count (n name)
  (when (> n 0) (format "%d %s%s" n name (if (= n 1) "" "s"))))

(defun goblins-acp-work--elapsed (item)
  (when-let* ((seconds (or (plist-get item :elapsed)
                           (and (goblins-acp-work--running-p item)
                                (when-let* ((start (or (plist-get item :started)
                                                       (plist-get (plist-get item :detail) :started))))
                                  (max 0 (- (floor (float-time)) start)))))))
    (format "%d:%02d" (/ seconds 60) (% seconds 60))))

(defun goblins-acp-work--width ()
  "Fit the shared text to the narrowest window displaying this chat."
  (when-let* ((windows (get-buffer-window-list nil nil t)))
    (apply #'min (mapcar #'window-body-width windows))))

(defun goblins-acp-work--row (item)
  (let* ((start (point)) (id (goblins-acp--id item))
         (label (goblins-acp-work--label item))
         (stopping (eq t (plist-get item :stopping)))
         (suffix (if stopping "  Stopping…" ""))
         (width (max 1 (- (or goblins-acp-work--width 80)
                          (if goblins-acp-show-work-buttons 38 24))))
         (title (truncate-string-to-width (goblins-acp-work--title item)
                                          (max 1 (- width (string-width suffix))) nil nil "…"))
         (open (lambda (_) (goblins-acp-work--open item)))
         (elapsed (format "%8s" (or (goblins-acp-work--elapsed item) ""))))
    (insert-text-button
     (concat (format "  %-8s  " label) title suffix
             (make-string (max 0 (- width (string-width title) (string-width suffix))) ?\s)
             elapsed)
     'action open 'face nil 'goblins-action (list 'work id) 'keymap goblins-acp-work--map)
    (put-text-property (+ start 2) (+ start 2 (length label)) 'face (get-text-property 0 'face label))
    (add-text-properties (- (point) (length elapsed)) (point) (list 'face 'shadow 'goblins-clock item))
    (when goblins-acp-show-work-buttons
      (insert " ")
      (goblins-acp-comint--button "Open" open (list 'open id))
      (when (and (eq t (plist-get item :cancel)) (not stopping))
        (insert " ")
        (goblins-acp-comint--button "Stop" (lambda (_) (goblins-acp-work--stop item)) (list 'stop id))))
    (add-text-properties start (point) (list 'goblins-work item 'keymap goblins-acp-work--map))
    (insert "\n")))

(defun goblins-acp-work--panel ()
  (when-let* ((items (goblins-acp-work--running)))
    (let ((children (seq-count (lambda (it) (plist-get it :sessionId)) items)))
      (insert-text-button
       (concat (if goblins-acp-work--expanded "▾ " "▸ ") "Running  "
               (string-join (delq nil (list (goblins-acp-work--count children "subagent")
                                            (goblins-acp-work--count (- (length items) children) "task")))
                            " · "))
       'action #'goblins-acp-work--toggle 'goblins-action 'running
       'keymap goblins-acp-comint--button-map 'face 'agent-shell-section-heading)
      (insert "\n"))
    (when goblins-acp-work--expanded
      (setq goblins-acp-work--width (goblins-acp-work--width))
      (mapc #'goblins-acp-work--row items))
    (insert "\n")))

(defun goblins-acp-work--refit (window)
  "Resize only the work rows, leaving decisions and queued text intact."
  (with-current-buffer (window-buffer window)
    (when-let* (goblins-acp--seq
                goblins-acp-work--expanded
                (width (goblins-acp-work--width))
                ((not (equal width goblins-acp-work--width)))
                (start (text-property-not-all goblins-acp-comint--panel (goblins-acp-comint--input)
                                              'goblins-work nil)))
      (setq goblins-acp-work--width width)
      (goblins-acp-comint--output
       (lambda ()
         (save-excursion
           (goto-char start)
           ;; The model may already contain a newer, unrendered batch.
           (while-let ((item (get-text-property (point) 'goblins-work)))
             (delete-region (point) (line-beginning-position 2))
             (goblins-acp-work--row item))
           (add-text-properties start (point)
                                '(read-only t field output front-sticky (read-only) rear-nonsticky t))))))))

(defun goblins-acp-work--name (id)
  (if-let* ((child (cl-find id (plist-get goblins-acp--state :subagents)
                            :key (lambda (c) (plist-get c :sessionId)) :test #'equal)))
      (goblins-acp-work--title child)
    "Parent"))

(defvar-local goblins-acp-work--tools nil "Tool IDs expanded in the work view.")

(defvar-keymap goblins-acp-work--button-map
  :parent button-map
  "<mouse-1>" #'push-button
  "TAB" #'forward-button
  "<backtab>" #'backward-button)

(defun goblins-acp-work--tool (block)
  (let* ((id (goblins-acp--id block))
         (open (member id goblins-acp-work--tools))
         (label (goblins-acp-comint--tool-label block))
         (toggle (lambda (_)
                   (with-current-buffer goblins-acp-work--parent
                     (if (member id goblins-acp-work--tools)
                         (setq goblins-acp-work--tools (delete id goblins-acp-work--tools))
                       (push id goblins-acp-work--tools))
                     (goblins-acp-work--refresh goblins-acp-work--item)))))
    (concat (make-text-button
             (concat (if open "▾ " "▸ ") (or label "Tool") "  " (goblins-acp-work--title block))
             nil 'action toggle 'keymap goblins-acp-work--button-map)
            (when open
              (let ((goblins-acp-comint--button-map goblins-acp-work--button-map))
                (concat "\n" (goblins-acp-view--tool-text block)))))))

(defun goblins-acp-work--conversation (item full)
  (let ((name (goblins-acp-work--title item))
        (parent (goblins-acp-work--name (plist-get item :parentSessionId)))
        answer parts)
    (cl-loop for part across (plist-get item :parts)
             for role = (plist-get part :role)
             for block = (gethash (goblins-acp--id part) goblins-acp--details)
             for text = (and (consp block) (plist-get block :text))
             when (or full (member role '("answer" "prompt" "message")))
             do
             (cond
              ((equal role "tool")
               (push (if text (goblins-acp-work--tool block) "Loading…") parts))
              ;; A launch reply can repeat the answer already streamed by the child.
              ((and answer text (equal role "message")
                    (equal (plist-get part :senderSessionId) (plist-get item :sessionId))
                    (equal (plist-get part :recipientSessionId) (plist-get item :parentSessionId))
                    (not (string-empty-p (string-trim text)))
                    (or (equal (string-trim text) (string-trim answer))
                        (string-suffix-p (concat "\n" (string-trim text)) (string-trim-right answer))))
               (setq answer nil))
              (t
               (let ((label (pcase role
                              ("message" (concat (goblins-acp-work--name (plist-get part :senderSessionId))
                                                 " → " (goblins-acp-work--name (plist-get part :recipientSessionId))))
                              ("answer" (concat name " → " parent))
                              ("prompt" (concat parent " → " name))
                              (_ (capitalize role)))))
                 (setq answer (and (equal role "answer") text))
                 (push (concat (propertize label 'face 'bold) "\n"
                               (cond ((not text) "Loading…")
                                     ((string-empty-p text) "No text supplied")
                                     (t (substring text (min (length text) (or (plist-get part :start) 0))
                                                   (min (length text) (or (plist-get part :end) (length text)))))))
                       parts)))))
    (concat (when-let* ((cwd (plist-get item :cwd))) (concat (goblins--safe cwd) "\n\n"))
            (if parts (string-join (nreverse parts) "\n\n") "No messages"))))

(defun goblins-acp-work--body (item full)
  (if (plist-get item :sessionId)
      (goblins-acp-work--conversation item full)
    (let ((block (gethash (goblins-acp--id item) goblins-acp--details)))
      (if (not (consp block)) "Loading…"
        (let* ((input (plist-get (plist-get block :detail) :rawInput))
               (command (and (listp input) (plist-get input :command)))
               (output (plist-get block :text)))
          (concat "$ " (if (stringp command) command (goblins-acp-work--title item)) "\n\n"
                  (if full output
                    (let ((lines (split-string (string-trim-right output) "\n")))
                      (concat (when (length> lines 5) "…\n") (string-join (last lines 5) "\n"))))))))))

(defun goblins-acp-work--heading (work)
  (let* ((status (or (plist-get work :stopReason) (plist-get work :status)))
         (outcome (cond ((eq t (plist-get work :stopping)) "Stopping…")
                        ((goblins-acp-work--running-p work) "running")
                        ((member status '("cancelled" "stopped")) "stopped")
                        ((member status '("error" "failed")) "failed")
                        ((member status '("idle" "end_turn" "completed" "done")) "done")
                        (t "ended")))
         (mark (pcase outcome
                 ("done" (goblins-acp-comint--tool-label '(:status "completed")))
                 ("failed" (goblins-acp-comint--tool-label '(:status "failed")))
                 ("stopped" (propertize "■" 'face 'warning))
                 ("ended" (propertize "–" 'face 'shadow)))))
    (concat (and mark (concat mark " ")) (goblins-acp-work--label work) "  "
            (goblins-acp-work--title work) " · " outcome
            (when-let* ((time (goblins-acp-work--elapsed work))) (concat "  " time)))))

(defun goblins-acp-work--summary (block)
  (let ((work (plist-get block :work)))
    (concat (plist-get block :summary) "\n\n"
            (with-temp-buffer
              (insert-text-button (if (plist-get work :sessionId) "Open conversation" "Full output")
                                  'action (lambda (_) (goblins-acp-work--open work))
                                  'keymap goblins-acp-comint--button-map)
              (buffer-string)))))

(defun goblins-acp-work--quit ()
  (interactive)
  (if (eq (goblins--window-key (selected-window)) 'work)
      (progn
        (goblins--close-work)
        (select-window (goblins--agent-window)))
    (quit-window t)))

(define-derived-mode goblins-acp-work-mode special-mode "Goblins Work"
  "Read a running or finished assignment or command."
  (keymap-local-set "TAB" #'forward-button)
  (keymap-local-set "<backtab>" #'backward-button)
  (keymap-local-set "q" #'goblins-acp-work--quit)
  (keymap-local-set "x" #'goblins-acp-work--stop))

(with-eval-after-load 'evil
  (evil-set-initial-state 'goblins-acp-work-mode 'motion)
  (evil-define-key* 'motion goblins-acp-work-mode-map
    (kbd "q") #'goblins-acp-work--quit
    (kbd "x") #'goblins-acp-work--stop
    (kbd "TAB") #'forward-button
    (kbd "<backtab>") #'backward-button
    (kbd "RET") #'push-button))

(defun goblins-acp-work--open (item)
  (unless goblins-acp--seq (user-error "Wait for a connected viewer"))
  (unless (buffer-live-p goblins-acp-work--buffer)
    (setq goblins-acp-work--buffer (generate-new-buffer "*Goblin work*"))
    (let ((parent (current-buffer)))
      (with-current-buffer goblins-acp-work--buffer
        (goblins-acp-work-mode)
        (setq goblins-acp-work--parent parent)
        (add-hook 'kill-buffer-hook
                  (lambda ()
                    (when (buffer-live-p parent)
                      (with-current-buffer parent
                        (setq goblins-acp-work--buffer nil goblins-acp-work--item nil goblins-acp-work--tools nil)
                        (goblins-acp-view--schedule)))) nil t))))
  (unless (equal (goblins-acp--id item) (goblins-acp--id goblins-acp-work--item))
    (let ((name (format "*Goblin work: %s: %s*"
                        (or goblins-acp-view--name (string-trim (buffer-name) "[*]+" "[*]+"))
                        (goblins-acp-work--title item))))
      (with-current-buffer goblins-acp-work--buffer
        (setq goblins-acp-work--last nil)
        (rename-buffer name t)
        (goto-char (point-max))
        (dolist (window (get-buffer-window-list nil nil t))
          (set-window-point window (point-max))))))
  (setq goblins-acp-work--item item)
  (goblins-acp-work--sync)
  (goblins-acp-work--start-clock)
  (if (goblins--in-workspace-p)
      (goblins--show-work goblins-acp-work--buffer goblins-acp-work-placement)
    (pop-to-buffer goblins-acp-work--buffer)))

(defun goblins-acp-work--header (item)
  (with-current-buffer goblins-acp-work--buffer
    (setq header-line-format (list "  " (string-replace "%" "%%" (goblins-acp-work--heading item))))
    (force-mode-line-update)))

(defun goblins-acp-work--refresh (item)
  (goblins-acp-work--header item)
  (let ((text (goblins-acp-work--body item t)))
    (with-current-buffer goblins-acp-work--buffer
      (unless (equal text goblins-acp-work--last)
        (let ((inhibit-read-only t) (here (point)) (follow (eobp))
              (windows (mapcar (lambda (w) (list w (window-point w) (window-start w)
                                                  (= (window-point w) (point-max))))
                               (get-buffer-window-list nil nil t))))
          (setq goblins-acp-work--last text)
          (erase-buffer)
          (insert text)
          (unless follow (goto-char (min here (point-max))))
          (pcase-dolist (`(,window ,pos ,start ,at-end) windows)
            (set-window-point window (if at-end (point-max) (min pos (point-max))))
            (unless at-end (set-window-start window (min start (point-max)) t))))))))

(defun goblins-acp-work--sync ()
  "Subscribe to the parts needed by open work and expanded summaries."
  (when goblins-acp--seq
    (let ((children (plist-get goblins-acp--state :subagents)) wanted)
      (when goblins-acp-work--item
        (let ((id (goblins-acp--id goblins-acp-work--item)))
          (let ((detail (gethash id goblins-acp--details)))
            (setq goblins-acp-work--item (or (goblins-acp--find id children)
                                             (and (consp detail) (equal (plist-get detail :kind) "task") detail)
                                             goblins-acp-work--item)))
          (push id wanted)))
      (mapc (lambda (child)
              (let* ((id (goblins-acp--id child))
                     (full (equal id (goblins-acp--id goblins-acp-work--item))))
                (when (or full (member id goblins-acp-view--expanded))
                  (cl-loop for part across (plist-get child :parts)
                           when (or full (member (plist-get part :role) '("answer" "prompt" "message")))
                           do (cl-pushnew (goblins-acp--id part) wanted :test #'equal)))))
            children)
      (dolist (id goblins-acp-work--followed)
        (unless (or (member id wanted) (member id goblins-acp-view--expanded)
                    (seq-some (lambda (p) (equal id (plist-get p :block))) (plist-get goblins-acp--state :pending)))
          (goblins-acp--collapse id)))
      (setq goblins-acp-work--followed wanted)
      (dolist (id wanted)
        (unless (gethash id goblins-acp--details) (goblins-acp--fetch id)))
      (when goblins-acp-work--item (goblins-acp-work--refresh goblins-acp-work--item)))))

(defun goblins-acp-work--start-clock ()
  (when (and goblins-acp--seq (not goblins-acp-work--clock)
             (or (goblins-acp-work--running-p goblins-acp-work--item)
                 (and goblins-acp-work--expanded (goblins-acp-work--running))))
    (setq goblins-acp-work--clock (run-at-time 1 nil #'goblins-acp-work--tick (current-buffer)))))

(defun goblins-acp-work--tick (parent)
  "Update only clock displays, leaving the draft and decision text in place."
  (when (buffer-live-p parent)
    (with-current-buffer parent
      (setq goblins-acp-work--clock nil)
      (when goblins-acp--seq
        (when goblins-acp-work--expanded
          (save-excursion
            (goto-char goblins-acp-comint--panel)
            (with-silent-modifications
              (let ((inhibit-read-only t) match)
                (while (and (< (point) (goblins-acp-comint--input))
                            (setq match (text-property-search-forward 'goblins-clock)))
                  (put-text-property (prop-match-beginning match) (prop-match-end match) 'display
                                     (format "%8s" (or (goblins-acp-work--elapsed (prop-match-value match)) ""))))))))
        (when goblins-acp-work--item (goblins-acp-work--header goblins-acp-work--item))
        (goblins-acp-work--start-clock)))))

(provide 'goblins-acp-work)
;;; goblins-acp-work.el ends here
