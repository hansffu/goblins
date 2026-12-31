;;; goblins-acp-links.el --- Shared Markdown rendering for Goblins ACP -*- lexical-binding: t; no-byte-compile: t; -*-

(require 'goblins-acp-comint)
(require 'goblins-acp-model)
(require 'goblins-tramp)
(require 'map)

(defvar-local goblins-acp-links--cache nil)

(defun goblins-acp-links-close ()
  (goblins-tramp--unhold)
  (when goblins-acp-links--cache
    (with-demoted-errors "Goblins image cache: %S"
      (delete-directory goblins-acp-links--cache t))
    (setq goblins-acp-links--cache nil)))

(defun goblins-acp-links-connect ()
  "Connect before rendering, as TRAMP can run process filters while waiting."
  (when (and goblins-acp-auto-connect-tramp goblins--session-key)
    (goblins-acp-model-defer-renders
     (lambda ()
       (condition-case err
           (goblins-tramp--hold (concat (goblins-acp--host) "/"))
         ((error quit) (message "Goblins: opening TRAMP: %S" err))))
     t)))

(defun goblins-acp-links--preview (file cache)
  "Let Agent Shell Markdown size, cache and display a pinned image FILE.
Only enable the renderer's image pass on an isolated sandbox destination.
An arbitrary reply could otherwise fetch a URL or open a local file."
  (when (and (display-images-p) (file-remote-p file nil t)
             (not (string-match-p "[<>]" file)) (file-regular-p file))
    (unless cache
      (setq cache (or goblins-acp-links--cache
                      (setq goblins-acp-links--cache (make-temp-file "goblins-markdown-" t)))))
    (let ((height (goblins-acp-comint-preview-height))
          (agent-shell-markdown-render-functions nil)
          (agent-shell-markdown-document-preview-handlers nil))
      (with-temp-buffer
        (insert "![Image](<" file ">)")
        (agent-shell-markdown-replace-markup
         :complete t :render-images t :image-cache-directory cache)
        (when-let* ((image (get-text-property (point-min) 'display)))
          ;; Older Markdown versions leave the TRAMP name in the image
          ;; descriptor. Emacs's native image loader needs local bytes.
          (when (equal file (plist-get (cdr image) :file))
            (let* ((mtime (file-attribute-modification-time (file-attributes file)))
                   (key (md5 (format "%s|%s" file mtime)))
                   (copy (expand-file-name (concat key (file-name-extension file t)) cache)))
              (unless (file-exists-p copy) (copy-file file copy))
              (plist-put (cdr image) :file copy)))
          (when height (setf (image-property image :max-height) height))
          (list 'display image 'face nil 'font-lock-face nil
                'agent-shell-markdown-image-width-ratio
                (get-text-property (point-min) 'agent-shell-markdown-image-width-ratio)
                'agent-shell-markdown-image-window-width
                (get-text-property (point-min) 'agent-shell-markdown-image-window-width)))))))

(defun goblins-acp-find-file (path &optional line)
  "Visit PATH in the sandbox, at LINE, through this session's TRAMP pin."
  (interactive (list (read-string "Absolute sandbox path: "
                                  (get-text-property (point) 'goblins-acp-path))))
  (unless (and (string-prefix-p "/" path) (not (string-match-p "[[:cntrl:]]" path)))
    (user-error "Expected an absolute sandbox path"))
  (find-file (concat (goblins-acp--host) path))
  (when line
    (goto-char (point-min))
    (forward-line (1- line))))

(defun goblins-acp-links--row-pipes (avoid)
  "Count cell boundaries on this line, skipping escapes and inline code."
  (let ((end (line-end-position)) (count 0))
    (while (re-search-forward (rx (or (seq "\\" nonl) "|")) end t)
      (when (and (eq (char-after (match-beginning 0)) ?|)
                 (not (agent-shell-markdown-in-avoid-range-p (1- (point)) (point) avoid)))
        (cl-incf count)))
    count))

(defun goblins-acp-links--stream-row (avoid)
  "Close the last row for this render only, before Agent Shell lays it out.
The next update draws from the original block, never this padded copy."
  (save-excursion
    (goto-char (point-max))
    (beginning-of-line)
    (when (and agent-shell-markdown-prettify-tables
               (looking-at (rx (* blank) "|"))
               (not (agent-shell-markdown-in-avoid-range-p (point) (match-end 0) avoid))
               (zerop (forward-line -1))
               (looking-at (rx (* blank) "|" (+ nonl) "|" (* blank) line-end)))
      (let ((expected (goblins-acp-links--row-pipes avoid)))
        (forward-line 1)
        (let ((missing (- expected (goblins-acp-links--row-pipes avoid))))
          (goto-char (point-max))
          (dotimes (_ missing) (insert " |"))
          (insert "\n"))))))

(defun goblins-acp-links--prepare (context streaming)
  "Prepare streaming tables and image labels outside code for Markdown."
  (let ((avoid (agent-shell-markdown-sort-ranges
                (map-elt context :inline-code-ranges)
                (mapcar (lambda (block)
                          (cons (map-nested-elt block '(:block :start))
                                (map-nested-elt block '(:block :end))))
                        (map-elt context :source-blocks)))))
    (when streaming (goblins-acp-links--stream-row avoid))
    (goto-char (point-min))
    (while (re-search-forward "![[][^]\n]*](" nil t)
      (let ((start (match-beginning 0)) (end (point)))
        (unless (or (eq (char-before start) ?\\)
                    (agent-shell-markdown-in-avoid-range-p start end avoid))
          (put-text-property start end 'goblins-acp-image t)
          (save-excursion
            (goto-char start)
            (delete-char 1)
            (when (looking-at-p "[[]]") (forward-char) (insert-and-inherit "Image"))))))
    (goto-char (point-min))
    (while (re-search-forward "^[ \t]*\\(\\(?:file:///\\|/\\|\\.\\.?/\\)[^ \t\n]+\\.[[:alnum:]]+\\)[ \t]*$" nil t)
      (let ((start (match-beginning 1)) (end (match-end 1)) (url (match-string-no-properties 1)))
        (unless (agent-shell-markdown-in-avoid-range-p start end avoid)
          (add-text-properties start end (list 'agent-shell-markdown-frozen t 'agent-shell-markdown-url url)))))
    nil))

(defun goblins-acp-links--button (start end url preview cache)
  "Rewrite a Markdown link to a session-pinned file or explicit web action."
  (remove-list-of-text-properties
   start end '(keymap cursor-sensor-functions help-echo pointer agent-shell-markdown-url browse-url-data))
  (cond
   ((string-match-p "\\`\\(?:https?://\\|www\\.\\|mailto:\\)" url)
    (make-text-button start end 'keymap goblins-acp-comint--button-map 'face 'link
                      'agent-shell-markdown-url url 'help-echo url
                      'action (lambda (_) (browse-url url))))
   ((and goblins--session-key
         (not (string-match-p "[[:cntrl:]]" url))
         (not (string-match-p "\\`\\(?:[[:alpha:]][[:alnum:]+.-]*:\\|//\\)"
                              (string-remove-prefix "file://" url))))
    (pcase-let* ((`(,path . ,line) (goblins-acp--link-target url))
                 (file (concat (goblins-acp--host) path)))
      (make-text-button start end 'keymap goblins-acp-comint--button-map 'face 'link
                        'agent-shell-markdown-url (if line (format "%s:%d" file line) file)
                        'goblins-acp-path path 'help-echo (concat "Open in the goblin: " path)
                        'action (lambda (_) (goblins-acp-find-file path line)))
      (when (and preview (not line) (image-supported-file-p file))
        (when-let* ((props (with-demoted-errors "Goblins image: %S"
                             (goblins-acp-links--preview file cache))))
          (add-text-properties start end props)))))))

(defun goblins-acp-links-upload (label)
  "Resolve a previous upload in the chat's session after reattachment."
  (when goblins--session-key
    (let* ((file (concat (goblins-acp--host) (substring label 1)))
           (props (and (image-supported-file-p file)
                       (with-demoted-errors "Goblins image: %S"
                         (goblins-acp-links--preview file nil)))))
      (apply #'make-text-button
             label nil 'keymap goblins-acp-comint--button-map 'rear-nonsticky t
             'agent-shell-markdown-url file 'help-echo (concat "Open " file)
             'goblins-thumbnail-size (and props (length label))
             'action (lambda (_) (goblins-acp-find-file (substring label 1))) props))))

(cl-defun goblins-acp--render-markdown (&rest arguments &key complete (render-images t)
                                           image-cache-directory &allow-other-keys)
  "Render sandbox file links through this goblin's TRAMP pin."
  (let ((agent-shell-markdown-render-functions
         (list (lambda (context)
                 (goblins-acp-links--prepare
                  context (and (not complete) (derived-mode-p 'goblins-acp-view-mode))))))
        (file-name-handler-alist nil))
    (apply #'agent-shell-markdown-replace-markup
           (append '(:render-images nil :image-cache-directory nil) arguments)))
  (goblins-acp-links--pin render-images image-cache-directory))

(defun goblins-acp-links-resize-tables ()
  "Reflow Markdown tables and restore sandbox targets on rebuilt links."
  (save-excursion
    (save-restriction
      (narrow-to-region (point-min) goblins-acp-comint--panel)
      (let ((old (marker-position (goblins-acp-comint--input)))
            (file-name-handler-alist nil)
            (agent-shell-markdown-render-functions nil))
        (agent-shell-markdown-rerender-tables)
        (goblins-acp-comint--shift-draft-undo old))
      (with-silent-modifications
        (goto-char (point-min))
        (while-let ((table (text-property-search-forward 'agent-shell-markdown-table-source)))
          (save-restriction
            (narrow-to-region (prop-match-beginning table) (prop-match-end table))
            (goblins-acp-links--pin nil nil)))))))

(defun goblins-acp-links--pin (render-images image-cache-directory)
  (save-excursion
    (goto-char (point-min))
    (while-let ((match (text-property-search-forward 'agent-shell-markdown-url)))
      (let ((url (prop-match-value match)) (start (prop-match-beginning match))
            (end (prop-match-end match)))
        (unless (or (get-text-property start 'goblins-acp-path)
                    (get-text-property start 'goblins-acp-button))
          (when-let* (((get-text-property start 'goblins-acp-image))
                      (source (get-text-property start 'agent-shell-markdown-source))
                      ((string-prefix-p "[" source)))
            (put-text-property start end 'agent-shell-markdown-source (concat "!" source)))
          (goblins-acp-links--button
           start end url
           (and render-images
                (or (get-text-property start 'goblins-acp-image)
                    (and (save-excursion (goto-char start) (skip-chars-backward " \t") (bolp))
                         (save-excursion (goto-char end) (skip-chars-forward " \t") (eolp)))))
           image-cache-directory))))))

(provide 'goblins-acp-links)
;;; goblins-acp-links.el ends here
