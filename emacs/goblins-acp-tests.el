;;; goblins-acp-tests.el --- Agent chat tests -*- lexical-binding: t; no-byte-compile: t; -*-

(require 'ert)
(require 'ert-x)
(require 'goblins-acp)

(defun goblins-acp-test--exchange ()
  (with-temp-buffer
    (insert-file-contents
     (expand-file-name "../packages/acp/schema/example.jsonl"
                       (file-name-directory (file-truename (locate-library "goblins")))))
    (split-string (buffer-string) "\n" t)))

(defun goblins-acp-test--until (predicate)
  "Run timers until PREDICATE, a function called in this buffer, holds."
  (with-timeout (5 (ert-fail (list "Timed out" predicate (buffer-string))))
    (while (not (funcall predicate)) (accept-process-output nil 0.01))))

(require 'goblins-acp-client)
(require 'goblins-acp-client-generate)

(ert-deftest goblins-acp-client-bindings-match-openrpc ()
  (let* ((file (file-truename (locate-library "goblins-acp-client-generated.el")))
         (schema (expand-file-name "../packages/acp/schema/viewer.openrpc.json"
                                   (file-name-directory file))))
    (with-temp-buffer
      (insert-file-contents file)
      (should (equal (buffer-string) (goblins-acp-client-generate-source schema))))))

(defun goblins-acp-test--relay (script)
  (list "python3" "-u" "-c"
        (concat "import json, os, sys, tty
assert os.isatty(0) and os.environ['GOBLINS_NEW_TERMINAL'] == '1'
tty.setraw(0)
print('mock diagnostic', file=sys.stderr)
def send(**fields):
    print(json.dumps(dict(jsonrpc='2.0', **fields)))
" script)))

(ert-deftest goblins-acp-client-example-over-pty ()
  (let* ((example (string-join (goblins-acp-test--exchange) "\n"))
         (command (append (goblins-acp-test--relay
                           "for line in sys.argv[1].splitlines():
    frame = json.loads(line)
    if 'method' in frame and 'id' in frame:
        assert json.loads(input()) == frame
    else:
        print(line)")
                          (list example)))
         seen closed reason client)
    (unwind-protect
        (progn
          (setq client
                (goblins-acp-client-open
                 command
                 :on-ready
                 (lambda (connection)
                   (goblins-acp-client-attach
                    connection :version 1 :limit 10
                    :on-success
                    (lambda (snapshot)
                      (push (plist-get snapshot :seq) seen)
                      (goblins-acp-client-history
                       connection :cursor (plist-get snapshot :cursor) :limit 20
                       :on-success (lambda (page) (push (length (plist-get page :turns)) seen)))
                      (goblins-acp-client-block
                       connection :id "b3" :follow t
                       :on-success (lambda (chunk)
                                     (push (plist-get (json-parse-string (plist-get chunk :data)
                                                                        :object-type 'plist)
                                                      :text) seen))))))
                 :on-events
                 (lambda (events)
                   (push (plist-get events :seq) seen)
                   (when (= (plist-get events :seq) 9)
                     (goblins-acp-client-respond
                      client :id "p4" :action "accept" :content '(:way "left")
                      :on-success (lambda (accepted) (push (plist-get accepted :returned) seen)))))
                 :on-close (lambda (error) (setq closed t reason error))))
          (should-error (goblins-acp-client-attach client :version 1 :limit 10) :type 'user-error)
          (goblins-acp-test--until (lambda () closed))
          (should-not reason)
          (should (equal (reverse seen) '(7 8 1 "Héllo!" 9 [] 10)))
          (should-not (buffer-live-p (goblins-acp-client-input client)))
          (should-not (buffer-live-p (goblins-acp-client-stderr client))))
      (when client (goblins-acp-client-close client)))))

(ert-deftest goblins-acp-client-out-of-order-and-loss ()
  (let ((command (goblins-acp-test--relay
                  "send(method='ready', params=dict(version=1))
attach = json.loads(input())
send(id=attach['id'], result=dict(seq=0, state={}, turns=[], cursor=None))
block, stop, submit = [json.loads(input()) for _ in range(3)]
assert block['params'] == dict(id='a', follow=False)
assert stop['method'] == 'interrupt' and stop['params'] == {}
assert submit['params']['text'] == 'héllo\\nworld'
send(id=stop['id'], result=dict(returned=['restore']))
send(id=block['id'], error=dict(code=-32002, message='gone'))
send(method='disconnected', params=dict(reason='connection_lost'))
input()"))
        client results reasons)
    (unwind-protect
        (progn
          (setq client
                (goblins-acp-client-open
                 command
                 :on-ready (lambda (c) (goblins-acp-client-attach c :version 1 :limit 0))
                 :on-close (lambda (reason) (push reason reasons))))
          (goblins-acp-test--until (lambda () (eq 'attached (goblins-acp-client-phase client))))
          (should-error (goblins-acp-client-submit client))
          (should-error (goblins-acp-client-block client :id "a" :offset -1))
          (should-error (goblins-acp-client-submit client :text (make-string 530000 ?é))
                        :type 'user-error)
          (goblins-acp-client-block client :id "a" :follow :false
                                    :on-error (lambda (err) (push (plist-get err :code) results)))
          (goblins-acp-client-interrupt client
                                        :on-success (lambda (ok) (push (plist-get ok :returned) results)))
          (goblins-acp-client-submit client :text "héllo\nworld"
                                     :on-error (lambda (err) (push (plist-get err :disconnected) results)))
          (goblins-acp-test--until (lambda () reasons))
          (goblins-acp-client-close client)
          (should (equal reasons '("connection_lost")))
          (should (equal results '(t -32002 ["restore"])))
          (should-not (process-live-p (goblins-acp-client-process client))))
      (when client (goblins-acp-client-close client)))))

(ert-deftest goblins-acp-client-split-unicode-and-coalesced-frames ()
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (let* (seen
           (client (goblins-acp-client--create
                    :input (current-buffer) :phase 'attached
                    :on-events (lambda (events) (push events seen))))
           (first (encode-coding-string
                   (json-serialize '(:jsonrpc "2.0" :method "events"
                                     :params (:seq 8 :changes [(:type "append" :text "é")])))
                   'utf-8-unix))
           (split (1+ (cl-position #xc3 first))))
      (goblins-acp-client--filter client (substring first 0 split))
      (should-not seen)
      (goblins-acp-client--filter
       client (concat (substring first split) "\n"
                      "{\"jsonrpc\":\"2.0\",\"method\":\"events\",\"params\":{\"seq\":9,\"changes\":[]}}\n"))
      (should (equal (mapcar (lambda (e) (plist-get e :seq)) seen) '(9 8)))
      (should (equal (plist-get (aref (plist-get (cadr seen) :changes) 0) :text) "é")))))

(ert-deftest goblins-acp-client-close-is-local ()
  (let ((command (goblins-acp-test--relay
                  "send(method='ready', params=dict(version=1))
attach = json.loads(input())
send(id=attach['id'], result=dict(seq=0, state={}, turns=[], cursor=None))
request = json.loads(input())
if request['method'] == 'submit':
    input()
else:
    send(id=request['id'], result=dict(returned=['ok']))"))
        (attach (lambda (c) (goblins-acp-client-attach c :version 1 :limit 0)))
        first second failed returned)
    (unwind-protect
        (progn
          (setq first (goblins-acp-client-open command :on-ready attach)
                second (goblins-acp-client-open command :on-ready attach))
          (goblins-acp-test--until (lambda () (and (eq 'attached (goblins-acp-client-phase first))
                                                  (eq 'attached (goblins-acp-client-phase second)))))
          (goblins-acp-client-submit first :text "pending" :on-error (lambda (err) (push err failed)))
          (goblins-acp-client-interrupt second :on-success (lambda (ok) (setq returned ok)))
          (goblins-acp-client-close first)
          (goblins-acp-test--until (lambda () returned))
          (should (equal (plist-get returned :returned) ["ok"]))
          (should (= (length failed) 1))
          (should (plist-get (car failed) :disconnected)))
      (when first (goblins-acp-client-close first))
      (when second (goblins-acp-client-close second)))))

(ert-deftest goblins-acp-client-rejects-bad-relays ()
  (pcase-dolist (`(,script ,diagnostic)
                 '(("send(method='ready', params=dict(version=2))" "handshake")
                   ("os.write(1, b'{\"text\":\"partial\\xc3')" "Truncated")
                   ("sys.exit(1)" "mock diagnostic")))
    (let* (closed
           (client (goblins-acp-client-open
                    (goblins-acp-test--relay script) :on-ready #'ignore
                    :on-close (lambda (reason) (push reason closed)))))
      (unwind-protect
          (progn
            (goblins-acp-test--until (lambda () closed))
            (should (string-match-p diagnostic (car closed))))
        (goblins-acp-client-close client)))))

(require 'goblins-acp-view)

(defmacro goblins-acp-test--live (script &rest body)
  "Run BODY in a live comint buffer connected to a scripted viewer PTY."
  (declare (indent 1))
  `(save-window-excursion
     (let ((buffer (generate-new-buffer "*live viewer test*"))
           (goblins-acp-render-interval 0.01))
       (unwind-protect
           (progn
             (switch-to-buffer buffer)
             (goblins-acp-view-mode)
             (goblins-acp-view--connect
              (goblins-acp-test--relay
               (concat "def receive(method):
    request = json.loads(input())
    assert request['method'] == method, request
    return request
def accept(request, returned=[]):
    send(id=request['id'], result=dict(returned=returned))
def events(seq, *changes):
    send(method='events', params=dict(seq=seq, changes=changes))
def snapshot(seq, turns=[], cursor=None):
    req = receive('attach')
    send(id=req['id'], result=dict(seq=seq, state=state, turns=turns, cursor=cursor))
state = dict(status='idle', commands=[], controls=[], pending=[], queue=[], subagents=[], usage=None, error=None)
send(method='ready', params=dict(version=1))
" ,script)))
             ,@body)
         (when (buffer-live-p buffer) (kill-buffer buffer))))))

(ert-deftest goblins-acp-view-list-editing ()
  (goblins-acp-test--live "snapshot(0)\ninput()"
    (goblins-acp-test--until (lambda () goblins-acp--seq))
    (dolist (pair '(("- one" . "- ") ("  * nested" . "  * ") ("+ one" . "+ ")
                    ("9. item" . "10. ") ("ordinary" . "")))
      (delete-region (goblins-acp-comint--input) (point-max))
      (insert (car pair))
      (execute-kbd-macro (kbd "C-j"))
      (should (equal (goblins-acp-comint--draft) (concat (car pair) "\n" (cdr pair))))
      (execute-kbd-macro (kbd "S-<return>"))
      (should (equal (goblins-acp-comint--draft) (concat (car pair) "\n\n"))))
    (insert "- pasted\nplain\n1. start")
    (require 'evil)
    (evil-local-mode 1)
    (evil-change-state 'normal)
    (execute-kbd-macro (kbd "o"))
    (should (string-suffix-p "- pasted\nplain\n1. start\n2. " (goblins-acp-comint--draft)))))

(ert-deftest goblins-acp-view-header-and-subagents ()
  (goblins-acp-test--live
      "state.update(usage=dict(used=5,size=20), controls=[dict(id='effort',category='thought_level', label='Reasoning',value='hi',options=[dict(id='hi',label='High'),dict(id='lo',label='Low')])], subagents=[dict(title='Scout',description='Reading files',status='running'),dict(title='Finished',status='completed')])
snapshot(1)
req=receive('configure')
assert req['params']==dict(id='effort',value='lo')
accept(req)
state.update(subagents=[])
events(2,dict(type='state',state=state))
input()"
    (goblins-acp-test--until (lambda () (string-search "Scout" (buffer-string))))
    (setq-local goblins-acp-view--source (current-buffer) goblins--instance "instance"
                goblins--session-key '("/state" "instance" "id")
                goblins--snapshot '(:sessions [(:id "id" :agent_name "Maple"
                                                :raid (:name "Forest" :role "reviewer"))]))
    (goblins-acp-header-init "codex")
    (let* ((agent-shell-header-style 'text)
           (header (goblins-acp-header "working")))
      (dolist (label '("Codex" "Maple" "Forest" "reviewer" "High" "5/20 (25%%)"))
        (should (string-search label header)))
      (should (get-text-property (string-search "High" header) 'local-map header)))
    (should-not (string-search "Finished" (buffer-string)))
    (insert "draft")
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "2. Low")))
      (execute-kbd-macro (kbd "C-c C-t")))
    (goblins-acp-test--until (lambda () (not (string-search "Scout" (buffer-string)))))
    (should (equal (goblins-acp-comint--draft) "draft"))))

(ert-deftest goblins-acp-view-header-agent-shell-styles ()
  (with-temp-buffer
    (goblins-acp-view-mode)
    (goblins-acp-header-init "claude")
    (setq-local goblins-acp-view--name "krug" goblins-acp--seq 1
                default-directory "/src/goblins/"
                goblins-acp--state '(:usage (:used 136000 :size 258000)))
    (let* ((agent-shell-header-style (lambda (model) (map-elt model :session-title)))
           (model (goblins-acp-header--model "idle"))
           (rows (goblins-acp-header--rows model)))
      (should (equal (goblins-acp-header "idle") "krug"))
      (should (equal (car rows) '("Claude" "136k/258k (53%)")))
      (should (equal (cadr rows) '("goblins" "krug" "idle")))
      (should (eq (get-text-property 0 'face (caar rows)) 'agent-shell-buffer-name))
      (setq agent-shell-header-style nil)
      (should-not (goblins-acp-header "idle")))))

(ert-deftest goblins-acp-view-evil-table-cell-copy-and-highlight ()
  (goblins-acp-test--live
      "md='| File | Notes |\\n|---|---|\\n| [Read](/src/a.txt) | All tests passed and rendering is consistent across the supported themes |\\n| Next | More |'
block=dict(id='a',kind='assistant',revision=1,text=md,truncated=False)
snapshot(1,[dict(id='t',kind='human',active=False,blocks=[block])])
input()"
    (let ((goblins--pins (make-hash-table :test #'equal))
          (kill-ring nil)
          (kill-ring-yank-pointer nil)
          (expected "All tests passed and rendering is consistent across the supported themes"))
      (setq-local goblins--session-key '("/state" "instance" "viewer"))
      (goblins-acp-test--until (lambda () (string-search "Notes" (buffer-string))))
      (goto-char (point-max))
      (insert "draft")
      (require 'evil)
      (evil-local-mode 1)
      (evil-change-state 'normal)
      (let ((other (split-window-right)))
        (goblins-acp-view--layout (selected-window))
        (goto-char (point-min))
        (search-forward "consistent")
        (execute-kbd-macro (kbd "h"))
        (should (> (length goblins-acp-comint--cell-overlays) 1))
        (should-not kill-ring)
        (should (eq (key-binding (kbd "<return>")) #'goblins-acp-comint-return))
        (execute-kbd-macro (kbd "<return>"))
        (should (equal (car kill-ring) expected))
        (delete-window other)
        (goblins-acp-view--layout (selected-window))
        (should (cl-intersection (overlays-at (point)) goblins-acp-comint--cell-overlays))
        (setq kill-ring nil)
        (execute-kbd-macro (kbd "RET"))
        (should (equal (car kill-ring) expected))
        (search-backward "Read")
        (let (visited)
          (cl-letf (((symbol-function 'goblins-acp-find-file)
                     (lambda (path &optional _) (setq visited path))))
            (execute-kbd-macro (kbd "RET")))
          (should (equal visited "/src/a.txt")))
        (execute-kbd-macro (kbd "G"))
        (should-not goblins-acp-comint--cell-overlays)
        (should (equal (goblins-acp-comint--draft) "draft"))))))

(ert-deftest goblins-acp-view-streaming-table-leaves-code-alone ()
  (with-temp-buffer
    (insert "```text\n| a | b |\n|---|---|\n| partial")
    (let ((before (buffer-string)))
      (goblins-acp-links--prepare (agent-shell-markdown-context) t)
      (should (equal (buffer-string) before)))
    (erase-buffer)
    (insert "| a | b | c |\n|---|---|---|\n| `a|b` | c\\|d")
    (goblins-acp-links--prepare (agent-shell-markdown-context) t)
    (should (string-suffix-p "| `a|b` | c\\|d | |\n" (buffer-string)))))

(ert-deftest goblins-acp-view-streaming-table-renders-partial-row ()
  (goblins-acp-test--live
      "md='| Team | Lead | Result |\\n|---|---|---|\\n| Tools | Hana | Done |\\n| Central'
block=dict(id='a',kind='assistant',revision=1,text=md,truncated=False)
snapshot(1,[dict(id='t',kind='human',active=True,blocks=[block])])
for rev,part in enumerate([' | Terry | Detailed',' findings |','\\n\\nFinished'],2):
    req=receive('submit')
    accept(req)
    events(rev,dict(type='append',turnId='t',id='a',field='text',revision=rev,offset=len(md.encode()),text=part))
    md+=part
input()"
    (dolist (word '("Central" "Detailed" "findings" "Finished"))
      (goblins-acp-test--until (lambda () (string-search word (buffer-string))))
      (save-excursion
        (goto-char (point-min))
        (search-forward "Central")
        (should (goblins-acp-comint--cell))
        (should (= 3 (length (goblins-acp-comint--cell-line))))
        (unless (equal word "Central")
          (search-forward "Detailed")
          (should (goblins-acp-comint--cell))))
      (unless (equal word "Finished")
        (goto-char (point-max))
        (insert "continue")
        (goblins-acp-comint-submit)))
    (should (equal (plist-get (aref (plist-get (car goblins-acp--turns) :blocks) 0) :text)
                   "| Team | Lead | Result |\n|---|---|---|\n| Tools | Hana | Done |\n| Central | Terry | Detailed findings |\n\nFinished"))))

(ert-deftest goblins-acp-view-reattach-table-stops-at-complete-row ()
  (goblins-acp-test--live
      "md='| Participant | Team | Points |\\n|---|---|---|\\n| Krug | Forest | 14 |\\n| Snickerdoodle | Terry | This sentence is cut ha'
block=dict(id='a',kind='assistant',revision=1,text=md,truncated=True)
snapshot(1,[dict(id='t',kind='human',active=False,blocks=[block])])
req=receive('block')
assert req['params']==dict(id='a',follow=True)
block.update(text=md+'lfway through |',truncated=False)
send(id=req['id'],result=dict(id='a',revision=1,offset=0,data=json.dumps(block),next=None))
input()"
    (goblins-acp-test--until (lambda () (string-search "Show full text" (buffer-string))))
    (goto-char (point-min))
    (search-forward "Krug")
    (should (goblins-acp-comint--cell))
    (should-not (string-search "Snickerdoodle" (buffer-string)))
    (search-forward "Show full text")
    (backward-char)
    (execute-kbd-macro (kbd "RET"))
    (goblins-acp-test--until (lambda () (string-search "Snickerdoodle" (buffer-string))))
    (goto-char (point-min))
    (search-forward "Snickerdoodle")
    (should (goblins-acp-comint--cell))
    (should-not (string-search "Show full text" (buffer-string)))))

(ert-deftest goblins-acp-view-table-resize-keeps-draft-and-links ()
  (goblins-acp-test--live
      "md='| File | Notes |\\n|---|---|\\n| [Read](/src/a.txt) | '+('words '*20)+' |'
block=dict(id='a',kind='assistant',revision=1,text=md,truncated=False)
snapshot(1,[dict(id='t',kind='human',active=False,blocks=[block])])
input()"
    (let ((goblins--pins (make-hash-table :test #'equal)))
      (setq-local goblins--session-key '("/state" "instance" "viewer"))
      (goblins-acp-test--until (lambda () (string-search "Notes" (buffer-string))))
      (goto-char (point-max))
      (insert "draft")
      (undo-boundary)
      (insert "!")
      (undo-boundary)
      (let ((other (split-window-right)))
        (dolist (small '(t nil))
          (unless small (delete-window other))
          (goblins-acp-view--layout (selected-window))
          (should (eobp))
          (save-excursion
            (search-backward "Notes")
            (should (get-text-property (point) 'read-only))
            (should (equal (get-text-property (point) 'agent-shell-markdown-table-width)
                           (window-body-width nil t)))
            (search-forward "Read")
            (should (equal (get-text-property (1- (point)) 'goblins-acp-path) "/src/a.txt")))
          (when small (undo-only 1))
          (should (equal (goblins-acp-comint--draft) "draft")))))))

(ert-deftest goblins-acp-view-diff-opens-pinned-file ()
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (goblins-acp-view-mode)
      (setq-local goblins--session-key '("/state" "instance" "viewer")
                  goblins-acp-view--expanded '("edit"))
      (let ((goblins--pins (make-hash-table :test #'equal))
            (goblins-acp--turns
             '((:id "t" :kind "human"
                :blocks [(:id "edit" :kind "tool" :title "Edit settings" :text ""
                          :detail (:content [(:type "diff" :path "/src/editor.el"
                                              :oldText "old\nkeep\n" :newText "new\nkeep\n")]))]))))
        (goblins-acp-view--transcript)
        (goto-char (point-min))
        (search-forward "View diff")
        (backward-char)
        (should (button-at (point)))
        (save-excursion
          (search-forward "-old")
          (should (eq (get-text-property (1- (point)) 'face) 'diff-removed))
          (search-forward "+new")
          (should (eq (get-text-property (1- (point)) 'face) 'diff-added)))
        (let ((expected (concat (goblins-acp--host) "/src/editor.el")))
          (execute-kbd-macro (kbd "RET"))
          (with-current-buffer (window-buffer)
            (should (derived-mode-p 'agent-shell-diff-mode))
            (unwind-protect
                (cl-letf (((symbol-function 'find-file)
                           (lambda (file) (throw 'visited file))))
                  (should (equal (catch 'visited (agent-shell-diff-open-file)) expected)))
              (agent-shell-diff-kill-buffer (current-buffer)))))))))

(ert-deftest goblins-acp-view-attach-and-resize-show-recent-replies ()
  (goblins-acp-test--live
      "block = dict(id='a', kind='assistant', text='line\\n'*100, revision=1, truncated=False)
snapshot(1, [dict(id='t', kind='human', active=False, blocks=[block])])
input()"
    (goblins-acp-test--until (lambda () (string-search "line" (buffer-string))))
    (should (= (point) (point-max)))
    (should (< (point-min) (window-start) goblins-acp-comint--panel))
    (insert "first\nlast")
    (backward-char 5)
    (let ((cursor (point))
          (other (split-window-below)))
      (run-hook-with-args 'window-size-change-functions (selected-window))
      (let ((small (window-start)))
        (delete-window other)
        (run-hook-with-args 'window-size-change-functions (selected-window))
        (should (< (window-start) small))
        (should (= cursor (point))))
      (goto-char (point-min))
      (forward-line 5)
      (set-window-start nil (point))
      (forward-line 2)
      (let ((top (window-start)))
        (run-hook-with-args 'window-size-change-functions (selected-window))
        (should (= top (window-start)))))))

(ert-deftest goblins-acp-view-scroll-loads-history-without-moving-reader ()
  (goblins-acp-test--live
      "def turn(i):
    block = dict(id='b'+str(i), kind='user', text='Question '+str(i), revision=1, truncated=False)
    return dict(id=str(i), kind='human', active=False, blocks=[block])
snapshot(1, [turn(i) for i in range(20,30)], '20')
req = receive('history')
assert req['params']==dict(cursor='20',limit=3)
send(id=req['id'],result=dict(cursor='17',turns=[turn(i) for i in range(17,20)]))
req = receive('history')
assert req['params']['cursor']=='17'
send(id=req['id'],result=dict(cursor=None,turns=[turn(16)]))
input()"
    (let ((goblins-acp-page-size 3)
          (goblins-acp-auto-load-history nil))
      (goblins-acp-test--until (lambda () (string-search "Question 20" (buffer-string))))
      (insert "draft")
      (let ((goblins-acp-auto-load-history t))
        (run-hook-with-args 'window-scroll-functions (selected-window) (point-min))
        (should-not goblins-acp--paging))
      (goto-char (point-min))
      (search-forward "Question 20")
      (set-window-start nil (pos-bol))
      (let ((scroll (lambda () (run-hook-with-args 'window-scroll-functions
                                                   (selected-window) (window-start)))))
        (funcall scroll)
        (should-not goblins-acp--paging)
        (setq goblins-acp-auto-load-history t)
        (funcall scroll)
        (funcall scroll)
        (goblins-acp-test--until (lambda () (string-search "Question 17" (buffer-string))))
        (should (looking-back "Question 20" (pos-bol)))
        (should (= (window-start) (pos-bol)))
        (should (equal "draft" (goblins-acp-comint--draft)))
        (setq goblins-acp-auto-load-history nil)
        (execute-kbd-macro (kbd "C-c C-l"))
        (goblins-acp-test--until (lambda () (string-search "Question 16" (buffer-string))))
        (should (looking-back "Question 20" (pos-bol)))
        (should-not (string-search "Earlier messages" (buffer-string)))))))

(ert-deftest goblins-acp-view-evict-only-offscreen-history ()
  (goblins-acp-test--live
      "def turn(id):
    block = dict(id='b'+id, kind='user', text=id, revision=1, truncated=False)
    return dict(id=id, kind='human', active=False, blocks=[block])
snapshot(1, [turn('old question'), turn('new question')])
req = receive('history')
assert req['params']['cursor']=='new question'
send(id=req['id'],result=dict(cursor=None,turns=[turn('old question')]))
input()"
    (let ((goblins-acp-max-loaded-turns 1))
      (goblins-acp-test--until (lambda () (string-search "new question" (buffer-string))))
      (goto-char (point-max))
      (set-window-start nil (point-min))
      (goblins-acp-view--render)
      (should (string-search "old question" (buffer-string)))
      (set-window-start nil (save-excursion (search-backward "new question") (pos-bol)))
      (goblins-acp-view--render)
      (should-not (string-search "old question" (buffer-string)))
      (should (save-excursion (goto-char (window-start)) (looking-at "new question")))
      (goblins-acp-load-history)
      (goblins-acp-test--until (lambda () (string-search "old question" (buffer-string))))
      ;; Paging at the draft must survive the next live update.
      (goblins-acp-view--render)
      (should (string-search "old question" (buffer-string)))
      (goto-char (point-min))
      (goblins-acp-view--render)
      (goto-char (point-max))
      (goblins-acp-view--render)
      (should-not (string-search "old question" (buffer-string))))))

(ert-deftest goblins-acp-view-stream-history-and-resync ()
  (goblins-acp-test--live
      "snapshot(1, cursor='older')
req = receive('submit')
assert req['params']['text'] == 'Hello'
accept(req)
def block(id, kind, text):
    return dict(id=id, kind=kind, text=text, revision=1, truncated=False)
turn = dict(id='t', kind='human', active=True, blocks=[block('u', 'user', 'Hello'), block('a', 'assistant', 'Hé')])
events(2, dict(type='turn', turn=turn))
req = receive('history')
assert req['params']['cursor'] == 'older'
events(3, dict(type='append', turnId='t', id='a', field='text', offset=3, revision=2, text='llo!'))
events(3, dict(type='remove', id='t'))
prior = dict(id='p', kind='human', active=False, blocks=[block('prev','user','Before')])
send(id=req['id'], result=dict(cursor=None, turns=[prior, turn]))
req = receive('submit')
send(id=req['id'], error=dict(code=-32003, message='Refused'))
events(5, dict(type='remove', id='t'))
snapshot(5, [prior])
input()"
    (goblins-acp-test--until (lambda () (equal goblins-acp-view--status "idle")))
    (insert "Hello")
    (execute-kbd-macro (kbd "RET"))
    (insert "next")
    (goblins-acp-test--until (lambda () (string-search "Hé" (buffer-string))))
    (set-marker (mark-marker) (save-excursion (search-backward "Hé")))
    (search-backward "Hello")
    (goblins-acp-load-history)
    (goblins-acp-test--until (lambda () (string-search "Héllo!" (buffer-string))))
    (should (string-search "Before" (buffer-string)))
    (should (looking-at "Hello"))
    (should (save-excursion (goto-char (mark t)) (looking-at "Héllo!")))
    (goto-char (point-max))
    (should (equal (goblins-acp-comint--draft) "next"))
    (execute-kbd-macro (kbd "RET"))
    (insert "more")
    (goblins-acp-test--until (lambda () (and (equal goblins-acp--seq 5)
                                           (not (string-search "Héllo!" (buffer-string))))))
    (should (equal (goblins-acp-comint--draft) "next\n\nmore"))
    (should (string-search "Refused" (buffer-string)))))

(ert-deftest goblins-acp-view-upload-is-binary ()
  (let* ((data (unibyte-string 0 13 10 128 255))
         (command (list "python3" "-c"
                        "import sys; assert sys.stdin.buffer.read() == bytes([0,13,10,128,255]); print('done')")))
    (should (equal "done" (goblins-acp-context--write command data)))))

(defmacro goblins-acp-test--with-upload (&rest body)
  "Exercise the actual pinned path handling with an in-memory goblin."
  (declare (indent 0))
  `(let ((goblins--pins (make-hash-table :test #'equal))
         (goblins--session-key '("/state" "instance" "viewer"))
         (uploads (make-hash-table :test #'equal)))
     (require 'goblins-tramp)
     (cl-letf (((symbol-function 'goblins-acp-context--write)
                (lambda (command data)
                  (should (equal (seq-take (member "exec" command) 7)
                                 '("exec" "--instance" "instance" "--session" "viewer" "viewer" "--")))
                  (let* ((template (car (last command)))
                         (path (string-replace "XXXXXXXXXXXX" "ZaB2eFg4iJk6" template)))
                    (should (string-prefix-p "/tmp/goblins-chat-XXXXXXXXXXXX." template))
                    (puthash (concat "/goblins:viewer:" path) data uploads)
                    path))))
       ,@body)))

(ert-deftest goblins-acp-view-private-attachment ()
  (ert-with-temp-file source :suffix ".pdf"
    (let ((coding-system-for-write 'no-conversion))
      (write-region (unibyte-string 37 80 68 70 0 128 255) nil source nil 'silent))
    (with-temp-buffer
      (goblins-acp-view-mode)
      (setq goblins-acp--seq 1)
      (goblins-acp-test--with-upload
        (goblins-acp-attach-file source)
        (should (equal (string-trim (goblins-acp-comint--draft)) "@/tmp/goblins-chat-ZaB2eFg4iJk6.pdf"))
        (should-not (string-search (file-name-nondirectory source) (goblins-acp-comint--draft)))
        (delete-region (goblins-acp-comint--input) (point-max))
        (should (equal (gethash "/goblins:viewer:/tmp/goblins-chat-ZaB2eFg4iJk6.pdf" uploads)
                       (unibyte-string 37 80 68 70 0 128 255)))))))

(ert-deftest goblins-acp-view-delete-whole-thumbnail ()
  (with-temp-buffer
    (goblins-acp-view-mode)
    (cl-letf (((symbol-function 'goblins-acp-context--preview) (lambda (&rest _) "thumbnail")))
      (dolist (backward '(t nil))
        (insert "before ")
        (let ((start (point)))
          (insert (goblins-acp-context--link "/tmp/image.png") " after")
          (if backward
              (progn (search-backward " after") (delete-char -1))
            (goto-char start)
            (delete-char 1))
          (should (equal "before  after" (goblins-acp-comint--draft)))
          (delete-region (goblins-acp-comint--input) (point-max))))
      (insert "look\n\n" (goblins-acp-context--link "/tmp/image.png"))
      (delete-char -1)
      (should (equal (goblins-acp-comint--draft) "look\n\n"))
      (should (overlay-get goblins-acp-comint--indent 'after-string)))))

(ert-deftest goblins-acp-view-image-height-respects-renderer-default ()
  (cl-letf (((symbol-function 'display-images-p) (lambda () t))
            ((symbol-function 'file-remote-p) (lambda (&rest _) t))
            ((symbol-function 'file-regular-p) (lambda (_) t))
            ((symbol-function 'agent-shell-markdown-replace-markup)
             (lambda (&rest _)
               (put-text-property (point-min) (point-max) 'display
                                  (list 'image :type 'png :max-height 500)))))
    (dolist (goblins-acp-image-max-height '(20 6 nil))
      (let* ((props (goblins-acp-links--preview "/goblins:test:/tmp/p.png" "/tmp/"))
             (image (plist-get props 'display)))
        (should (= (image-property image :max-height)
                   (if goblins-acp-image-max-height
                       (* goblins-acp-image-max-height (frame-char-height))
                     500)))))))

(ert-deftest goblins-acp-view-inline-image ()
  (with-temp-buffer
    (goblins-acp-view-mode)
    (setq goblins-acp--seq 1)
    (insert "before\nafter")
    (search-backward "\n")
    (goblins-acp-test--with-upload
      (cl-letf (((symbol-function 'goblins-acp-context--preview) (lambda (&rest _) "thumbnail")))
        (goblins-acp-context--yank 'image/png "pixels")))
    (should (looking-at "after"))
    (insert "more ")
    (should-not (button-at (1- (point))))
    (let ((text (goblins-acp-comint--draft)))
      (should (equal text "before\n\n@/tmp/goblins-chat-ZaB2eFg4iJk6.png\nmore after"))
      (goblins-acp-comint--output
       (lambda ()
         (goblins-acp-view--draw-row (list 'block (list :kind "user" :text text) nil) nil)))
      (goto-char (point-min))
      (search-forward "@")
      (should (get-text-property (point) 'read-only))
      (should (button-at (point)))
      (should (equal "thumbnail" (get-text-property (point) 'display))))))

(ert-deftest goblins-acp-view-evil-paste-and-queue-focus ()
  (with-temp-buffer
    (goblins-acp-view-mode)
    (setq goblins-acp--seq 1)
    (insert "look")
    (backward-char)
    (goblins-acp-test--with-upload
      (cl-letf (((symbol-function 'goblins-acp-context--preview) (lambda (&rest _) "thumbnail")))
        (cl-progv '(evil-state) '(normal)
          (goblins-acp-context--yank 'image/png "pixels"))))
    (should (equal (goblins-acp-comint--draft) "look\n\n@/tmp/goblins-chat-ZaB2eFg4iJk6.png\n"))
    (setq goblins-acp-comint--queue (list (list :id "q" :text (goblins-acp-comint--draft))))
    (delete-region (goblins-acp-comint--input) (point-max))
    (insert "unfinished")
    (goblins-acp-comint--panel)
    (goto-char (point-min))
    (search-forward "@")
    (goblins-acp-comint--panel)
    (should (button-at (point)))
    (should (equal "thumbnail" (get-text-property (point) 'display)))))

(ert-deftest goblins-acp-view-yank-media-and-open ()
  (ert-with-temp-file root :directory t
    (goblins-acp-test--live
        "snapshot(0)
req = receive('submit')
text = req['params']['text']
assert text=='look\\n\\n@/tmp/goblins-chat-ZaB2eFg4iJk6.png\\nhere', text
send(id=req['id'], error=dict(code=-32003, message='Refused'))
input()"
      (setq default-directory (file-name-as-directory root))
      (goblins-acp-test--until (lambda () goblins-acp--seq))
      (insert "look")
      (let ((data (unibyte-string 137 80 78 71 13 10 26 10 0 255))
            opened)
        (goblins-acp-test--with-upload
          (cl-letf (((symbol-function 'image-type-available-p) (lambda (type) (eq type 'png)))
                    ((symbol-function 'gui-get-selection)
                     (lambda (_selection target &rest _)
                       (pcase target ('TARGETS [image/png]) ('image/png data)))))
            (yank-media))
          (should (eobp))
          (insert "here")
          (goblins-acp-comint-submit)
          (goblins-acp-test--until (lambda () (string-search "Refused" (buffer-string))))
          (goto-char (point-max))
          (search-backward "@")
          (cl-letf (((symbol-function 'find-file-other-window) (lambda (file) (setq opened file))))
            (push-button))
          (should (equal opened "/goblins:viewer:/tmp/goblins-chat-ZaB2eFg4iJk6.png"))
          (should (equal (concat "look\n\n@" (file-local-name opened) "\nhere") (goblins-acp-comint--draft)))
          (should (equal (gethash opened uploads) data))
          (should-not (directory-files root nil directory-files-no-dot-files-regexp)))))))

(ert-deftest goblins-acp-view-disconnected-does-not-retarget ()
  (with-temp-buffer
    (goblins-acp-view-mode)
    (setq goblins-acp--seq 1)
    (with-temp-buffer
      (goblins-acp-view-mode)
      (should-error (goblins-acp-context--target nil) :type 'user-error))))

(ert-deftest goblins-acp-view-send-file-and-region ()
  (ert-with-temp-file root :directory t
    (goblins-acp-test--live
        "snapshot(0)
input()"
      (goblins-acp-test--until (lambda () goblins-acp--seq))
      (setq default-directory (file-name-as-directory root))
      (let ((chat (current-buffer))
            (file (expand-file-name "sample text.el"))
            (goblins-display-agent-function #'switch-to-buffer))
        (insert "Check")
        (with-temp-file file (insert "private\nsecond\nthird\n"))
        (with-temp-buffer
          (setq buffer-file-name file)
          (insert-file-contents file)
          (save-window-excursion
            (switch-to-buffer (current-buffer))
            (goblins-acp-send-file))
          (should (equal (with-current-buffer chat (goblins-acp-comint--draft))
                         (concat "Check\n\n@" (prin1-to-string file))))
          (goto-char (point-min))
          (forward-line 1)
          (push-mark (point-max) t t)
          (let ((transient-mark-mode t))
            (save-window-excursion
              (switch-to-buffer (current-buffer))
              (goblins-acp-send-file))))
        (should (string-suffix-p "sample text.el:2-3\n\nsecond\nthird\n" (goblins-acp-comint--draft)))
        (should-not (string-search "private" (goblins-acp-comint--draft)))
        (goto-char (point-max))
        (insert "@sample text.el")
        (let ((start (- (point) (length "@sample text.el"))))
          (goto-char (+ 2 start))
          (let ((completion (goblins-acp-context-complete)))
            (goto-char (point-max))
            (funcall (plist-get (nthcdr 3 completion) :exit-function) "sample text.el" 'finished))
          (should (button-at start))
          (should (string-suffix-p (concat "@" (prin1-to-string file)) (goblins-acp-comint--draft))))))))

(ert-deftest goblins-acp-view-send-dired-files-to ()
  (ert-with-temp-file root :directory t
    (goblins-acp-test--live
        "snapshot(0)
input()"
      (goblins-acp-test--until (lambda () goblins-acp--seq))
      (setq default-directory (file-name-as-directory root))
      (let ((chat (current-buffer))
            (goblins-display-agent-function #'switch-to-buffer))
        (dolist (name '("a" "b" "c")) (with-temp-file (expand-file-name name) (insert "private")))
        (let ((dired (dired-noselect root)))
          (unwind-protect
              (save-window-excursion
                (switch-to-buffer dired)
                (dired-goto-file (expand-file-name "a" root))
                (dired-mark 2)
                (cl-letf (((symbol-function 'completing-read)
                           (lambda (_prompt candidates &rest _)
                             (should (member (buffer-name chat) candidates))
                             (buffer-name chat))))
                  (goblins-acp-send-file-to))
                (should (eq (current-buffer) chat))
                (should (equal (string-trim (goblins-acp-comint--draft))
                               (concat "@" (expand-file-name "a" root) "\n\n@" (expand-file-name "b" root)))))
            (kill-buffer dired)))))))

(ert-deftest goblins-acp-view-detach-closes-only-confirmed-attachments ()
  (dolist (case '((t nil (:state "running") "draft" t)
                  (t nil (:state "running") "" nil (("pending" . refused)))
                  (t nil (:state "running") "" t (("acknowledged" . accepted)))
                  (nil nil (:state "running") "" nil)
                  (t nil (:state "stopped") "" nil)
                  (t "connection_lost" (:state "running") "" nil)
                  (t "connection_lost" (:state "stopped" :stop_reason "killed") "" t)
                  (t "connection_lost" (:state "stopped" :stop_reason "killed") "draft" nil)))
    (pcase-let ((`(,enabled ,reason ,record ,draft ,close . ,pending) case))
      (with-temp-buffer
        (goblins-acp-view-mode)
        (setq-local goblins--session-key '("directory" "instance" "session"))
        (insert draft)
        (setq goblins-acp-view--outbox (car pending))
        (let ((goblins-kill-buffer-on-detach enabled) (chat (current-buffer)) closed)
          (cl-letf (((symbol-function 'goblins--ask-daemon)
                     (lambda (directory instance method params callback)
                       (should (equal (list directory instance method params)
                                      '("directory" "instance" sessions.get (:session "session"))))
                       (funcall callback record)))
                    ((symbol-function 'goblins--kill-detached)
                     (lambda (buffer) (setq closed (eq buffer chat)))))
            (goblins-acp-view--disconnected reason)
            (should (eq close closed))
            (when reason (should (equal draft (goblins-acp-comint--draft))))))))))

(ert-deftest goblins-acp-view-queue-and-loss ()
  (goblins-acp-test--live
      "state.update(status='working', queue=[dict(id='q', text='queued')])
snapshot(0)
req = receive('remove')
assert req['params']['id']=='q'
state.update(queue=[])
events(1, dict(type='state', state=state))
accept(req, ['queued'])
req = receive('steer')
assert req['params']['text'] == 'draft\\n\\nqueued'
send(method='disconnected', params=dict(reason='connection_lost'))"
    (goblins-acp-test--until (lambda () goblins-acp-comint--queue))
    (insert "draft")
    (search-backward "Edit")
    (execute-kbd-macro (kbd "RET"))
    (goblins-acp-test--until (lambda () (equal (goblins-acp-comint--draft) "draft\n\nqueued")))
    (execute-kbd-macro (kbd "M-RET"))
    (goblins-acp-test--until (lambda () (string-search "outcome unknown" (buffer-string))))
    (should (equal (goblins-acp-comint--draft) "draft\n\nqueued"))
    (should-error (goblins-acp-comint-submit) :type 'user-error)))

(ert-deftest goblins-acp-view-background-table ()
  (goblins-acp-test--live
      "summary = dict(count=2, participants=['riddler'], assessment='# We won!\\n\\n| Guess | Number | Response |\\n|---:|---:|---|\\n| 10 | **541** | Correct! |')
snapshot(1, [dict(id='a', kind='activity', active=False, summary=summary, blocks=[])])
req = receive('activity')
assert req['params']['id']=='a'
events(2, dict(type='turn', turn=dict(id='a', kind='activity', active=True, summary=summary, blocks=[])))
block = dict(id='b', kind='assistant', revision=1, text='Earlier guess', truncated=False)
turn = dict(id='child', kind='background', parent='a', active=False, blocks=[block])
send(id=req['id'], result=dict(turns=[turn], cursor=None))
input()"
    (goblins-acp-test--until (lambda () (string-search "Show the work" (buffer-string))))
    (goto-char (point-min))
    (mapc #'search-forward '("Background activity" "2 messages · riddler" "We won!" "Guess"))
    (should (search-forward "541"))
    (should-not (string-search "**541**" (buffer-string)))
    (should-not (string-search "|---:|---:|---|" (buffer-string)))
    (should-not (string-search "\\u000a" (buffer-string)))
    (should-not (invisible-p (1- (point))))
    (search-backward "Background activity")
    (execute-kbd-macro (kbd "RET"))
    (should (invisible-p (save-excursion (search-forward "541"))))
    (execute-kbd-macro (kbd "RET"))
    (should-not (invisible-p (search-forward "541")))
    (search-backward "Background activity")
    (execute-kbd-macro (kbd "RET"))
    (search-forward "Show the work")
    (backward-char)
    (execute-kbd-macro (kbd "RET"))
    (goblins-acp-test--until (lambda () (string-search "Earlier guess" (buffer-string))))
    (goto-char (point-min))
    (search-forward "Background activity")
    (should (invisible-p (save-excursion (search-forward "541"))))
    (backward-char)
    (execute-kbd-macro (kbd "RET"))
    (should-not (string-search "**541**" (buffer-string)))
    (mapc #'search-forward '("541" "Hide the work" "Earlier guess"))))

(ert-deftest goblins-acp-view-inert-file-links ()
  (with-temp-buffer
    (goblins-acp-view-mode)
    (goblins-acp-comint--output
     (lambda () (goblins-acp-comint--markdown "[notes](/tmp/notes.md) [web](https://example.org)" t)))
    (search-backward "web")
    (should (get-text-property (point) 'keymap))
    (search-backward "notes")
    (should-not (get-text-property (point) 'keymap))
    (should-not (get-text-property (point) 'agent-shell-markdown-url))))

(ert-deftest goblins-acp-view-connects-tramp-before-attaching ()
  (dolist (mode '(enabled failed disabled))
    (with-temp-buffer
      (goblins-acp-view-mode)
      (setq-local goblins--session-key '("/state" "instance" "viewer"))
      (let ((goblins--pins (make-hash-table :test #'equal))
            (goblins-acp-auto-connect-tramp (not (eq mode 'disabled)))
            calls)
        (cl-letf (((symbol-function 'goblins-tramp--hold)
                   (lambda (root)
                     (push root calls)
                     (when (eq mode 'failed) (error "Unavailable"))))
                  ((symbol-function 'goblins-acp-client-open)
                   (lambda (&rest _) (push 'attach calls) (throw 'attached t))))
          (catch 'attached (goblins-acp-view--connect '("viewer")))
          (should (equal (reverse calls) (if (eq mode 'disabled)
                                             '(attach)
                                           '("/goblins:viewer:/" attach)))))))))

(ert-deftest goblins-acp-view-pinned-markdown-links ()
  (with-temp-buffer
    (goblins-acp-view-mode)
    (setq-local goblins--session-key '("/state" "instance" "viewer")
                default-directory "/ssh:remote:/project/")
    (let ((goblins--pins (make-hash-table :test #'equal))
          (goblins-acp-auto-connect-tramp t)
          visited browsed previews)
      (cl-letf (((symbol-function 'display-images-p) (lambda (&rest _) t))
                ((symbol-function 'image-supported-file-p)
                 (lambda (file) (string-match-p "\\.\\(png\\|svg\\)\\'" file)))
                ((symbol-function 'goblins-acp-links--preview)
                 (lambda (file _) (push file previews) '(display "preview" face nil)))
                ((symbol-function 'goblins-acp-find-file)
                 (lambda (path line) (setq visited (list :file (concat (goblins-acp--host) path) :line-start line))))
                ((symbol-function 'browse-url) (lambda (url &rest _) (setq browsed url))))
        (goblins-acp-comint--output
         (lambda ()
           (goblins-acp-comint--markdown
            (concat "See ![Chart](out/chart.svg), [notes](/tmp/notes.md#L8) and ![Web](https://example.org/a.png).\n\n"
                    "[Screen](file:///tmp/screen.png)\n\n/tmp/plot.svg\n\n"
                    "`![Literal](code.png)`\n\n```text\n![Sample](/tmp/sample.svg)\n```\n") t)))
        (should (equal (sort (copy-sequence previews) #'string<)
                       '("/goblins:viewer:/project/out/chart.svg" "/goblins:viewer:/tmp/plot.svg"
                         "/goblins:viewer:/tmp/screen.png")))
        (should (equal (goblins-pin "viewer") goblins--session-key))
        (should-not browsed)
        (goto-char (point-min))
        (search-forward "Chart")
        (backward-char)
        (goblins-acp-comint-return)
        (should (equal (plist-get visited :file) "/goblins:viewer:/project/out/chart.svg"))
        (search-forward "notes")
        (backward-char)
        (goblins-acp-comint-return)
        (should (equal visited '(:file "/goblins:viewer:/tmp/notes.md" :line-start 8)))
        (search-forward "Web")
        (backward-char)
        (goblins-acp-comint-return)
        (should (equal browsed "https://example.org/a.png"))
        (search-forward "![Literal](code.png)")
        (search-forward "![Sample](/tmp/sample.svg)")
        (goblins-acp-links-close)
        (should-not goblins-acp-links--cache)))))

(ert-deftest goblins-acp-view-reattach-image-keeps-the-whole-reference ()
  (with-temp-buffer
    (goblins-acp-view-mode)
    (setq-local goblins--session-key '("/state" "instance" "viewer"))
    (let* ((goblins--pins (make-hash-table :test #'equal))
           (path "@/tmp/goblins-chat-hSZVWkVLJBl3.png")
           (text (concat "Look here\n" path "\nthen text"))
           (goblins-acp--turns
            (list (list :kind "human" :id "t"
                        :blocks (list (list :kind "user" :id "u" :text text)
                                      '(:kind "assistant" :id "a" :text "Done"))))))
      (cl-letf (((symbol-function 'image-supported-file-p) (lambda (_) t))
                ((symbol-function 'goblins-acp-links--preview)
                 (lambda (&rest _)
                   ;; TRAMP and Markdown both match strings during a preview.
                   (string-match "x+" (concat "/" (make-string 95 ?x)))
                   '(display "preview"))))
        (goblins-acp-view--transcript))
      (goto-char (point-min))
      (search-forward "Look here\n")
      (should (looking-at (regexp-quote (concat path "\nthen text"))))
      (should (equal (button-label (button-at (point))) path))
      (should (equal (get-text-property (point) 'display) "preview"))
      (search-forward "Done")
      (should (= 2 (goblins-acp-test--shown "Me"))))))

(ert-deftest goblins-acp-view-image-fallback-and-history ()
  (with-temp-buffer
    (goblins-acp-view-mode)
    (setq-local goblins--session-key '("/state" "instance" "viewer"))
    (let ((goblins--pins (make-hash-table :test #'equal))
          (goblins-acp-auto-connect-tramp nil))
      (cl-letf (((symbol-function 'display-images-p) (lambda (&rest _) t))
                ((symbol-function 'image-supported-file-p) (lambda (_) t)))
        (goblins-acp-comint--output
         (lambda ()
           (insert (goblins-acp-comint--with-thumbnails "@/tmp/goblins-chat-ZaB2eFg4iJk6.png") "\n")
           (goblins-acp-comint--markdown "![](/tmp/unavailable.png)" t)))
        (should-not (text-property-not-all (point-min) goblins-acp-comint--panel 'display nil))
        (goto-char (point-min))
        (search-forward "@/tmp/")
        (should (equal (get-text-property (point) 'agent-shell-markdown-url)
                       "/goblins:viewer:/tmp/goblins-chat-ZaB2eFg4iJk6.png"))
        (search-forward "Image")
        (should (button-at (1- (point))))))))

(ert-deftest goblins-acp-view-inline-question ()
  (goblins-acp-test--live
      "fields = dict(
    twist=dict(type='string', title='What twist?', oneOf=[
        dict(const='you', title='You pick'), dict(const='me', title='I pick', description='You guess')]),
    color=dict(type='string', enum=['red','blue'], default='blue'),
    extras=dict(type='array', items=dict(anyOf=[dict(const='a', title='Map'),dict(const='b', title='Lamp')])),
    certain=dict(type='boolean', title='Certain'),
    notify=dict(type='boolean', title='Notify'),
    note=dict(type='string', title='Additional answer or note'))
schema = dict(type='object', properties=fields, required=['twist','notify'])
state.update(pending=[dict(id='q', title='Round three', options=[], form=dict(blocking=True, schema=schema))])
snapshot(0)
req = receive('respond')
assert req['params']==dict(id='q', action='accept', content=dict(twist='me', extras=['b'], certain=True, notify=False))
accept(req)
state.update(pending=[])
events(1, dict(type='state', state=state))
input()"
    (goblins-acp-test--until (lambda () (string-search "Round three" (buffer-string))))
    (insert "unsent draft")
    (goto-char (point-min))
    (mapc #'search-forward '("Round three" "What twist?" "(*) You pick" "( ) I pick" "You guess"
                             "(*) blue" "[ ] Map" "[ ] Lamp" "[ ] Certain" "[ ] Notify"
                             "Additional answer or note: (empty)"))
    (search-backward "(*) You pick")
    (should-error (push-button) :type 'user-error)
    (execute-kbd-macro (kbd "TAB"))
    (should (looking-at (regexp-quote "( ) I pick")))
    (execute-kbd-macro (kbd "RET"))
    (goblins-acp-test--until (lambda () (looking-at (regexp-quote "(*) I pick"))))
    (should (string-search "( ) You pick" (buffer-string)))
    (cl-labels ((toggle (before after)
                  (goto-char (point-min))
                  (search-forward before)
                  (backward-char)
                  (push-button)
                  (goblins-acp-test--until (lambda () (looking-at (regexp-quote after))))))
      (toggle "(*) blue" "( ) blue")
      (toggle "[ ] Map" "[x] Map")
      (toggle "[ ] Lamp" "[x] Lamp")
      (should (string-search "[x] Map" (buffer-string)))
      (toggle "[x] Map" "[ ] Map")
      (toggle "[ ] Certain" "[x] Certain"))
    (search-forward "Submit")
    (backward-char)
    (execute-kbd-macro (kbd "RET"))
    (goblins-acp-test--until (lambda () (not (string-search "Round three" (buffer-string)))))
    (should (equal goblins-acp--seq 1))
    (should (equal (goblins-acp-comint--draft) "unsent draft"))))

(ert-deftest goblins-acp-view-long-question-keeps-window-start ()
  (goblins-acp-test--live
      "fields = {'question_'+str(i): dict(type='string', title='Question '+str(i), enum=['First','Second','Third']) for i in range(12)}
fields.update(branch=dict(type='string', title='Which branch?'), unavailable=dict(type='string', enum=[]))
schema = dict(type='object', properties=fields, required=['branch'])
state.update(pending=[dict(id='q', title='Options', options=[], form=dict(blocking=True, schema=schema))])
snapshot(0)
req = receive('respond')
assert req['params']==dict(id='q', action='decline')
accept(req)
state.update(pending=[])
events(1, dict(type='state', state=state))
input()"
    (goblins-acp-test--until (lambda () (string-search "Question 10" (buffer-string))))
    (search-backward "unavailable (unsupported)")
    (search-backward "Question 8")
    (let ((start (line-beginning-position)))
      (set-window-start nil start)
      (search-forward "Second")
      (backward-char)
      (push-button)
      (goblins-acp-test--until (lambda () (looking-at (regexp-quote "(*) Second"))))
      (should (= start (window-start))))
    (search-forward "Submit")
    (backward-char)
    (should (string-search "Which branch?" (error-message-string (should-error (push-button) :type 'user-error))))
    (search-forward "Decline")
    (backward-char)
    (push-button)
    (goblins-acp-test--until (lambda () (not (string-search "Question 10" (buffer-string)))))
    (should (= goblins-acp--seq 1))
    (should (<= (window-start) goblins-acp-comint--panel))))

(ert-deftest goblins-acp-view-required-radio-preserves-answer ()
  (let ((answers (make-hash-table :test #'equal)))
    (puthash "color" "red" answers)
    ;; Re-selecting the active required radio option cannot clear it.
    (should-error (goblins-acp-view--field "color" '(:type "string" :enum ["red" "blue"])
                                           answers "red" t)
                  :type 'user-error)
    (should (equal (gethash "color" answers) "red"))))

(ert-deftest goblins-acp-view-resync-open-tool ()
  (goblins-acp-test--live
      "tool = dict(id='b', kind='tool', title='Read file', revision=1, text='', truncated=True)
turn = dict(id='t', kind='human', active=True, blocks=[tool])
snapshot(0, [turn])
for revision in (1, 2):
    req = receive('block')
    assert req['params']['id']=='b'
    full = dict(tool, text='content '+str(revision), truncated=False)
    send(id=req['id'], result=dict(id='b', revision=revision, offset=0, data=json.dumps(full), next=None))
    if revision==1:
        events(3, dict(type='remove', id='t'))
        tool.update(revision=2)
        snapshot(3, [turn])
input()"
    (should-error (goblins-acp--fetch "b") :type 'user-error)
    (should-error (goblins-acp--toggle-activity "a") :type 'user-error)
    (should-not (gethash "a" goblins-acp--activities))
    (should-not (gethash "b" goblins-acp--fetches))
    (goblins-acp-test--until (lambda () (string-search "Read file" (buffer-string))))
    (search-backward "Read file")
    (execute-kbd-macro (kbd "RET"))
    (goblins-acp-test--until (lambda () (string-search "content 2" (buffer-string))))
    (goto-char (point-max))
    (should-not (invisible-p (search-backward "content 2")))))

(ert-deftest goblins-acp-view-open-tool-and-answer ()
  (goblins-acp-test--live
      "tool = dict(id='b', kind='tool', title='Read sample', category='read', revision=2, text='', truncated=True)
turn = dict(id='t', kind='human', active=True, blocks=[tool])
snapshot(0, [turn])
req = receive('block')
assert req['params']==dict(id='b', follow=True)
tool.update(text='Full content', truncated=False, detail=dict(rawInput=dict(command='echo blåbær')))
send(id=req['id'], result=dict(id='b', revision=2, offset=0, data=json.dumps(tool), next=None))
state.update(pending=[dict(id='p', title='Allow?', options=[dict(id='no', label='Deny')])])
events(1, dict(type='state', state=state))
req = receive('answer')
assert req['params']==dict(id='p', option='no')
accept(req)
schema = dict(type='object', properties=dict(note=dict(type='string', title='Note'), branch=dict(type='string', default='main')), required=['note'])
state.update(pending=[dict(id='x', title='Your note', options=[], form=dict(blocking=True, schema=schema))])
events(2, dict(type='state', state=state))
req = receive('respond')
assert req['params']==dict(id='x', action='accept', content=dict(note='prøve', branch='main'))
accept(req)
state.update(pending=[])
events(3, dict(type='state', state=state))
input()"
    (goblins-acp-test--until (lambda () (string-search "Read sample" (buffer-string))))
    (insert "unsent")
    (search-backward "Read sample")
    (execute-kbd-macro (kbd "RET"))
    (goblins-acp-test--until (lambda () (string-search "Full content" (buffer-string))))
    (goto-char (point-max))
    (should-not (invisible-p (search-backward "Full content")))
    (should (search-backward "blåbær" nil t))
    (search-forward "Deny")
    (backward-char)
    (should (eq (key-binding (kbd "C-c g i")) #'goblins-info))
    (should-not (eq (key-binding (kbd "C-c g v")) #'goblins-paste-image))
    (should (eq (key-binding (kbd "C-c g v")) #'goblins-acp-send-clipboard-image))
    ;; The same approval survives a queue update while point is on Deny.
    (setq goblins-acp--state
          (plist-put (copy-sequence goblins-acp--state) :queue [(:id "q" :text "pending")]))
    (goblins-acp-view--render)
    (should (equal (button-label (button-at (point))) " Deny "))
    (let ((chat (current-buffer)))
      (save-selected-window
        (select-window (split-window-below))
        (switch-to-buffer (get-buffer-create "*scratch*"))
        (with-current-buffer chat
          (setq goblins-acp--state (plist-put (copy-sequence goblins-acp--state) :queue []))
          (goblins-acp-view--render))))
    (should (equal (button-label (button-at (point))) " Deny "))
    (execute-kbd-macro (kbd "RET"))
    (goblins-acp-test--until (lambda () (string-search "Your note" (buffer-string))))
    (goto-char (point-max))
    (search-backward "main")
    (search-backward "Note")
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "prøve")))
      (push-button))
    (goblins-acp-test--until (lambda () (string-search "\"prøve\"" (buffer-string))))
    (goto-char (point-max))
    (search-backward "Submit")
    (push-button)
    (goblins-acp-test--until (lambda () (not (string-search "Your note" (buffer-string)))))
    (should (equal goblins-acp--seq 3))
    (should (equal (goblins-acp-comint--draft) "unsent"))))

(defun goblins-acp-test--draw ()
  "Bring the chat up to date, with what agent-shell answers later."
  (let ((end (+ (float-time) 0.02)))
    (while (< (float-time) end) (accept-process-output nil 0.01)))
  (goblins-acp--render))

(defmacro goblins-acp-test--with-chat (&rest body)
  "Run BODY in the agent-shell buffer of a goblin that is not connected."
  (declare (indent 0))
  `(let* ((agent-shell-inhibit-system-sleep nil)
          (kill-buffer-query-functions nil)
          (goblins-acp-render-interval 60)
          (goblins-acp-auto-connect-tramp nil)
          ;; A window left over from another test may show this buffer.
          (goblins-acp-auto-load-history nil)
          (buffer (goblins-acp--buffer nil "s" "gribble" temporary-file-directory)))
     ;; Leave the user's saved input history alone.
     (cl-letf (((symbol-function 'shell-maker--write-input-ring-history) #'ignore))
       (unwind-protect (with-current-buffer buffer ,@body)
         (kill-buffer buffer)))))

(defmacro goblins-acp-test--viewer (&rest body)
  "Run BODY in a chat attached to the exchange in example.jsonl.
SENT has the requests, newest first, and FRAMES the exchange."
  (declare (indent 0))
  `(goblins-acp-test--with-chat
     (let ((frames (goblins-acp-test--exchange))
           (send (symbol-function 'process-send-string))
           sent)
       (setq goblins--bridge (make-pipe-process :name "relay" :buffer nil :noquery t)
             goblins--session-key '("/state" "instance" "s"))
       (cl-letf (((symbol-function 'process-send-string)
                  (lambda (process text)
                    (if (eq process goblins--bridge) (push (goblins-acp--json text) sent)
                      (funcall send process text))))
                 ((symbol-function 'goblins--forget-terminal) #'ignore))
         (let* ((bytes (encode-coding-string (concat (nth 0 frames) "\n" (nth 2 frames) "\n")
                                             'utf-8-unix))
                (split (1+ (string-search (unibyte-string #xc3) bytes))))
           (goblins-acp--filter (substring bytes 0 split))
           (goblins-acp--filter (substring bytes split)))
         (goblins-acp-test--until (lambda () goblins-acp--load))
         (goblins-acp--render)
         (goblins-acp-test--draw)
         ,@body))))

(ert-deftest goblins-acp-tramp-load ()
  (dolist (failure '(nil file-error quit))
    (let ((enabled (and failure t))
          (goblins--pins (make-hash-table :test #'equal))
          (attributes (symbol-function 'file-attributes))
          opened)
      (cl-letf (((symbol-function 'file-attributes)
                 (lambda (file &rest args)
                   (if (equal file "/goblins:s:/")
                       (progn
                         (push (cons file tramp-error-show-message-timeout) opened)
                         (signal (or failure 'file-error) '("Unavailable")))
                     (apply attributes file args)))))
        (goblins-acp-test--with-chat
          (setq goblins--session-key '("/state" "instance" "s")
                goblins-acp-auto-connect-tramp enabled
                goblins-acp--seq 1)
          (goblins-acp-test--until (lambda () goblins-acp--load))
          (goblins-acp--render)
          (should goblins-acp--told)
          (goblins-acp--render)
          (should (equal opened (and enabled '(("/goblins:s:/")))))
          (should (eq enabled (goblins-tramp--host-in-use-p "s"))))
        (should-not (goblins-tramp--host-in-use-p "s"))))))

(ert-deftest goblins-acp-disconnect-during-tramp-setup ()
  (with-temp-buffer
    (let ((other (current-buffer))
          (goblins--pins (make-hash-table :test #'equal)))
      (unwind-protect
          (goblins-acp-test--with-chat
            (setq goblins--session-key '("/state" "instance" "s")
                  goblins-acp-auto-connect-tramp t
                  goblins-acp--seq 1)
            (goblins-acp-test--until (lambda () goblins-acp--load))
            (cl-letf (((symbol-function 'goblins--forget-terminal) #'ignore)
                      ((symbol-function 'goblins--terminal-exited) #'ignore)
                      ((symbol-function 'goblins-tramp--hold)
                       (lambda (_)
                         (setq goblins-tramp--held-host "s")
                         (with-current-buffer other
                           (goblins-acp--schedule)
                           (should-not goblins-acp--timer))
                         (goblins-acp--finish "lost\n" nil)
                         (should goblins-tramp--held-host))))
              (goblins-acp--render))
            (should-not goblins-tramp--held-host)
            (should (buffer-local-value 'goblins-acp--timer other)))
        (when goblins-acp--timer (cancel-timer goblins-acp--timer))))))

(defun goblins-acp-test--shown (text)
  "Return how often TEXT is in the buffer."
  (save-excursion (goto-char (point-min)) (how-many (regexp-quote text))))

(defun goblins-acp-test--change (&rest changes)
  (mapc #'goblins-acp--change changes)
  (goblins-acp--render))

(defun goblins-acp-test--press (label)
  "Press RET on the last button LABEL."
  (goto-char (point-max))
  (search-backward label)
  (call-interactively (key-binding (kbd "RET")))
  (goblins-acp-test--draw))

(defun goblins-acp-test--answer (id result)
  "Answer request ID with RESULT and show what follows."
  (goblins-acp--receive (list :id id :result result))
  (goblins-acp-test--draw))

(defun goblins-acp-test--type (text)
  (goto-char (point-max))
  (insert text))

(ert-deftest goblins-acp-selects-chat-only-when-advertised ()
  (cl-letf (((symbol-function 'goblins-acp-open) (lambda (integration &rest _) integration))
            ((symbol-function 'goblins--open-terminal) (lambda (&rest _) 'terminal)))
    (should (equal (goblins--open-agent '(:protocol "acp" :integration "codex")) "codex"))
    (should (eq (goblins--open-agent '(:protocol "terminal")) 'terminal))
    (should (eq (goblins--open-agent nil) 'terminal))))

(ert-deftest goblins-acp-launches-use-the-comint-viewer ()
  (cl-letf (((symbol-function 'goblins-acp-view-open) #'list))
    (dolist (agent '("codex" "claude"))
      (should (equal (goblins--open-agent (list :protocol "acp" :integration agent)
                                          "s" "name" "/project/" nil t)
                     (list "s" "name" "/project/" nil t agent))))))

(ert-deftest goblins-acp-is-an-agent-shell-without-side-effects ()
  (let ((map (copy-keymap agent-shell-mode-map))
        (queries (default-value 'kill-buffer-query-functions)))
    (goblins-acp-test--viewer
      (should (derived-mode-p 'agent-shell-mode))
      (should (equal (buffer-name) "*Goblin: gribble*"))
      (should (shell-maker-busy))
      (should-not (local-variable-p 'goblins-acp--state (get-buffer-create "*scratch*")))
      ;; Its commands act on the sandbox, whatever key runs them.
      (should (eq (key-binding (kbd "M-RET")) #'goblins-acp-steer))
      (should (eq (key-binding (kbd "S-<return>")) #'newline))
      (should (eq (command-remapping 'agent-shell-reload) #'goblins-acp-reload))
      (should-error (call-interactively (command-remapping 'agent-shell-restart)) :type 'user-error)
      (should (eq (key-binding (kbd "C-d")) #'delete-char))
      (dolist (key '("C-c C-d" "C-c C-\\")) (call-interactively (key-binding (kbd key))))
      (should (process-live-p (get-buffer-process (current-buffer))))
      (should (eq (key-binding (kbd "C-c g i")) #'goblins-info))
      (should-not (key-binding (kbd "C-c g v"))))
    (should (equal map agent-shell-mode-map))
    (should (equal queries (default-value 'kill-buffer-query-functions)))))

(ert-deftest goblins-acp-pages-while-streaming ()
  (goblins-acp-test--viewer
    (should (equal (car sent) (goblins-acp--json (nth 1 frames))))
    (goblins-acp-test--type "local draft")
    (goto-char (point-min))
    (search-forward "Say ")
    (goblins-acp-load-history)
    (should (equal (car sent) (goblins-acp--json (nth 3 frames))))
    (let ((event (encode-coding-string (nth 4 frames) 'utf-8-unix)))
      (goblins-acp--filter (substring event 0 10))
      (goblins-acp--filter (concat (substring event 10) "\n" event "\n" (nth 5 frames) "\n")))
    (goblins-acp--render)
    (should (looking-at "hello"))
    (should (save-excursion (search-backward "Tests passed." nil t)))
    (should (= 1 (goblins-acp-test--shown "Tests passed.")))
    (should (= 1 (goblins-acp-test--shown "Héllo!")))
    (should (equal "local draft" (goblins-acp--draft)))
    (goblins-acp--fetch "b3")
    (should (equal (car sent) (goblins-acp--json (nth 6 frames))))
    (goblins-acp--receive (goblins-acp--json (nth 7 frames)))
    (should (equal "Héllo!" (plist-get (gethash "b3" goblins-acp--details) :text)))))

(ert-deftest goblins-acp-pages-within-a-turn-during-streaming ()
  (goblins-acp-test--viewer
    (setf (car goblins-acp--turns) (plist-put (car goblins-acp--turns) :before "b2"))
    (goblins-acp--render)
    (goblins-acp-test--press "Earlier blocks")
    (should (equal (plist-get (car sent) :params) '(:id "t2" :before "b2")))
    (goblins-acp--receive (goblins-acp--json (nth 4 frames)))
    (goblins-acp-test--answer 2 '(:id "t2" :kind "human" :active t
                              :blocks [(:id "b1" :kind "user" :text "Earlier prompt" :revision 1)]))
    (goblins-acp-test--change
     '(:type "turn" :turn (:id "t2" :kind "human" :active :false :before "b3"
                           :blocks [(:id "b3" :kind "assistant" :revision 3 :text "Héllo!!")])))
    (goto-char (point-min))
    (should-not (save-excursion (search-forward "Earlier blocks" nil t)))
    (search-forward "Earlier prompt")
    (search-forward "Say hello")
    (search-forward "Héllo!!")
    (should-not (shell-maker-busy))))

(ert-deftest goblins-acp-resynchronizes-on-gap-or-wrong-byte-offset ()
  (dolist (bad '(:gap :offset))
    (goblins-acp-test--viewer
      (let ((frame (goblins-acp--json (nth 4 frames))))
        (if (eq bad :gap)
            (setf (plist-get (plist-get frame :params) :seq) 9)
          (setf (plist-get (aref (plist-get (plist-get frame :params) :changes) 0) :offset) 2))
        (goblins-acp--receive frame))
      (should (= (length sent) 2))
      (should (equal (if (eq bad :gap) "attach" "block") (plist-get (car sent) :method)))
      (when (eq bad :gap) (should-not goblins-acp--seq)))))

(ert-deftest goblins-acp-replaced-text-and-late-output-stay-in-place ()
  (goblins-acp-test--viewer
    (goblins-acp-test--change
     '(:type "block" :turnId "t2" :block (:id "b4" :kind "tool" :revision 1 :title "Read" :text "x"))
     '(:type "block" :turnId "t2" :block (:id "b3" :kind "assistant" :revision 2 :text "Hé there"))
     '(:type "turn" :turn (:id "t3" :kind "human" :active t
                           :blocks [(:id "b5" :kind "user" :revision 1 :text "Next prompt")])))
    (goblins-acp-test--change
     '(:type "block" :turnId "t2" :block (:id "b3" :kind "assistant" :revision 3 :text "Corrected")))
    (should (= 0 (goblins-acp-test--shown "Hé there")))
    (goblins-acp-test--change
     '(:type "block" :turnId "t2" :block (:id "b3" :kind "assistant" :revision 4 :text "Correct")))
    (should (= 0 (goblins-acp-test--shown "Corrected")))
    (goto-char (point-min))
    (mapc #'search-forward '("Say hello" "Correct" "Read" "Next prompt"))))

(ert-deftest goblins-acp-submits-queues-steers-and-interrupts ()
  (goblins-acp-test--viewer
    (goblins-acp-test--change '(:type "turn" :turn (:id "t2" :kind "human" :active :false
                                                :blocks [(:id "b2" :kind "user" :revision 1 :text "Say hello")])))
    (should-not (shell-maker-busy))
    (goblins-acp-test--type "run **it**")
    (call-interactively (key-binding (kbd "RET")))
    (goblins-acp-test--draw)
    (should (equal (car sent) '(:jsonrpc "2.0" :id 2 :method "submit" :params (:text "run **it**"))))
    (goblins-acp-test--answer 2 '(:returned []))
    (goblins-acp-test--change '(:type "turn" :turn (:id "t3" :kind "human" :active t
                                                :blocks [(:id "b5" :kind "user" :revision 1 :text "run **it**")])))
    (should (= 1 (goblins-acp-test--shown "run **it**")))
    (should (shell-maker-busy))
    ;; Busy: RET queues, M-RET steers, and what is refused comes back.
    (goblins-acp-test--type "queued")
    (call-interactively (key-binding (kbd "RET")))
    (should (equal (plist-get (car sent) :params) '(:text "queued")))
    (should (equal (plist-get (car sent) :method) "submit"))
    (goblins-acp-test--answer 3 '(:returned []))
    (should (string-empty-p (goblins-acp--draft)))
    (goblins-acp-test--type "draft")
    (call-interactively (key-binding (kbd "M-RET")))
    (should (equal (plist-get (car sent) :method) "steer"))
    ;; They go before what was typed since, in order.
    (goblins-acp-test--type "next")
    (call-interactively (key-binding (kbd "M-RET")))
    (goblins-acp-test--type "last")
    (dolist (id '(4 5))
      (goblins-acp--receive `(:id ,id :error (:message "unsupported")))
      (goblins-acp-test--draw))
    (should (equal (goblins-acp--draft) "draft\n\nnext\n\nlast"))
    (should (shell-maker-busy))
    ;; The queue alone is enough to steer with.
    (goblins-acp-test--change '(:type "state" :state (:status "working" :queue [(:id "q" :text "queued")])))
    (agent-shell--clear-prompt-input)
    (call-interactively (key-binding (kbd "M-RET")))
    (should (equal (plist-get (car sent) :params) '(:text "")))
    (goblins-acp-test--type "more")
    (let ((agent-shell-confirm-interrupt nil)) (agent-shell-interrupt t))
    (should (equal (plist-get (car sent) :method) "interrupt"))
    (goblins-acp-test--answer 7 '(:returned ["first" "second"]))
    (should (equal (goblins-acp--draft) "more\n\nfirst\n\nsecond"))
    (goblins-acp-test--change '(:type "state" :state (:status "paused"))
                          '(:type "turn" :turn (:id "t3" :kind "human" :active :false :blocks [])))
    (should-not (shell-maker-busy))
    ;; A paused queue takes the prompt without starting on it.
    (call-interactively (key-binding (kbd "RET")))
    (goblins-acp-test--draw)
    (goblins-acp-test--answer 8 '(:returned []))
    (goblins-acp--receive
     '(:method "events" :params (:seq 8 :changes [(:type "state" :state (:status "paused" :queue [(:id "q" :text "more")]))])))
    (goblins-acp-test--draw)
    (goblins-acp-test--draw)
    (should-not (shell-maker-busy))
    (should (= 1 (goblins-acp-test--shown "Queued more")))
    (should (= 1 (goblins-acp-test--shown "more")))))

(ert-deftest goblins-acp-asks-for-decisions-without-guessing-what-they-mean ()
  (goblins-acp-test--viewer
    (goblins-acp-test--change
     '(:type "state" :state (:status "working"
                             :pending [(:id "p" :title "Run rm?" :block "b9"
                                        :options [(:id "yes" :label "Proceed" :kind "allow_once")
                                                  (:id "odd" :label "Something new" :kind "future")])])))
    ;; The tool may be in history that is not loaded.
    (should (equal (plist-get (car sent) :params) '(:id "b9" :follow t)))
    (goto-char (point-min))
    (search-forward "Run rm?")
    (search-forward "[ Proceed (y) ]")
    (search-forward "[ Something new ]")
    (goblins-acp-test--press "Something new")
    (should (equal (plist-get (car sent) :params) '(:id "p" :option "odd")))
    ;; A refused answer leaves the question open.
    (goblins-acp--receive '(:id 3 :error (:message "try again")))
    (goblins-acp-test--draw)
    (should (= 1 (goblins-acp-test--shown "Something new")))
    (goblins-acp-test--change '(:type "state" :state (:status "working" :pending [])))
    (should (= 0 (goblins-acp-test--shown "Something new")))
    ;; One that comes while the user types does not take their keys.
    (goblins-acp-test--type "yes, but")
    (goblins-acp-test--change
     '(:type "state" :state (:status "working"
                             :pending [(:id "p2" :title "Run ls?"
                                        :options [(:id "yes" :label "Proceed" :kind "allow_once")])])))
    (should (eobp))
    (should (= 1 (goblins-acp-test--shown "Hé")))))

(ert-deftest goblins-acp-decisions-send-only-the-answer ()
  (let ((agent-shell-permission-responder-function #'agent-shell-permission-allow-always)
        visited)
    (goblins-acp-test--viewer
      (goblins-acp-test--change
       '(:type "state" :state (:status "working"
                               :pending [(:id "p" :title "Edit it?" :block "b9"
                                          :options [(:id "yes" :label "Proceed" :kind "allow_once")
                                                    (:id "no" :label "Deny" :kind "reject_once")])])))
      (goblins-acp-test--answer
       2 (list :id "b9" :revision 1 :offset 0 :next nil
               :data (json-serialize '(:id "b9" :kind "tool" :title "Edit it?" :text "" :revision 1 :truncated :false
                                       :detail (:content [(:type "diff" :path "/src/test"
                                                           :oldText "a\n" :newText "b\n")])))))
      (should (= 2 (length sent)))
      ;; The diff opens the sandbox's file.
      (cl-letf (((symbol-function 'find-file) (lambda (file) (setq visited file)))
                ((symbol-function 'agent-shell-diff--jump-to-anchor) #'ignore))
        (save-window-excursion
          (goblins-acp-test--press "View (v)")
          (with-current-buffer (window-buffer) (call-interactively #'agent-shell-diff-open-file)
                               (agent-shell-diff-kill-buffer (current-buffer)))))
      (should (equal visited "/goblins:s:/src/test"))
      (goblins-acp-test--press "Deny")
      (should (= 3 (length sent)))
      (should (equal (plist-get (car sent) :params) '(:id "p" :option "no"))))))

(defconst goblins-acp-test--form
  '(:id "p" :title "Which way?" :options []
    :form (:blocking t
           :schema (:type "object" :required ["way"]
                    :properties (:way (:type "string" :title "Way"
                                       :oneOf [(:const "left" :title "Left" :description "Shorter")
                                               (:const "right" :title "Right")])
                                 :also (:type "array" :title "Also" :items (:enum ["map" "lamp"]))
                                 :way_custom (:type "string" :title "Other")
                                 :count (:type "integer" :title "Count")
                                 :certain (:type "boolean" :title "Certain")))))
  "A pending question with every type of field.")

(defun goblins-acp-test--pending (status &rest pending)
  "Show PENDING items in a chat with STATUS."
  (goblins-acp-test--change
   `(:type "state" :state (:status ,status :pending ,(vconcat pending)))))

(ert-deftest goblins-acp-questions-are-answered-in-agent-shells-form ()
  (goblins-acp-test--viewer
    (goblins-acp-test--pending "working" goblins-acp-test--form)
    (goto-char (point-min))
    (mapc #'search-forward '("Which way?" "Left" "Shorter" "Right" "map" "Count" "Certain" "Submit"))
    (goblins-acp-test--press "Right")
    (goblins-acp-test--press "lamp")
    (goblins-acp-test--press "Certain")
    (cl-letf (((symbol-function 'read-string)
               (lambda (&rest _)
                 ;; The chat goes on while the human types.
                 (goblins-acp-test--change
                  '(:type "append" :turnId "t2" :id "b3" :revision 2 :field "text" :offset 3 :text "llo!"))
                 "3")))
      (goblins-acp-test--press "Count:"))
    ;; Updates that leave the question open keep what was entered.
    (goblins-acp-test--pending "working" goblins-acp-test--form)
    (should (= 1 (goblins-acp-test--shown "Héllo!")))
    (dolist (text '("(*) Right" "( ) Left" "[x] lamp" "[x] Certain" "Count: 3" "Which way?"))
      (should (= 1 (goblins-acp-test--shown text))))
    (should (= 1 (length sent)))
    (goblins-acp-test--press "Submit")
    (let ((params (plist-get (car sent) :params)))
      (should (equal (plist-get (car sent) :method) "respond"))
      (should (equal (plist-get params :action) "accept"))
      (should (equal (plist-get params :content)
                     '(:way "right" :also ["lamp"] :count 3 :certain t))))
    ;; A refused answer can be corrected and sent again.
    (goblins-acp--receive '(:id 2 :error (:message "try again")))
    (goblins-acp-test--draw)
    (should (= 1 (goblins-acp-test--shown "Count: 3")))
    (goblins-acp-test--press "Left")
    (goblins-acp-test--press "Submit")
    (should (equal "left" (plist-get (plist-get (plist-get (car sent) :params) :content) :way)))
    (goblins-acp-test--answer 3 '(:returned []))
    (goblins-acp-test--pending "working")
    (should (= 1 (goblins-acp-test--shown "Way: Left")))
    (should (= 0 (goblins-acp-test--shown "Submit")))
    (should (= 3 (length sent)))))

(ert-deftest goblins-acp-questions-from-a-tool-wait-for-it ()
  (goblins-acp-test--viewer
    (goblins-acp-test--pending "working" (append '(:block "b9") goblins-acp-test--form))
    (should (= 0 (goblins-acp-test--shown "Which way?")))
    (goblins-acp-test--answer
     2 (list :id "b9" :revision 1 :offset 0 :next nil
             :data (json-serialize
                    '(:id "b9" :kind "tool" :title "Ask" :text "" :revision 1 :truncated :false
                      :detail (:rawInput (:questions [(:question "Which way?")]))))))
    (should (= 1 (goblins-acp-test--shown "Which way?")))
    ;; Declining sends only that.
    (goblins-acp-test--press "Decline")
    (should (= 3 (length sent)))
    (should (equal (plist-get (car sent) :params) '(:id "p" :action "decline"))))
  ;; Without the tool, the question is shown all the same.
  (goblins-acp-test--viewer
    (goblins-acp-test--pending "working" (append '(:block "b9") goblins-acp-test--form))
    (goblins-acp--receive '(:id 2 :error (:message "gone")))
    (goblins-acp-test--draw)
    (goblins-acp--render)
    (should (= 1 (goblins-acp-test--shown "Which way?")))
    (should (= 2 (length sent)))))

(ert-deftest goblins-acp-withdrawn-questions-disappear ()
  (goblins-acp-test--viewer
    (goblins-acp-test--type "a draft")
    (goblins-acp-test--pending "working" goblins-acp-test--form)
    ;; It did not take the keys of someone typing.
    (should (eobp))
    (goblins-acp-test--pending "working")
    (should (= 0 (goblins-acp-test--shown "Which way?")))
    (should (equal "a draft" (goblins-acp--draft)))
    (agent-shell--clear-prompt-input)
    (goblins-acp-test--pending "working" goblins-acp-test--form)
    ;; Now it did: where in the form is up to agent-shell.
    (should (< (save-excursion (goto-char (point-min)) (search-forward "╭─"))
               (point) (goblins-acp--prompt-start)))
    ;; One withdrawn while its answer was on the way was not answered.
    (goblins-acp-test--press "Right")
    (goblins-acp-test--press "Submit")
    (goblins-acp-test--pending "working")
    (goblins-acp--receive '(:id 2 :error (:code -32002 :message "unknown question")))
    (goblins-acp-test--draw)
    (goblins-acp--render)
    (should (= 0 (goblins-acp-test--shown "Way: Right")))
    (should (= 0 (goblins-acp-test--shown "Which way?")))
    ;; Interrupting withdraws it in the sandbox, so it sends no answer.
    (goblins-acp-test--pending "working" goblins-acp-test--form)
    (agent-shell-interrupt t)
    (should (equal (plist-get (car sent) :method) "interrupt"))
    (should (= 3 (length sent)))))

(ert-deftest goblins-acp-questions-outlive-their-turn ()
  (goblins-acp-test--viewer
    (goblins-acp-test--pending "working" goblins-acp-test--form)
    (goblins-acp-test--press "Right")
    (goblins-acp-test--change
     '(:type "turn" :turn (:id "t2" :kind "human" :active :false
                           :blocks [(:id "b2" :kind "user" :revision 1 :text "Say hello")])))
    (goblins-acp-test--type "go on")
    (call-interactively (key-binding (kbd "RET")))
    (goblins-acp-test--draw)
    (goblins-acp-test--answer 2 '(:returned []))
    (dolist (active '(t :false))
      (goblins-acp-test--change
       `(:type "turn" :turn (:id "t3" :kind "human" :active ,active
                             :blocks [(:id "b5" :kind "user" :revision 1 :text "go on")]))))
    (should-not (shell-maker-busy))
    (goblins-acp-test--press "lamp")
    (dolist (text '("(*) Right" "[x] lamp" "Which way?"))
      (should (= 1 (goblins-acp-test--shown text))))
    ;; It stayed where it was asked.
    (goto-char (point-min))
    (mapc #'search-forward '("Say hello" "Which way?" "Submit" "go on"))
    ;; Reading the chat again keeps what was entered.
    (goblins-acp--drop-regions)
    (goblins-acp--render)
    (dolist (text '("(*) Right" "[x] lamp" "Which way?"))
      (should (= 1 (goblins-acp-test--shown text))))
    (goblins-acp-test--press "Submit")
    (should (equal (plist-get (plist-get (car sent) :params) :content) '(:way "right" :also ["lamp"])))))

(ert-deftest goblins-acp-redrawn-questions-keep-a-cleared-default ()
  (goblins-acp-test--viewer
    (goblins-acp-test--pending
     "working" '(:id "p" :title "Anything else?" :options []
                 :form (:blocking t :schema (:type "object" :properties
                                             (:note (:type "string" :title "Note" :default "include me"))))))
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "")))
      (goblins-acp-test--press "Note: include me"))
    (goblins-acp--drop-regions)
    (goblins-acp--render)
    (should (= 1 (goblins-acp-test--shown "Anything else?")))
    (goblins-acp-test--press "Submit")
    (should (equal (plist-get (car sent) :params) '(:id "p" :action "accept" :content nil)))))

(ert-deftest goblins-acp-questions-without-form-support-can-be-declined ()
  (cl-letf (((symbol-function 'goblins-acp--forms-p) #'ignore))
    (goblins-acp-test--viewer
      (goblins-acp-test--pending "working" goblins-acp-test--form)
      (should (= 1 (goblins-acp-test--shown "Which way?")))
      (should (= 1 (goblins-acp-test--shown "newer agent-shell")))
      (goblins-acp-test--press "Decline")
      (should (equal (plist-get (car sent) :params) '(:id "p" :action "decline")))
      (goblins-acp-test--answer 2 '(:returned []))
      (goblins-acp-test--pending "working")
      (should (= 0 (goblins-acp-test--shown "Which way?"))))))

(ert-deftest goblins-acp-withdrawn-commands-disappear ()
  (goblins-acp-test--viewer
    (goblins-acp-test--change
     '(:type "state" :state (:status "working" :commands [(:name "review" :description "Review it")])))
    (should (= 1 (length (map-elt agent-shell--state :available-commands))))
    (goblins-acp-test--change '(:type "state" :state (:status "working" :commands [])))
    (should (= 0 (length (map-elt agent-shell--state :available-commands))))
    (should (= 0 (goblins-acp-test--shown "review")))))

(ert-deftest goblins-acp-queue-stays-in-view-at-the-prompt ()
  (goblins-acp-test--viewer
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      (goto-char (point-max))
      (goblins-acp-test--type "later")
      (call-interactively (key-binding (kbd "RET")))
      (goblins-acp-test--answer 2 '(:returned []))
      (set-window-start nil (goblins-acp--prompt-start))
      (goblins-acp-test--change
       '(:type "state" :state (:status "working" :queue [(:id "q" :text "later")])))
      (should (search-backward "Queued later" (window-start) t))
      (goto-char (point-max))
      (goblins-acp-test--change
       '(:type "state" :state (:status "working" :queue [(:id "q" :text "later") (:id "r" :text "next")])))
      (should (search-backward "Queued next" (window-start) t)))))

(ert-deftest goblins-acp-shows-queue-subagents-and-trouble-above-the-prompt ()
  (goblins-acp-test--viewer
    (goblins-acp-test--type "draft")
    (goblins-acp-test--change
     '(:type "state" :state (:status "paused" :error "overloaded"
                             :queue [(:id "q" :text "later") (:id "r" :text "last")]
                             :subagents [(:title "Checker" :status "idle" :description "Done checking")
                                         (:title "Archived" :status "unknown")
                                         (:title "Runner" :status "running" :description "Run checks")])))
    (goto-char (point-min))
    (mapc #'search-forward '("Hé" "Subagent Runner running · Run checks" "overloaded"
                             "Queued later" "Queued last" "Continue" "Agent> draft"))
    (should (= 0 (goblins-acp-test--shown "Checker")))
    (should (= 0 (goblins-acp-test--shown "Archived")))
    (goblins-acp-test--press "Continue")
    (should (equal (plist-get (car sent) :method) "continue"))
    (goblins-acp-test--press "Remove")
    (should (equal (plist-get (car sent) :params) '(:id "r")))
    (goblins-acp-test--answer 3 '(:returned ["last"]))
    (should (equal (goblins-acp--draft) "draft"))
    (goto-char (point-min))
    (search-forward "Queued later")
    (search-forward "Edit")
    (call-interactively (key-binding (kbd "RET")))
    (should (equal (plist-get (car sent) :params) '(:id "q")))
    (goblins-acp-test--answer 4 '(:returned ["later"]))
    (should (equal (goblins-acp--draft) "draft\n\nlater"))
    (goblins-acp-test--change '(:type "state" :state (:status "working")))
    (should (= 0 (goblins-acp-test--shown "Queued")))))

(ert-deftest goblins-acp-reads-tools-only-while-they-are-open ()
  (goblins-acp-test--viewer
    (goblins-acp-test--change
     '(:type "block" :turnId "t2"
       :block (:id "b4" :revision 1 :kind "tool" :title "Run tests" :category "execute" :text "preview")))
    (should (= 1 (length sent)))
    (agent-shell-ui-toggle-all-fragments)
    (goto-char (point-min))
    (search-forward "Run tests")
    (when (map-elt (get-text-property (1- (point)) 'agent-shell-ui-state) :collapsed)
      (agent-shell-ui-toggle-fragment))
    (should (equal (plist-get (car sent) :params) '(:id "b4" :follow t)))
    (let ((data (json-serialize '(:id "b4" :kind "tool" :title "Run tests" :text "line one" :revision 2
                                  :category "execute" :status "completed" :truncated :false
                                  :detail (:rawInput (:command "printf blåbær")
                                           :rawOutput "line one"
                                           :content [(:type "diff" :path "/src/test"
                                                      :oldText "before\n" :newText "after\n")])))))
      (goblins-acp-test--answer 2 (list :id "b4" :revision 2 :offset 0 :next nil
                                    :data (decode-coding-string data 'utf-8))))
    (goto-char (point-min))
    (mapc #'search-forward '("printf blåbær" "/src/test" "-before" "+after"))
    ;; Binary data stays out of files on this computer.
    (cl-letf (((symbol-function 'agent-shell--data-to-cache-file)
               (lambda (&rest _) (ert-fail "Wrote a file"))))
      (let ((tool (goblins-acp--tool
                   '(:id "b5" :kind "tool" :detail
                     (:content [(:type "content" :content (:type "image" :mimeType "image/png" :data "AAAA"))])))))
        (should (equal "[image/png, not shown]"
                       (agent-shell--tool-call-update-output-markdown tool)))))
    ;; Following ends with the first change after it is folded.
    (goblins-acp-test--change '(:type "invalidate" :id "b4" :revision 3))
    (should (equal (plist-get (car sent) :method) "block"))
    (setq goblins-acp--fetches (make-hash-table :test #'equal))
    (goto-char (point-min))
    (search-forward "Run tests")
    (agent-shell-ui-toggle-fragment)
    (goblins-acp-test--change '(:type "invalidate" :id "b4" :revision 4))
    (should (equal (plist-get (car sent) :method) "collapse"))
    ;; So does reading a large result.
    (goblins-acp--fetch "b4")
    (goblins-acp--receive (list :id (plist-get (car sent) :id)
                                :result '(:id "b4" :revision 4 :offset 0 :next 1 :data "{")))
    (should (equal (plist-get (car sent) :method) "collapse"))))

(ert-deftest goblins-acp-finished-turns-fold-their-tools ()
  (goblins-acp-test--viewer
    (goblins-acp-test--change
     '(:type "block" :turnId "t2" :block (:id "b4" :revision 1 :kind "tool" :title "Run tests" :text "x")))
    (should (map-elt agent-shell--state :expanded-activity-group))
    ;; Even when nothing but the end of the turn is new.
    (goblins-acp-test--change
     (list :type "turn" :turn (plist-put (copy-sequence (car goblins-acp--turns)) :active :false)))
    (goto-char (point-max))
    (search-backward "Run tests")
    (should (invisible-p (point)))))

(ert-deftest goblins-acp-long-replies-load-in-full ()
  (goblins-acp-test--viewer
    (goblins-acp-test--change '(:type "block" :turnId "t2"
                            :block (:id "b3" :kind "assistant" :text "Hé" :revision 2 :truncated t)))
    (should (equal (plist-get (car sent) :params) '(:id "b3" :follow t)))
    (goblins-acp-test--answer 2 (plist-get (goblins-acp--json (nth 7 frames)) :result))
    (should (= 1 (goblins-acp-test--shown "Héllo!")))))

(ert-deftest goblins-acp-markdown-acts-on-nothing-by-itself ()
  (goblins-acp-test--viewer
    (let ((agent-shell-markdown-render-functions (list (lambda (&rest _) (ert-fail "external renderer"))))
          opened)
      (goblins-acp-test--change
       '(:type "block" :turnId "t2"
         :block (:id "b3" :kind "assistant" :revision 2
                 :text "Hé **bold** [notes](/etc/notes.txt:12) [web](https://example.org/a) ![img](https://example.org/i.png)")))
      (should (= 0 (goblins-acp-test--shown "**bold**")))
      (should-not (text-property-any (point-min) (point-max) 'display '(image)))
      ;; A file is the goblin's, not this computer's.
      (cl-letf (((symbol-function 'goblins-acp-find-file) (lambda (&rest target) (setq opened target))))
        (goblins-acp-test--press "notes"))
      (should (equal opened '("/etc/notes.txt" 12)))
      (search-forward "web")
      (should (equal (get-text-property (1- (point)) 'agent-shell-markdown-url)
                     "https://example.org/a")))))

(ert-deftest goblins-acp-image-links-use-the-chat-session ()
  (goblins-acp-test--viewer
    (let ((goblins--pins (make-hash-table :test #'equal))
          (default-directory "/ssh:remote:/project/")
          opened)
      (goblins-acp-test--change
       '(:type "block" :turnId "t2"
         :block (:id "b3" :kind "assistant" :revision 2
                 :text "![Chart](/tmp/riddler-guesses.svg)\n\n![Plot](pics/plot.png)\n\n`![literal](/tmp/code.svg)`")))
      (goto-char (point-min))
      (search-forward "Chart")
      (should (equal (get-text-property (1- (point)) 'agent-shell-markdown-url)
                     "/goblins:s:/tmp/riddler-guesses.svg"))
      (should (equal (get-text-property (1- (point)) 'agent-shell-markdown-source)
                     "![Chart](/tmp/riddler-guesses.svg)"))
      (search-forward "Plot")
      (should (equal (get-text-property (1- (point)) 'agent-shell-markdown-url)
                     "/goblins:s:/project/pics/plot.png"))
      (search-forward "![literal](/tmp/code.svg)")
      (should-not (get-text-property (1- (point)) 'goblins-acp-path))
      (cl-letf (((symbol-function 'find-file) (lambda (file) (setq opened file))))
        (goblins-acp-test--press "Chart"))
      (should (equal opened "/goblins:s:/tmp/riddler-guesses.svg"))
      (should (equal (goblins-pin "s") goblins--session-key)))))

(ert-deftest goblins-acp-previews-image-markup-and-standalone-links ()
  (with-temp-buffer
    (setq-local goblins--session-key '("/state" "instance" "s"))
    (let ((goblins--pins (make-hash-table :test #'equal))
          previews)
      (insert "See [link](/tmp/a.svg) and ![Chart](/tmp/b.svg).\n\n  [Plot](/tmp/c.svg)  \n")
      (cl-letf (((symbol-function 'image-supported-file-p) (lambda (_) 'svg))
                ((symbol-function 'goblins-acp-links--preview)
                 (lambda (file _)
                   (push file previews)
                   '(display "preview" face nil font-lock-face nil))))
        (goblins-acp--render-markdown :complete t))
      (should (equal (nreverse previews) '("/goblins:s:/tmp/b.svg" "/goblins:s:/tmp/c.svg")))
      (goto-char (point-min))
      (search-forward "link")
      (should (get-text-property (1- (point)) 'face))
      (dolist (label '("Chart" "Plot"))
        (search-forward label)
        (should-not (get-text-property (1- (point)) 'face))
        (should-not (get-text-property (1- (point)) 'font-lock-face))))))

(ert-deftest goblins-acp-shows-plans-and-subagent-activity ()
  (goblins-acp-test--viewer
    (goblins-acp-test--change '(:type "block" :turnId "t2"
                            :block (:id "b4" :kind "plan" :revision 1 :text "serialized" :truncated t))
                          '(:type "block" :turnId "t2"
                            :block (:id "b5" :kind "subagent" :revision 1 :title "Verifier" :text "Building")))
    (should (equal (plist-get (car sent) :params) '(:id "b4" :follow t)))
    (puthash "b4" '(:id "b4" :kind "plan" :revision 1
                    :detail (:entries [(:content "Compile" :status "completed")
                                       (:content "Check" :status "in_progress")]))
             goblins-acp--details)
    (goblins-acp--render)
    (goto-char (point-min))
    (mapc #'search-forward '("Compile" "Check" "Subagent: Verifier" "Building"))
    (should (= 0 (goblins-acp-test--shown "serialized")))))

(ert-deftest goblins-acp-background-activity-opens-closes-and-promotes ()
  (goblins-acp-test--viewer
    (push '(:id "a" :kind "activity" :summary (:count 2 :participants ["snaga"] :assessment "Earlier"))
          goblins-acp--turns)
    (goblins-acp--render)
    (goto-char (point-min))
    (mapc #'search-forward '("Background activity" "2 messages · snaga" "Earlier" "Say hello"))
    (goblins-acp-test--press "Show the work")
    (should (equal (plist-get (car sent) :params) '(:id "a" :limit 20)))
    (goblins-acp-test--answer 2 '(:turns [(:id "child" :kind "background" :parent "a"
                                       :blocks [(:id "b" :kind "assistant" :revision 1 :text "hidden")])]
                              :cursor "child"))
    (goto-char (point-min))
    (mapc #'search-forward '("Older activity" "hidden" "Say hello"))
    ;; Steering moves the turn out to the end of the chat.
    (goblins-acp-test--change '(:type "turn" :turn (:id "child" :kind "human" :active t
                                                :blocks [(:id "b" :kind "assistant" :revision 2 :text "live")])))
    (should (= 0 (goblins-acp-test--shown "hidden")))
    (goto-char (point-min))
    (mapc #'search-forward '("Say hello" "live"))
    (goblins-acp-test--press "Hide the work")
    (should (equal (plist-get (car sent) :method) "collapse"))
    (should (= 1 (goblins-acp-test--shown "live")))
    (should (= 1 (goblins-acp-test--shown "Show the work")))))

(ert-deftest goblins-acp-eviction-keeps-visible-turns-and-enables-reload ()
  (goblins-acp-test--viewer
    (let ((goblins-acp-max-loaded-turns 1))
      (save-window-excursion
        (switch-to-buffer (current-buffer))
        (goblins-acp-test--change '(:type "turn" :turn (:id "t3" :kind "human" :active t
                                                    :blocks [(:id "b4" :kind "user" :revision 1 :text "new")])))
        (goto-char (point-min))
        (goblins-acp--render)
        (should (= 1 (goblins-acp-test--shown "Say hello")))
        (goto-char (point-max))
        (set-window-start nil (save-excursion (search-backward "new") (pos-bol)))
        (goblins-acp--render)
        (should (= 0 (goblins-acp-test--shown "Say hello")))
        (goblins-acp-load-history)
        (should (equal "t3" (plist-get (plist-get (car sent) :params) :cursor)))))))

(ert-deftest goblins-acp-undo-after-streaming-only-changes-draft ()
  (goblins-acp-test--viewer
    (buffer-enable-undo)
    (goblins-acp-test--type "kept")
    (goblins-acp--receive (goblins-acp--json (nth 4 frames)))
    (goblins-acp--render)
    (undo-boundary)
    (insert " typed after")
    (undo-boundary)
    (undo)
    (should (equal "kept" (goblins-acp--draft)))
    (should (= 1 (goblins-acp-test--shown "Héllo!")))))

(ert-deftest goblins-acp-scroll-honors-preferences-and-coalesces-requests ()
  (goblins-acp-test--viewer
    (let ((goblins-acp-page-size 6))
      (goblins-acp--scroll nil 1)
      (should (= (length sent) 1))
      (setq goblins-acp-auto-load-history t)
      (goblins-acp--scroll nil 1)
      (goblins-acp--scroll nil 1)
      (should (= (length sent) 2))
      (should (equal (plist-get (car sent) :params) '(:cursor "t2" :limit 6))))))

(ert-deftest goblins-acp-streaming-keeps-the-readers-place ()
  (goblins-acp-test--viewer
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      (let ((body (apply #'concat "Hé" (make-list 200 "paragraph\n"))))
        (goblins-acp-test--change
         (list :type "block" :turnId "t2"
               :block (list :id "b3" :kind "assistant" :text body :revision 2)))
        (goto-char (point-min))
        (search-forward "paragraph" nil nil 40)
        (let ((point (point)) (start (save-excursion (forward-line -9) (point))))
          (set-window-start nil start)
          (goblins-acp-test--change
           (list :type "append" :turnId "t2" :id "b3" :revision 3 :field "text"
                 :offset (string-bytes body) :text "more"))
          (should (= start (window-start)))
          (should (= point (point))))))))

(ert-deftest goblins-acp-coalesces-invalidations-while-fetching ()
  (goblins-acp-test--viewer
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

(ert-deftest goblins-acp-evil-keys-are-those-of-agent-shell ()
  (defvar evil-want-keybinding)
  (let ((evil-want-keybinding nil)) (require 'evil))
  (skip-unless (require 'evil-collection nil t))
  (evil-collection-init '(agent-shell))
  (goblins-acp-test--viewer
    (evil-local-mode 1)
    (dolist (state '(normal insert))
      (evil-change-state state)
      (let ((shared (with-temp-buffer
                      (setq major-mode 'agent-shell-mode)
                      (use-local-map agent-shell-mode-map)
                      (evil-local-mode 1)
                      (evil-change-state state)
                      (mapcar (lambda (key) (cons key (key-binding (kbd key) nil t)))
                              '("RET" "TAB" "<backtab>" "C-c C-c" "y" "n" "!" "v" "j" "i"
                                "gs" "gx" "gm" "gv" "go" "gp" "gr" "gR" "gc" "gq" "gt")))))
        (pcase-dolist (`(,key . ,command) shared)
          (should (equal (cons key command) (cons key (key-binding (kbd key) nil t))))))
      (should (eq (key-binding (kbd "M-RET")) #'goblins-acp-steer)))
    (evil-change-state 'normal)
    (should (eq (key-binding "gr") #'goblins-acp-reload))
    ;; RET presses what is at point, and y answers from anywhere.
    (goblins-acp-test--change
     '(:type "state" :state (:status "working" :queue [(:id "q" :text "later")]
                             :pending [(:id "p" :title "Run rm?"
                                        :options [(:id "yes" :label "Proceed" :kind "allow_once")])])))
    (goblins-acp-test--press "Remove")
    (should (equal (plist-get (car sent) :params) '(:id "q")))
    (goto-char (point-max))
    (call-interactively (key-binding "y"))
    (should (equal (plist-get (car sent) :params) '(:id "p" :option "yes")))))

(ert-deftest goblins-acp-uses-a-raw-pty-and-keeps-diagnostics-separate ()
  (goblins-acp-test--with-chat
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
    (goblins-acp-test--until (lambda () (or goblins-acp--seq (not (process-live-p goblins--bridge)))))
    (should (equal goblins-acp--seq 9))
    (should-not (string-search "Starting..." (buffer-string)))
    (let ((process goblins--bridge) (errors goblins-acp--stderr))
      (goblins-acp--close)
      (should-not (process-live-p process))
      (should-not (buffer-live-p errors)))))

(ert-deftest goblins-acp-transport-loss-keeps-unacknowledged-text ()
  (dolist (end (list (lambda () (goblins-acp--receive
                                 '(:method "disconnected" :params (:reason "connection_lost")))
                       (goblins-acp--finish "finished\n" nil))
                     (lambda () (goblins-acp--filter "{\"text\":\"partial\303")
                       (goblins-acp--finish "finished\n" nil))
                     (lambda () (goblins-acp--finish "exited abnormally with code 1\n" "broken"))))
    (goblins-acp-test--viewer
      (goblins-acp-test--type "check before repeating")
      (call-interactively (key-binding (kbd "RET")))
      (should (string-empty-p (goblins-acp--draft)))
      (cl-letf (((symbol-function 'goblins--terminal-exited)
                 (lambda (&rest _) (ert-fail "Asked to close"))))
        (funcall end)
        (goblins-acp-test--draw))
      (should (equal "check before repeating" (goblins-acp--draft)))
      (should (= 1 (goblins-acp-test--shown "Submission outcome unknown")))
      (should (= 1 (goblins-acp-test--shown "Hé")))
      ;; Nothing more can be sent, and nothing typed is lost.
      (goto-char (point-max))
      (setq goblins--bridge nil)
      (call-interactively (key-binding (kbd "RET")))
      (goblins-acp-test--draw)
      (should (equal "check before repeating" (goblins-acp--draft))))))

(ert-deftest goblins-acp-loss-closes-only-killed-goblins-without-unsent-work ()
  (dolist (case '(("exited abnormally with code 137\n" "killed" "" nil t)
                  ("finished\n" "killed" "" nil t)
                  ("finished\n" nil "" nil nil)
                  ("finished\n" "killed" "draft" nil nil)
                  ("finished\n" "killed" "" (("sent")) nil)))
    (pcase-let ((`(,event ,reason ,draft ,unacknowledged ,close) case))
      (goblins-acp-test--viewer
        (goblins-acp-test--type draft)
        (setq goblins-acp--loss "connection_lost"
              goblins-acp--unacknowledged unacknowledged)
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
  (goblins-acp-test--viewer
    (goblins-acp-test--type "discard this")
    (let ((goblins-kill-buffer-on-detach nil))
      (goblins-acp--finish "finished\n" nil)
      (should (equal "Disconnected" (plist-get goblins-acp--state :status)))
      (should (string-empty-p (goblins-acp--draft))))))

(ert-deftest goblins-acp-follows-only-the-pinned-daemon-session ()
  (require 'goblins-tramp)
  (with-temp-buffer
    (let ((source (current-buffer))
          (session '(:id "s" :state "running" :cwd "/launch"
                     :selected_directory (:path "/selected"))))
      (setq-local goblins--directory "/state"
                  goblins--instance "current"
                  goblins--snapshot (list :sessions (vector session)))
      (goblins-acp-test--with-chat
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

(ert-deftest goblins-acp-older-block-changes-wait-for-their-page ()
  (goblins-acp-test--viewer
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

(require 'goblins-acp-demo)

(defmacro goblins-acp-test--demo (&rest body)
  "Exercise the demo keys with the relay clock under test control."
  (declare (indent 0))
  `(save-window-excursion
     (let ((buffer (generate-new-buffer "*viewer demo*")))
       (unwind-protect
           (progn
             (switch-to-buffer buffer)
             (goblins-acp-demo-mode)
             (let ((goblins-acp-demo--interval nil))
               ,@body))
         (when (buffer-live-p buffer) (kill-buffer buffer))))))

(ert-deftest goblins-acp-view-prompt-spinner ()
  (goblins-acp-test--demo
    (let ((agent-shell-prompt-busy-frames ["|" "/" "-" "\\"]))
      (insert "/long")
      (goblins-acp-comint-submit)
      (insert "draft")
      (let ((before (buffer-string)) (undo buffer-undo-list) (pos (point)))
        (should (equal (overlay-get goblins-acp-comint--spinner 'display) "|"))
        (goblins-acp-comint--spin (current-buffer))
        (should (equal (overlay-get goblins-acp-comint--spinner 'display) "/"))
        (should (= pos (point)))
        (should (equal before (buffer-string)))
        (should (eq undo buffer-undo-list)))
      (goblins-acp-comint-interrupt)
      (should-not goblins-acp-comint--spinner)
      (should-not goblins-acp-comint--heartbeat)
      (should (equal (goblins-acp-comint--draft) "draft")))))

(ert-deftest goblins-acp-demo-question-buttons-stay-idle ()
  (goblins-acp-test--demo
    (insert "/question")
    (let ((goblins-acp-demo--interval 60))
      (execute-kbd-macro (kbd "RET")))
    (should-not goblins-acp-comint--working)
    (should-not (goblins-acp-demo--relay-timer goblins-acp-demo--relay))
    (insert "Cheese")
    (dolist (label '("Peppers" "Olives" "Peppers"))
      (goto-char (goblins-acp-comint--input))
      (search-backward label)
      (execute-kbd-macro (kbd "RET")))
    (should (equal (goblins-acp-comint--draft) "Cheese, Peppers, Olives, Peppers"))
    (should-not goblins-acp-comint--working)))

(ert-deftest goblins-acp-demo-draft-and-history ()
  (goblins-acp-test--demo
    (should-not (derived-mode-p 'agent-shell-mode))
    (insert "/ch")
    (execute-kbd-macro (kbd "TAB"))
    (should (equal (goblins-acp-comint--draft) "/check"))
    (execute-kbd-macro (kbd "C-j"))
    (insert "hello")
    (execute-kbd-macro (kbd "RET"))
    (should goblins-acp-comint--working)
    (insert "draft")
    (backward-char 2)
    (dotimes (_ 8) (goblins-acp-demo--tick (current-buffer)))
    (should (= (point) (- (point-max) 2)))
    (should (= (window-start) (point-min)))
    (should (equal (goblins-acp-comint--draft) "draft"))
    (should (= 1 (goblins-acp-test--shown "Both che")))
    (undo-boundary)
    (undo)
    (should (equal (goblins-acp-comint--draft) ""))
    (should (= 1 (goblins-acp-test--shown "Both che")))
    (dotimes (_ 2) (goblins-acp-demo--tick (current-buffer)))
    (undo-redo)
    (should (equal (goblins-acp-comint--draft) "draft"))
    (goto-char (point-max))
    (execute-kbd-macro (kbd "M-p"))
    (should (equal (goblins-acp-comint--draft) "/check\nhello"))
    (goto-char (point-min))
    (should-error (delete-char 1) :type 'text-read-only)))

(ert-deftest goblins-acp-demo-vanished-action-does-not-submit ()
  (goblins-acp-test--demo
    (insert "unfinished draft")
    (setq goblins-acp-comint--queue '((:id "q" :text "pending")))
    (goblins-acp-comint--panel)
    (search-backward "Edit")
    (setq goblins-acp-comint--queue nil)
    (goblins-acp-comint--panel)
    (execute-kbd-macro (kbd "RET"))
    (should (equal (goblins-acp-comint--draft) "unfinished draft"))))

(ert-deftest goblins-acp-demo-queue-buttons-and-interrupt ()
  (goblins-acp-test--demo
    (dolist (prompt '("one" "two" "three" "four"))
      (insert prompt)
      (execute-kbd-macro (kbd "RET")))
    (should (= 3 (length goblins-acp-comint--queue)))
    (goto-char (point-min))
    (search-forward "Edit")
    (backward-char)
    (execute-kbd-macro (kbd "RET"))
    (should (equal (goblins-acp-comint--draft) "two"))
    (goto-char (point-min))
    (search-forward "Remove")
    (backward-char)
    (execute-kbd-macro (kbd "RET"))
    (should (= 1 (length goblins-acp-comint--queue)))
    (goblins-acp-demo--tick (current-buffer))
    (should (>= (point) (goblins-acp-comint--input)))
    (execute-kbd-macro (kbd "C-c C-c"))
    (should (equal (goblins-acp-comint--draft) "two\n\nfour"))
    (should-not goblins-acp-comint--queue)
    (should-not goblins-acp-comint--working)))

(ert-deftest goblins-acp-demo-steering-and-queue-drain ()
  (goblins-acp-test--demo
    (dolist (prompt '("first" "second"))
      (insert prompt)
      (execute-kbd-macro (kbd "RET")))
    (insert "/reject")
    (should-error (goblins-acp-comint-steer) :type 'user-error)
    (should (equal (goblins-acp-comint--draft) "/reject"))
    (should (= 1 (length goblins-acp-comint--queue)))
    (comint-kill-input)
    (insert "third")
    (execute-kbd-macro (kbd "M-RET"))
    (should (= 1 (goblins-acp-test--shown "second\n\nthird")))
    (should-not goblins-acp-comint--queue)
    (insert "fourth")
    (execute-kbd-macro (kbd "RET"))
    (execute-kbd-macro (kbd "M-RET"))
    (should-not goblins-acp-comint--queue)
    (should (= 1 (goblins-acp-test--shown "fourth")))
    (dolist (prompt '("fifth" "sixth"))
      (insert prompt)
      (execute-kbd-macro (kbd "RET")))
    (insert "unsent")
    (dotimes (_ 200)
      (when goblins-acp-comint--working (goblins-acp-demo--tick (current-buffer))))
    (should-not goblins-acp-comint--working)
    (should (= 1 (goblins-acp-test--shown "fifth\n\nsixth")))
    (should (equal (goblins-acp-comint--draft) "unsent"))))

(ert-deftest goblins-acp-demo-follow-visible-tool ()
  (goblins-acp-test--demo
    (insert "run")
    (execute-kbd-macro (kbd "RET"))
    (insert "draft")
    (execute-kbd-macro (kbd "TAB RET"))
    (should-not goblins-acp-demo--following)
    (should (= 0 (goblins-acp-test--shown "Mock viewer check")))
    (execute-kbd-macro (kbd "TAB RET"))
    (should goblins-acp-demo--following)
    (should (= 1 (goblins-acp-test--shown "Mock viewer check")))
    (let ((reader (point)))
      (goblins-acp-demo--tick (current-buffer))
      (should (= reader (point))))
    (goto-char (point-min))
    (search-forward "Run a command")
    (backward-char)
    (execute-kbd-macro (kbd "RET"))
    (should-not goblins-acp-demo--following)
    (should (equal (goblins-acp-comint--draft) "draft"))))

(ert-deftest goblins-acp-demo-evil-return-and-tab-with-comint ()
  (defvar evil-want-keybinding)
  (let ((evil-want-keybinding nil)) (require 'evil))
  (require 'evil-collection)
  (evil-collection-init '(comint))
  (goblins-acp-test--demo
    (evil-local-mode 1)
    (evil-change-state 'insert)
    (insert "/question")
    (execute-kbd-macro (kbd "<return>"))
    (insert "/check")
    (execute-kbd-macro (kbd "RET"))
    (insert "draft")
    (evil-change-state 'normal)
    ;; The question precedes a folded activity.  Visit both in order.
    (execute-kbd-macro (kbd "<tab>"))
    (should (button-at (point)))
    (execute-kbd-macro (kbd "<return>"))
    (should (equal (goblins-acp-comint--draft) "draft, Olives"))
    (should-not goblins-acp-comint--queue)
    (goto-char (point-max))
    (execute-kbd-macro (kbd "<backtab>"))
    (should (looking-at-p ".*Run a command"))
    (let ((start (point)))
      (execute-kbd-macro (kbd "<return>"))
      (should (= (point) start))
      (execute-kbd-macro (kbd "<return>")))
    (execute-kbd-macro (kbd "<backtab> RET"))
    (should (equal (goblins-acp-comint--draft) "draft, Olives, Mushrooms"))
    (goto-char (point-max))
    (execute-kbd-macro (kbd "<return>"))
    (goto-char (point-max))
    (execute-kbd-macro (kbd "<backtab> <backtab> <return>"))
    (should-not goblins-acp-comint--queue)
    (should (equal (goblins-acp-comint--draft) "draft, Olives, Mushrooms"))))

(ert-deftest goblins-acp-demo-evil-prompt-navigation ()
  (defvar evil-want-keybinding)
  (let ((evil-want-keybinding nil)) (require 'evil))
  (goblins-acp-test--demo
    (evil-local-mode 1)
    (evil-change-state 'insert)
    (dolist (text '("/question" "/long\nsecond line" "queued"))
      (insert text)
      (execute-kbd-macro (kbd "RET")))
    (insert "draft")
    (evil-change-state 'normal)
    (execute-kbd-macro (kbd "g k"))
    (should (looking-at-p "/long"))
    (search-forward "second")
    (execute-kbd-macro (kbd "g k"))
    (should (looking-at-p "/question"))
    (execute-kbd-macro (kbd "g k"))
    (should (looking-at-p "/question"))
    (execute-kbd-macro (kbd "g j"))
    (should (looking-at-p "/long"))
    (goblins-acp-demo--tick (current-buffer))
    (execute-kbd-macro (kbd "g j"))
    (should (= (point) (goblins-acp-comint--input)))
    (should (equal (goblins-acp-comint--draft) "draft"))))

(ert-deftest goblins-acp-demo-evil-edit-while-streaming ()
  (defvar evil-want-keybinding)
  (let ((evil-want-keybinding nil)) (require 'evil))
  (goblins-acp-test--demo
    (evil-local-mode 1)
    (evil-change-state 'insert)
    (insert "/long")
    (execute-kbd-macro (kbd "RET"))
    (insert "first middle last\nkeep this")
    (evil-change-state 'normal)
    (search-backward "middle")
    ;; Deliver chunks between the operator and its motion.
    (let ((pending 0) (previews 0))
      (add-hook 'evil-operator-state-entry-hook
                (lambda ()
                  (cl-incf pending)
                  (let ((start (marker-position (goblins-acp-comint--input))))
                    (dotimes (_ 3) (goblins-acp-demo--tick (current-buffer)))
                    (should (= start (goblins-acp-comint--input)))))
                nil t)
      ;; Both commands call evil-delete.  Simulate a preview that yields
      ;; after the range is calculated but before the text is deleted.
      (let ((preview (lambda (&rest _)
                       (cl-incf previews)
                       (goblins-acp-demo--tick (current-buffer)))))
        (advice-add 'evil-delete :before preview)
        (unwind-protect
            (progn
              (execute-kbd-macro (kbd "c i w X"))
              (should (equal (goblins-acp-comint--draft) "first X last\nkeep this"))
              (goblins-acp-demo--tick (current-buffer))
              (should (looking-at-p " last"))
              (evil-change-state 'normal)
              (execute-kbd-macro (kbd "d d"))
              (should (equal (goblins-acp-comint--draft) "keep this"))
              (goblins-acp-demo--tick (current-buffer))
              (execute-kbd-macro (kbd "d d")))
          (advice-remove 'evil-delete preview)))
      (should (= pending 3))
      (should (= previews 3))
      (should (equal (goblins-acp-comint--draft) ""))
      (should (= (point) (goblins-acp-comint--input)))
      (should (get-text-property (1- (point)) 'read-only))
      (should (search-backward "A chat in two windows")))))

(ert-deftest goblins-acp-demo-evil-input-and-folding ()
  (defvar evil-want-keybinding)
  (let ((evil-want-keybinding nil)) (require 'evil))
  (goblins-acp-test--demo
    (evil-local-mode 1)
    (evil-change-state 'insert)
    (execute-kbd-macro (kbd "h i RET"))
    (should goblins-acp-comint--working)
    (execute-kbd-macro (kbd "n e x t RET"))
    (should (= 1 (length goblins-acp-comint--queue)))
    (evil-change-state 'normal)
    (goto-char (point-max))
    (execute-kbd-macro (kbd "TAB"))
    (should (looking-at "▶ Run a command"))
    (execute-kbd-macro (kbd "RET"))
    (search-forward "Run tests")
    (should-not (invisible-p (1- (point))))
    (execute-kbd-macro (kbd "C-c C-c"))
    (should-not goblins-acp-comint--working)
    (should (equal (goblins-acp-comint--draft) "next"))))

(ert-deftest goblins-acp-demo-click-before-finishing-reply ()
  (goblins-acp-test--demo
    (dolist (text '("/check" "edit me"))
      (insert text)
      (execute-kbd-macro (kbd "RET")))
    (search-backward "Edit")
    (let ((before (buffer-string))
          (this-command 'evil-mouse-drag-region)
          (track-mouse t))
      ;; The reply would finish and consume the queue during a long press.
      (dotimes (_ 50) (goblins-acp-demo--tick (current-buffer)))
      (should (equal before (buffer-string)))
      (should (button-at (point))))
    (push-button)
    (goblins-acp-demo--tick (current-buffer))
    (should-not goblins-acp-comint--working)
    (should (equal (goblins-acp-comint--draft) "edit me"))))

(ert-deftest goblins-acp-demo-selection-survives-stream ()
  (goblins-acp-test--demo
    (insert "/long")
    (execute-kbd-macro (kbd "RET"))
    (dotimes (_ 70) (goblins-acp-demo--tick (current-buffer)))
    (search-backward "Select a sentence")
    (push-mark (point) t t)
    (forward-char (length "Select a sentence"))
    (dotimes (_ 5) (goblins-acp-demo--tick (current-buffer)))
    (should (equal (buffer-substring-no-properties (region-beginning) (region-end))
                   "Select a sentence"))))

(ert-deftest goblins-acp-demo-second-window-keeps-reading ()
  (goblins-acp-test--demo
    (insert "/long")
    (execute-kbd-macro (kbd "RET"))
    (dotimes (_ 70) (goblins-acp-demo--tick (current-buffer)))
    (insert "unsent")
    (let* ((other (split-window-below))
           (start (save-excursion (search-backward "Split the window")))
           (reader (save-excursion (search-backward "Select a sentence"))))
      (set-window-point other reader)
      (set-window-start other start)
      (goblins-acp-demo--tick (current-buffer))
      (should (= (window-start other) start))
      (should (= (window-point other) reader))
      (should (eobp))
      (should (equal (goblins-acp-comint--draft) "unsent")))))

(ert-deftest goblins-acp-demo-closing-stops-the-relay ()
  (goblins-acp-test--demo
    (let ((goblins-acp-demo--interval 60))
      (insert "hello")
      (goblins-acp-comint-submit)
      (let ((timer (goblins-acp-demo--relay-timer goblins-acp-demo--relay))
            (proc (get-buffer-process (current-buffer))))
        (should (memq timer timer-list))
        (kill-buffer (current-buffer))
        (should-not (memq timer timer-list))
        (should-not (process-live-p proc))))))

(ert-deftest goblins-acp-demo-undo-preserves-draft-edits ()
  (goblins-acp-test--demo
    (insert "go")
    (execute-kbd-macro (kbd "RET"))
    (insert "first")
    (undo-boundary)
    (insert " second")
    (undo-boundary)
    (goblins-acp-demo--tick (current-buffer))
    (undo)
    (should (equal (goblins-acp-comint--draft) "first"))
    (goblins-acp-demo--tick (current-buffer))
    (undo-redo)
    (should (equal (goblins-acp-comint--draft) "first second"))
    (undo-boundary)
    (delete-char -2)
    (undo-boundary)
    (goblins-acp-demo--tick (current-buffer))
    (undo)
    (should (equal (goblins-acp-comint--draft) "first second"))))

(ert-deftest goblins-acp-demo-inactive-window-keeps-empty-prompt ()
  (goblins-acp-test--demo
    (insert "one")
    (execute-kbd-macro (kbd "RET"))
    (let ((chat (current-buffer)))
      (with-selected-window (split-window-below)
        (switch-to-buffer "*scratch*")
        (dotimes (_ 100)
          (when (buffer-local-value 'goblins-acp-comint--working chat)
            (goblins-acp-demo--tick chat)))))
    (should-not goblins-acp-comint--working)
    (should (= (point) (goblins-acp-comint--input)))
    (insert "still editable")))

(ert-deftest goblins-acp-demo-navigation-crosses-queue ()
  (goblins-acp-test--demo
    (insert "first")
    (execute-kbd-macro (kbd "RET"))
    (insert "second")
    (execute-kbd-macro (kbd "RET TAB TAB"))
    (should (looking-at " Edit "))
    (execute-kbd-macro (kbd "TAB"))
    (should (looking-at " Remove "))
    (execute-kbd-macro (kbd "TAB"))
    (should (= (point) (goblins-acp-comint--input)))
    (execute-kbd-macro (kbd "<backtab> <backtab> <backtab>"))
    (should (looking-at "▶ Run a command"))))

(ert-deftest goblins-acp-demo-history-after-recovery ()
  (goblins-acp-test--demo
    (insert "a")
    (execute-kbd-macro (kbd "RET b RET c RET M-p C-c C-c"))
    (should (equal (goblins-acp-comint--draft) "c\n\nb\n\nc"))
    (execute-kbd-macro (kbd "M-p M-n"))
    (should (equal (goblins-acp-comint--draft) "c\n\nb\n\nc"))))

(ert-deftest goblins-acp-demo-input-boundaries ()
  (goblins-acp-test--demo
    (insert "one")
    (execute-kbd-macro (kbd "C-c SPC"))
    (insert "two")
    (execute-kbd-macro (kbd "RET C-c C-c M-p"))
    (should (equal (goblins-acp-comint--draft) "one\ntwo"))
    (insert " see @file")
    (search-backward "@")
    (should-not (goblins-acp-comint--complete))
    (forward-char)
    (should (= (car (goblins-acp-comint--complete)) (point)))))

(ert-deftest goblins-acp-demo-region-undo-follows-stream ()
  (goblins-acp-test--demo
    (insert "go")
    (execute-kbd-macro (kbd "RET"))
    (dolist (text '("aaa" "bbb" "ccc"))
      (insert text)
      (undo-boundary))
    (let ((transient-mark-mode t))
      (push-mark (goblins-acp-comint--input) t t)
      (execute-kbd-macro (kbd "C-/"))
      (should (equal (goblins-acp-comint--draft) "aaabbb"))
      (dotimes (_ 2) (goblins-acp-demo--tick (current-buffer)))
      ;; Continue the same undo sequence across the simulated timer ticks.
      (let ((last-command 'undo)) (undo))
      (should (equal (goblins-acp-comint--draft) "aaa"))
      (should (equal (buffer-substring-no-properties
                      (- (goblins-acp-comint--input) 2) (goblins-acp-comint--input))
                     "❯ ")))))

(ert-deftest goblins-acp-demo-multiline-indent-is-display-only ()
  (goblins-acp-test--demo
    (insert "/long")
    (execute-kbd-macro (kbd "RET"))
    (insert "multi line")
    (execute-kbd-macro (kbd "C-j"))
    (should (equal (overlay-get goblins-acp-comint--indent 'after-string) "     "))
    (insert "test\n  pasted line")
    (goblins-acp-demo--tick (current-buffer))
    (should-not (overlay-get goblins-acp-comint--indent 'after-string))
    (let ((draft "multi line\ntest\n  pasted line"))
      (should (equal (goblins-acp-comint--draft) draft))
      (dolist (prop '(line-prefix wrap-prefix))
        (should (equal (get-char-property (1- (point-max)) prop) "    ")))
      (execute-kbd-macro (kbd "RET"))
      (should (equal (plist-get (car goblins-acp-comint--queue) :text) draft))
      (should (equal (get-char-property (save-excursion (search-backward "pasted line"))
                                        'line-prefix)
                     "         "))
      (execute-kbd-macro (kbd "C-c C-c"))
      (should (equal (goblins-acp-comint--draft) draft))
      (should (equal (get-char-property (1- (point-max)) 'line-prefix) "    ")))))

(ert-deftest goblins-acp-demo-game-streams-markdown ()
  (goblins-acp-test--demo
    (insert "/game")
    (execute-kbd-macro (kbd "RET"))
    (goblins-acp-demo--tick (current-buffer))
    (should (> (goblins-acp-demo--relay-offset goblins-acp-demo--relay) 1))
    (should goblins-acp-comint--working)
    (dotimes (_ 100)
      (when goblins-acp-comint--working (goblins-acp-demo--tick (current-buffer))))
    (should-not goblins-acp-comint--working)
    (should (= 1 (goblins-acp-test--shown "Remaining range")))
    (should (= 1 (goblins-acp-test--shown "def guess")))
    (should (= 1 (goblins-acp-test--shown "Read a file")))))

(provide 'goblins-acp-tests)
;;; goblins-acp-tests.el ends here
