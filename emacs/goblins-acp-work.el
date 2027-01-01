;;; goblins-acp-work.el --- Child conversations and background commands -*- lexical-binding: t; no-byte-compile: t; -*-

(require 'goblins-acp-model)
(require 'goblins-acp-comint)
(require 'goblins-windows)

(defcustom goblins-acp-show-work-buttons nil
  "Show explicit Open and Stop buttons beside running work."
  :group 'goblins-acp :type 'boolean)
(defcustom goblins-acp-work-placement 'below
  "Where to split the workspace's agent window for a work buffer."
  :group 'goblins-acp :type '(choice (const below) (const right)))

(defvar-local goblins-acp-work--expanded nil)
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

(defun goblins-acp-work--stop ()
  (interactive)
  (let ((item (get-text-property (point) 'goblins-work)))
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
      (dolist (item items)
        (let* ((item item) (start (point)) (id (goblins-acp--id item))
               (seconds (max 0 (- (floor (float-time)) (or (plist-get item :started) (floor (float-time))))))
               (open (lambda (_) (goblins-acp-work--open item))))
          (insert-text-button
           (concat "  " (goblins-acp-work--label item) "  "
                   (truncate-string-to-width (goblins-acp-work--title item)
                                             (max 12 (- (window-body-width) (if goblins-acp-show-work-buttons 48 32)))
                                             nil nil "…")
                   (if (eq t (plist-get item :stopping)) "  Stopping…" "")
                   (propertize (format "  %d:%02d" (/ seconds 60) (% seconds 60)) 'face 'shadow))
           'action open 'face nil 'goblins-action (list 'work id) 'keymap goblins-acp-work--map)
          (when goblins-acp-show-work-buttons
            (insert " ")
            (goblins-acp-comint--button "Open" open (list 'open id))
            (when (and (eq t (plist-get item :cancel)) (not (eq t (plist-get item :stopping))))
              (insert " ")
              (goblins-acp-comint--button "Stop" (lambda (_) (goblins-acp-work--stop)) (list 'stop id))))
          (put-text-property start (point) 'goblins-work item)
          (put-text-property start (point) 'keymap goblins-acp-work--map)
          (put-text-property (+ start 2) (+ start 2 (length (goblins-acp-work--label item)))
                             'face (get-text-property 0 'face (goblins-acp-work--label item)))
          (insert "\n"))))
    (insert "\n")))

(defun goblins-acp-work--name (id)
  (if-let* ((child (cl-find id (plist-get goblins-acp--state :subagents)
                            :key (lambda (c) (plist-get c :sessionId)) :test #'equal)))
      (goblins-acp-work--title child)
    "Parent"))

(defun goblins-acp-work--part (item part)
  (let* ((block (gethash (goblins-acp--id part) goblins-acp--details))
         (role (plist-get part :role))
         (name (goblins-acp-work--title item))
         (parent (goblins-acp-work--name (plist-get item :parentSessionId)))
         (label (pcase role
                  ("message" (concat (goblins-acp-work--name (plist-get part :senderSessionId))
                                     " → " (goblins-acp-work--name (plist-get part :recipientSessionId))))
                  ("answer" (concat name " → " parent))
                  ("prompt" (concat parent " → " name))
                  ("tool" (if (consp block) (goblins-acp-work--title block) "Tool"))
                  (_ (capitalize role)))))
    (concat (propertize label 'face 'bold) "\n"
            (cond ((not (consp block)) "Loading…")
                  ((equal role "tool") (goblins-acp-view--tool-text block))
                  ((string-empty-p (plist-get block :text)) "No text supplied")
                  (t (let ((text (plist-get block :text)))
                       (substring text (min (length text) (or (plist-get part :start) 0))
                                  (min (length text) (or (plist-get part :end) (length text))))))))))

(defun goblins-acp-work--body (item full)
  (if (plist-get item :sessionId)
      (let ((parts (cl-loop for part across (plist-get item :parts)
                            when (or full (member (plist-get part :role) '("answer" "prompt" "message")))
                            collect (goblins-acp-work--part item part))))
        (concat (when-let* ((cwd (plist-get item :cwd))) (concat (goblins--safe cwd) "\n\n"))
                (if parts (string-join parts "\n\n") "No messages")))
    (let ((block (gethash (goblins-acp--id item) goblins-acp--details)))
      (if (not (consp block)) "Loading…"
        (let* ((input (plist-get (plist-get block :detail) :rawInput))
               (command (and (listp input) (plist-get input :command)))
               (output (plist-get block :text)))
          (concat (if (stringp command) command (goblins-acp-work--title item)) "\n\n"
                  (if full output (string-join (last (split-string (string-trim-right output) "\n") 5) "\n"))))))))

(defun goblins-acp-work--heading (work)
  (let ((status (or (plist-get work :stopReason) (plist-get work :status))))
    (concat (goblins-acp-work--label work) "  " (goblins-acp-work--title work)
            (pcase status
              ((or "cancelled" "stopped") " · stopped")
              ((or "error" "failed") " · failed")
              ((or "idle" "end_turn" "completed" "done") " · done")
              (_ "")))))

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
      (goblins--close-work)
    (quit-window t)))

(define-derived-mode goblins-acp-work-mode special-mode "Goblins Work"
  "Read a running or finished assignment or command."
  (keymap-local-set "q" #'goblins-acp-work--quit)
  (keymap-local-set "x" #'goblins-acp-work--stop))

(defun goblins-acp-work--open (item)
  (unless (buffer-live-p goblins-acp-work--buffer)
    (setq goblins-acp-work--buffer (generate-new-buffer (format "*Work %s*" (buffer-name))))
    (let ((parent (current-buffer)))
      (with-current-buffer goblins-acp-work--buffer
        (goblins-acp-work-mode)
        (setq goblins-acp-work--parent parent)
        (add-hook 'kill-buffer-hook
                  (lambda ()
                    (when (buffer-live-p parent)
                      (with-current-buffer parent
                        (setq goblins-acp-work--buffer nil goblins-acp-work--item nil)
                        (goblins-acp-view--schedule)))) nil t))))
  (unless (equal (goblins-acp--id item) (goblins-acp--id goblins-acp-work--item))
    (with-current-buffer goblins-acp-work--buffer (goto-char (point-max))))
  (setq goblins-acp-work--item item)
  (goblins-acp-work--sync)
  (if (goblins--in-workspace-p)
      (goblins--show-work goblins-acp-work--buffer goblins-acp-work-placement)
    (pop-to-buffer goblins-acp-work--buffer)))

(defun goblins-acp-work--refresh (item)
  (let ((text (concat (goblins-acp-work--heading item)
                      (when (eq t (plist-get item :stopping)) "  Stopping…")
                      "\n\n" (goblins-acp-work--body item t))))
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

(defun goblins-acp-work--tick (parent)
  (when (buffer-live-p parent)
    (with-current-buffer parent
      (setq goblins-acp-work--clock nil)
      (when goblins-acp-work--expanded (goblins-acp-view--schedule)))))

(provide 'goblins-acp-work)
;;; goblins-acp-work.el ends here
