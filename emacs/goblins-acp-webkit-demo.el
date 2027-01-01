;;; goblins-acp-webkit-demo.el --- Inline WebKit experiment -*- lexical-binding: t; no-byte-compile: t; -*-

(require 'goblins-acp-comint)
(require 'goblins-acp-model)

(defconst goblins-acp-webkit-demo--digest
  "c6e52ab746dd2bad2b46784bdfcdbf94dabb2aa0966d7fd171ef8f91197f40f2"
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

(defun goblins-acp-webkit-demo-prune (&optional all)
  "Release browsers on collapse, eviction or snapshot replacement."
  (dolist (pair goblins-acp-webkit-demo--widgets)
    (when (or all (not (gethash (car pair) goblins-acp--details)))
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
    (insert "\n")
    (when (consp full)
      (if (and (stringp html)
               (equal (secure-hash 'sha256 (encode-coding-string html 'utf-8-unix))
                      goblins-acp-webkit-demo--digest))
          (insert (propertize " " 'display (list 'xwidget :xwidget
                                                 (goblins-acp-webkit-demo--browser id html))))
        (insert "Unrecognized demo version. Update the viewer and ACP client together."))
      (insert "\n"))
    (insert "\n")))

(provide 'goblins-acp-webkit-demo)
;;; goblins-acp-webkit-demo.el ends here
