;;; goblins-acp-context.el --- Files and images in live ACP drafts -*- lexical-binding: t; no-byte-compile: t; -*-

(require 'goblins-acp-model)
(require 'goblins-acp-comint)
(require 'goblins-terminal)
(require 'dired)
(require 'xref)
(require 'yank-media)

(defun goblins-acp-context--target (pick)
  "Choose a connected viewer, preferring the current chat or project."
  (let* ((directory default-directory)
         (candidates
          (cl-loop for buffer in (buffer-list)
                   when (with-current-buffer buffer
                          (and (derived-mode-p 'goblins-acp-view-mode) goblins-acp--seq))
                   collect buffer))
         (local (unless pick
                  (seq-filter (lambda (buffer)
                                (string-prefix-p (buffer-local-value 'default-directory buffer) directory))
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
  (let ((name (file-local-name file))
        (base (file-name-as-directory (file-local-name default-directory))))
    (when (string-match-p "[[:cntrl:]]" name) (user-error "Invalid file name"))
    (if (string-prefix-p base name) (substring name (length base)) name)))

(defun goblins-acp-context--preview (file &optional data)
  "Return a thumbnail for an explicitly selected image."
  (when (and (display-images-p) (image-supported-file-p file))
    (ignore-errors
      (if (or data (file-remote-p file))
          (create-image (or data (with-temp-buffer
                                   (set-buffer-multibyte nil)
                                   (insert-file-contents-literally file)
                                   (buffer-string)))
                        nil t :max-width 200 :max-height 200)
        (create-image file nil nil :max-width 200 :max-height 200)))))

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
     'help-echo (concat "Open " file) 'rear-nonsticky t
     'keymap goblins-acp-comint--button-map
     'action (lambda (_)
               (find-file-other-window file)
               (when lines
                 (goto-char (point-min))
                 (forward-line (1- (cdr lines))))))))

(defun goblins-acp-context--insert (target text)
  "Append TEXT to TARGET's draft without submitting it."
  (unless (eq target (current-buffer))
    (xref-push-marker-stack)
    (funcall goblins-display-agent-function target))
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

(defun goblins-acp-context--yank (type data)
  "Save clipboard DATA of MIME TYPE in the chat project and insert a reference."
  (unless goblins-acp--seq (user-error "Viewer disconnected"))
  (let* ((extension (goblins--image-extension type))
         (directory (expand-file-name ".agent-shell/screenshots/" default-directory))
         (prefix (expand-file-name (format-time-string "clipboard-%Y%m%d-%H%M%S-") directory))
         (coding-system-for-write 'no-conversion))
    (unless (and extension (string-match-p "\\`[[:alnum:]-]+\\'" extension))
      (user-error "Unsupported image type %s" type))
    (make-directory directory t)
    (let ((file (make-temp-file prefix nil (concat "." extension) data)))
      (goblins-acp-context--insert (current-buffer) (goblins-acp-context--link file data)))))

(defun goblins-acp-send-clipboard-image (&optional pick)
  "Paste an image into a live viewer.  With prefix PICK, choose the chat."
  (interactive "P")
  (let ((target (goblins-acp-context--target pick)))
    (unless (eq target (current-buffer))
      (xref-push-marker-stack)
      (funcall goblins-display-agent-function target))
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
