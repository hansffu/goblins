;;; goblins-acp-links.el --- Pinned ACP chat links -*- lexical-binding: t; no-byte-compile: t; -*-

(require 'goblins-acp-comint)
(require 'goblins-acp-model)
(require 'goblins-tramp)
(require 'map)

(defvar-local goblins-acp-links--cache nil)
(defvar-local goblins-acp-links--timer nil)
(defvar-local goblins-acp-links--pending nil)

(defun goblins-acp-links-close ()
  (when goblins-acp-links--timer (cancel-timer goblins-acp-links--timer))
  (setq goblins-acp-links--timer nil goblins-acp-links--pending nil)
  (goblins-tramp--unhold)
  (when goblins-acp-links--cache
    (with-demoted-errors "Goblins image cache: %S"
      (delete-directory goblins-acp-links--cache t))
    (setq goblins-acp-links--cache nil)))

(defun goblins-acp-links--preview (file)
  "Ask Agent Shell Markdown to render only the pinned image link FILE.
Never pass untrusted Markdown to a renderer with downloads enabled."
  (when (and goblins--session-key (string-prefix-p (concat (goblins-acp--host) "/") file))
    (goblins-tramp--hold (concat (goblins-acp--host) "/"))
    (when (and goblins-acp--seq (file-remote-p file nil t) (file-regular-p file))
      (unless goblins-acp-links--cache
        (setq goblins-acp-links--cache (make-temp-file "goblins-markdown-" t)))
      (let ((cache goblins-acp-links--cache)
            (agent-shell-markdown-render-functions nil)
            (agent-shell-markdown-document-preview-handlers nil))
        (with-temp-buffer
          ;; A standalone rendered link is a preview candidate. Keeping
          ;; FILE in a property also handles brackets and spaces literally.
          (insert (propertize "Image" 'agent-shell-markdown-url file))
          (agent-shell-markdown-replace-markup
           :complete t :render-images t :image-cache-directory cache)
          (when (get-text-property (point-min) 'display)
            (text-properties-at (point-min))))))))

(defun goblins-acp-links--show (file)
  "Apply Markdown's preview to still-present links, keeping the Evil buttons."
  (when-let* ((props (goblins-acp-links--preview file)))
    (save-excursion
      (goto-char (point-min))
      (with-silent-modifications
        (while-let ((match (text-property-search-forward 'goblins-preview file #'equal)))
          (let ((start (prop-match-beginning match)) (end (prop-match-end match)))
            (add-text-properties start end '(face nil font-lock-face nil))
            (dolist (key '(display agent-shell-markdown-image-width-ratio
                                   agent-shell-markdown-image-window-width))
              (put-text-property start end key (plist-get props key)))))))
    (agent-shell-markdown-rerender-images)))

(defun goblins-acp-links--schedule ()
  ;; TRAMP waits for process output. Never enter it from a transcript edit.
  (when (and goblins-acp-links--pending (not goblins-acp-links--timer))
    (setq goblins-acp-links--timer
          (run-at-time
           0.1 nil
           (lambda (buffer)
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (unwind-protect
                     (when (and goblins-acp--seq goblins-acp-links--pending)
                       (let ((file (pop goblins-acp-links--pending)))
                         (when (save-excursion
                                 (goto-char (point-min))
                                 (text-property-search-forward 'goblins-preview file #'equal))
                           (with-demoted-errors "Goblins image: %S"
                             (goblins-acp-model-defer-renders
                              (lambda () (goblins-acp-links--show file)))))))
                   (setq goblins-acp-links--timer nil)
                   (when goblins-acp--seq (goblins-acp-links--schedule))))))
           (current-buffer)))))

(defun goblins-acp-links--file (url)
  "Resolve URL in the sandbox using the same rules as the agent-shell viewer."
  (when (and goblins--session-key
             (not (string-match-p "[[:cntrl:]]" url))
             (not (string-match-p "\\`\\(?:[[:alpha:]][[:alnum:]+.-]*:\\|//\\)"
                                  (string-remove-prefix "file://" url))))
    (pcase-let ((`(,path . ,line) (goblins-acp--link-target url)))
      (cons (concat (goblins-acp--host) path) line))))

(defun goblins-acp-links--properties (file line)
  (let ((show (and (not line) (display-images-p) (image-supported-file-p file)
                   (or goblins-acp-auto-connect-tramp (file-remote-p file nil t)))))
    (when show
      (cl-pushnew file goblins-acp-links--pending :test #'equal)
      (goblins-acp-links--schedule))
    (list 'goblins-preview (and show file) 'face 'link 'pointer 'hand
          'keymap goblins-acp-comint--button-map 'help-echo (concat "Open " file)
          'agent-shell-markdown-url (if line (format "%s:%d" file line) file)
          'action (lambda (_) (agent-shell-markdown-visit-file :file file :line-start line)))))

(defun goblins-acp-links-upload (label)
  "Restore a previously uploaded image referenced by LABEL after reattachment."
  (when-let* ((target (goblins-acp-links--file (substring label 1))))
    (apply #'make-text-button label nil 'rear-nonsticky t
           'goblins-thumbnail-size (and (image-supported-file-p (car target)) (length label))
           (goblins-acp-links--properties (car target) nil))))

(defun goblins-acp-links-render (start end url)
  "Turn a rendered Markdown link into a button in the pinned session."
  (if (string-match-p "\\`\\(?:https?://\\|www\\.\\|mailto:\\)" url)
      (make-text-button start end 'keymap goblins-acp-comint--button-map 'face 'link
                        'agent-shell-markdown-url url 'help-echo url
                        'action (lambda (_) (browse-url url)))
    (when-let* ((target (goblins-acp-links--file url)))
      (apply #'make-text-button start end
             (goblins-acp-links--properties (car target) (cdr target))))))

(defun goblins-acp-links-markup (context)
  "Let the public Markdown link pass handle image labels outside code."
  (let ((avoid (agent-shell-markdown-sort-ranges
                (map-elt context :inline-code-ranges)
                (mapcar (lambda (block)
                          (cons (map-nested-elt block '(:block :start))
                                (map-nested-elt block '(:block :end))))
                        (map-elt context :source-blocks)))))
    (goto-char (point-min))
    (while (re-search-forward "![[][^]\n]*](" nil t)
      (let ((start (match-beginning 0)) (end (point)))
        (unless (or (eq (char-before start) ?\\)
                    (agent-shell-markdown-in-avoid-range-p start end avoid))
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

(provide 'goblins-acp-links)
;;; goblins-acp-links.el ends here
