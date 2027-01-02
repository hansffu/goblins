;;; goblins-acp-comint.el --- ACP transcript and draft editing -*- lexical-binding: t; no-byte-compile: t; -*-

;; Load this only on demand.  The optional UI libraries
;; may load shell-maker, but this buffer has no shell or agent-shell session.

(require 'comint)
(require 'face-remap)
(require 'text-property-search)
(require 'goblins-acp-generated)
(require 'agent-shell)
(require 'agent-shell-ui)
(require 'agent-shell-chat-mode)
(require 'agent-shell-list-edit)
(require 'agent-shell-markdown)

(defvar-local goblins-acp-comint--pipe nil)
(defvar-local goblins-acp-comint--panel nil "Start of the queue and live prompt.")
(defvar-local goblins-acp-comint--queue nil)
(defvar-local goblins-acp-comint--working nil)
(defvar-local goblins-acp-comint--send nil "Function accepting METHOD, PARAMS and RESTORE.")
(defvar-local goblins-acp-comint--panel-extra nil "Optional function drawing pending decisions.")
(defvar-local goblins-acp-comint--commands nil)
(defvar-local goblins-acp-comint--render-markdown nil)
(defvar-local goblins-acp-comint--upload-preview nil)
(defvar-local goblins-acp-comint--thumbnails nil
  "Clickable image references uploaded in this buffer.")

(defcustom goblins-acp-image-max-height 20
  "Maximum height in lines for new inline image previews.
Set to nil to leave height to the renderer.  Width limits still apply.
Reattach to apply a change to previously rendered messages."
  :group 'goblins-acp
  :type '(choice (const :tag "Renderer default" nil)
                 (restricted-sexp :tag "Lines" :value 20
                                  :match-alternatives
                                  ((lambda (n) (and (integerp n) (> n 0)))))))

(defun goblins-acp-comint-preview-height ()
  "Return the chat's preview height limit in pixels, or nil."
  (when goblins-acp-image-max-height
    (* goblins-acp-image-max-height
       (frame-char-height (window-frame (get-buffer-window nil t))))))

(defun goblins-acp-comint--with-thumbnails (text &optional queue-id)
  "Restore previews in echoed user TEXT, preserving QUEUE-ID for navigation."
  (if (or goblins-acp-comint--thumbnails goblins-acp-comint--upload-preview)
      (replace-regexp-in-string
       "@/tmp/goblins-chat-[[:alnum:]]+\\.[[:alnum:]+-]+"
       (lambda (path)
         (if-let* ((link (or (car (member path goblins-acp-comint--thumbnails))
                             (and goblins-acp-comint--upload-preview
                                  ;; Keep the replacement bounds across TRAMP and Markdown.
                                  (save-match-data
                                    (funcall goblins-acp-comint--upload-preview path))))))
             (if queue-id
                 (propertize link 'goblins-action (list 'thumbnail queue-id path))
               link)
           path))
       text t t)
    text))

(defun goblins-acp-comint--input ()
  (process-mark goblins-acp-comint--pipe))

(defun goblins-acp-comint--draft ()
  (buffer-substring-no-properties (goblins-acp-comint--input) (point-max)))

(defun goblins-acp-comint--move-undo (records delta)
  "Move draft undo RECORDS by DELTA when output moves the prompt.
The transcript never records edits.  Keep the undo list cells themselves
because Emacs uses their identity to recognize redo history."
  (let ((tail records))
    (while (consp tail)
      (pcase (car tail)
        ((pred integerp) (cl-incf (car tail) delta))
        (`(,(pred integerp) . ,(pred integerp))
         (cl-incf (caar tail) delta)
         (cl-incf (cdar tail) delta))
        (`(,(pred stringp) . ,(pred integerp))
         ;; A negative position restores point after the deleted text.
         (cl-incf (cdar tail) (if (< (cdar tail) 0) (- delta) delta)))
        (`(nil ,_ ,_ ,_ . ,_)
         (cl-incf (nth 3 (car tail)) delta)
         (cl-incf (cddddr (car tail)) delta)))
      (setq tail (cdr tail)))))

(defun goblins-acp-comint--shift-draft-undo (old)
  "Adjust undo positions after transcript changes moved the draft from OLD."
  (let ((input (goblins-acp-comint--input)))
    (unless (or (= old input) (eq buffer-undo-list t))
      (goblins-acp-comint--move-undo buffer-undo-list (- input old))
      ;; Ordinary undo shares the original list.  Region undo keeps
      ;; separate, position-adjusted records for the selected edits.
      (when undo-in-region
        (goblins-acp-comint--move-undo pending-undo-list (- input old))))))

(defun goblins-acp-comint--action-position (action)
  "Find ACTION after a redraw, falling back to the protected prompt.
RET on a vanished action must never submit an unfinished draft."
  (save-excursion
    (goto-char goblins-acp-comint--panel)
    (if-let* ((match (text-property-search-forward 'goblins-action action #'equal)))
        (prop-match-beginning match)
      (1- (goblins-acp-comint--input)))))

(defun goblins-acp-comint--output (draw &optional replace-from restore-row)
  "Run DRAW before the queue, replacing a streaming block from REPLACE-FROM."
  (let* ((input (goblins-acp-comint--input))
         (old (marker-position input))
         (offset (and (>= (point) old) (- (point) old)))
         ;; Markers track edits above the reader.  Inside a replaced
         ;; block, keep absolute positions instead of collapsing to its start.
         (anchor (lambda (pos &optional cursor)
                   (cond
                    ((and replace-from (<= replace-from pos) (< pos goblins-acp-comint--panel))
                     (if restore-row (funcall restore-row pos) pos))
                    ((and cursor (not replace-from) (get-text-property pos 'goblins-action))
                     (let ((action (get-text-property pos 'goblins-action)))
                       (lambda () (goblins-acp-comint--action-position action))))
                    ;; Keep the top of a long form in place across toggles.
                    ((and (not cursor) (not replace-from)
                          (<= goblins-acp-comint--panel pos) (< pos old))
                     (lambda () (if (< pos input) pos goblins-acp-comint--panel)))
                    (t (copy-marker pos (and cursor (>= pos goblins-acp-comint--panel)))))))
         (resolve (lambda (pos) (min (if (functionp pos) (funcall pos) pos) (point-max))))
         (here (funcall anchor (point) t))
         (selection (and (mark t) (funcall anchor (mark t) t)))
         (windows (mapcar (lambda (w)
                            (list w (funcall anchor (window-start w))
                                  (funcall anchor (window-point w) t)))
                          (get-buffer-window-list nil nil t))))
    (let ((inhibit-read-only t) (buffer-undo-list t))
      (goto-char (or replace-from goblins-acp-comint--panel))
      (when replace-from (delete-region (point) goblins-acp-comint--panel))
      (let ((start (point)))
        (funcall draw)
        (add-text-properties start (point) '(read-only t field output front-sticky (read-only)))
        (set-marker goblins-acp-comint--panel (point))))
    (goblins-acp-comint--shift-draft-undo old)
    (when selection
      (set-marker (mark-marker) (funcall resolve selection)))
    (pcase-dolist (`(,window ,start ,pos) windows)
      (set-window-point window (funcall resolve pos))
      (set-window-start window (funcall resolve start) t))
    (goto-char (if offset (+ input offset) (funcall resolve here)))))

(defun goblins-acp-comint--source (name)
  "Describe a message that the MCP App of server NAME sent."
  (concat "MCP App · " (goblins--safe name)))

(defun goblins-acp-comint--badge (role &optional steered source)
  "Label a speaker.  SOURCE names the MCP App that spoke instead of the user."
  (insert (funcall agent-shell-chat-label-function
                   `((:role . ,role)
                     (:text . ,(cond (source (goblins-acp-comint--source source))
                                     ((eq role 'user) "Me")
                                     (t "Agent")))
                     (:steered . ,steered)))
          "\n\n"))

(defun goblins-acp-comint--markdown (text complete)
  (let ((start (point))
        (agent-shell-markdown-render-functions nil))
    (insert text)
    (save-restriction
      (narrow-to-region start (point))
      (funcall goblins-acp-comint--render-markdown complete)
      (goto-char (point-min))
      (while (< (point) (point-max))
        (unless (get-text-property (point) 'line-prefix)
          (put-text-property (point) (line-end-position) 'line-prefix "  "))
        (unless (get-text-property (point) 'wrap-prefix)
          (put-text-property (point) (line-end-position) 'wrap-prefix "  "))
        (forward-line 1))
      (goto-char (point-max)))))

(defun goblins-acp-comint--tool-label (block)
  (let* ((status (pcase (plist-get block :status)
                   ((or "running" "working") "in_progress")
                   ((and value (or "pending" "in_progress" "completed" "failed")) value)
                   (_ nil)))
         (label (funcall agent-shell-status-kind-label-function status (plist-get block :category))))
    ;; The upstream formatter uses font-lock-face.  No font-lock pass runs
    ;; over the transcript in this mode.
    (when label
      (setq label (copy-sequence label))
      (let ((i 0))
        (while (< i (length label))
          (let ((end (next-single-property-change i 'font-lock-face label (length label))))
            (when-let* ((face (get-text-property i 'font-lock-face label)))
              (put-text-property i end 'face face label))
            (setq i end)))))
    label))

(defvar-keymap goblins-acp-comint--button-map
  :parent button-map
  "<mouse-1>" #'push-button
  "TAB" #'goblins-acp-comint-next
  "<backtab>" #'goblins-acp-comint-previous)

(defun goblins-acp-comint--button (label action &optional id)
  (insert-text-button
   (concat " " label " ") 'face '(:box (:line-width -1))
   'keymap goblins-acp-comint--button-map
   'action action 'goblins-action id))

(defvar-local goblins-acp-comint--indent nil)

(defun goblins-acp-comint--empty-line (_beg end _old)
  ;; At end of buffer there is no character to carry a line prefix.
  (when (and goblins-acp-comint--indent (not (buffer-narrowed-p)) (= end (point-max)))
    (overlay-put goblins-acp-comint--indent 'after-string
                 (when (eq (char-before end) ?\n)
                   (concat (overlay-get goblins-acp-comint--indent 'line-prefix)
                           (propertize " " 'cursor t))))))

(defvar-local goblins-acp-comint--spinner nil)
(defvar-local goblins-acp-comint--heartbeat nil)

(defun goblins-acp-comint--spin (buffer)
  "Animate the prompt without editing the transcript or draft."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when-let* ((overlay goblins-acp-comint--spinner))
        (let* ((frames (if (boundp 'agent-shell-prompt-busy-frames)
                           agent-shell-prompt-busy-frames '("|" "/" "-" "\\")))
               (frames (if (functionp frames) (funcall frames) frames))
               (index (or (overlay-get overlay 'frame) 0))
               (frame (cond ((stringp frames) frames)
                            ((length> frames 0) (elt frames (mod index (length frames))))
                            (t " "))))
          (overlay-put overlay 'frame (1+ index))
          (overlay-put overlay 'display (propertize frame 'face 'agent-shell-secondary)))))))

(defun goblins-acp-comint--stop-spinner ()
  (when goblins-acp-comint--heartbeat (cancel-timer goblins-acp-comint--heartbeat))
  (when goblins-acp-comint--spinner (delete-overlay goblins-acp-comint--spinner))
  (setq goblins-acp-comint--heartbeat nil goblins-acp-comint--spinner nil))

(defun goblins-acp-comint--update-spinner (start)
  (if (not goblins-acp-comint--working)
      (goblins-acp-comint--stop-spinner)
    (unless goblins-acp-comint--spinner
      (setq goblins-acp-comint--spinner (make-overlay start (1+ start))
            goblins-acp-comint--heartbeat
            (run-at-time 0.15 0.15 #'goblins-acp-comint--spin (current-buffer)))
      (goblins-acp-comint--spin (current-buffer)))
    (move-overlay goblins-acp-comint--spinner start (1+ start))))

(defun goblins-acp-comint--panel ()
  (goblins-acp-comint--output
   (lambda ()
     (let ((start (point)) (input (goblins-acp-comint--input)))
       (delete-region start input)
       (when goblins-acp-comint--panel-extra (funcall goblins-acp-comint--panel-extra))
       (dolist (item goblins-acp-comint--queue)
         (let* ((id (plist-get item :id))
                (label "  Queued ")
                (indent (make-string (string-width label) ?\s)))
           (insert (propertize label 'face 'agent-shell-section-heading)
                   (if-let* ((source (plist-get item :source)))
                       (propertize (format "[%s] " (goblins-acp-comint--source source))
                                   'face 'agent-shell-secondary)
                     "")
                   (propertize (goblins-acp-comint--with-thumbnails (plist-get item :text) id)
                               'line-prefix indent 'wrap-prefix indent))
           (dolist (label '("Edit" "Remove"))
             (let ((edit (equal label "Edit")))
               (insert " ")
               (goblins-acp-comint--button
                label (lambda (_)
                        (funcall goblins-acp-comint--send "remove" (list :id id) edit)
                        (goto-char (point-max)))
                (list 'queue id label))))
           (insert "\n\n")))
       (goblins-acp-comint--badge 'user)
       (let ((prompt "  ❯ "))
         (insert prompt)
         (goblins-acp-comint--update-spinner (- (point) (length prompt)))
         ;; Keep indentation out of history, copied text and requests.
         (unless goblins-acp-comint--indent
           (setq goblins-acp-comint--indent (make-overlay (point) (point-max) nil nil t)))
         (move-overlay goblins-acp-comint--indent (point) (point-max))
         (dolist (prop '(line-prefix wrap-prefix))
           (overlay-put goblins-acp-comint--indent prop (make-string (string-width prompt) ?\s))))
       (add-text-properties start (point)
                            '(read-only t field output front-sticky (read-only) rear-nonsticky t))
       (set-marker input (point))
       (goto-char start)))))

(defun goblins-acp-comint--state (state)
  (goblins-acp-read-state state)
  (setq goblins-acp-comint--working (equal (plist-get state :status) "working")
        goblins-acp-comint--queue (append (plist-get state :queue) nil)
        goblins-acp-comint--commands (mapcar (lambda (c) (concat "/" (plist-get c :name)))
                                           (plist-get state :commands)))
  (goblins-acp-comint--panel))

(defun goblins-acp-comint-submit (&optional steer)
  "Submit the draft or queue it during a reply.  With STEER, redirect work."
  (interactive)
  (let* ((text (goblins-acp-comint--draft))
         (redirect (and steer goblins-acp-comint--working)))
    (unless (or (and redirect goblins-acp-comint--queue) (string-match-p "\\S-" text))
      (user-error "Nothing to send"))
    (funcall goblins-acp-comint--send (if redirect "steer" "submit") (list :text text) nil)
    (unless (string-empty-p text) (comint-add-to-input-history text))
    (setq comint-input-ring-index nil comint-stored-incomplete-input nil)
    (delete-region (goblins-acp-comint--input) (point-max))
    (goto-char (point-max))
    (setq buffer-undo-list nil)
    (setq-local pending-undo-list nil)))

(defun goblins-acp-comint-steer ()
  "Send the queue and draft to the active turn."
  (interactive)
  (goblins-acp-comint-submit t))

(defun goblins-acp-comint-interrupt ()
  "Stop the reply and return queued prompts to the draft."
  (interactive)
  (funcall goblins-acp-comint--send "interrupt" nil t))

(defun goblins-acp-comint--complete ()
  (when (> (point) (goblins-acp-comint--input))
    (let ((end (point)))
      (save-excursion
        (skip-chars-backward "^ \t\n" (goblins-acp-comint--input))
        (pcase (char-after)
          (?/ (list (point) end goblins-acp-comint--commands))
          (?@ (when (< (point) end) (list (1+ (point)) end #'completion-file-name-table))))))))

(defun goblins-acp-comint--visible-button (move)
  "Skip links inside folded headings when moving with MOVE."
  (let ((button (funcall move (point))))
    (while (and button (invisible-p (button-start button)))
      (setq button (funcall move (button-start button))))
    button))

(defun goblins-acp-comint-next ()
  "Complete input or visit the next activity or queue action."
  (interactive)
  (if (and (not (eq (bound-and-true-p evil-state) 'normal))
           (>= (point) (goblins-acp-comint--input)) (goblins-acp-comint--complete))
      (completion-at-point)
    (when (>= (point) (goblins-acp-comint--input)) (goto-char (point-min)))
    (let ((button (goblins-acp-comint--visible-button #'next-button))
          (block (agent-shell-ui-forward-block)))
      (cond ((and button (or (not block) (< (button-start button) block)))
             (goto-char (button-start button)))
            ((not block) (goto-char (goblins-acp-comint--input)))))))

(defun goblins-acp-comint-previous ()
  "Visit the previous queue action or activity."
  (interactive)
  (let ((button (goblins-acp-comint--visible-button #'previous-button))
        (block (agent-shell-ui-backward-block)))
    (cond ((and button (or (not block) (> (button-start button) block)))
           (goto-char (button-start button)))
          ((not block) (goto-char (point-max))))))

(defun goblins-acp-comint-previous-prompt ()
  "Jump to the preceding submitted prompt."
  (interactive)
  (text-property-search-backward 'goblins-acp-comint-prompt t t t))

(defun goblins-acp-comint-next-prompt ()
  "Jump to the next submitted prompt or the live draft."
  (interactive)
  (when (< (point) (goblins-acp-comint--input))
    (if-let* ((match (text-property-search-forward 'goblins-acp-comint-prompt t t t)))
        (goto-char (prop-match-beginning match))
      (goto-char (goblins-acp-comint--input)))))

(defvar-local goblins-acp-comint--cell-overlays nil)

(defun goblins-acp-comint--cell-line ()
  "Return the cell spans on this physical line, excluding styled borders."
  (let ((end (line-end-position)) left cells)
    (save-excursion
      (beginning-of-line)
      (while (re-search-forward "[│|]" end t)
        ;; A literal pipe in the text is not a column boundary.
        (when (eq (get-text-property (1- (point)) 'face) 'agent-shell-markdown-table-border)
          (when (and left (< left (1- (point))))
            (push (cons left (1- (point))) cells))
          (setq left (point)))))
    (nreverse cells)))

(defun goblins-acp-comint--cell ()
  "Return one span per wrapped line of the cell under point."
  (when (and (< (point) goblins-acp-comint--panel)
             (get-text-property (point) 'agent-shell-markdown-table-source)
             (not (invisible-p (point))))
    (save-excursion
      (save-match-data
        (when-let* ((column (cl-position-if
                             (lambda (span) (and (<= (car span) (point)) (< (point) (cdr span))))
                             (goblins-acp-comint--cell-line))))
          ;; Only the first physical line of a row has cell starts.
          (cl-flet ((first-line-p ()
                      (text-property-any (line-beginning-position) (line-end-position)
                                         'agent-shell-markdown-table-cell-start t)))
            (while (and (not (first-line-p)) (zerop (forward-line -1))
                        (get-text-property (point) 'agent-shell-markdown-table-source)))
            (when (first-line-p)
              (cl-loop for span = (nth column (goblins-acp-comint--cell-line))
                       while span collect span
                       while (and (zerop (forward-line 1)) (not (first-line-p))
                                  (get-text-property (point) 'agent-shell-markdown-table-source))))))))))

(defun goblins-acp-comint--highlight-cell ()
  "Follow point with a window-local highlight across the complete cell."
  (unless (cl-some (lambda (overlay)
                     (and (overlay-buffer overlay)
                          (eq (overlay-get overlay 'window) (selected-window))
                          (<= (overlay-start overlay) (point))
                          (< (point) (overlay-end overlay))))
                   goblins-acp-comint--cell-overlays)
    (mapc #'delete-overlay goblins-acp-comint--cell-overlays)
    (setq goblins-acp-comint--cell-overlays nil)
    (dolist (span (goblins-acp-comint--cell))
      (let ((overlay (make-overlay (car span) (cdr span))))
        (overlay-put overlay 'face (if (facep 'agent-shell-markdown-table-active-cell)
                                       'agent-shell-markdown-table-active-cell 'highlight))
        (overlay-put overlay 'window (selected-window))
        (overlay-put overlay 'evaporate t)
        (push overlay goblins-acp-comint--cell-overlays)))
    (when (and goblins-acp-comint--cell-overlays (not (button-at (point))))
      (message "Press RET to copy cell"))))

(defun goblins-acp-comint--cell-anchor ()
  "Remember the logical cell across a table reflow, even with duplicate text."
  (when-let* ((spans (goblins-acp-comint--cell))
              ((not (equal (get-text-property (point) 'agent-shell-markdown-table-width)
                           (window-body-width nil t)))))
    (let ((start (copy-marker (previous-single-property-change
                               (1+ (point)) 'agent-shell-markdown-table-source nil (point-min))))
          (count 0))
      (save-excursion
        (goto-char start)
        (while (and (<= (point) (caar spans))
                    (text-property-search-forward 'agent-shell-markdown-table-cell-start t t))
          (cl-incf count)))
      (lambda ()
        (goto-char start)
        (dotimes (_ count)
          (text-property-search-forward 'agent-shell-markdown-table-cell-start t t))
        (when (> count 0) (backward-char))
        (goblins-acp-comint--highlight-cell)))))

(defun goblins-acp-comint--copy-cell ()
  "Copy the rendered cell, including on older Agent Shell releases."
  (when-let* ((spans (goblins-acp-comint--cell)))
    (if (fboundp 'agent-shell-markdown-copy-table-cell-at-point)
        (agent-shell-markdown-copy-table-cell-at-point)
      (kill-new (string-join
                 (cl-loop for (start . end) in spans
                          for text = (string-trim (buffer-substring-no-properties start end))
                          unless (string-empty-p text) collect text)
                 " "))
      (message "Table cell copied"))
    t))

(defun goblins-acp-comint-return ()
  "Activate a button, copy a table cell or submit from the prompt."
  (interactive)
  (cond ((button-at (point)) (push-button))
        ((goblins-acp-comint--copy-cell))
        ((eq (key-binding (kbd "RET")) #'agent-shell-ui-toggle-fragment)
         (call-interactively #'agent-shell-ui-toggle-fragment))
        ((>= (point) (goblins-acp-comint--input)) (goblins-acp-comint-submit))
        (t (goto-char (point-max)))))

(defun goblins-acp-comint--continue-list ()
  "Continue a typed list in the draft, excluding the prompt and transcript."
  (let ((start (goblins-acp-comint--input)))
    (when (and (> (point) start) (eq (char-before) ?\n))
      (save-restriction
        (narrow-to-region start (point-max))
        (if (fboundp 'agent-shell-list-edit-continue-item)
            (agent-shell-list-edit-continue-item)
          ;; Older Agent Shell inserts the newline itself.
          (let ((post-self-insert-hook nil))
            (delete-char -1)
            (agent-shell-list-edit-newline)))))
    (goblins-acp-comint--empty-line nil (point) nil)))

(defun goblins-acp-comint--typed-newline ()
  (when (eq last-command-event ?\n)
    (goblins-acp-comint--continue-list)))

(defun goblins-acp-comint--open-below ()
  ;; Evil's `o' inserts a literal newline without post-self-insert-hook.
  (when (eq this-command 'evil-open-below)
    (goblins-acp-comint--continue-list)))

(defvar-keymap goblins-acp-comint-mode-map
  "RET" #'goblins-acp-comint-return
  "M-RET" #'goblins-acp-comint-steer
  "C-j" #'newline
  "S-<return>" #'newline
  "C-c C-c" #'goblins-acp-comint-interrupt
  "TAB" #'goblins-acp-comint-next
  "<backtab>" #'goblins-acp-comint-previous
  "C-d" #'delete-char
  "<remap> <comint-accumulate>" #'newline
  "<remap> <comint-send-input>" #'goblins-acp-comint-submit
  "<remap> <comint-delete-output>" #'ignore
  "<remap> <comint-clear-buffer>" #'ignore
  "<remap> <comint-send-eof>" #'ignore
  "<remap> <comint-quit-subjob>" #'ignore
  "<remap> <comint-kill-subjob>" #'ignore
  "<remap> <comint-stop-subjob>" #'ignore)

(with-eval-after-load 'evil
  ;; Physical Return must be a command even if Evil intercepts the cell map.
  (evil-define-key* '(normal insert) goblins-acp-comint-mode-map
    (kbd "RET") #'goblins-acp-comint-return
    (kbd "<return>") #'goblins-acp-comint-return)
  (evil-define-key* 'normal goblins-acp-comint-mode-map
    (kbd "g k") #'goblins-acp-comint-previous-prompt
    (kbd "g j") #'goblins-acp-comint-next-prompt
    (kbd "<tab>") #'goblins-acp-comint-next
    (kbd "TAB") #'goblins-acp-comint-next
    (kbd "<backtab>") #'goblins-acp-comint-previous))

(defun goblins-acp-comint--hold-p ()
  "Keep positions stable until a mouse gesture or Evil edit finishes."
  (and (eq (current-buffer) (window-buffer))
       (or (and this-command (eq this-command (bound-and-true-p evil-this-operator)))
           (eq track-mouse 'drag-tracking)
           (memq this-command '(mouse-drag-region evil-mouse-drag-region)))))

(define-derived-mode goblins-acp-comint-mode comint-mode "Goblin chat"
  "Display a Goblins transcript with a protected prompt and editable draft."
  (when (or (> (buffer-size) 0) (get-buffer-process (current-buffer)))
    (user-error "Open a fresh Goblins chat buffer"))
  ;; Comint fontification would erase the badges and Markdown faces.
  (setq-local font-lock-defaults nil)
  (font-lock-mode -1)
  ;; Draw borders inside the line so scrolling past a badge keeps the
  ;; prompt at the same height as scrolling past ordinary text.
  (dolist (face '(agent-shell-chat-me-label agent-shell-chat-agent-label))
    (face-remap-add-relative face :box '(:line-width -1)))
  (agent-shell-ui-mode 1)
  (visual-line-mode 1)
  (electric-indent-local-mode -1)
  ;; A timer may update this chat while another buffer is undoing edits.
  (setq-local pending-undo-list nil
              undo-in-region nil
              scroll-conservatively 101
              comint-input-ring-file-name nil
              goblins-acp-comint--panel (point-marker))
  ;; comint's history commands use the process mark to find editable input.
  (setq goblins-acp-comint--pipe
        (make-pipe-process :name "goblins-input" :buffer (current-buffer) :noquery t
                           :filter #'ignore :sentinel #'ignore))
  (add-hook 'kill-buffer-hook #'goblins-acp-comint--stop-spinner nil t)
  (add-hook 'change-major-mode-hook #'goblins-acp-comint--stop-spinner nil t)
  (add-hook 'post-command-hook #'goblins-acp-comint--highlight-cell nil t)
  (add-hook 'post-self-insert-hook #'goblins-acp-comint--typed-newline nil t)
  (add-hook 'evil-insert-state-entry-hook #'goblins-acp-comint--open-below nil t)
  (add-hook 'after-change-functions #'goblins-acp-comint--empty-line nil t)
  (add-hook 'change-major-mode-hook
            (lambda () (delete-process goblins-acp-comint--pipe)) nil t))

(provide 'goblins-acp-comint)
;;; goblins-acp-comint.el ends here
