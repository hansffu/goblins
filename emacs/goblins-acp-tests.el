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
         (let* ((bytes (encode-coding-string (concat (nth 0 frames) "\n" (nth 2 frames) "\n")
                                             'utf-8-unix))
                (split (1+ (string-search (unibyte-string #xc3) bytes))))
           (goblins-acp--filter (substring bytes 0 split))
           (goblins-acp--filter (substring bytes split)))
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
    (let ((event (encode-coding-string (nth 4 frames) 'utf-8-unix)))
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

(ert-deftest goblins-acp-pages-within-a-turn-during-streaming ()
  (goblins-test--viewer
    (let ((turn (car goblins-acp--turns)))
      (setf (car goblins-acp--turns) (plist-put turn :before "b2"))
      (goblins-acp--render)
      (goto-char (point-min))
      (search-forward "Earlier blocks")
      (push-button)
      (should (equal (plist-get (car sent) :params) '(:id "t2" :before "b2")))
      (goblins-acp--receive (goblins-acp--json (nth 4 frames)))
      (goblins-acp--receive
       '(:id 2 :result (:id "t2" :kind "human" :active t
                        :blocks [(:id "b1" :kind "user" :text "Earlier prompt" :revision 1)])))
      (goblins-acp--change
       '(:type "turn" :turn (:id "t2" :kind "human" :active :false :before "b3"
                              :blocks [(:id "b3" :kind "assistant" :revision 3 :text "Héllo!!")])))
      (goblins-acp--render)
      (goto-char (point-min))
      (should-not (search-forward "Earlier blocks" nil t))
      (should (search-forward "Earlier prompt" nil t))
      (should (search-forward "Héllo!" nil t)))))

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

(ert-deftest goblins-acp-long-replies-stay-visible-and-fold-independently ()
  (goblins-test--viewer
    (let ((block '(:id "b3" :kind "assistant" :text "visible preview" :revision 2 :truncated t)))
      (goblins-acp--change (list :type "block" :turnId "t2" :block block))
      (goblins-acp--render)
      (goto-char (point-min))
      (search-forward "visible preview")
      (should-not (invisible-p (1- (point))))
      (should (equal "block" (plist-get (car sent) :method)))
      (goblins-acp-toggle)
      (should (equal "collapse" (plist-get (car sent) :method)))
      (goto-char (point-min))
      (search-forward "visible preview")
      (should (invisible-p (1- (point))))
      ;; Completed history does not subscribe until explicitly requested.
      (goblins-acp--change
       (list :type "turn" :turn (list :id "past" :kind "human" :active :false
                                      :blocks (vector (plist-put (copy-sequence block) :id "old")))))
      (goblins-acp--render)
      (should (equal "collapse" (plist-get (car sent) :method)))
      (goto-char (point-min))
      (search-forward "Load full text")
      (push-button (1- (point)))
      (should (equal "old" (plist-get (plist-get (car sent) :params) :id))))))

(ert-deftest goblins-acp-detail-survives-refresh-and-displays-unicode ()
  (goblins-test--viewer
    (goblins-acp--change '(:type "block" :turnId "t2"
                           :block (:id "b3" :kind "tool" :title "Read" :text "preview")))
    (goblins-acp--fetch "b3")
    (let ((data (json-serialize '(:id "b3" :kind "tool" :text "tail" :revision 2
                                  :truncated :false :detail (:out "blåbær")))))
      (goblins-acp--receive
       (list :id 2 :result (list :id "b3" :revision 2 :offset 0
                                 :data (decode-coding-string data 'utf-8) :next nil))))
    (goblins-acp--render)
    (should (string-search "blåbær" (buffer-string)))
    (goblins-acp--change '(:type "invalidate" :id "b3" :revision 3))
    (goblins-acp--render)
    (should (string-search "tail" (buffer-string)))
    (should (equal 3 (plist-get (car sent) :id)))))

(ert-deftest goblins-acp-prompt-survives-comint-process-keys ()
  (goblins-test--viewer
    (should (eq (key-binding (kbd "C-d")) #'delete-char))
    (dolist (key '("C-c C-d" "C-c C-\\"))
      (call-interactively (key-binding (kbd key))))
    (should (process-live-p (get-buffer-process (current-buffer))))
    (should (eq (key-binding (kbd "C-c g i")) #'goblins-info))
    (should-not (key-binding (kbd "C-c g v")))))

(ert-deftest goblins-acp-streaming-keeps-window-inside-long-row ()
  (goblins-test--viewer
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      (let ((body (apply #'concat (make-list 200 "paragraph\n"))))
        (goblins-acp--change
         (list :type "block" :turnId "t2"
               :block (list :id "b3" :kind "assistant" :text body :revision 2)))
        (goblins-acp--render)
        (goto-char 410)
        (set-window-start nil 401)
        (goblins-acp--change
         (list :type "append" :turnId "t2" :id "b3" :revision 3 :field "text"
               :offset (string-bytes body) :text "more"))
        (goblins-acp--render)
        (should (= 401 (window-start)))
        (should (= 410 (point)))))))

(ert-deftest goblins-acp-links-show-inert-targets-once ()
  (should (equal (goblins-acp--markdown "[docs](https://example.org/a) https://example.org/b" t)
                 "docs (https://example.org/a) https://example.org/b")))

(ert-deftest goblins-acp-protocol-error-keeps-draft-and-replaces-stale-status ()
  (with-temp-buffer
    (goblins-acp-mode)
    (insert "unsent")
    (setq goblins-acp--error "steer refused" goblins-acp--state '(:status "working"))
    (goblins-acp--connect '("python3" "-c" "print('invalid JSON', flush=True); input()"))
    (with-timeout (5 (ert-fail "Relay did not exit"))
      (while (process-live-p goblins--bridge) (accept-process-output nil 0.05)))
    (goblins-acp--render)
    (should (equal "unsent" (goblins-acp--draft)))
    (should (string-search "Disconnected" (buffer-string)))
    (should-not (string-search "working" (buffer-string)))
    (should-not (string-search "steer refused" (buffer-string)))))

(ert-deftest goblins-acp-transport-loss-keeps-the-buffer-and-draft ()
  (dolist (script '("print('{\"jsonrpc\":\"2.0\",\"method\":\"disconnected\",\"params\":{\"reason\":\"connection_lost\"}}')"
                    "import os; os.write(1, b'{\"text\":\"partial\\xc3')"
                    "raise SystemExit(1)"
                    "print('invalid JSON', flush=True); input()"))
    (with-temp-buffer
      (goblins-acp-mode)
      (insert "check before repeating")
      (setq goblins-acp--submitting t)
      (let ((goblins-kill-buffer-on-detach t) close-requested)
        (cl-letf (((symbol-function 'goblins--terminal-exited)
                   (lambda (&rest _) (setq close-requested t))))
          (goblins-acp--connect (list "python3" "-c" script))
          (with-timeout (5 (ert-fail "Relay did not exit"))
            (while (process-live-p goblins--bridge) (accept-process-output nil 0.05)))
          (goblins-acp--render)
          (should-not close-requested)
          (when (string-match-p "connection_lost" script)
            (should (string-search "connection_lost" (buffer-string))))
          (when (string-match-p "partial" script)
            (should (string-search "Incomplete viewer frame" (buffer-string))))
          (should (equal "check before repeating" (goblins-acp--draft)))
          (should (string-search "Submission outcome unknown" (buffer-string))))))))

(ert-deftest goblins-acp-loss-closes-only-killed-goblins-without-unsent-work ()
  (dolist (case '(("exited abnormally with code 137\n" "killed" "" nil t)
                  ("finished\n" "killed" "" nil t)
                  ("finished\n" nil "" nil nil)
                  ("finished\n" "killed" "draft" nil nil)
                  ("finished\n" "killed" "" t nil)))
    (pcase-let ((`(,event ,reason ,draft ,submitting ,close) case))
      (with-temp-buffer
        (goblins-acp-mode)
        (insert draft)
        (setq goblins--session-key '("/tmp/test" "instance" "s")
              goblins-acp--loss "connection_lost"
              goblins-acp--submitting submitting)
        (let ((goblins-kill-buffer-on-detach t) closed)
          (cl-letf (((symbol-function 'goblins--ask-daemon)
                     (lambda (_directory _instance _method _params callback)
                       (funcall callback (if reason (list :state "stopped" :stop_reason reason)
                                           '(:state "running")))))
                    ((symbol-function 'goblins--kill-detached)
                     (lambda (buffer) (setq closed (eq buffer (current-buffer))))))
            (goblins-acp--finish event nil)
            (should (eq close closed))))))))

(ert-deftest goblins-acp-clean-detach-discards-the-draft ()
  (with-temp-buffer
    (goblins-acp-mode)
    (insert "discard this")
    (let ((goblins-kill-buffer-on-detach nil))
      (goblins-acp--connect '("sh" "-c" "exit 0"))
      (with-timeout (5 (ert-fail "Relay did not exit"))
        (while (process-live-p goblins--bridge) (accept-process-output nil 0.05)))
      (should (equal "Disconnected" (plist-get goblins-acp--state :status)))
      (should (string-empty-p (goblins-acp--draft))))))

(ert-deftest goblins-acp-coalesces-invalidations-while-fetching ()
  (goblins-test--viewer
    (goblins-acp--fetch "b3")
    (dotimes (i 5)
      (goblins-acp--change (list :type "invalidate" :id "b3" :revision (+ 3 i))))
    ;; Attach and one block request, despite a slow round trip.
    (should (= 2 (length sent)))
    (goblins-acp--receive (list :id 2 :result (plist-get (goblins-acp--json (nth 7 frames)) :result)))
    (goblins-acp--render)
    (should (string-search "Héllo!" (buffer-string)))
    (should (= 3 (length sent)))
    (should (equal (plist-get (car sent) :params) '(:id "b3" :follow t)))
    (goblins-acp--receive
     '(:id 3 :result (:id "b3" :revision 7 :offset 0 :next nil
                      :data "{\"id\":\"b3\",\"revision\":7,\"kind\":\"assistant\",\"text\":\"caught up\",\"truncated\":false}")))
    (goblins-acp--render)
    (should (string-search "caught up" (buffer-string)))
    (should (= 3 (length sent)))))

(ert-deftest goblins-acp-follows-only-the-pinned-daemon-session ()
  (require 'goblins-tramp)
  (with-temp-buffer
    (let ((source (current-buffer))
          (session '(:id "s" :state "running" :cwd "/launch"
                     :selected_directory (:path "/selected"))))
      (setq-local goblins--directory "/state"
                  goblins--instance "current"
                  goblins--snapshot (list :sessions (vector session)))
      (with-temp-buffer
        (goblins-acp-mode)
        (setq-local goblins--directory "/state" default-directory "/launch/")
        (dolist (pin '(("/other" "current" "s") ("/state" "old" "s") ("/state" "current" "other")))
          (setq goblins--session-key pin)
          (with-current-buffer source (goblins--follow-worktrees))
          (should (equal "/launch/" default-directory))
          (should-not (goblins-tramp--current-session source)))
        (setq goblins--session-key '("/state" "current" "s"))
        (with-current-buffer source (goblins--follow-worktrees))
        (should (equal "/selected/" default-directory))
        (should (eq session (goblins-tramp--current-session source)))
        (setf (plist-get session :state) "stopped")
        (should-not (goblins-tramp--current-session source))))))

(ert-deftest goblins-acp-resume-preflights-the-recorded-configuration ()
  (require 'goblins-completion)
  (with-temp-buffer
    (let (checked)
      (cl-letf (((symbol-function 'goblins--configurations)
                 (lambda (_) '(:configuration "/manifest" :names ("cli" "chat")
                               :protocols (:cli "terminal" :chat "acp"))))
                ((symbol-function 'goblins--require-viewer)
                 (lambda (configs name &optional _)
                   (setq checked (goblins--configuration-field configs :protocols name))
                   (user-error "Missing viewer")))
                ((symbol-function 'goblins--host-call)
                 (lambda (&rest _) (ert-fail "Started before checking viewer"))))
        (should-error (goblins-resume (current-buffer) '(:id "r" :configuration "chat"))
                      :type 'user-error)
        (should (equal "acp" checked))))))

(ert-deftest goblins-acp-tool-details-show-command-output-and-diff-once ()
  (goblins-test--viewer
    (let ((detail '(:rawInput (:command "printf hello" :cwd "/src")
                    :rawOutput "line one\nline two"
                    :content [(:type "content" :content (:type "text" :text "line one\nline two"))
                              (:type "diff" :path "/src/test" :oldText "before\nold" :newText "after\nnew")
                              (:type "future" :payload "https://example.org/")])))
      (goblins-acp--change '(:type "block" :turnId "t2"
                             :block (:id "b3" :kind "tool" :title "Run" :text "preview")))
      (puthash "b3" (list :id "b3" :kind "tool" :title "Run" :status "completed"
                          :text "line one\nline two" :detail detail)
               goblins-acp--details)
      (goblins-acp--render)
      (goto-char (point-min))
      (search-forward "Command\nprintf hello")
      (search-forward "/src")
      (search-forward "Output\nline one\nline two")
      (should-not (search-forward "line one" nil t))
      (search-forward "Diff  /src/test")
      (search-forward "- before\n- old")
      (search-forward "+ after\n+ new")
      (search-forward "https://example.org/")
      (should-not (get-text-property (1- (point)) 'keymap))
      (should-not (string-search "rawOutput" (buffer-string)))
      (should (equal "printf hello" (plist-get (plist-get detail :rawInput) :command))))))

(ert-deftest goblins-acp-plans-and-child-activity-are-readable ()
  (goblins-test--viewer
    (goblins-acp--change '(:type "block" :turnId "t2"
                           :block (:id "b3" :kind "plan" :text "serialized preview")))
    (puthash "b3" '(:id "b3" :kind "plan" :text "serialized preview"
                    :detail (:entries [(:content "Compile" :status "completed")
                                       (:content "Check" :status "in_progress")]))
             goblins-acp--details)
    (goblins-acp--change '(:type "state" :state (:status "working"
                            :subagents [(:sessionId "child-1" :title "Verifier" :status "running"
                                         :description "Run checks")])))
    (goblins-acp--change '(:type "block" :turnId "t2"
                           :block (:id "b4" :kind "subagent" :title "Verifier"
                                   :text "Building" :detail (:sessionId "child-1"))))
    (goblins-acp--render)
    (goto-char (point-min))
    (search-forward "[completed] Compile")
    (search-forward "[in_progress] Check")
    (search-forward "Building")
    (search-forward "Subagent  Verifier  running")
    (search-forward "Run checks")
    (should-not (string-search "serialized preview" (buffer-string)))
    (should-not (string-search "child-1" (buffer-string)))))

(ert-deftest goblins-acp-footer-hides-finished-children-without-removing-history ()
  (goblins-test--viewer
    (goblins-acp--change
     '(:type "block" :turnId "t2"
       :block (:id "child" :kind "subagent" :revision 1 :title "Checker" :text "Checked files")))
    (goblins-acp--change
     '(:type "state" :state (:status "working"
                            :subagents [(:title "Checker" :status "idle" :description "Done checking")
                                        (:title "Builder" :status "completed")
                                        (:title "Archived" :status "unknown" :description "Closed thread")
                                        (:title "Runner" :status "running")])))
    (goblins-acp--render)
    (should (string-search "Checked files" (buffer-string)))
    (should (string-search "Subagent  Runner" (buffer-string)))
    (should-not (string-search "Subagent  Checker" (buffer-string)))
    (should-not (string-search "Done checking" (buffer-string)))
    (should-not (string-search "Subagent  Builder" (buffer-string)))
    (should-not (string-search "Subagent  Archived" (buffer-string)))
    (should-not (string-search "Closed thread" (buffer-string)))
    (should (= 4 (length (plist-get goblins-acp--state :subagents))))))

(ert-deftest goblins-acp-older-block-changes-wait-for-their-page ()
  (goblins-test--viewer
    (setf (car goblins-acp--turns) (plist-put (car goblins-acp--turns) :before "b2"))
    (goblins-acp--older-blocks "t2" "b2")
    (goblins-acp--receive
     '(:method "events" :params
       (:seq 8 :changes
        [(:type "block" :turnId "t2" :block (:id "b1" :revision 2 :kind "tool" :text "old preview"))
         (:type "append" :turnId "t2" :id "b0" :revision 3 :field "text" :offset 7 :text "more")
         (:type "block" :turnId "t2" :block (:id "b3" :revision 2 :kind "assistant" :text "updated"))
         (:type "block" :turnId "t2" :block (:id "b4" :revision 1 :kind "assistant" :text "new"))])))
    (should (= 2 (length sent)))
    (should (equal (mapcar #'goblins-acp--id (plist-get (car goblins-acp--turns) :blocks))
                   '("b2" "b3" "b4")))
    (goblins-acp--receive
     '(:id 2 :result (:id "t2" :kind "human" :active t
                      :blocks [(:id "b0" :kind "assistant" :revision 3 :text "earlier more")
                               (:id "b1" :kind "tool" :revision 2 :text "authoritative")])))
    (let ((blocks (plist-get (car goblins-acp--turns) :blocks)))
      (should (equal (mapcar #'goblins-acp--id blocks) '("b0" "b1" "b2" "b3" "b4")))
      (should (equal "updated" (plist-get (goblins-acp--find "b3" blocks) :text))))))

(provide 'goblins-acp-tests)
;;; goblins-acp-tests.el ends here
