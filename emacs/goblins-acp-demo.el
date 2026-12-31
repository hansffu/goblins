;;; goblins-acp-demo.el --- Try the independent viewer -*- lexical-binding: t; no-byte-compile: t; -*-

;; Like goblins-acp.el, load this only on demand.  The optional UI libraries
;; may load shell-maker, but this buffer has no shell or agent-shell session.

(require 'comint)
(require 'face-remap)
(require 'text-property-search)
(require 'goblins-acp-generated)
(require 'agent-shell)
(require 'agent-shell-ui)
(require 'agent-shell-chat-mode)
(require 'agent-shell-markdown)

(defvar-local goblins-acp-demo--pipe nil)
(defvar-local goblins-acp-demo--panel nil "Start of the queue and live prompt.")
(defvar-local goblins-acp-demo--queue nil)
(defvar-local goblins-acp-demo--working nil)
(defvar-local goblins-acp-demo--request nil "Local viewer request handler.")
(defvar-local goblins-acp-demo--commands nil)

(defun goblins-acp-demo--input ()
  (process-mark goblins-acp-demo--pipe))

(defun goblins-acp-demo--draft ()
  (buffer-substring-no-properties (goblins-acp-demo--input) (point-max)))

(defun goblins-acp-demo--move-undo (records delta)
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

(defun goblins-acp-demo--output (draw &optional replace-from)
  "Run DRAW before the queue, replacing a streaming block from REPLACE-FROM."
  (let* ((input (goblins-acp-demo--input))
         (old (marker-position input))
         (offset (and (>= (point) old) (- (point) old)))
         ;; Markers track edits above the reader.  Inside a replaced
         ;; block, keep absolute positions instead of collapsing to its start.
         (anchor (lambda (pos &optional cursor)
                   (if (and replace-from (<= replace-from pos) (< pos goblins-acp-demo--panel))
                       pos (copy-marker pos (and cursor (>= pos goblins-acp-demo--panel))))))
         (here (funcall anchor (point) t))
         (selection (and (mark t) (funcall anchor (mark t) t)))
         (windows (mapcar (lambda (w)
                            (list w (funcall anchor (window-start w))
                                  (funcall anchor (window-point w) t)))
                          (get-buffer-window-list nil nil t))))
    (let ((inhibit-read-only t) (buffer-undo-list t))
      (goto-char (or replace-from goblins-acp-demo--panel))
      (when replace-from (delete-region (point) goblins-acp-demo--panel))
      (let ((start (point)))
        (funcall draw)
        (add-text-properties start (point) '(read-only t field output front-sticky (read-only)))
        (set-marker goblins-acp-demo--panel (point))))
    (unless (or (= old input) (eq buffer-undo-list t))
      (goblins-acp-demo--move-undo buffer-undo-list (- input old))
      ;; Ordinary undo shares the original list.  Region undo keeps
      ;; separate, position-adjusted records for the selected edits.
      (when undo-in-region
        (goblins-acp-demo--move-undo pending-undo-list (- input old))))
    (when selection
      (set-marker (mark-marker) (min selection (point-max))))
    (pcase-dolist (`(,window ,start ,pos) windows)
      (set-window-point window (min pos (point-max)))
      (set-window-start window (min start (point-max)) t))
    (goto-char (if offset (+ input offset) (min here (point-max))))))

(defun goblins-acp-demo--badge (role &optional steered)
  (insert (funcall agent-shell-chat-label-function
                   `((:role . ,role) (:text . ,(if (eq role 'user) "Me" "Agent"))
                     (:steered . ,steered)))
          "\n\n"))

(defun goblins-acp-demo--markdown (text complete)
  (let ((start (point))
        (agent-shell-markdown-render-functions nil))
    (insert text)
    (save-restriction
      (narrow-to-region start (point))
      (agent-shell-markdown-replace-markup :render-images nil :complete complete)
      (goto-char (point-min))
      (while (< (point) (point-max))
        (unless (get-text-property (point) 'line-prefix)
          (put-text-property (point) (line-end-position) 'line-prefix "  "))
        (unless (get-text-property (point) 'wrap-prefix)
          (put-text-property (point) (line-end-position) 'wrap-prefix "  "))
        (forward-line 1))
      (goto-char (point-max)))))

(defun goblins-acp-demo--turn (text &optional steered)
  (goblins-acp-demo--output
   (lambda ()
     (goblins-acp-demo--badge 'user steered)
     (insert (propertize text 'goblins-acp-demo-prompt t
                         'line-prefix "  " 'wrap-prefix "  ") "\n\n")
     (goblins-acp-demo--badge 'agent))))

(defvar-local goblins-acp-demo--reply nil "Start of the streaming Markdown block.")

(defun goblins-acp-demo--reply (text complete)
  "Replace only the unfinished reply as TEXT grows."
  (goblins-acp-demo--output
   (lambda ()
     (setq goblins-acp-demo--reply (unless complete (point-marker)))
     (goblins-acp-demo--markdown text complete)
     (insert "\n\n"))
   goblins-acp-demo--reply))

(defvar-keymap goblins-acp-demo--button-map
  :parent button-map
  "<mouse-1>" #'push-button
  "TAB" #'goblins-acp-demo-next
  "<backtab>" #'goblins-acp-demo-previous)

(defun goblins-acp-demo--button (label action)
  (insert-text-button
   (concat " " label " ") 'face '(:box (:line-width -1))
   'keymap goblins-acp-demo--button-map
   'action action))

(defvar-local goblins-acp-demo--indent nil)

(defun goblins-acp-demo--empty-line (_beg end _old)
  ;; At end of buffer there is no character to carry a line prefix.
  (when (and goblins-acp-demo--indent (not (buffer-narrowed-p)) (= end (point-max)))
    (overlay-put goblins-acp-demo--indent 'after-string
                 (when (eq (char-before end) ?\n)
                   (concat (overlay-get goblins-acp-demo--indent 'line-prefix)
                           (propertize " " 'cursor t))))))

(defun goblins-acp-demo--panel ()
  (goblins-acp-demo--output
   (lambda ()
     (let ((start (point)) (input (goblins-acp-demo--input)))
       (delete-region start input)
       (dolist (item goblins-acp-demo--queue)
         (let* ((id (plist-get item :id))
                (label "  Queued ")
                (indent (make-string (string-width label) ?\s)))
           (insert (propertize label 'face 'agent-shell-section-heading)
                   (propertize (plist-get item :text) 'line-prefix indent 'wrap-prefix indent))
           (dolist (label '("Edit" "Remove"))
             (let ((edit (equal label "Edit")))
               (insert " ")
               (goblins-acp-demo--button
                label (lambda (_) (goblins-acp-demo--mutate "remove" (list :id id) edit)))))
           (insert "\n\n")))
       (goblins-acp-demo--badge 'user)
       (let ((prompt (if goblins-acp-demo--working "⋯ ❯ " "  ❯ ")))
         (insert prompt)
         ;; Keep indentation out of history, copied text and requests.
         (unless goblins-acp-demo--indent
           (setq goblins-acp-demo--indent (make-overlay (point) (point-max) nil nil t)))
         (move-overlay goblins-acp-demo--indent (point) (point-max))
         (dolist (prop '(line-prefix wrap-prefix))
           (overlay-put goblins-acp-demo--indent prop (make-string (string-width prompt) ?\s))))
       (add-text-properties start (point)
                            '(read-only t field output front-sticky (read-only) rear-nonsticky t))
       (set-marker input (point))
       (goto-char start)))))

(defun goblins-acp-demo--state (state)
  (goblins-acp-read-state state)
  (setq goblins-acp-demo--working (equal (plist-get state :status) "working")
        goblins-acp-demo--queue (append (plist-get state :queue) nil)
        goblins-acp-demo--commands (mapcar (lambda (c) (concat "/" (plist-get c :name)))
                                           (plist-get state :commands)))
  (goblins-acp-demo--panel))

(defun goblins-acp-demo--mutate (method &optional params restore)
  (let* ((result (funcall goblins-acp-demo--request method params))
         (returned (plist-get (goblins-acp-read-accepted result) :returned)))
    (when (and restore (length> returned 0))
      (setq comint-input-ring-index nil comint-stored-incomplete-input nil)
      (goto-char (point-max))
      (unless (string-empty-p (goblins-acp-demo--draft)) (insert "\n\n"))
      (insert (string-join (append returned nil) "\n\n")))))

(defun goblins-acp-demo-submit (&optional steer)
  "Submit the draft or queue it during a reply.  With STEER, redirect work."
  (interactive)
  (let* ((text (goblins-acp-demo--draft))
         (redirect (and steer goblins-acp-demo--working)))
    (unless (or (and redirect goblins-acp-demo--queue) (string-match-p "\\S-" text))
      (user-error "Nothing to send"))
    ;; The local relay is synchronous.  A refusal leaves the draft intact.
    (goblins-acp-demo--mutate (if redirect "steer" "submit") (list :text text))
    (unless (string-empty-p text) (comint-add-to-input-history text))
    (setq comint-input-ring-index nil comint-stored-incomplete-input nil)
    (delete-region (goblins-acp-demo--input) (point-max))
    (goto-char (point-max))
    (setq buffer-undo-list nil)
    (setq-local pending-undo-list nil)))

(defun goblins-acp-demo-steer ()
  "Send the queue and draft to the active turn."
  (interactive)
  (goblins-acp-demo-submit t))

(defun goblins-acp-demo-interrupt ()
  "Stop the reply and return queued prompts to the draft."
  (interactive)
  (goblins-acp-demo--mutate "interrupt" nil t))

(defun goblins-acp-demo--complete ()
  (when (> (point) (goblins-acp-demo--input))
    (let ((end (point)))
      (save-excursion
        (skip-chars-backward "^ \t\n" (goblins-acp-demo--input))
        (pcase (char-after)
          (?/ (list (point) end goblins-acp-demo--commands))
          (?@ (when (< (point) end) (list (1+ (point)) end #'completion-file-name-table))))))))

(defun goblins-acp-demo-next ()
  "Complete input or visit the next activity or queue action."
  (interactive)
  (if (and (not (eq (bound-and-true-p evil-state) 'normal))
           (>= (point) (goblins-acp-demo--input)) (goblins-acp-demo--complete))
      (completion-at-point)
    (when (>= (point) (goblins-acp-demo--input)) (goto-char (point-min)))
    (let ((button (next-button (point)))
          (block (agent-shell-ui-forward-block)))
      (cond ((and button (or (not block) (< (button-start button) block)))
             (goto-char (button-start button)))
            ((not block) (goto-char (goblins-acp-demo--input)))))))

(defun goblins-acp-demo-previous ()
  "Visit the previous queue action or activity."
  (interactive)
  (let ((button (previous-button (point)))
        (block (agent-shell-ui-backward-block)))
    (cond ((and button (or (not block) (> (button-start button) block)))
           (goto-char (button-start button)))
          ((not block) (goto-char (point-max))))))

(defun goblins-acp-demo-previous-prompt ()
  "Jump to the preceding submitted prompt."
  (interactive)
  (text-property-search-backward 'goblins-acp-demo-prompt t t t))

(defun goblins-acp-demo-next-prompt ()
  "Jump to the next submitted prompt or the live draft."
  (interactive)
  (when (< (point) (goblins-acp-demo--input))
    (if-let* ((match (text-property-search-forward 'goblins-acp-demo-prompt t t t)))
        (goto-char (prop-match-beginning match))
      (goto-char (goblins-acp-demo--input)))))

(defun goblins-acp-demo-return ()
  "Activate at point or submit from the prompt."
  (interactive)
  (cond ((button-at (point)) (push-button))
        ((>= (point) (goblins-acp-demo--input)) (goblins-acp-demo-submit))
        (t (goto-char (point-max)))))

(defvar-keymap goblins-acp-demo-mode-map
  "RET" #'goblins-acp-demo-return
  "M-RET" #'goblins-acp-demo-steer
  "C-j" #'newline
  "C-c C-c" #'goblins-acp-demo-interrupt
  "TAB" #'goblins-acp-demo-next
  "<backtab>" #'goblins-acp-demo-previous
  "C-d" #'delete-char
  "<remap> <comint-accumulate>" #'newline
  "<remap> <comint-send-input>" #'goblins-acp-demo-submit
  "<remap> <comint-delete-output>" #'ignore
  "<remap> <comint-clear-buffer>" #'ignore
  "<remap> <comint-send-eof>" #'ignore
  "<remap> <comint-quit-subjob>" #'ignore
  "<remap> <comint-kill-subjob>" #'ignore
  "<remap> <comint-stop-subjob>" #'ignore)

(with-eval-after-load 'evil
  ;; Evil Collection binds physical Return separately in comint.  Route it
  ;; through RET so the button and fragment maps under point still win.
  (evil-define-key* '(normal insert) goblins-acp-demo-mode-map
    (kbd "RET") #'goblins-acp-demo-return
    (kbd "<return>") (kbd "RET"))
  (evil-define-key* 'normal goblins-acp-demo-mode-map
    (kbd "g k") #'goblins-acp-demo-previous-prompt
    (kbd "g j") #'goblins-acp-demo-next-prompt
    (kbd "<tab>") #'goblins-acp-demo-next
    (kbd "TAB") #'goblins-acp-demo-next
    (kbd "<backtab>") #'goblins-acp-demo-previous))

;; The group can be folded with the mouse, RET or a recursive fold.
;; Track visibility of our own body text, independent of UI cache internals.
(defvar-local goblins-acp-demo--tools nil)
(defvar-local goblins-acp-demo--following nil)

(defun goblins-acp-demo--tool (block &optional body)
  (let* ((id (plist-get block :id))
         (kind (plist-get block :category))
         (status (plist-get block :status))
         (label (funcall agent-shell-status-kind-label-function status kind)))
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
    (goblins-acp-demo--output
     (lambda ()
       (save-restriction
         (narrow-to-region (point-min) (point))
         (agent-shell-ui-update-fragment
          (agent-shell-ui-make-fragment-model
           :block-id id :group-id (concat "group-" id)
           :group-label (propertize (if (equal kind "execute") "Run a command" "Read a file")
                                    'face 'agent-shell-secondary)
           :group-expanded nil
           :label-left (string-join (delq nil (list label (plist-get block :title))) " ")
           :body (propertize (or body "Loading…") 'goblins-demo-tool id))
          :create-new (not body) :navigation 'always :no-undo t)
         (unless body (push block goblins-acp-demo--tools))
         (goto-char (point-max)))))))

(defun goblins-acp-demo--visibility ()
  (dolist (block goblins-acp-demo--tools)
    (let* ((id (plist-get block :id))
           (pos (text-property-any (point-min) goblins-acp-demo--panel 'goblins-demo-tool id))
           (open (and pos (not (invisible-p pos))))
           (following (member id goblins-acp-demo--following)))
      (cond
       ((and open (not following))
        (let* ((chunk (funcall goblins-acp-demo--request "block" (list :id id :follow t)))
               (detail (json-parse-string (plist-get (goblins-acp-read-chunk chunk) :data)
                                          :object-type 'plist)))
          (goblins-acp-demo--tool block (plist-get (goblins-acp-read-block detail) :text))
          (push id goblins-acp-demo--following)))
       ((and following (not open))
        (funcall goblins-acp-demo--request "collapse" (list :id id))
        (setq goblins-acp-demo--following (delete id goblins-acp-demo--following)))))))

;;; Local relay.  One outstanding reply, with a deterministic clock for ERT.

(cl-defstruct goblins-acp-demo--relay queue (serial 0) reply (offset 0) timer tools)
(defvar-local goblins-acp-demo--relay nil)
(defconst goblins-acp-demo--interval 0.05 "Seconds per tick, or nil for manual stepping.")

(defun goblins-acp-demo--notify (relay)
  (goblins-acp-demo--state
   (list :status (if (goblins-acp-demo--relay-reply relay) "working" "idle")
         :queue (vconcat (goblins-acp-demo--relay-queue relay))
         :commands [(:name "check" :description "Replay the viewer checks")
                    (:name "game" :description "Walk through a number guessing game")
                    (:name "long" :description "Stream a longer answer")
                    (:name "question" :description "Try buttons without streaming")
                    (:name "reject" :description "Simulate a rejected prompt")]
         :pending [] :controls [] :subagents [] :usage nil :error nil)))

(defun goblins-acp-demo--cancel ()
  (when-let* ((relay goblins-acp-demo--relay)
              (timer (goblins-acp-demo--relay-timer relay)))
    (cancel-timer timer)
    (setf (goblins-acp-demo--relay-timer relay) nil)))

(defconst goblins-acp-demo--check
  "Both checks passed.

- Streaming preserves the draft.
- Undo only changes your input.

### Try a second window

Split the window with `C-x 2`, then send `/long`. Scroll back in one window while you keep typing in the other.

| Action | Key |
| --- | --- |
| New line | C-j |
| Queue while busy | RET |
| Steer | M-RET |
| Interrupt | C-c C-c |

> Want a different example? Send `/game` for a worked round of a guessing game.")

(defconst goblins-acp-demo--game
  "## The missing number

I picked **73**. You had seven guesses to find it among the integers from 1 to 100.

| Guess | Hint | Remaining range |
| --- | --- | --- |
| 50 | Higher | 51–100 |
| 75 | Lower | 51–74 |
| 62 | Higher | 63–74 |
| 68 | Higher | 69–74 |
| 71 | Higher | 72–74 |
| 73 | Correct | 73 |

### Why 62?

The second hint ruled out 75 itself. That left **24 numbers**, with 62 and 63 in the middle. Either makes a good guess. This version always takes the lower one.

```python
def guess(low, high):
    return low + (high - low) // 2
```

> The key is to discard the number you just tried, even when it sits at the edge of the remaining range.

With two numbers left, rounding down picks the lower one. If the hint is *higher*, the only possible answer is its neighbor.")

(defconst goblins-acp-demo--long
  "## A chat in two windows

Imagine you are reading a code review in one window and composing a reply in another. Both windows show the same conversation. A new paragraph arrives just as you are about to quote a sentence.

**What should move?** The prompt needs room for the new paragraph. The sentence you are reading should stay where it is.

### 1. Follow the reply

Try this while the text is arriving.

1. Split the window with `C-x 2`.
2. Leave one cursor at the prompt.
3. In the other window, move up to the first paragraph.
4. Select a sentence and copy it with `M-w`.

The two windows share the transcript and the draft. Each still has its own view of the buffer.

### 2. Write a multiline draft

Type the first line, press `C-j`, then type the second. Try pasting the sentence you copied on a third line.

```text
Could you check the queue?
I want to keep this draft while the reply streams.
```

The prompt takes up a few columns. The next line starts under the first word, and the space to its left is purely visual. Copy the draft into another buffer to check the actual whitespace.

### 3. Change direction

There are three ways to send input while the agent works.

| Intent | Action | Result |
| --- | --- | --- |
| Wait for the reply | RET | Queue the draft |
| Redirect the turn | M-RET | Send the queue and draft |
| Stop and reconsider | C-c C-c | Recover queued text |

Try queuing two short prompts. Choose **Edit** on the first one, add a sentence, and steer. The entry still in the queue goes first.

> If you interrupt instead, the queue returns to the end of your draft. You can review everything before sending it again.

### 4. Inspect the work

Open the activity summary above this reply, then expand the command inside. The viewer requests its result when the command body becomes visible. Close the whole group to hide it again.

- Use **TAB** to move forward and **Shift-TAB** to go back.
- Use **RET** on a label to toggle it.
- Return to the prompt and use **M-p** to recall the last input.

### 5. Check the finished conversation

Once the header says *Idle*, look back at the table and the code block. Compare the indentation in a narrow window with the same text in a wide one. The words should wrap without changing the draft.

For a shorter example with a code sample and a table of guesses, try `/game`.")

(defun goblins-acp-demo--start (relay text &optional steer)
  (goblins-acp-demo--turn text steer)
  (if (equal text "/question")
      (goblins-acp-demo--output
       (lambda ()
         (insert "  Which pizza toppings would you like?\n  Each press adds a topping to your draft.\n\n")
         (dolist (name '("Olives" "Peppers" "Mushrooms"))
           (insert "  ")
           (let ((topping name))
             (goblins-acp-demo--button
              topping (lambda (_)
                        (goto-char (point-max))
                        (unless (string-empty-p (goblins-acp-demo--draft)) (insert ", "))
                        (insert topping)))))
         (insert "\n\n")))
    (goblins-acp-demo--stream relay text)))

(defun goblins-acp-demo--stream (relay text)
  (let* ((command (car (split-string text)))
         (game (equal command "/game"))
         (id (format "b%d" (cl-incf (goblins-acp-demo--relay-serial relay))))
         (block (list :id id :kind "tool" :category (if game "read" "execute") :status "completed"
                      :revision 1 :truncated :false :title (if game "round.txt" "Run tests")
                      :text (if game "Secret: 73\nGuesses: 50, 75, 62, 68, 71, 73"
                              "Mock viewer check\n  streaming: passed\n  prompt: passed"))))
    (when (equal command "/long")
      (goblins-acp-demo--output
       (lambda ()
         (save-restriction
           (narrow-to-region (point-min) (point))
           (agent-shell-ui-update-fragment
            (agent-shell-ui-make-fragment-model
             :block-id (concat "thought-" id)
             :label-left (propertize "Thought" 'face 'agent-shell-secondary)
             :body (propertize "This reply needs enough lines to scroll in a second window."
                               'face 'agent-shell-thought-body))
            :create-new t :navigation 'always :no-undo t)
           (goto-char (point-max))))))
    (goblins-acp-demo--reply
     (cond (game "I’ll read the **round log** and walk through the guesses.")
           ((equal command "/long") "I’ll walk through the viewer checks in **five steps**.")
           (t "I’ll check **streaming** and the prompt.")) t)
    (push (cons id block) (goblins-acp-demo--relay-tools relay))
    (goblins-acp-demo--tool (plist-put (copy-sequence block) :text ""))
    (setf (goblins-acp-demo--relay-reply relay)
          (pcase command
            ("/long" goblins-acp-demo--long)
            ("/game" goblins-acp-demo--game)
            (_ goblins-acp-demo--check))))
  (setf (goblins-acp-demo--relay-offset relay) 0
        (goblins-acp-demo--relay-timer relay)
        (when goblins-acp-demo--interval
          (run-at-time goblins-acp-demo--interval goblins-acp-demo--interval
                       #'goblins-acp-demo--tick (current-buffer)))))

(defun goblins-acp-demo--take-queue (relay)
  (prog1 (mapcar (lambda (entry) (plist-get entry :text))
                 (goblins-acp-demo--relay-queue relay))
    (setf (goblins-acp-demo--relay-queue relay) nil)))

(defun goblins-acp-demo--tick (buffer)
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let* ((relay goblins-acp-demo--relay)
             (reply (goblins-acp-demo--relay-reply relay))
             (offset (cl-incf (goblins-acp-demo--relay-offset relay) 12))
             (done (>= offset (length reply))))
        ;; Evil leaves operator state before applying the edit.  Keep its
        ;; range stable through any preview, just as for a held mouse click.
        (unless (and (eq buffer (window-buffer))
                     (or (and this-command
                              (eq this-command (bound-and-true-p evil-this-operator)))
                         (eq track-mouse 'drag-tracking)
                         (memq this-command '(mouse-drag-region evil-mouse-drag-region))))
          (goblins-acp-demo--reply (substring reply 0 (min offset (length reply))) done)
          (when done
            (goblins-acp-demo--cancel)
            (setf (goblins-acp-demo--relay-reply relay) nil)
            (when-let* ((queue (goblins-acp-demo--take-queue relay)))
              (goblins-acp-demo--start relay (string-join queue "\n\n")))
            (goblins-acp-demo--notify relay)))))))

(defun goblins-acp-demo--dispatch (method params)
  (let* ((relay goblins-acp-demo--relay)
         (text (plist-get params :text))
         (id (plist-get params :id))
         returned)
    (when (equal text "/reject") (user-error "Mock viewer refused this prompt"))
    (pcase method
      ("block"
       (let ((block (cdr (assoc id (goblins-acp-demo--relay-tools relay)))))
         (list :id id :revision 1 :offset 0 :next nil :data (json-serialize block))))
      ("collapse" nil)
      (_
       (pcase method
         ("submit"
          (if (goblins-acp-demo--relay-reply relay)
              (setf (goblins-acp-demo--relay-queue relay)
                    (append (goblins-acp-demo--relay-queue relay)
                            (list (list :id (format "q%d" (cl-incf (goblins-acp-demo--relay-serial relay)))
                                        :text text))))
            (goblins-acp-demo--start relay text)))
         ("remove"
          (let* ((queue (goblins-acp-demo--relay-queue relay))
                 (entry (cl-find id queue :key (lambda (q) (plist-get q :id)) :test #'equal)))
            (unless entry (user-error "Queue entry already sent"))
            (setq returned (list (plist-get entry :text)))
            (setf (goblins-acp-demo--relay-queue relay) (remq entry queue))))
         ((or "interrupt" "steer")
          (goblins-acp-demo--cancel)
          (setf (goblins-acp-demo--relay-reply relay) nil)
          (setq goblins-acp-demo--reply nil)
          (let ((queue (goblins-acp-demo--take-queue relay)))
            (if (equal method "interrupt")
                (setq returned queue)
              (goblins-acp-demo--start
               relay (string-join (append queue (unless (string-empty-p text) (list text)))
                                  "\n\n") t))))
         (_ (error "Unexpected mock request %s" method)))
       (goblins-acp-demo--notify relay)
       (list :returned (vconcat returned))))))

(define-derived-mode goblins-acp-demo-mode comint-mode "Goblin demo"
  "Experiment with a local ACP viewer.  No agent is connected."
  (when (or (> (buffer-size) 0) (get-buffer-process (current-buffer)))
    (user-error "Use M-x goblins-acp-demo to open a fresh chat"))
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
              header-line-format
              '("  Goblins   /   Local demo      "
                (:eval (if goblins-acp-demo--working "Working" "Idle")))
              comint-input-ring-file-name nil
              completion-at-point-functions '(goblins-acp-demo--complete)
              goblins-acp-demo--panel (point-marker)
              goblins-acp-demo--request #'goblins-acp-demo--dispatch
              goblins-acp-demo--relay (make-goblins-acp-demo--relay))
  ;; comint's history commands use the process mark to find editable input.
  (setq goblins-acp-demo--pipe
        (make-pipe-process :name "goblins-demo" :buffer (current-buffer) :noquery t
                           :filter #'ignore :sentinel #'ignore))
  (add-hook 'after-change-functions #'goblins-acp-demo--empty-line nil t)
  (add-hook 'post-command-hook #'goblins-acp-demo--visibility nil t)
  (add-hook 'kill-buffer-hook #'goblins-acp-demo--cancel nil t)
  (add-hook 'change-major-mode-hook
            (lambda ()
              (goblins-acp-demo--cancel)
              (delete-process goblins-acp-demo--pipe)) nil t)
  (goblins-acp-demo--notify goblins-acp-demo--relay))

(defun goblins-acp-demo ()
  "Open a fresh local demo.  Submit /check, /game or /long, then queue or steer."
  (interactive)
  (switch-to-buffer (generate-new-buffer "*Goblin: ACP demo*"))
  (goblins-acp-demo-mode)
  (message "Local demo: RET submits or queues, M-RET steers, C-c C-c stops"))

(provide 'goblins-acp-demo)
;;; goblins-acp-demo.el ends here
