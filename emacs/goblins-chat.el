;;; goblins-chat.el --- Format host conversation messages -*- lexical-binding: t; -*-

;;; Commentary:
;; Each message has its own Markdown document.  A broken fence cannot
;; swallow the next sender's name or affect the reply prompt.

;;; Code:

(require 'goblins-messages)

(defcustom goblins-chat-markdown-mode 'markdown-mode
  "Function called without arguments to format each chat message.
For example, use `markdown-mode', `markdown-ts-mode', or
`markdown-modern-mode'.  A custom function can apply its own faces.
The function runs in a temporary buffer containing the message, with
mode hooks delayed.  Goblins copies faces and markup visibility back
to the conversation.  Set this variable to nil for plain text."
  ;; A mode symbol may name a library that has not been loaded yet.
  :type '(restricted-sexp :tag "Formatting function"
                          :match-alternatives (symbolp functionp))
  :group 'goblins)

(declare-function treesit-ready-p "treesit")
(declare-function treesit-query-capture "treesit.c")
(declare-function treesit-node-start "treesit.c")
(declare-function treesit-node-end "treesit.c")
(declare-function treesit-node-text "treesit")
(defvar markdown-ts-fontify-code-blocks-natively)
(defvar markdown-ts-enable-code-block-context-mode)
(defvar markdown-ts-inline-images)
(defvar markdown-ts-hide-markup)
(defvar markdown-modern-code-block-syntax-highlight)
(defvar markdown-modern-display-images)
(declare-function markdown-code-block-lang "markdown-mode")
(defvar markdown-fontify-code-blocks-natively)
(defvar markdown-hide-markup)

(defconst goblins--chat-languages
  '(("elisp" . emacs-lisp-mode) ("emacs-lisp" . emacs-lisp-mode)
    ("lisp" . lisp-mode) ("python" . python-mode) ("py" . python-mode)
    ("js" . js-mode) ("javascript" . js-mode) ("json" . js-json-mode)
    ("rust" . rust-mode) ("rs" . rust-mode) ("go" . go-mode)
    ("c" . c-mode) ("cpp" . c++-mode) ("c++" . c++-mode)
    ("java" . java-mode) ("ruby" . ruby-mode) ("sql" . sql-mode)
    ("sh" . sh-mode) ("bash" . sh-mode) ("shell" . sh-mode)
    ("css" . css-mode) ("html" . html-mode) ("diff" . diff-mode)
    ("nix" . nix-mode) ("yaml" . yaml-mode) ("typescript" . typescript-mode)
    ("ts" . typescript-mode))
  "Only these modes may be selected by an incoming code fence.")

(defun goblins--chat-code (out lang start end)
  "Highlight LANG between START and END of the Markdown buffer in OUT."
  (when-let* ((mode (cdr (assoc-string lang goblins--chat-languages t)))
              ((or (fboundp mode) (require mode nil t))))
    (let ((code (buffer-substring-no-properties start end)))
      (with-temp-buffer
        (insert code)
        (let ((inhibit-message t)) (delay-mode-hooks (funcall mode)))
        (font-lock-ensure)
        (let ((pos (point-min)))
          (while (< pos (point-max))
            (let ((next (next-single-property-change pos 'face nil (point-max))))
              (when-let* ((face (get-text-property pos 'face)))
                (font-lock-prepend-text-property
                 (+ start pos -2) (+ start next -2) 'face face out))
              (setq pos next))))))))

(defun goblins--chat-fences (out)
  "Apply code faces to OUT using the current formatter's parse."
  (pcase major-mode
    ('markdown-mode
     (dolist (matcher '(markdown-match-gfm-code-blocks markdown-match-fenced-code-blocks))
       (goto-char (point-min))
       (while (funcall matcher (point-max))
         (let ((start (match-beginning 0)) (end (match-end 0)))
           (when-let* ((lang (save-excursion (markdown-code-block-lang))))
             (ignore-errors (goblins--chat-code out lang start end)))))))
    ((or 'markdown-ts-mode 'markdown-modern-mode)
     (cl-loop for ((_ . lang) (_ . code)) on
              (treesit-query-capture
               'markdown '((fenced_code_block (info_string (language) @lang)
                                               (code_fence_content) @code)))
              by #'cddr do
              (ignore-errors
                (goblins--chat-code out (treesit-node-text lang t)
                                    (treesit-node-start code) (treesit-node-end code)))))))

(declare-function markdown-code-block-at-point-p "markdown-mode")

(defun goblins--chat-cell-width (out start end)
  "Measure visible text in OUT from START to END, ignoring hidden markup."
  (let ((width 0))
    (while (< start end)
      (let ((next (next-single-property-change start 'invisible out end)))
        (unless (get-text-property start 'invisible out)
          (cl-incf width (string-width (substring-no-properties out start next))))
        (setq start next)))
    width))

(defun goblins--chat-table-row (out)
  "Return (pipe index . preceding cell width) pairs for the current row in OUT."
  (let ((start (1- (line-beginning-position))) cells)
    (save-excursion
      (beginning-of-line)
      ;; Consume escaped characters in pairs so an escaped pipe stays in its cell.
      (while (re-search-forward "\\\\.\\||" (line-end-position) t)
        (when (eq (char-after (match-beginning 0)) ?|)
          (let ((pipe (- (point) 2)))
            (push (cons pipe (goblins--chat-cell-width out start pipe)) cells)
            (setq start (1+ pipe))))))
    (nreverse cells)))

(defun goblins--chat-align-table (out end)
  "Align separators from the current header to END in OUT without editing text."
  (let* ((begin (1- (line-beginning-position)))
         (header (goblins--chat-table-row out))
         (widths (vconcat (mapcar #'cdr header)))
         (rows (list header)))
    (forward-line 1)
    (cl-loop while (< (point) end)
             for row = (goblins--chat-table-row out)
             while (and row (length= row (length widths)))
             do (push row rows)
             (cl-loop for (_ . width) in row for i from 0
                      do (aset widths i (max (aref widths i) width)))
             (forward-line 1))
    (when (cdr rows)
      (add-face-text-property begin (1- (point)) 'fixed-pitch nil out)
      (dolist (row rows)
        (cl-loop for (pipe . width) in row for target across widths
                 when (< width target) do
                 ;; Show the unpadded source when the reader toggles markup.
                 (put-text-property pipe (1+ pipe) 'display
                                    `(when buffer-invisibility-spec
                                       . ,(concat (make-string (- target width) ?\s) "|"))
                                    out))))))

