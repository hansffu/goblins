;;; goblins-acp-tests.el --- Agent chat tests -*- lexical-binding: t; -*-

(require 'ert)
(require 'goblins-acp)

(defun goblins-test--exchange ()
  (with-temp-buffer
    (insert-file-contents
     (expand-file-name "../packages/acp/schema/example.jsonl"
                       (file-name-directory (file-truename (locate-library "goblins")))))
    (split-string (buffer-string) "\n" t)))

(defmacro goblins-test--viewer (&rest body)
  (declare (indent 0))
  `(with-temp-buffer
     (goblins-acp-mode)
     (let ((frames (goblins-test--exchange)) sent)
       (setq goblins--bridge (get-buffer-process (current-buffer)))
       (cl-letf (((symbol-function 'process-send-string)
                  (lambda (_ text) (push (goblins-acp--json text) sent))))
         (goblins-acp--filter (concat (nth 0 frames) "\n" (nth 2 frames) "\n"))
         (goblins-acp--render)
         ,@body))))

(ert-deftest goblins-acp-selects-chat-only-when-advertised ()
  (cl-letf (((symbol-function 'goblins-acp-open) (lambda (&rest _) 'viewer))
            ((symbol-function 'goblins--open-terminal) (lambda (&rest _) 'terminal)))
    (should (eq (goblins--open-agent '(:protocol "acp")) 'viewer))
    (should (eq (goblins--open-agent '(:protocol "terminal")) 'terminal))
    (should (eq (goblins--open-agent nil) 'terminal))))

(ert-deftest goblins-acp-pages-while-streaming ()
  (goblins-test--viewer
    (should (equal (car sent) (goblins-acp--json (nth 1 frames))))
    (insert "local draft")
    (goto-char (point-min))
    (search-forward "Say ")
    (goblins-acp-load-history)
    (should (equal (car sent) (goblins-acp--json (nth 3 frames))))
    (let ((event (nth 4 frames)))
      (goblins-acp--filter (substring event 0 10))
      (goblins-acp--filter (concat (substring event 10) "\n" event "\n" (nth 5 frames) "\n")))
    (goblins-acp--render)
    (should (looking-at "hello"))
    (should (search-backward "Tests passed." nil t))
    (should (search-forward "Héllo!" nil t))
    (should-not (search-forward "Héllo!" nil t))
    (should (equal "local draft" (goblins-acp--draft)))
    (goblins-acp--fetch "b3")
    (should (equal (car sent) (goblins-acp--json (nth 6 frames))))
    (goblins-acp--receive (goblins-acp--json (nth 7 frames)))
    (should (equal "Héllo!" (plist-get (gethash "b3" goblins-acp--details) :text)))))

(ert-deftest goblins-acp-resynchronizes-on-gap-or-wrong-byte-offset ()
  (dolist (bad '(:gap :offset))
    (goblins-test--viewer
      (let ((frame (goblins-acp--json (nth 4 frames))))
        (if (eq bad :gap)
            (setf (plist-get (plist-get frame :params) :seq) 9)
          (setf (plist-get (aref (plist-get (plist-get frame :params) :changes) 0) :offset) 2))
        (goblins-acp--receive frame))
      (should (= (length sent) 2))
      (should (equal (if (eq bad :gap) "attach" "block") (plist-get (car sent) :method)))
      (when (eq bad :gap) (should-not goblins-acp--seq)))))

(ert-deftest goblins-acp-acceptance-and-interruption-preserve-local-edits ()
  (goblins-test--viewer
    (should (shell-maker-local-config))
    (should (eq (key-binding (kbd "RET")) #'goblins-acp-submit))
    (insert "draft")
    (call-interactively (key-binding (kbd "S-<return>")))
    (should (equal (plist-get (car sent) :method) "steer"))
    (goblins-acp--receive '(:id 2 :error (:message "unsupported")))
    (should (equal (goblins-acp--draft) "draft"))
    (goblins-acp-submit)
    (insert "more")
    (goblins-acp--receive '(:id 3 :result (:returned [])))
    (should (equal (goblins-acp--draft) "more"))
    (call-interactively (key-binding (kbd "C-c C-c")))
    (should (equal (plist-get (car sent) :method) "interrupt"))
    (goblins-acp--receive '(:id 4 :result (:returned ["first" "second"])))
    (should (equal (goblins-acp--draft) "more\n\nfirst\n\nsecond"))))

(ert-deftest goblins-acp-approvals-and-queue-are-independent-of-activity ()
  (goblins-test--viewer
    (setq goblins-acp--turns (append (plist-get (plist-get (goblins-acp--json (nth 5 frames)) :result)
                                                :turns) nil))
    (goblins-acp--change
     '(:type "state" :state (:status "paused" :queue [(:id "q" :text "later")]
                             :pending [(:id "p" :title "Run?" :options [(:id "no" :label "Deny")])])))
    (goblins-acp--render)
    (insert "draft")
    (goto-char (point-min))
    (search-forward "Tests passed.")
    (search-forward "Run?")
    (search-forward "Deny")
    (push-button (1- (point)))
    (should (equal (plist-get (car sent) :params) '(:id "p" :option "no")))
    (search-forward "Edit")
    (push-button (1- (point)))
    (should (equal (plist-get (car sent) :method) "remove"))
    (goblins-acp--receive '(:id 3 :result (:returned ["later"])))
    (should (equal (goblins-acp--draft) "draft\n\nlater"))))

(ert-deftest goblins-acp-collapsed-tool-ignores-outstanding-detail ()
  (goblins-test--viewer
    (goblins-acp--change '(:type "block" :turnId "t2"
                           :block (:id "b3" :revision 1 :kind "tool" :title "Read" :text "preview")))
    (goblins-acp--render)
    (goto-char (point-min))
    (search-forward "Read")
    (goblins-acp-toggle)
    (should (equal "block" (plist-get (car sent) :method)))
    (goblins-acp-toggle)
    (should (equal "collapse" (plist-get (car sent) :method)))
    (goblins-acp--receive (list :id 2 :result (plist-get (goblins-acp--json (nth 7 frames)) :result)))
    (goblins-acp--render)
    (should-not (string-search "Héllo!" (buffer-string)))))

(ert-deftest goblins-acp-markdown-retains-style-without-actions ()
  (let* ((agent-shell-markdown-render-functions (list (lambda (_) (ert-fail "external renderer"))))
         (text (goblins-acp--markdown "**bold** [link](/etc/passwd) ![img](https://example.org/i.png)" nil)))
    (should (string-prefix-p "bold" text))
    (should (get-text-property 0 'face text))
    (dolist (prop '(keymap display browse-url-data))
      (should-not (text-property-not-all 0 (length text) prop nil text)))))

(ert-deftest goblins-acp-eviction-keeps-turn-at-point-and-enables-reload ()
  (goblins-test--viewer
    (let ((goblins-acp-max-loaded-turns 1))
      (goblins-acp--change '(:type "turn" :turn (:id "t3" :kind "human" :active t
                                                 :blocks [(:id "b4" :kind "user" :text "new")])))
      (goto-char (point-min))
      (search-forward "Say")
      (goblins-acp--render)
      (should (string-search "Say hello" (buffer-string)))
      (goto-char (point-max))
      (goblins-acp--render)
      (should-not (string-search "Say hello" (buffer-string)))
      (goblins-acp-load-history)
      (should (equal "t3" (plist-get (plist-get (car sent) :params) :cursor))))))

(ert-deftest goblins-acp-uses-a-raw-pty-and-keeps-diagnostics-separate ()
  (with-temp-buffer
    (goblins-acp-mode)
    (goblins-acp--connect
     (list "python3" "-c"
           "import json, os, select, sys, tty
assert os.isatty(0) and os.environ['GOBLINS_NEW_TERMINAL'] == '1'
assert not select.select([0], [], [], 0)[0]
print('Starting...', file=sys.stderr)
tty.setraw(0)
print(json.dumps(dict(jsonrpc='2.0', method='ready', params=dict(version=1))), flush=True)
assert json.loads(input())['method'] == 'attach'
print(json.dumps(dict(jsonrpc='2.0', id=1, result=dict(seq=9, state=dict(status='working'), turns=[], cursor=None))), flush=True)
input()"))
    (with-timeout (5 (ert-fail "Timed out waiting for attachment"))
      (while (and (process-live-p goblins--bridge) (not goblins-acp--seq))
        (accept-process-output nil 0.05)))
    (should (equal goblins-acp--seq 9))
    (should-not (string-search "Starting" (buffer-string)))
    (let ((process goblins--bridge) (errors goblins-acp--stderr))
      (goblins-acp--close)
      (should-not (process-live-p process))
      (should-not (buffer-live-p errors)))))

(ert-deftest goblins-acp-evil-and-shell-maker-bindings-stay-local ()
  (require 'evil)
  (let ((original (copy-keymap shell-maker-mode-map))
        (queries (default-value 'kill-buffer-query-functions)))
    (with-temp-buffer
      (goblins-acp-mode)
      (evil-local-mode 1)
      (dolist (state '(normal insert))
        (evil-change-state state)
        (should (eq (key-binding (kbd "RET")) #'goblins-acp-submit))
        (should (eq (key-binding (kbd "S-<return>")) #'goblins-acp-steer)))
      (should (equal original shell-maker-mode-map))
      (should (equal queries (default-value 'kill-buffer-query-functions))))))

(ert-deftest goblins-acp-promotion-moves-the-expanded-child ()
  (goblins-test--viewer
    (setq goblins-acp--turns (list '(:id "a" :kind "activity" :summary (:assessment "Earlier"))))
    (goblins-acp--toggle-activity "a")
    (goblins-acp--receive
     '(:id 2 :result (:turns [(:id "child" :kind "background" :parent "a"
                               :blocks [(:id "b" :kind "assistant" :text "hidden")])] :cursor nil)))
    (goblins-acp--render)
    (should (string-search "hidden" (buffer-string)))
    (goblins-acp--change '(:type "turn" :turn (:id "child" :kind "human" :active t
                                               :blocks [(:id "b" :kind "assistant" :text "live")])))
    (goblins-acp--render)
    (should-not (string-search "hidden" (buffer-string)))
    (goblins-acp--toggle-activity "a")
    (should (string-search "live" (buffer-string)))))

(ert-deftest goblins-acp-inspects-hidden-pending-tools-on-demand ()
  (goblins-test--viewer
    (setq goblins-acp--turns nil)
    (goblins-acp--change '(:type "state" :state (:status "working"
                                                 :pending [(:id "p" :title "Run?" :block "b3")])))
    (goblins-acp--render)
    (goto-char (point-min))
    (search-forward "Inspect tool")
    (push-button (1- (point)))
    (should (equal "block" (plist-get (car sent) :method)))
    (should (equal "b3" (plist-get (plist-get (car sent) :params) :id)))
    (goblins-acp--receive (list :id 2 :result (plist-get (goblins-acp--json (nth 7 frames)) :result)))
    (goblins-acp--render)
    (should (string-search "Héllo!" (buffer-string)))
    (goblins-acp--change '(:type "state" :state (:status "working" :pending [])))
    (goblins-acp--render)
    (should-not (string-search "Héllo!" (buffer-string)))))

(ert-deftest goblins-acp-undo-after-streaming-only-changes-draft ()
  (goblins-test--viewer
    (buffer-enable-undo)
    (insert "unfinished")
    (goblins-acp--receive (goblins-acp--json (nth 4 frames)))
    (goblins-acp--render)
    (undo-boundary)
    (undo)
    (should (string-empty-p (goblins-acp--draft)))
    (should (string-search "Héllo!" (buffer-string)))))

(ert-deftest goblins-acp-scroll-honors-preferences-and-coalesces-requests ()
  (goblins-test--viewer
    (let ((goblins-acp-auto-load-history nil)
          (goblins-acp-page-size 6))
      (goblins-acp--scroll nil 1)
      (should (= (length sent) 1))
      (setq goblins-acp-auto-load-history t)
      (goblins-acp--scroll nil 1)
      (goblins-acp--scroll nil 1)
      (should (= (length sent) 2))
      (should (equal (plist-get (car sent) :params) '(:cursor "t2" :limit 6))))))

(provide 'goblins-acp-tests)
;;; goblins-acp-tests.el ends here
