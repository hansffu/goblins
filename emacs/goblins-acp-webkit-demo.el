;;; goblins-acp-webkit-demo.el --- Inline WebKit experiment -*- lexical-binding: t; -*-

;; Load this file before opening a chat or use M-x goblins-acp-webkit-demo directly.
(require 'goblins-acp)

(defconst goblins-acp-webkit-demo--html
  (with-temp-buffer
    (insert-file-contents
     (expand-file-name "goblins-acp-webkit-demo.html" (file-name-directory load-file-name)))
    (buffer-string)))

(defvar-local goblins-acp-webkit-demo--widget nil)

(defun goblins-acp-webkit-demo--draw ()
  ;; Reinsert the same browser on panel refresh so its JS state survives.
  (insert (propertize " " 'display (list 'xwidget :xwidget goblins-acp-webkit-demo--widget))
          "\n\n"))

(defun goblins-acp-webkit-demo--width (window)
  (max 1 (- (window-body-width window t) (frame-char-width (window-frame window)))))

(defun goblins-acp-webkit-demo--resize (window)
  (when (and goblins-acp-webkit-demo--widget (window-live-p window)
             (eq (window-buffer window) (current-buffer)))
    (let ((width (goblins-acp-webkit-demo--width window)))
      (unless (= width (aref (xwidget-info goblins-acp-webkit-demo--widget) 2))
        (xwidget-resize goblins-acp-webkit-demo--widget width 412)))))

(defun goblins-acp-webkit-demo ()
  "Toggle a local interactive WebKit chart above the ACP draft."
  (interactive)
  (unless (derived-mode-p 'goblins-acp-view-mode)
    (user-error "Run this in a Goblins ACP chat"))
  (unless (and (display-graphic-p) (fboundp 'xwidget-webkit-load-html)
               (require 'xwidget nil t))
    (user-error "This demo requires graphical Emacs with WebKit xwidgets"))
  (if goblins-acp-webkit-demo--widget
      (progn
        (remove-hook 'window-size-change-functions #'goblins-acp-webkit-demo--resize t)
        (remove-function (local 'goblins-acp-comint--panel-extra) #'goblins-acp-webkit-demo--draw)
        (goblins-acp-comint--panel)
        (kill-xwidget goblins-acp-webkit-demo--widget)
        (setq goblins-acp-webkit-demo--widget nil))
    ;; Only load the bundled page.  Never interpret chat text as HTML.
    (let ((widget (make-xwidget 'webkit "Test duration"
                                (goblins-acp-webkit-demo--width (selected-window)) 412)))
      (unless widget (user-error "Could not create WebKit widget"))
      (set-xwidget-query-on-exit-flag widget nil)
      (xwidget-webkit-load-html widget goblins-acp-webkit-demo--html)
      (setq goblins-acp-webkit-demo--widget widget)
      (add-function :after (local 'goblins-acp-comint--panel-extra) #'goblins-acp-webkit-demo--draw)
      (add-hook 'window-size-change-functions #'goblins-acp-webkit-demo--resize nil t)
      (goblins-acp-comint--panel)
      (goto-char (point-max))
      (set-window-start (selected-window)
                        (save-excursion
                          (goto-char goblins-acp-comint--panel)
                          (forward-line -3)
                          (point))))))

(defun goblins-acp-webkit-demo--button (_complete)
  "Make the repo skill's standalone invitation clickable in the rendered reply."
  (save-excursion
    (goto-char (point-min))
    (when (re-search-forward "^Toggle WebKit demo$" nil t)
      (make-text-button (match-beginning 0) (match-end 0)
                        'keymap goblins-acp-comint--button-map
                        'action (lambda (_) (goblins-acp-webkit-demo))))))

(defun goblins-acp-webkit-demo--setup ()
  (add-function :after (local 'goblins-acp-comint--render-markdown)
                #'goblins-acp-webkit-demo--button))

(add-hook 'goblins-acp-view-mode-hook #'goblins-acp-webkit-demo--setup)

(provide 'goblins-acp-webkit-demo)
;;; goblins-acp-webkit-demo.el ends here
