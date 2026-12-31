;;; goblins-acp-header.el --- Agent and goblin identity in chat -*- lexical-binding: t; no-byte-compile: t; -*-

(require 'goblins-views)
(require 'goblins-acp-model)
(require 'agent-shell)
(require 'agent-shell-openai)
(require 'agent-shell-anthropic)
(require 'svg)

(defvar-local goblins-acp-header--config nil)
(defvar-local goblins-acp-header--integration nil)
(defvar-local goblins-acp-header--cache nil)
(defvar-local goblins-acp-view--source nil)
(defvar-local goblins-acp-view--name nil)

(declare-function goblins-acp-view-configure "goblins-acp-view" (&optional id))

(defun goblins-acp-header-init (integration)
  "Use the public agent configuration for its name and icon only."
  (setq goblins-acp-header--integration integration
        goblins-acp-header--config
        ;; A standalone agent's authentication setup must not block attach.
        (condition-case nil
            (pcase integration
              ("codex" (agent-shell-openai-make-codex-config))
              ("claude" (agent-shell-anthropic-make-claude-code-config)))
          (user-error nil))))

(defun goblins-acp-header-control (category)
  (cl-find category (plist-get goblins-acp--state :controls) :test #'equal
           :key (lambda (control) (or (plist-get control :category) (plist-get control :id)))))

(defun goblins-acp-header--count (tokens)
  (cond ((>= tokens 1000000) (format "%.0fm" (/ tokens 1000000.0)))
        ((>= tokens 1000) (format "%.0fk" (/ tokens 1000.0)))
        (t (number-to-string tokens))))

(defun goblins-acp-header--context ()
  (let* ((usage (plist-get goblins-acp--state :usage))
         (used (plist-get usage :used))
         (size (plist-get usage :size)))
    (when (and agent-shell-show-context-usage-indicator
               (numberp used) (>= used 0) (numberp size) (> size 0))
      (let ((pct (/ (* 100.0 used) size)))
        (propertize
         (if (eq agent-shell-show-context-usage-indicator 'detailed)
             (format "%s/%s (%.0f%%)" (goblins-acp-header--count used)
                     (goblins-acp-header--count size) pct)
           (string (aref " ▁▂▃▄▅▆▇█" (min 8 (ceiling (/ pct 12.5))))))
         'face (cond ((>= pct 85) 'agent-shell-error)
                     ((>= pct 60) 'agent-shell-warning)
                     (t 'agent-shell-success)))))))

(defun goblins-acp-header--model (status)
  "Build the public `agent-shell-header-style' inputs from viewer data."
  (let* ((source goblins-acp-view--source)
         (session (and (buffer-live-p source)
                       (equal (nth 1 goblins--session-key) (buffer-local-value 'goblins--instance source))
                       (goblins--snapshot-session (buffer-local-value 'goblins--snapshot source)
                                                  (nth 2 goblins--session-key))))
         (raid (plist-get session :raid))
         (name (or (plist-get session :agent_name) goblins-acp-view--name "Goblins"))
         (config goblins-acp-header--config))
    (append
     `((:buffer-name . ,(or (map-elt config :buffer-name) "Agent"))
       (:icon-name . ,(map-elt config :icon-name))
       (:project-name . ,(goblins--safe (file-name-nondirectory (directory-file-name default-directory))))
       (:session-title . ,(goblins--safe name))
       (:session-id . ,(nth 2 goblins--session-key))
       (:raid . ,(when-let* ((value (plist-get raid :name))) (goblins--safe value)))
       (:role . ,(when-let* ((value (plist-get raid :role))) (goblins--safe value)))
       (:status . ,(goblins--safe status))
       (:context-indicator . ,(and goblins-acp--seq (goblins-acp-header--context)))
       (:width . ,(window-body-width nil t))
       (:background-mode . ,(frame-parameter nil 'background-mode)))
     (when goblins-acp--seq
       (cl-loop for (category key) in '(("model" :model-name) ("thought_level" :thought-level-name)
                                        ("mode" :mode-name))
                for control = (goblins-acp-header-control category)
                when control collect
                (let* ((value (plist-get control :value))
                       (option (goblins-acp--find value (plist-get control :options))))
                  (cons key (propertize (goblins--safe (or (plist-get option :label) value))
                                        'goblins-control (plist-get control :id)))))))))

(defun goblins-acp-header--map (target)
  "Open TARGET's setting, or all settings when clicking outside a control."
  (let ((map (make-sparse-keymap)))
    (define-key map [header-line down-mouse-1] #'ignore)
    (define-key map [header-line mouse-1]
                (lambda (event)
                  (interactive "e")
                  (let ((pos (event-start event)))
                    (with-selected-window (posn-window pos)
                      (goblins-acp-view-configure
                       (if (functionp target) (funcall target pos) target))))))
    map))

(defun goblins-acp-header--rows (model)
  (cl-flet ((field (key face)
              (when-let* ((text (map-elt model key)))
                (unless (string-empty-p text) (propertize text 'face face)))))
    (list
     (delq nil (list (field :buffer-name 'agent-shell-buffer-name)
                     (field :model-name 'agent-shell-model)
                     (field :thought-level-name 'agent-shell-thought-level)
                     (field :mode-name 'agent-shell-session-mode)
                     (map-elt model :context-indicator)))
     (delq nil (list (field :project-name 'agent-shell-session-directory)
                     (field :session-title 'agent-shell-session-title)
                     (field :raid 'agent-shell-session-id)
                     (field :role 'agent-shell-session-mode)
                     (field :status 'shadow))))))

(defun goblins-acp-header--text (rows)
  (concat " "
          (mapconcat
           (lambda (text)
             (if-let* ((id (get-text-property 0 'goblins-control text)))
                 (propertize text 'mouse-face 'mode-line-highlight
                             'local-map (goblins-acp-header--map id))
               text))
           (apply #'append rows) " ➤ ")))

(defun goblins-acp-header--icon (model)
  "Prefer Agent Shell's theme-specific cache, with an offline Goblins fallback."
  (when-let* ((name (map-elt model :icon-name)))
    (let* ((mode (symbol-name (frame-parameter nil 'background-mode)))
           (cached (ignore-errors (expand-file-name name (agent-shell-cache-dir mode))))
           (fallback (plist-get (cdr (assoc goblins-acp-header--integration goblins-agent-icons)) :svg)))
      (cond ((and cached (file-readable-p cached)) cached)
            (fallback (expand-file-name fallback goblins--icons-directory))))))

(defun goblins-acp-header--svg (model rows)
  "Draw the two Agent Shell rows with clickable settings."
  (let* ((height (frame-char-height))
         (font (face-attribute 'default :font))
         (size (or (and (fontp font) (font-get font :size)) height))
         (side (* 3 height))
         (width (max 1 (- (map-elt model :width) (frame-char-width))))
         (svg (svg-create width (+ side size)))
         (y (+ (/ size 2) height (/ (- height size) 2)))
         (icon (goblins-acp-header--icon model))
         targets)
    (when (and icon (file-readable-p icon))
      (svg-embed svg icon (if (string-suffix-p ".svg" icon) "image/svg+xml" "image/png")
                 nil :x 6 :y (/ size 2) :width side :height side))
    (dolist (row rows)
      (let ((x (if icon (+ side 16) 6)))
        (dolist (text row)
          (unless (eq text (car row))
            (svg-text svg "➤" :x (+ x 8) :y y :font-size size :fill (face-foreground 'default))
            (cl-incf x (+ 16 (frame-char-width))))
          (let ((end (+ x (* (string-width text) (frame-char-width)))))
            (svg-text svg (substring-no-properties text) :x x :y y
                      :font-size size :font-family (face-attribute 'default :family)
                      :fill (face-foreground (get-text-property 0 'face text) nil t))
            (when-let* ((id (get-text-property 0 'goblins-control text)))
              (push (list x end id) targets))
            (setq x end))))
      (cl-incf y height))
    (propertize (concat " " (propertize " " 'display (svg-image svg :scale 1)))
                'help-echo "Open settings" 'mouse-face 'mode-line-highlight
                'local-map (goblins-acp-header--map
                            (lambda (pos)
                              (pcase-let ((`(,x . ,top) (posn-object-x-y pos)))
                                (when (and x top (< top (* 2 height)))
                                  (cl-loop for (start end id) in targets
                                           when (<= start x end) return id))))))))

(defun goblins-acp-header (status)
  "Return the header for this viewer's STATUS, respecting Agent Shell's style."
  (unless (memq agent-shell-header-style '(nil none))
    (let* ((model (goblins-acp-header--model status))
           (key (list model agent-shell-header-style (selected-frame)
                      (frame-char-height) (frame-char-width) custom-enabled-themes)))
      (unless (equal-including-properties key (car goblins-acp-header--cache))
        (let* ((rows (goblins-acp-header--rows model))
               (header
                (cond
                 ((functionp agent-shell-header-style) (funcall agent-shell-header-style model))
                 ((and (eq agent-shell-header-style 'graphical)
                       (display-images-p) (image-type-available-p 'svg))
                  (condition-case nil
                      (goblins-acp-header--svg model rows)
                    (error (string-replace "%" "%%" (goblins-acp-header--text rows)))))
                 (t (string-replace "%" "%%" (goblins-acp-header--text rows))))))
          (setq goblins-acp-header--cache (cons key header))))
      (cdr goblins-acp-header--cache))))

(provide 'goblins-acp-header)
;;; goblins-acp-header.el ends here
