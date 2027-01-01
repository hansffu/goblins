;;; goblins-acp-webkit-demo.el --- Inline WebKit experiment -*- lexical-binding: t; no-byte-compile: t; -*-

;; Loaded at Goblins startup, before optional ACP and WebKit libraries.
(require 'cl-lib)
(defvar goblins-acp--details)
(defvar goblins-acp-model-schedule-function)

(defconst goblins-acp-webkit-demo--digest
  "b3775356c132ae4ffaa214599c71540585ab586a252f4d271b0d166d27189d1c"
  "SHA-256 of packages/acp/src/webkit-demo.html.  Never run arbitrary viewer HTML.")

(defvar-local goblins-acp-webkit-demo--widgets nil
  "Alist of explicitly opened block IDs and browsers, nil while loading.")

(defun goblins-acp-webkit-demo--width (window)
  (max 1 (- (window-body-width window t) (frame-char-width (window-frame window)))))

(defun goblins-acp-webkit-demo--resize (window)
  (when (and goblins-acp-webkit-demo--widgets (window-live-p window)
             (eq (window-buffer window) (current-buffer)))
    (let ((width (goblins-acp-webkit-demo--width window)))
      (pcase-dolist (`(,_ . ,widget) goblins-acp-webkit-demo--widgets)
        (when (and widget (not (xwidget-get widget 'callback))
                   (/= width (aref (xwidget-info widget) 2)))
          (xwidget-resize widget width 412))))))

(defun goblins-acp-webkit-demo--loaded (widget event)
  "Fit the chart to its window once WebKit has finished loading."
  (when (and (eq event 'load-changed)
             (equal (nth 3 last-input-event) "load-finished")
             (xwidget-live-p widget))
    (xwidget-put widget 'callback nil)
    (when-let* ((buffer (xwidget-buffer widget))
                (window (get-buffer-window buffer t)))
      (with-current-buffer buffer
        (goblins-acp-webkit-demo--resize window)))))

(defvar-local goblins-acp-webkit-demo--editing nil
  "Browser receiving keystrokes in this chat, or nil.")

(defun goblins-acp-webkit-demo--finish (&optional apply-run)
  (when-let* ((widget goblins-acp-webkit-demo--editing))
    (setq goblins-acp-webkit-demo--editing nil)
    (remove-hook 'pre-command-hook #'goblins-acp-webkit-demo--check-focus t)
    (when (xwidget-live-p widget)
      (xwidget-webkit-execute-script
       widget (if apply-run "editRun('apply')" "editRun('cancel')")))))

(defun goblins-acp-webkit-demo--key ()
  "Send editing keys to the focused WebKit field, keeping Return out of Comint."
  (interactive)
  (pcase last-command-event
    ((or 'return 13) (goblins-acp-webkit-demo--finish t))
    ((or 'escape 27 7) (goblins-acp-webkit-demo--finish))
    (event (when goblins-acp-webkit-demo--editing
             (xwidget-perform-lispy-event goblins-acp-webkit-demo--editing
                                          (if (eq event 127) 'backspace event))))))

(defvar goblins-acp-webkit-demo--keymap
  (let ((map (make-keymap)))
    (set-char-table-range (cadr map) '(32 . 126) #'goblins-acp-webkit-demo--key)
    (dolist (key '("RET" "<return>" "<escape>" "C-g" "DEL" "<backspace>"
                   "<left>" "<right>" "<home>" "<end>" "<delete>"))
      (keymap-set map key #'goblins-acp-webkit-demo--key))
    map))

(defconst goblins-acp-webkit-demo--maps
  (list (cons 'goblins-acp-webkit-demo--editing goblins-acp-webkit-demo--keymap)))

(defun goblins-acp-webkit-demo--check-focus ()
  (unless (eq this-command #'goblins-acp-webkit-demo--key)
    (goblins-acp-webkit-demo--finish)))

(defun goblins-acp-webkit-demo--edit (widget)
  (unless (and (xwidget-live-p widget) (fboundp 'xwidget-perform-lispy-event))
    (user-error "WebKit keyboard input unavailable"))
  (goblins-acp-webkit-demo--finish)
  (xwidget-webkit-execute-script widget "editRun('start')")
  (setq goblins-acp-webkit-demo--editing widget)
  ;; Give the field priority over Evil only in the owning chat.
  (make-local-variable 'emulation-mode-map-alists)
  (cl-pushnew 'goblins-acp-webkit-demo--maps emulation-mode-map-alists)
  (add-hook 'pre-command-hook #'goblins-acp-webkit-demo--check-focus nil t)
  (message "Type a run number in the chart. RET applies it, Esc or C-g cancels."))

(defun goblins-acp-webkit-demo-prune (&optional all)
  "Release browsers on collapse, eviction or snapshot replacement."
  (dolist (pair goblins-acp-webkit-demo--widgets)
    (when (or all (not (gethash (car pair) goblins-acp--details)))
      (when (eq (cdr pair) goblins-acp-webkit-demo--editing)
        (goblins-acp-webkit-demo--finish))
      (setq goblins-acp-webkit-demo--widgets (delq pair goblins-acp-webkit-demo--widgets))
      (when (and (cdr pair) (xwidget-live-p (cdr pair))) (kill-xwidget (cdr pair))))))

(defun goblins-acp-webkit-demo--browser (id html)
  (or (cdr (assoc id goblins-acp-webkit-demo--widgets))
      (let* ((window (or (get-buffer-window nil t) (selected-window)))
             ;; Start a pixel short so the first fit changes the GTK allocation
             ;; even when the Emacs window has stayed the same size.
             (width (max 1 (1- (goblins-acp-webkit-demo--width window))))
             (widget (make-xwidget 'webkit "Test duration" width 412)))
        (unless widget (error "Could not create WebKit widget"))
        (set-xwidget-query-on-exit-flag widget nil)
        (xwidget-put widget 'callback #'goblins-acp-webkit-demo--loaded)
        (xwidget-webkit-load-html widget html)
        (setf (alist-get id goblins-acp-webkit-demo--widgets nil nil #'equal) widget)
        (add-hook 'window-buffer-change-functions #'goblins-acp-webkit-demo--resize nil t)
        (add-hook 'window-size-change-functions #'goblins-acp-webkit-demo--resize nil t)
        widget)))

(defun goblins-acp-webkit-demo-draw (block)
  "Offer the demo in BLOCK at its original position in the conversation."
  (let* ((id (plist-get block :id))
         (full (and (assoc id goblins-acp-webkit-demo--widgets)
                    (gethash id goblins-acp--details)))
         (html (and (consp full) (plist-get (plist-get full :detail) :html))))
    (insert (plist-get block :text) "  ")
    (goblins-acp-comint--button
     (if (consp full) "Hide chart" "Show chart")
     (lambda (_)
       (cond
        ((assoc id goblins-acp-webkit-demo--widgets)
         (goblins-acp--collapse id)
         (goblins-acp-webkit-demo-prune)
         (funcall goblins-acp-model-schedule-function))
        ((not (and (display-graphic-p) (fboundp 'xwidget-webkit-load-html)
                   (require 'xwidget nil t)))
         (user-error "This demo requires graphical Emacs with WebKit xwidgets"))
        (t
         ;; A streaming reply may have already been followed. Only a click
         ;; should authorize displaying its replacement as a browser.
         (goblins-acp--fetch id)
         (push (cons id nil) goblins-acp-webkit-demo--widgets)))))
    (when (consp full)
      (if (and (stringp html)
               (equal (secure-hash 'sha256 (encode-coding-string html 'utf-8-unix))
                      goblins-acp-webkit-demo--digest))
          (let ((widget (goblins-acp-webkit-demo--browser id html)))
            (insert " ")
            (goblins-acp-comint--button "Edit run" (lambda (_) (goblins-acp-webkit-demo--edit widget)))
            (insert "\n" (propertize " " 'display (list 'xwidget :xwidget widget))))
        (insert "\nUnrecognized demo version. Update the viewer and ACP client together.")))
    (insert "\n\n")))

(provide 'goblins-acp-webkit-demo)
;;; goblins-acp-webkit-demo.el ends here
