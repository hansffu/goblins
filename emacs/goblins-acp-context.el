;;; goblins-acp-context.el --- Files and images in live ACP drafts -*- lexical-binding: t; no-byte-compile: t; -*-

(require 'goblins-acp-model)
(require 'goblins-acp-comint)
(require 'goblins-terminal)
(require 'goblins-windows)
(require 'dired)
(require 'xref)
(require 'yank-media)

(defun goblins-acp-context--target (pick)
  "Choose a connected viewer, preferring the current chat or project."
  (when (and (not pick) (derived-mode-p 'goblins-acp-view-mode) (not goblins-acp--seq))
    (user-error "Viewer disconnected"))
  (let* ((directory (expand-file-name default-directory))
         (candidates
          (cl-loop for buffer in (buffer-list)
                   when (with-current-buffer buffer
                          (and (derived-mode-p 'goblins-acp-view-mode) goblins-acp--seq))
                   collect buffer))
         (local (unless pick
                  (seq-filter (lambda (buffer)
                                (string-prefix-p
                                 (expand-file-name (buffer-local-value 'default-directory buffer))
                                 directory))
                              candidates)))
         (choices (or local candidates)))
    (cond ((null choices) (user-error "Open a live Goblins ACP viewer first"))
          ((and (not pick) (memq (current-buffer) choices)) (current-buffer))
          ((and (not pick) (not (cdr choices))) (car choices))
          (t (or (get-buffer (completing-read "Send to chat: " (mapcar #'buffer-name choices) nil t))
                 (user-error "No chat selected"))))))

(defun goblins-acp-context--path (file)
  "Name FILE as seen by the agent, without an Emacs TRAMP prefix."
  (unless (or (goblins--same-machine-p file default-directory)
              (and (equal (file-remote-p file 'method) "goblins")
                   goblins--session-key
                   (equal (goblins-pin (file-remote-p file 'host)) goblins--session-key)))
    (user-error "Choose a file on the chat's machine"))
  ;; The agent's launch directory can differ from a selected worktree.
  (let ((name (file-local-name (expand-file-name file))))
    (when (string-match-p "[[:cntrl:]]" name) (user-error "Invalid file name"))
    name))

(defun goblins-acp-context--preview (file &optional data)
  "Return a thumbnail for an explicitly selected image."
  (when (and (display-images-p) (image-supported-file-p file))
    (ignore-errors
      (when (and (not data) (file-remote-p file))
        (setq data (with-temp-buffer
                     (set-buffer-multibyte nil)
                     (insert-file-contents-literally file)
                     (buffer-string))))
      (create-image (or data file) nil (and data t)
                    :max-width 200 :max-height (goblins-acp-comint-preview-height)))))

(defun goblins-acp-context--open-image (file bytes)
  "Show uploaded BYTES at full size without a local file or second transfer."
  (let ((buffer (get-buffer-create (format "*Goblin image: %s*" (file-name-nondirectory file)))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'image-mode)
        (set-buffer-multibyte nil)
        (insert bytes)
        (goto-char (point-min))
        (set-buffer-modified-p nil)
        (image-mode)
        (setq buffer-read-only t)))
    (pop-to-buffer buffer)))

(defun goblins-acp-context--link (file &optional data lines)
  "Make a clickable draft reference to FILE with optional image DATA or LINES."
  (let* ((path (goblins-acp-context--path file))
         (image (unless lines (goblins-acp-context--preview file data)))
         (label (if lines
                    (concat path ":" (car lines))
                  (concat "@" (if (string-match-p "[[:space:]\"]" path)
                                  (prin1-to-string path) path)))))
    (make-text-button
     label nil 'face (unless image 'link) 'display image 'pointer 'hand
     'goblins-thumbnail-size (and image (length label))
     'help-echo (concat "Open " file) 'rear-nonsticky t
     'keymap goblins-acp-comint--button-map
     'action (if (and data image)
                 (lambda (_) (goblins-acp-context--open-image file data))
               (lambda (_)
                 (find-file-other-window file)
                 (when lines
                   (goto-char (point-min))
                   (forward-line (1- (cdr lines)))))))))

(defun goblins-acp-context--after-edit (start end removed)
  "Remove fragments of a thumbnail left by DEL, C-d or a region edit."
  (when (and (> removed 0) (not undo-in-progress)
             (>= start (goblins-acp-comint--input)))
    ;; Only the two edges can cut through the path under an image.
    (dolist (pos (list end (1- start)))
      (when-let* (((>= pos (goblins-acp-comint--input)))
                  (size (get-text-property pos 'goblins-thumbnail-size))
                  (button (button-at pos))
                  ((< (- (button-end button) (button-start button)) size)))
        (delete-region (button-start button) (button-end button))
        ;; The nested deletion runs with change hooks inhibited.
        (goblins-acp-comint--empty-line (point-max) (point-max) 0)))))

(defun goblins-acp-context--insert (target text)
  "Append TEXT to TARGET's draft without submitting it."
  (unless (eq target (current-buffer))
    (xref-push-marker-stack)
    (goblins--display-new-agent target))
  (with-current-buffer target
    (unless goblins-acp--seq (user-error "Viewer disconnected"))
    ;; Keep point above the attachments, ready to type the question.
    (when (< (point) (goblins-acp-comint--input)) (goto-char (point-max)))
    (save-excursion
      (goto-char (point-max))
      (insert "\n\n" text))))

(defun goblins-acp-context-complete ()
  "Offer chat completions and turn completed @files into draft links."
  (when-let* ((completion (goblins-acp-comint--complete)))
    (if (not (eq (nth 2 completion) #'completion-file-name-table))
        completion
      (let ((start (copy-marker (1- (car completion)) t)))
        (append completion
                (list :exit-function
                      (lambda (_candidate status)
                        (when (and (memq status '(finished sole))
                                   (<= (goblins-acp-comint--input) start) (< start (point))
                                   (eq (char-after start) ?@))
                          (let ((file (expand-file-name
                                       (buffer-substring-no-properties (1+ start) (point)))))
                            (when (file-regular-p file)
                              (let ((link (goblins-acp-context--link file)))
                                (delete-region start (point))
                                (insert link))))))))))))

(defun goblins-acp-context--write (command data)
  "Pipe DATA to COMMAND without staging the attachment on local disk."
  (let ((default-directory (expand-file-name "~/"))
        (stderr (generate-new-buffer " *Goblins upload diagnostics*"))
        process)
    (unwind-protect
        (with-temp-buffer
          (setq process (make-process :name "goblins-upload" :command command
                                      :connection-type 'pipe :coding 'binary :noquery t
                                      :buffer (current-buffer) :stderr stderr :sentinel #'ignore))
          (let ((errors (get-buffer-process stderr)))
            (set-process-sentinel errors #'ignore)
            (process-send-string process data)
            (process-send-eof process)
            (while (process-live-p process) (accept-process-output process 0.1))
            (unless (and (eq (process-status process) 'exit) (zerop (process-exit-status process)))
              (while (accept-process-output errors 0.1))
              (user-error "Attachment upload failed: %s"
                          (with-current-buffer stderr (goblins--safe (string-trim (buffer-string))))))
            (string-trim-right (buffer-string))))
      (when (and process (process-live-p process)) (delete-process process))
      (kill-buffer stderr))))

(defun goblins-acp-context--upload (data extension)
  "Store DATA in the current goblin's private /tmp.  Return its pinned file."
  (unless (and goblins-acp--seq goblins--session-key)
    (user-error "Connect the viewer before attaching a file"))
  (require 'goblins-tramp)
  (pcase-let* ((`(,directory ,instance ,session) goblins--session-key)
               (host (goblins-pin-host session directory instance session))
               (suffix (if (and extension (string-match-p "\\`[a-zA-Z0-9+-]+\\'" extension))
                           (concat "." extension) ""))
               (template (concat "/tmp/goblins-chat-XXXXXXXXXXXX" suffix))
               (command (append (list goblins-executable) (goblins--daemon-arguments directory)
                                (list "exec" "--instance" instance "--session" session session
                                      "--" "/bin/sh" "-c"
                                      "file=$(mktemp \"$1\") && cat > \"$file\" && printf '%s' \"$file\""
                                      "sh" template)))
               (path (goblins-acp-context--write command data)))
    (unless (string-match-p (concat "\\`/tmp/goblins-chat-[a-zA-Z0-9]\\{12\\}"
                                    (regexp-quote suffix) "\\'") path)
      (user-error "Unexpected attachment path from the goblin"))
    (concat "/goblins:" host ":" path)))

(defun goblins-acp-context--attach (data extension &optional paste)
  "Upload DATA with EXTENSION.  For clipboard PASTE insert at point."
  (let* ((file (goblins-acp-context--upload data extension))
         (link (goblins-acp-context--link file data)))
    (when (get-text-property 0 'display link)
      (push link goblins-acp-comint--thumbnails))
    (if (not paste)
        (goblins-acp-context--insert (current-buffer) link)
      (when (< (point) (goblins-acp-comint--input)) (goto-char (point-max)))
      ;; Evil normal state rests on the character to paste after.
      (when (and (eq (bound-and-true-p evil-state) 'normal) (not (eolp)))
        (if-let* ((button (button-at (point))))
            (goto-char (button-end button))
          (forward-char)))
      (unless (or (= (point) (goblins-acp-comint--input)) (bolp))
        (insert "\n\n"))
      (insert link)
      (if (eq (char-after) ?\n) (forward-char) (insert "\n")))))

(defun goblins-acp-context--yank (type data)
  "Save clipboard DATA of MIME TYPE in the goblin and insert a reference."
  (goblins-acp-context--attach data (goblins--image-extension type) t))

(defun goblins-acp-attach-file (file &optional pick)
  "Upload a private copy of FILE to a live goblin.  With prefix PICK, choose it."
  (interactive (list (read-file-name "Upload attachment: " nil nil t) current-prefix-arg))
  (let ((target (goblins-acp-context--target pick))
        (source (expand-file-name file)))
    (unless (file-regular-p source) (user-error "Choose a regular file"))
    (let ((data (with-temp-buffer
                  (set-buffer-multibyte nil)
                  (insert-file-contents-literally source)
                  (buffer-string))))
      (unless (eq target (current-buffer))
        (xref-push-marker-stack)
        (goblins--display-new-agent target))
      (with-current-buffer target
        (goblins-acp-context--attach data (file-name-extension source))))))

(defun goblins-acp-send-clipboard-image (&optional pick)
  "Paste an image into a live viewer.  With prefix PICK, choose the chat."
  (interactive "P")
  (let ((target (goblins-acp-context--target pick)))
    (unless (eq target (current-buffer))
      (xref-push-marker-stack)
      (goblins--display-new-agent target))
    (with-current-buffer target (yank-media))))

(defun goblins-acp-send-region (&optional pick)
  "Insert the active region with its file and line range into a chat draft.
With prefix PICK, choose the chat."
  (interactive "P")
  (unless (use-region-p) (user-error "Select a region first"))
  (let* ((target (goblins-acp-context--target pick))
         (start (region-beginning)) (end (region-end))
         (text (buffer-substring-no-properties start end))
         (file buffer-file-name)
         (first (line-number-at-pos start t))
         (last (line-number-at-pos (max start (1- end)) t))
         (range (if (= first last) (number-to-string first) (format "%d-%d" first last))))
    (goblins-acp-context--insert
     target
     (if file
         (concat (with-current-buffer target
                   (goblins-acp-context--link file nil (cons range first)))
                 "\n\n" text)
       text))))

(defun goblins-acp-send-region-to ()
  "Choose a chat for the active region."
  (interactive)
  (goblins-acp-send-region t))

(defun goblins-acp-context--dired-files ()
  (if (not (use-region-p))
      (dired-get-marked-files)
    (let ((start (region-beginning)) (end (region-end)) files)
      (save-excursion
        (goto-char start)
        (beginning-of-line)
        (while (< (point) end)
          (when-let* ((file (dired-get-filename nil t))) (push file files))
          (forward-line 1)))
      (or (nreverse files) (user-error "No files selected")))))

(defun goblins-acp-send-file (&optional prompt pick)
  "Insert the visited file, region or Dired selection in a live chat.
From a chat or with prefix PROMPT, choose a file.  PICK selects the target."
  (interactive "P")
  (if (and (not prompt) buffer-file-name (use-region-p))
      (goblins-acp-send-region pick)
    (let* ((target (goblins-acp-context--target pick))
           (files (cond ((and (not prompt) (derived-mode-p 'dired-mode))
                         (goblins-acp-context--dired-files))
                        ((and (not prompt) buffer-file-name) (list buffer-file-name))
                        (t (list (expand-file-name
                                  (read-file-name "Insert file: " (buffer-local-value 'default-directory target)
                                                  nil t)))))))
      (goblins-acp-context--insert
       target (with-current-buffer target
                (mapconcat #'goblins-acp-context--link files "\n\n"))))))

(defalias 'goblins-acp-insert-file #'goblins-acp-send-file)
(defalias 'goblins-acp-send-current-file #'goblins-acp-send-file)

(defun goblins-acp-send-file-to (&optional prompt)
  "Choose a chat for the current file or selection.  PROMPT asks for a file."
  (interactive "P")
  (goblins-acp-send-file prompt t))

(defun goblins-acp-send-other-file ()
  "Choose a file to insert in a live chat."
  (interactive)
  (goblins-acp-send-file t))

(provide 'goblins-acp-context)
;;; goblins-acp-context.el ends here