(defun goblins--chat-tables (out)
  "Align pipe tables in OUT using the formatter's document boundaries."
  (cond
   ((memq major-mode '(markdown-ts-mode markdown-modern-mode))
    (dolist (table (treesit-query-capture 'markdown '((pipe_table) @table) nil nil t))
      (goto-char (treesit-node-start table))
      (goblins--chat-align-table out (treesit-node-end table))))
   ((derived-mode-p 'markdown-mode)
    (goto-char (point-min))
    ;; A delimiter row distinguishes a table from prose containing pipes.
    (while (re-search-forward
            (rx bol (* blank) (optional "|" (* blank))
                (? ":") (+ "-") (? ":") (* blank)
                (+ "|" (* blank) (? ":") (+ "-") (? ":") (* blank))
                (optional "|" (* blank)) eol)
            nil t)
      (unless (or (= (line-beginning-position) (point-min))
                  (markdown-code-block-at-point-p))
        (let ((resume (point)))
          (forward-line -1)
          (goblins--chat-align-table out (point-max))
          (goto-char (max resume (point)))))))))

(defun goblins--chat-markdown (text mode)
  "Format TEXT using MODE without copying commands, images or keymaps."
  (unless (functionp mode)
    (require (if (eq mode 'markdown-modern-mode) 'markdown-modern mode)))
  (with-temp-buffer
    (insert text "\n")
    ;; A fence supplied by a sender must never select an arbitrary command.
    (let ((markdown-fontify-code-blocks-natively nil)
          (markdown-ts-fontify-code-blocks-natively nil)
          (markdown-ts-enable-code-block-context-mode nil)
          (markdown-ts-inline-images nil)
          (markdown-modern-code-block-syntax-highlight nil)
          (markdown-modern-display-images nil))
      (delay-mode-hooks (funcall mode))
      (setq-local markdown-hide-markup t markdown-ts-hide-markup t)
      (font-lock-ensure)
      (when (eq mode 'markdown-modern-mode) (jit-lock-fontify-now))
      (let ((out (buffer-substring-no-properties (point-min) (point-max)))
            (pos (point-min)))
        ;; Modern uses overlays, including empty display strings for markup.
        (while (< pos (point-max))
          (let ((next (next-char-property-change pos (point-max))))
            ;; Higher-priority overlays win conflicts, but lower faces
            ;; still contribute attributes such as a heading's height.
            (dolist (overlay (overlays-at pos t))
              (when-let* ((face (overlay-get overlay 'face)))
                (add-face-text-property (1- pos) (1- next) face t out)))
            (when-let* ((face (get-text-property pos 'face)))
              (add-face-text-property (1- pos) (1- next) face t out))
            (when (or (get-char-property pos 'invisible)
                      (equal (get-char-property pos 'display) ""))
              (put-text-property (1- pos) (1- next) 'invisible t out))
            (setq pos next)))
        (goblins--chat-fences out)
        (goblins--chat-tables out)
        (substring out 0 -1)))))

(defvar-local goblins--chat-cache nil)
;; Keep the rendered history when switching between reading and composing.
(put 'goblins--chat-cache 'permanent-local t)

(defun goblins--chat-text (body)
  "Format BODY once per conversation buffer, falling back to plain text."
  (unless goblins--chat-cache (setq goblins--chat-cache (make-hash-table :test #'equal)))
  (let* ((mode goblins-chat-markdown-mode)
         (key (cons mode body)))
    (or (gethash key goblins--chat-cache)
        (let ((text (goblins--messages-text body)))
          (puthash key
                   (or (and mode
                            (or (not (memq mode '(markdown-ts-mode markdown-modern-mode)))
                                (and (require 'treesit nil t)
                                     (treesit-ready-p '(markdown markdown-inline) t)))
                            (ignore-errors (goblins--chat-markdown text mode)))
                       text)
                   goblins--chat-cache)))))

(provide 'goblins-chat)
;;; goblins-chat.el ends here
