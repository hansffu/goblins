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

(ert-deftest goblins-acp-remote-viewer-uses-pipes ()
  (with-temp-buffer
    (goblins-acp-view-mode)
    (setq-local goblins--directory "/ssh:fake:/state")
    (let ((goblins-acp-auto-connect-tramp nil))
      (unwind-protect
          (progn
            (goblins-acp-view--connect
             (list "python3" "-u" "-c"
                   "import json, os, sys
assert not os.isatty(0) and not os.isatty(1)
assert sys.argv[3:] == ['--snapshot', '--size', '24x80']
print('remote diagnostic', file=sys.stderr)
os.write(1, bytes(4) + sys.argv[1].encode() + b'\\n')
assert json.loads(input())['method'] == 'attach'
print(sys.argv[2])
input()"
                   (car (goblins-acp-test--exchange))
                   (nth 2 (goblins-acp-test--exchange))))
            (goblins-acp-test--until (lambda () (or goblins-acp--seq goblins-acp--error)))
            (should-not goblins-acp--error)
            (should (equal goblins-acp--seq 7)))
        (goblins-acp-view--close)))))

(ert-deftest goblins-acp-client-split-snapshot-header ()
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (let ((client (goblins-acp-client--create :input (current-buffer) :snapshot t
                                               :on-ready #'ignore)))
      (goblins-acp-client--filter client (unibyte-string 0 0))
      (should-error (goblins-acp-client--filter client (unibyte-string 0 1))))))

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
      "state.update(usage=dict(used=5,size=20), controls=[dict(id='effort',category='thought_level', label='Reasoning',value='hi',options=[dict(id='hi',label='High'),dict(id='lo',label='Low')])], subagents=[dict(sessionId='scout', id='b7',title='Scout',description='Reading files',status='running'),dict(title='Finished',status='completed')])
snapshot(1)
req=receive('configure')
assert req['params']==dict(id='effort',value='lo')
accept(req)
state.update(subagents=[])
events(2,dict(type='state',state=state))
input()"
    (goblins-acp-test--until (lambda () (string-search "Running  1 subagent" (buffer-string))))
    (goblins-acp-test--press "Running  1 subagent")
    (should (string-search "Scout" (buffer-string)))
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
    (goto-char (point-max))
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
                        "import sys; assert sys.stdin.buffer.read() == bytes([0,13,10,128,255]); print('warning',file=sys.stderr); print('done')")))
    (should (equal "done" (goblins-acp-context--write command data)))))

(ert-deftest goblins-acp-view-upload-reports-stderr ()
  (let ((err (should-error
              (goblins-acp-context--write '("sh" "-c" "cat >/dev/null; echo full >&2; exit 1") "data")
              :type 'user-error)))
    (should (string-match-p "full" (error-message-string err)))))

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
         (goblins-acp-view--draw-row (list 'block (list :kind "user" :text text) nil) nil nil)))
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
                   (lambda (_command &rest callbacks)
                     (should-not calls)
                     (funcall (plist-get callbacks :on-ready)
                              (goblins-acp-client--create :phase 'ready))))
                  ((symbol-function 'goblins-acp-view--snapshot)
                   (lambda () (push 'attach calls) (throw 'attached t))))
          (catch 'attached (goblins-acp-view--connect '("viewer")))
          (should (equal (reverse calls) (if (eq mode 'disabled)
                                             '(attach)
                                           '("/goblins:viewer:/" attach)))))))))

(ert-deftest goblins-acp-view-disconnect-during-tramp ()
  (cl-letf (((symbol-function 'goblins-acp-links-connect)
             (lambda ()
               ;; TRAMP waits can dispatch the relay's close callback.
               (goblins-acp-client--finish goblins-acp-view--client "connection_lost"))))
    (goblins-acp-test--live "input()"
      (goblins-acp-test--until
       (lambda () (eq (goblins-acp-client-phase goblins-acp-view--client) 'closed)))
      (should (equal goblins-acp-view--status "Disconnected"))
      (should (equal goblins-acp--error "connection_lost")))))

(ert-deftest goblins-acp-view-structured-tool-output ()
  (should (equal (goblins-acp-view--tool-text
                  '(:text "" :detail (:rawOutput (:formatted_output ["blåbær"]))))
                 "[\"blåbær\"]")))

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

(defun goblins-acp-test--shown (text)
  "Return how often TEXT is in the buffer."
  (save-excursion (goto-char (point-min)) (how-many (regexp-quote text))))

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

(defmacro goblins-acp-test--with-chat (&rest body)
  "Run BODY in a visible chat without starting a relay."
  (declare (indent 0))
  `(save-window-excursion
     (let ((buffer (generate-new-buffer "*ACP test*"))
           (goblins-acp-auto-load-history nil)
           (goblins-acp-auto-connect-tramp nil)
           (goblins-acp-render-interval 60))
       (unwind-protect
           (progn
             (switch-to-buffer buffer)
             (goblins-acp-view-mode)
             ,@body)
         (when (buffer-live-p buffer) (kill-buffer buffer))))))

(defun goblins-acp-test--receive (frame)
  (goblins-acp-client--receive goblins-acp-view--client (plist-put frame :jsonrpc "2.0")))

(defmacro goblins-acp-test--viewer (&rest body)
  "Replay the example attachment, capturing requests in SENT, newest first."
  (declare (indent 0))
  `(goblins-acp-test--with-chat
     (let ((frames (goblins-acp-test--exchange))
           (send (symbol-function 'process-send-string))
           sent)
       (goblins-acp-view--connect '("cat"))
       (cl-letf (((symbol-function 'process-send-string)
                  (lambda (process text)
                    (if (eq process goblins--bridge) (push (goblins-acp--json text) sent)
                      (funcall send process text)))))
         (dolist (i '(0 2))
           (goblins-acp-client--receive goblins-acp-view--client (goblins-acp--json (nth i frames))))
         (goblins-acp-view--render)
         ,@body))))

(defun goblins-acp-test--state (&rest changes)
  (let ((state (copy-sequence goblins-acp--state)))
    (while changes (setq state (plist-put state (pop changes) (pop changes))))
    (goblins-acp-test--change (list :type "state" :state state))))

(defun goblins-acp-test--change (&rest changes)
  (mapc #'goblins-acp--change changes)
  (goblins-acp-view--render))

(defun goblins-acp-test--press (label)
  "Press RET on the last button LABEL."
  (goto-char (point-max))
  (search-backward label)
  (call-interactively (key-binding (kbd "RET")))
  (goblins-acp-view--render))

(defun goblins-acp-test--answer (id result)
  "Answer request ID with RESULT and show what follows."
  (goblins-acp-test--receive (list :id id :result result))
  (goblins-acp-view--render))

(defun goblins-acp-test--type (text)
  (goto-char (point-max))
  (insert text))

(ert-deftest goblins-acp-pages-while-streaming ()
  (goblins-acp-test--viewer
    (should (equal (car sent) (goblins-acp--json (nth 1 frames))))
    (goblins-acp-test--type "local draft")
    (goto-char (point-min))
    (search-forward "Say ")
    (goblins-acp-load-history)
    (should (equal (car sent) (goblins-acp--json (nth 3 frames))))
    (let ((event (encode-coding-string (nth 4 frames) 'utf-8-unix)))
      (goblins-acp-client--filter goblins-acp-view--client (substring event 0 10))
      (goblins-acp-client--filter goblins-acp-view--client (concat (substring event 10) "\n" event "\n" (nth 5 frames) "\n")))
    (goblins-acp-view--render)
    (should (looking-at "hello"))
    (should (save-excursion (search-backward "Tests passed." nil t)))
    (should (= 1 (goblins-acp-test--shown "Tests passed.")))
    (should (= 1 (goblins-acp-test--shown "Héllo!")))
    (should (equal "local draft" (goblins-acp-comint--draft)))
    (goblins-acp--fetch "b3")
    (should (equal (car sent) (goblins-acp--json (nth 6 frames))))
    (goblins-acp-test--receive (goblins-acp--json (nth 7 frames)))
    (should (equal "Héllo!" (plist-get (gethash "b3" goblins-acp--details) :text)))))

(ert-deftest goblins-acp-pages-within-a-turn-during-streaming ()
  (goblins-acp-test--viewer
    (setf (car goblins-acp--turns) (plist-put (car goblins-acp--turns) :before "b2"))
    (goblins-acp-view--render)
    (goblins-acp-test--press "Earlier blocks")
    (should (equal (plist-get (car sent) :params) '(:id "t2" :before "b2")))
    (goblins-acp-test--receive (goblins-acp--json (nth 4 frames)))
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
    (should-not (goblins-acp--active-p (car goblins-acp--turns)))))

(ert-deftest goblins-acp-resynchronizes-on-gap-or-wrong-byte-offset ()
  (dolist (bad '(:gap :offset))
    (goblins-acp-test--viewer
      (let ((frame (goblins-acp--json (nth 4 frames))))
        (if (eq bad :gap)
            (setf (plist-get (plist-get frame :params) :seq) 9)
          (setf (plist-get (aref (plist-get (plist-get frame :params) :changes) 0) :offset) 2))
        (goblins-acp-test--receive frame))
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
    (goblins-acp-test--state :status "idle")
    (should-not goblins-acp-comint--working)
    (goblins-acp-test--type "run **it**")
    (call-interactively (key-binding (kbd "RET")))
    (goblins-acp-view--render)
    (goblins-acp-test--state :status "working")
    (should (equal (car sent) '(:jsonrpc "2.0" :id 2 :method "submit" :params (:text "run **it**"))))
    (goblins-acp-test--answer 2 '(:returned []))
    (goblins-acp-test--change '(:type "turn" :turn (:id "t3" :kind "human" :active t
                                                :blocks [(:id "b5" :kind "user" :revision 1 :text "run **it**")])))
    (should (= 1 (goblins-acp-test--shown "run **it**")))
    (should goblins-acp-comint--working)
    ;; Busy: RET queues, M-RET steers, and what is refused comes back.
    (goblins-acp-test--type "queued")
    (call-interactively (key-binding (kbd "RET")))
    (should (equal (plist-get (car sent) :params) '(:text "queued")))
    (should (equal (plist-get (car sent) :method) "submit"))
    (goblins-acp-test--answer 3 '(:returned []))
    (should (string-empty-p (goblins-acp-comint--draft)))
    (goblins-acp-test--type "draft")
    (call-interactively (key-binding (kbd "M-RET")))
    (should (equal (plist-get (car sent) :method) "steer"))
    ;; They go before what was typed since, in order.
    (goblins-acp-test--type "next")
    (call-interactively (key-binding (kbd "M-RET")))
    (goblins-acp-test--type "last")
    (dolist (id '(4 5))
      (goblins-acp-test--receive `(:id ,id :error (:message "unsupported")))
      (goblins-acp-view--render))
    (should (equal (goblins-acp-comint--draft) "draft\n\nnext\n\nlast"))
    (should goblins-acp-comint--working)
    ;; The queue alone is enough to steer with.
    (goblins-acp-test--state :status "working" :queue [(:id "q" :text "queued")])
    (delete-region (goblins-acp-comint--input) (point-max))
    (call-interactively (key-binding (kbd "M-RET")))
    (should (equal (plist-get (car sent) :params) '(:text "")))
    (goblins-acp-test--type "more")
    (execute-kbd-macro (kbd "C-c C-c"))
    (should (equal (plist-get (car sent) :method) "interrupt"))
    (goblins-acp-test--answer 7 '(:returned ["first" "second"]))
    (should (equal (goblins-acp-comint--draft) "more\n\nfirst\n\nsecond"))
    (goblins-acp-test--state :status "paused" :queue [])
    (goblins-acp-test--change
                          '(:type "turn" :turn (:id "t3" :kind "human" :active :false :blocks [])))
    (should-not goblins-acp-comint--working)
    ;; A paused queue takes the prompt without starting on it.
    (call-interactively (key-binding (kbd "RET")))
    (goblins-acp-view--render)
    (goblins-acp-test--answer 8 '(:returned []))
    (goblins-acp-test--state :queue [(:id "q" :text "more")])
    (should-not goblins-acp-comint--working)
    (should (= 1 (goblins-acp-test--shown "Queued more")))
    (should (= 1 (goblins-acp-test--shown "more")))))

(ert-deftest goblins-acp-withdrawn-commands-disappear ()
  (goblins-acp-test--viewer
    (goblins-acp-test--state :commands [(:name "review" :description "Review it")])
    (should (= 1 (length goblins-acp-comint--commands)))
    (goblins-acp-test--state :status "working" :commands [])
    (should (= 0 (length goblins-acp-comint--commands)))
    (should (= 0 (goblins-acp-test--shown "review")))))

(ert-deftest goblins-acp-queue-stays-in-view-at-the-prompt ()
  (goblins-acp-test--viewer
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      (goto-char (point-max))
      (goblins-acp-test--type "later")
      (call-interactively (key-binding (kbd "RET")))
      (goblins-acp-test--answer 2 '(:returned []))
      (set-window-start nil goblins-acp-comint--panel)
      (goblins-acp-test--state :status "working" :queue [(:id "q" :text "later")])
      (should (search-backward "Queued later" (window-start) t))
      (goto-char (point-max))
      (goblins-acp-test--state :status "working" :queue [(:id "q" :text "later") (:id "r" :text "next")])
      (should (search-backward "Queued next" (window-start) t)))))

(ert-deftest goblins-acp-long-replies-load-in-full ()
  (goblins-acp-test--viewer
    (goblins-acp-test--change '(:type "block" :turnId "t2"
                            :block (:id "b3" :kind "assistant" :text "Hé" :revision 2 :truncated t)))
    (should (equal (plist-get (car sent) :params) '(:id "b3" :follow t)))
    (goblins-acp-test--answer 2 (plist-get (goblins-acp--json (nth 7 frames)) :result))
    (should (= 1 (goblins-acp-test--shown "Héllo!")))))

(ert-deftest goblins-acp-undo-after-streaming-only-changes-draft ()
  (goblins-acp-test--viewer
    (buffer-enable-undo)
    (goblins-acp-test--type "kept")
    (goblins-acp-test--receive (goblins-acp--json (nth 4 frames)))
    (goblins-acp-view--render)
    (undo-boundary)
    (insert " typed after")
    (undo-boundary)
    (undo)
    (should (equal "kept" (goblins-acp-comint--draft)))
    (should (= 1 (goblins-acp-test--shown "Héllo!")))))

(ert-deftest goblins-acp-scroll-honors-preferences-and-coalesces-requests ()
  (goblins-acp-test--viewer
    (goto-char (point-min))
    (let ((goblins-acp-page-size 6))
      (goblins-acp-view--scroll (selected-window) 1)
      (should (= (length sent) 1))
      (setq goblins-acp-auto-load-history t)
      (goblins-acp-view--scroll (selected-window) 1)
      (goblins-acp-view--scroll (selected-window) 1)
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
    (goblins-acp-test--receive (list :id 2 :result (plist-get (goblins-acp--json (nth 7 frames)) :result)))
    (goblins-acp-view--render)
    (should (string-search "Héllo!" (buffer-string)))
    (should (= 3 (length sent)))
    (should (equal (plist-get (car sent) :params) '(:id "b3" :follow t)))
    (goblins-acp-test--receive
     '(:id 3 :result (:id "b3" :revision 7 :offset 0 :next nil
                      :data "{\"id\":\"b3\",\"revision\":7,\"kind\":\"assistant\",\"text\":\"caught up\",\"truncated\":false}")))
    (goblins-acp-view--render)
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
    (goblins-acp-test--receive
     '(:method "events" :params
       (:seq 8 :changes
        [(:type "block" :turnId "t2" :block (:id "b1" :revision 2 :kind "tool" :text "old preview"))
         (:type "append" :turnId "t2" :id "b0" :revision 3 :field "text" :offset 7 :text "more")
         (:type "block" :turnId "t2" :block (:id "b3" :revision 2 :kind "assistant" :text "updated"))
         (:type "block" :turnId "t2" :block (:id "b4" :revision 1 :kind "assistant" :text "new"))])))
    (should (= 2 (length sent)))
    (should (equal (mapcar #'goblins-acp--id (plist-get (car goblins-acp--turns) :blocks))
                   '("b2" "b3" "b4")))
    (goblins-acp-test--receive
     '(:id 2 :result (:id "t2" :kind "human" :active t
                      :blocks [(:id "b0" :kind "assistant" :revision 3 :text "earlier more")
                               (:id "b1" :kind "tool" :revision 2 :text "authoritative")])))
    (let ((blocks (plist-get (car goblins-acp--turns) :blocks)))
      (should (equal (mapcar #'goblins-acp--id blocks) '("b0" "b1" "b2" "b3" "b4")))
      (should (equal "updated" (plist-get (goblins-acp--find "b3" blocks) :text))))))

(defun goblins-acp-test--stream ()
  "Append a real update and fire the pending render timer synchronously."
  (let ((block (goblins-acp--find "b3" (plist-get (car goblins-acp--turns) :blocks))))
    (goblins-acp-model-events
     (list :seq (1+ goblins-acp--seq)
           :changes (vector (list :type "append" :turnId "t2" :id "b3" :field "text"
                                  :revision (1+ (plist-get block :revision))
                                  :offset (string-bytes (plist-get block :text)) :text " more"))))
    (goblins-acp-view--schedule)
    (cancel-timer goblins-acp--timer)
    (goblins-acp-view--flush (current-buffer))))

(ert-deftest goblins-acp-view-prompt-spinner ()
  (goblins-acp-test--viewer
    (let ((agent-shell-prompt-busy-frames ["|" "/" "-" "\\"]))
      (goblins-acp-test--state :status "idle")
      (goblins-acp-test--state :status "working")
      (insert "draft")
      (let ((before (buffer-string)) (undo buffer-undo-list) (pos (point)))
        (should (equal (overlay-get goblins-acp-comint--spinner 'display) "|"))
        (goblins-acp-comint--spin (current-buffer))
        (should (equal (overlay-get goblins-acp-comint--spinner 'display) "/"))
        (should (= pos (point)))
        (should (equal before (buffer-string)))
        (should (eq undo buffer-undo-list)))
      (goblins-acp-test--state :status "idle")
      (should-not goblins-acp-comint--spinner)
      (should-not goblins-acp-comint--heartbeat)
      (should (equal (goblins-acp-comint--draft) "draft")))))

(ert-deftest goblins-acp-view-draft-and-history ()
  (goblins-acp-test--viewer
    (should-not (derived-mode-p 'agent-shell-mode))
    (goblins-acp-test--state :commands [(:name "check" :description "Check")])
    (insert "/ch")
    (execute-kbd-macro (kbd "TAB"))
    (should (equal (goblins-acp-comint--draft) "/check"))
    (execute-kbd-macro (kbd "C-j"))
    (insert "hello")
    (execute-kbd-macro (kbd "RET"))
    (should goblins-acp-comint--working)
    (insert "draft")
    (backward-char 2)
    (dotimes (_ 8) (goblins-acp-test--stream))
    (should (= (point) (- (point-max) 2)))
    (should (= (window-start) (point-min)))
    (should (equal (goblins-acp-comint--draft) "draft"))
    (should (= 1 (goblins-acp-test--shown "Hé more")))
    (undo-boundary)
    (undo)
    (should (equal (goblins-acp-comint--draft) ""))
    (should (= 1 (goblins-acp-test--shown "Hé more")))
    (dotimes (_ 2) (goblins-acp-test--stream))
    (undo-redo)
    (should (equal (goblins-acp-comint--draft) "draft"))
    (goto-char (point-max))
    (execute-kbd-macro (kbd "M-p"))
    (should (equal (goblins-acp-comint--draft) "/check\nhello"))
    (goto-char (point-min))
    (should-error (delete-char 1) :type 'text-read-only)))

(ert-deftest goblins-acp-view-vanished-action-does-not-submit ()
  (goblins-acp-test--viewer
    (insert "unfinished draft")
    (setq goblins-acp-comint--queue '((:id "q" :text "pending")))
    (goblins-acp-comint--panel)
    (search-backward "Edit")
    (setq goblins-acp-comint--queue nil)
    (goblins-acp-comint--panel)
    (execute-kbd-macro (kbd "RET"))
    (should (equal (goblins-acp-comint--draft) "unfinished draft"))))

(ert-deftest goblins-acp-view-evil-prompt-navigation ()
  (defvar evil-want-keybinding)
  (let ((evil-want-keybinding nil)) (require 'evil))
  (goblins-acp-test--viewer
    (evil-local-mode 1)
    (evil-change-state 'insert)
    (goblins-acp-test--change
     '(:type "turn" :turn (:id "t3" :kind "human" :active t
                          :blocks [(:id "b4" :kind "user" :revision 1 :text "Next prompt\nsecond line")])))
    (insert "draft")
    (evil-change-state 'normal)
    (execute-kbd-macro (kbd "g k"))
    (should (looking-at-p "Next prompt"))
    (search-forward "second")
    (execute-kbd-macro (kbd "g k"))
    (should (looking-at-p "Say hello"))
    (execute-kbd-macro (kbd "g k"))
    (should (looking-at-p "Say hello"))
    (execute-kbd-macro (kbd "g j"))
    (should (looking-at-p "Next prompt"))
    (goblins-acp-test--stream)
    (execute-kbd-macro (kbd "g j"))
    (should (= (point) (goblins-acp-comint--input)))
    (should (equal (goblins-acp-comint--draft) "draft"))))

(ert-deftest goblins-acp-view-evil-edit-while-streaming ()
  (defvar evil-want-keybinding)
  (let ((evil-want-keybinding nil)) (require 'evil))
  (goblins-acp-test--viewer
    (evil-local-mode 1)
    (evil-change-state 'insert)
    (insert "first middle last\nkeep this")
    (evil-change-state 'normal)
    (search-backward "middle")
    ;; Deliver chunks between the operator and its motion.
    (let ((pending 0) (previews 0))
      (add-hook 'evil-operator-state-entry-hook
                (lambda ()
                  (cl-incf pending)
                  (let ((start (marker-position (goblins-acp-comint--input))))
                    (dotimes (_ 3) (goblins-acp-test--stream))
                    (should (= start (goblins-acp-comint--input)))))
                nil t)
      ;; Both commands call evil-delete.  Simulate a preview that yields
      ;; after the range is calculated but before the text is deleted.
      (let ((preview (lambda (&rest _)
                       (cl-incf previews)
                       (goblins-acp-test--stream))))
        (advice-add 'evil-delete :before preview)
        (unwind-protect
            (progn
              (execute-kbd-macro (kbd "c i w X"))
              (should (equal (goblins-acp-comint--draft) "first X last\nkeep this"))
              (goblins-acp-test--stream)
              (should (looking-at-p " last"))
              (evil-change-state 'normal)
              (execute-kbd-macro (kbd "d d"))
              (should (equal (goblins-acp-comint--draft) "keep this"))
              (goblins-acp-test--stream)
              (execute-kbd-macro (kbd "d d")))
          (advice-remove 'evil-delete preview)))
      (should (= pending 3))
      (should (= previews 3))
      (should (equal (goblins-acp-comint--draft) ""))
      (should (= (point) (goblins-acp-comint--input)))
      (should (get-text-property (1- (point)) 'read-only))
      (should (search-backward "Hé more")))))

(ert-deftest goblins-acp-view-selection-survives-stream ()
  (goblins-acp-test--viewer
    (search-backward "Say hello")
    (push-mark (point) t t)
    (forward-char (length "Say hello"))
    (dotimes (_ 5) (goblins-acp-test--stream))
    (should (equal (buffer-substring-no-properties (region-beginning) (region-end))
                   "Say hello"))))

(ert-deftest goblins-acp-view-second-window-keeps-reading ()
  (goblins-acp-test--viewer
    (insert "unsent")
    (let* ((other (split-window-below))
           (start (save-excursion (search-backward "Say hello")))
           (reader (save-excursion (search-backward "hello"))))
      (set-window-point other reader)
      (set-window-start other start)
      (goblins-acp-test--stream)
      (should (= (window-start other) start))
      (should (= (window-point other) reader))
      (should (eobp))
      (should (equal (goblins-acp-comint--draft) "unsent")))))

(ert-deftest goblins-acp-view-undo-preserves-draft-edits ()
  (goblins-acp-test--viewer
    (insert "first")
    (undo-boundary)
    (insert " second")
    (undo-boundary)
    (goblins-acp-test--stream)
    (undo)
    (should (equal (goblins-acp-comint--draft) "first"))
    (goblins-acp-test--stream)
    (undo-redo)
    (should (equal (goblins-acp-comint--draft) "first second"))
    (undo-boundary)
    (delete-char -2)
    (undo-boundary)
    (goblins-acp-test--stream)
    (undo)
    (should (equal (goblins-acp-comint--draft) "first second"))))

(ert-deftest goblins-acp-view-region-undo-follows-stream ()
  (goblins-acp-test--viewer
    (dolist (text '("aaa" "bbb" "ccc"))
      (insert text)
      (undo-boundary))
    (let ((transient-mark-mode t))
      (push-mark (goblins-acp-comint--input) t t)
      (execute-kbd-macro (kbd "C-/"))
      (should (equal (goblins-acp-comint--draft) "aaabbb"))
      (dotimes (_ 2) (goblins-acp-test--stream))
      ;; Continue the same undo sequence across the simulated timer ticks.
      (let ((last-command 'undo)) (undo))
      (should (equal (goblins-acp-comint--draft) "aaa"))
      (should (equal (buffer-substring-no-properties
                      (- (goblins-acp-comint--input) 2) (goblins-acp-comint--input))
                     "❯ ")))))

(ert-deftest goblins-acp-view-multiline-draft-and-queue ()
  (goblins-acp-test--viewer
    (insert "multi line")
    (execute-kbd-macro (kbd "C-j"))
    (should (equal (overlay-get goblins-acp-comint--indent 'after-string) "     "))
    (insert "test\n  pasted line")
    (goblins-acp-test--stream)
    (should-not (overlay-get goblins-acp-comint--indent 'after-string))
    (let ((draft "multi line\ntest\n  pasted line"))
      (should (equal (goblins-acp-comint--draft) draft))
      (dolist (prop '(line-prefix wrap-prefix))
        (should (equal (get-char-property (1- (point-max)) prop) "    ")))
      (execute-kbd-macro (kbd "RET"))
      (should (equal (plist-get (plist-get (car sent) :params) :text) draft))
      (goblins-acp-test--answer 2 '(:returned []))
      (goblins-acp-test--state :queue (vector (list :id "q" :text draft)))
      (should (equal (get-char-property (save-excursion (search-backward "pasted line"))
                                        'line-prefix)
                     "         "))
      (execute-kbd-macro (kbd "C-c C-c"))
      (goblins-acp-test--answer 3 (list :returned (vector draft)))
      (should (equal (goblins-acp-comint--draft) draft))
      (should (equal (get-char-property (1- (point-max)) 'line-prefix) "    ")))))

(ert-deftest goblins-acp-view-queue-click-during-stream ()
  (goblins-acp-test--viewer
    (goblins-acp-test--state :queue [(:id "q" :text "edit me")])
    (search-backward "Edit")
    (let ((before (buffer-string))
          (this-command 'evil-mouse-drag-region)
          (track-mouse t))
      (goblins-acp-test--stream)
      (should (equal before (buffer-string)))
      (should (button-at (point))))
    (push-button)
    (should (equal (plist-get (car sent) :params) '(:id "q")))
    (goblins-acp-test--answer 2 '(:returned ["edit me"]))
    (should (search-backward "Hé more"))
    (should (equal (goblins-acp-comint--draft) "edit me"))))

(ert-deftest goblins-acp-view-evil-queue-actions ()
  (require 'evil)
  (require 'evil-collection)
  (evil-collection-init '(comint))
  (goblins-acp-test--viewer
    (evil-local-mode 1)
    (evil-change-state 'insert)
    (insert "draft")
    (goblins-acp-test--state :queue [(:id "q" :text "edit me")])
    (evil-change-state 'normal)
    (execute-kbd-macro (kbd "<backtab>"))
    (should (looking-at-p " Remove "))
    (execute-kbd-macro (kbd "<backtab>"))
    (should (looking-at-p " Edit "))
    (execute-kbd-macro (kbd "<return>"))
    (should (equal (plist-get (car sent) :method) "remove"))
    (goblins-acp-test--answer 2 '(:returned ["edit me"]))
    (should (equal (goblins-acp-comint--draft) "draft\n\nedit me"))))

(ert-deftest goblins-acp-view-failed-details-still-allow-rejection ()
  (goblins-acp-test--viewer
    (goblins-acp-test--state
     :pending [(:id "p" :block "b" :title "Proceed?"
                :options [(:id "yes" :label "Allow" :kind "allow_once")
                          (:id "no" :label "Deny" :kind "reject_once")
                          (:id "other" :label "Unknown" :kind "reject_custom")])
               (:id "q" :block "c" :title "Choose" :options []
                :form (:blocking t :schema (:type "object" :properties nil)))])
    (dolist (id '(2 3))
      (goblins-acp-test--receive `(:id ,id :error (:code -32603 :message "Unavailable"))))
    (goblins-acp-view--render)
    (should (= 2 (goblins-acp-test--shown "Retry details")))
    (dolist (label '("Allow" "Unknown" "Submit"))
      (should (zerop (goblins-acp-test--shown label))))
    (should (= 1 (goblins-acp-test--shown "Cancel")))
    (goblins-acp-test--press "Deny")
    (should (equal (plist-get (car sent) :params) '(:id "p" :option "no")))
    (goblins-acp-test--press "Decline")
    (should (equal (plist-get (car sent) :params) '(:id "q" :action "decline")))))

(defun goblins-acp-test--work (&optional finished outcome)
  "Show two subagents and a shell tool in the current attached test viewer."
  (let* ((child (list :id "c" :sessionId "checker" :parentSessionId "root"
                      :title "Review parser" :started (- (floor (float-time)) 42)
                      :status (if finished "idle" "running") :elapsed (and finished 42) :cancel t
                      :stopReason (and finished "end_turn")
                      :parts [(:id "m" :role "message" :senderSessionId "root" :recipientSessionId "checker")
                              (:id "r" :role "tool") (:id "c" :role "answer")]))
         (runner (list :id "tt" :sessionId "runner" :parentSessionId "root"
                       :title "Run unit tests" :started (- (floor (float-time)) 21)
                       :status (if finished "idle" "running") :elapsed (and finished 21)
                       :stopReason (and finished (or outcome "end_turn"))
                       :parts [(:id "tt" :role "answer")]))
         (result '(:id "tt" :kind "subagent" :title "Run unit tests" :revision 2 :truncated t
                   :text "make test\none\ntwo\nthree\nfour\nfive\nsix"))
         (shell (list :id "sh" :kind "tool" :category "execute" :title "Build project"
                      :status (if finished "completed" "in_progress") :revision (if finished 2 1)
                      :text "one\ntwo\nthree\nfour\nfive\nsix" :detail '(:rawInput (:command "make all"))))
         (answer '(:id "c" :kind "subagent" :title "Review parser" :revision 2 :text "Looks good"))
         (tool '(:id "r" :kind "tool" :title "Read parser.rs" :category "read" :status "completed" :text "fn parse()" :revision 1)))
    (dolist (block (list shell result answer tool '(:id "m" :kind "message" :text "Check the parser")))
      (puthash (goblins-acp--id block) block goblins-acp--details))
    (setq goblins-acp--turns (list (list :id "turn" :kind "human" :active :false
                                        :blocks (vector '(:id "u" :kind "user" :text "Check this change")
                                                        answer tool result shell))))
    (goblins-acp-test--state :subagents (vector child runner))))

(ert-deftest goblins-acp-work-refits-on-display-and-resize ()
  (goblins-acp-test--viewer
    (let ((chat (current-buffer))
          (window (selected-window))
          (hidden (generate-new-buffer " *hidden chat*")))
      (unwind-protect
          (progn
            (set-window-buffer window hidden)
            (with-current-buffer chat
              (goblins-acp-test--work)
              (goblins-acp-test--state :pending [(:id "p" :title "Copy this approval" :options [])])
              (setq goblins-acp-work--expanded t)
              (goblins-acp-comint--panel)
              (goto-char (point-max))
              (insert "unfinished draft"))
            (let ((other (split-window window 40 'right)))
              (switch-to-buffer chat)
              (goto-char (point-min))
              (search-forward "Copy this approval")
              (set-mark (match-beginning 0))
              (cl-labels ((check-rows ()
                            (should goblins-acp-work--expanded)
                            (should (equal (buffer-substring-no-properties (mark) (point)) "Copy this approval"))
                            (should (equal (goblins-acp-comint--draft) "unfinished draft"))
                            (save-excursion
                              (goto-char (point-min))
                              (search-forward "Review parser")
                              (beginning-of-line)
                              (dotimes (_ 2)
                                (should (button-at (point)))
                                (end-of-line)
                                (should (< (current-column) (window-body-width window)))
                                (forward-line 1)))))
                (run-hook-with-args 'window-buffer-change-functions window)
                (check-rows)
                (let ((narrow (buffer-size)))
                  (delete-window other)
                  (run-hook-with-args 'window-size-change-functions window)
                  (check-rows)
                  (should (> (buffer-size) narrow))
                  (split-window window 40 'right)
                  (run-hook-with-args 'window-size-change-functions window)
                  (check-rows)
                  (should (= (buffer-size) narrow))))))
        (kill-buffer hidden)))))

(ert-deftest goblins-acp-work-approval-and-clock-preserve-selection ()
  (goblins-acp-test--viewer
    (let ((goblins-acp-show-work-buttons t) (case-fold-search nil))
      (goblins-acp-test--work)
      (goblins-acp-test--state :pending [(:id "approval" :title "Checker: Read" :block "r"
                                         :options [(:id "yes" :label "Allow")])])
      (goblins-acp-test--press "Running  2 subagents")
      (goto-char (point-min))
      (search-forward "Subagent")
      (should (eq 'font-lock-type-face (get-text-property (1- (point)) 'face)))
      (search-forward "Review parser")
      (let ((column (current-column)))
        (search-forward "Subagent")
        (should (eq 'font-lock-type-face (get-text-property (1- (point)) 'face)))
        (search-forward "Run unit tests")
        (should (= (- column (length "Review parser")) (- (current-column) (length "Run unit tests")))))
      (let ((stop (save-excursion (search-backward " Stop ") (button-at (point)))))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) t))) (button-activate stop))
        (should (equal (plist-get (car sent) :params) '(:id "checker"))))
      (search-forward "Checker: Read")
      (set-mark (match-beginning 0))
      (save-excursion (search-forward "fn parse()"))
      (cancel-timer goblins-acp-work--clock)
      (goblins-acp-work--tick (current-buffer))
      (should (equal (buffer-substring-no-properties (mark) (point)) "Checker: Read"))
      (let ((child (copy-sequence (car (goblins-acp-work--running)))))
        (setf (plist-get child :parts)
              (vconcat (plist-get child :parts) [(:id "next" :role "tool")]))
        (goblins-acp-test--state :subagents (vector child (cadr (goblins-acp-work--running)))))
      (should (equal (buffer-substring-no-properties (mark) (point)) "Checker: Read"))
      (goto-char (point-min))
      (should (get-text-property (text-property-not-all (point) (point-max) 'goblins-clock nil) 'display)))))

(ert-deftest goblins-acp-work-finished-subagent-refetches-after-quit ()
  (goblins-acp-test--viewer
    (goblins-acp-test--work)
    (let ((parent (current-buffer)))
      (goblins-acp-work--open (cadr (goblins-acp-work--running)))
      (goblins-acp-work--quit)
      (with-current-buffer parent
        (goblins-acp-view--render)
        (should-not (gethash "tt" goblins-acp--details))
        (let ((children (copy-sequence (plist-get goblins-acp--state :subagents)))
              (state (copy-sequence goblins-acp--state)))
          (aset children 1 (copy-sequence (aref children 1)))
          (setf (plist-get (aref children 1) :status) "idle"
                (plist-get (aref children 1) :elapsed) 28)
          (goblins-acp-test--change
           (list :type "state" :state (plist-put state :subagents children))
           '(:type "block" :turnId "turn" :block (:id "tt" :kind "subagent" :title "Run unit tests"
                                                  :revision 3 :status "idle" :text "" :truncated t))))
        (goto-char (point-min))
        (search-forward "Run unit tests")
        (call-interactively (key-binding (kbd "RET")))
        (goblins-acp-view--visibility)
        (should (equal (plist-get (car sent) :method) "block"))
        (should (equal (plist-get (plist-get (car sent) :params) :id) "tt"))
        (goblins-acp-test--answer
         (plist-get (car sent) :id)
         (list :id "tt" :revision 3 :offset 0 :next nil
               :data (json-serialize '(:id "tt" :kind "subagent" :title "Run unit tests" :status "idle"
                                       :revision 3 :truncated :false :text "Final output"))))
        (goto-char (point-min))
        (search-forward "Final output")
        (should-not (invisible-p (match-beginning 0)))))))

(ert-deftest goblins-acp-work-elapsed-and-outcome ()
  (goblins-acp-test--viewer
    (goblins-acp-test--work 'finished)
    (should (string-search "Review parser · done  0:42" (buffer-string)))
    (should (string-search "make all" (buffer-string)))
    (should (string-search "one\ntwo\nthree\nfour\nfive\nsix" (buffer-string)))
    (goblins-acp-test--work 'finished "finished")
    (should (string-search "Run unit tests · ended  0:21" (buffer-string)))
    (goblins-acp-test--work 'finished "failed")
    (should (string-search "Run unit tests · failed  0:21" (buffer-string)))))

(ert-deftest goblins-acp-work-child-reply-and-tool-fold ()
  (goblins-acp-test--viewer
    (goblins-acp-test--work)
    (let* ((parent (current-buffer))
           (child (copy-sequence (car (goblins-acp-work--running))))
           (reply '(:id "reply" :role "message" :senderSessionId "checker" :recipientSessionId "root")))
      (setf (plist-get child :parts) (vconcat (plist-get child :parts) (list reply)))
      (puthash "reply" '(:id "reply" :text "Looks good\n") goblins-acp--details)
      (goblins-acp-test--state :subagents (vector child))
      (goblins-acp-work--open child)
      (should (= 1 (goblins-acp-test--shown "Looks good")))
      (should (string-search "Review parser · running" (cadr header-line-format)))
      (should (string-search "Review parser" (buffer-name)))
      (should-not (string-search "fn parse()" (buffer-string)))
      (goto-char (point-min))
      (search-forward "Read parser.rs")
      (backward-char)
      (push-button)
      (should (string-search "fn parse()" (buffer-string)))
      (with-current-buffer parent
        (puthash "reply" '(:id "reply" :text "A different reply") goblins-acp--details)
        (goblins-acp-view--render))
      (should (string-search "A different reply" (buffer-string)))
      (should (string-search "fn parse()" (buffer-string)))
      (goblins-acp-work--quit)
      (with-current-buffer parent
        (setq goblins-acp--seq nil)
        (should-error (goblins-acp-work--open child) :type 'user-error)
        (should-not (buffer-live-p goblins-acp-work--buffer))))))

(ert-deftest goblins-acp-work-evil-and-diff-navigation ()
  (require 'evil)
  (goblins-acp-test--viewer
    (goblins-acp-test--work)
    (puthash "r" '(:id "r" :kind "tool" :title "Edit parser" :text "" :status "completed"
                   :category "edit" :detail (:content [(:type "diff" :path "/parser" :oldText "a" :newText "b")]))
             goblins-acp--details)
    (let ((parent (current-buffer)) diff-file)
      (setq-local goblins--session-key '("/state" "instance" "id"))
      (goblins-acp-work--open (car (goblins-acp-work--running)))
      (goto-char (point-min))
      (search-forward "Edit parser")
      (backward-char)
      (push-button)
      (call-interactively (key-binding (kbd "TAB")))
      (should (equal (button-label (button-at (point))) " View diff "))
      (cl-letf (((symbol-function 'goblins-acp--host)
                 (lambda () (should (eq parent (current-buffer))) "/goblins:child:"))
                ((symbol-function 'agent-shell-diff)
                 (lambda (&rest params)
                   (setq diff-file (alist-get :file (car (plist-get params :diffs))))
                   (current-buffer))))
        (push-button))
      (should (equal diff-file "/goblins:child:/parser"))
      (call-interactively (key-binding (kbd "<backtab>")))
      (should (string-search "Edit parser" (button-label (button-at (point)))))
      (evil-local-mode 1)
      (should (eq evil-state 'motion))
      (should (eq (key-binding "x") #'goblins-acp-work--stop))
      (should (eq (key-binding "q") #'goblins-acp-work--quit))
      (execute-kbd-macro (kbd "q")))))

(ert-deftest goblins-acp-view-running-work ()
  (goblins-acp-test--viewer
    (goblins-acp-test--work)
    (should-not (string-search "Review parser" (buffer-string)))
    (should (= 1 (goblins-acp-test--shown "Build project")))
    (goblins-acp-test--press "Build project")
    (goblins-acp-view--visibility)
    (should (member "sh" goblins-acp-view--expanded))
    (should (= 1 (goblins-acp-test--shown "make all")))
    (should (= 1 (goblins-acp-test--shown "one\ntwo\nthree\nfour\nfive\nsix")))
    (goblins-acp-test--press "Running  2 subagents")
    (should (= 1 (goblins-acp-test--shown "Review parser")))
    (should-not (string-search "Read parser.rs" (buffer-string)))
    (goto-char (point-min))
    (search-forward "Review parser")
    (beginning-of-line)
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) t)))
      (call-interactively (key-binding "x")))
    (should (equal (plist-get (car sent) :method) "stop"))
    (should (equal (plist-get (car sent) :params) '(:id "checker")))
    (let ((parent (current-buffer)))
      (call-interactively (key-binding (kbd "RET")))
      (should (derived-mode-p 'goblins-acp-work-mode))
      (should buffer-read-only)
      (should (string-search "Read parser.rs" (buffer-string)))
      (goto-char 3)
      (let ((work (current-buffer)))
        (with-current-buffer parent
          (goblins-acp-test--work t)
          (should-not (string-search "Running  " (buffer-string)))
          (should (string-search "Subagent  Run unit tests · done" (buffer-string)))
          (should (string-search "Parent → Review parser" (buffer-string)))
          (should-not (string-search "Read parser.rs" (buffer-string)))
          (goto-char (point-min))
          (search-forward "Build project")
          (search-forward "two\nthree\nfour\nfive\nsix")
          (should-not (invisible-p (match-beginning 0))))
        (should (= 3 (point)))
        (call-interactively (key-binding "q"))
        (should-not (buffer-live-p work))))))

(ert-deftest goblins-acp-view-running-buttons-and-fold-choice ()
  (goblins-acp-test--viewer
    (let ((goblins-acp-show-work-buttons t))
      (goblins-acp-test--work)
      (goblins-acp-test--press "Running  2 subagents")
      (should (= 2 (goblins-acp-test--shown " Open ")))
      (should (= 1 (goblins-acp-test--shown " Stop ")))
      (goto-char (point-min))
      (search-forward "Run unit tests")
      (should-error (call-interactively (key-binding "x")) :type 'user-error)
      (goblins-acp-test--state :subagents (vector (car (goblins-acp-work--running))))
      (should (string-search "Review parser" (buffer-string)))
      (goblins-acp-test--press "Running  1 subagent")
      (goblins-acp-test--work)
      (should-not (string-search "Review parser" (buffer-string))))))

(ert-deftest goblins-acp-view-finished-work-navigation ()
  (goblins-acp-test--viewer
    (goblins-acp-test--work t)
    (goto-char (point-min))
    (goblins-acp-comint-next)
    (should (looking-at-p ".*Review parser"))
    (goblins-acp-comint-next)
    (should (looking-at-p ".*Run unit tests"))
    (call-interactively (key-binding (kbd "RET")))
    (goblins-acp-comint-next)
    (should (equal (button-label (button-at (point))) "Open conversation"))
    (call-interactively (key-binding (kbd "RET")))
    (should (derived-mode-p 'goblins-acp-work-mode))
    (should (string-search "one\ntwo" (buffer-string)))
    (goblins-acp-work--quit)))

(ert-deftest goblins-acp-workspace-work-is-separate ()
  (goblins-acp-test--viewer
    (goblins--set-agent-buffer (selected-window) (current-buffer))
    (goblins-acp-test--work)
    (let* ((parent (current-buffer)) (items (goblins-acp-work--running))
           (file (generate-new-buffer "*test file*")))
      (unwind-protect
          (progn
            (goblins-acp-work--open (car items))
            (let ((work (selected-window)))
              (should (window-dedicated-p work))
              (should-not (goblins--goblin-window-p work))
              (goto-char 2)
              (goblins--display-right file)
              (should (> (window-left-column) (window-left-column work)))
              (select-window (get-buffer-window parent))
              (goblins-acp-work--open (cadr items))
              (should (eq work (selected-window)))
              (should (eobp))
              (should (string-search "make test" (buffer-string)))
              (should (get-buffer-window file))
              (call-interactively (key-binding "q"))
              (should (eq (selected-window) (get-buffer-window parent)))
              (should-not (window-live-p work))
              (should (get-buffer-window parent))))
        (goblins--close-work)
        (let ((agent (get-buffer-window parent)))
          (goblins--release-window agent)
          (set-window-parameter agent 'goblins-workspace nil))
        (kill-buffer file)))))

(ert-deftest goblins-acp-view-completed-subagents ()
  (goblins-acp-test--viewer
    (goblins-acp-test--change
     '(:type "turn" :turn (:id "t3" :kind "human" :active :false
                           :blocks [(:id "s1" :kind "subagent" :title "Verifier" :status "completed"
                                     :text "" :revision 2 :truncated t)
                                    (:id "s2" :kind "subagent" :title "Checker" :status "failed"
                                     :text "Found two issues" :revision 3 :truncated t)])))
    (goto-char (point-min))
    (search-forward "Subagent: Verifier · completed")
    (search-forward "Subagent: Checker · failed")
    (search-forward "Found two issues")
    (should (invisible-p (match-beginning 0)))
    (should (invisible-p (1- (match-end 0))))
    (should (zerop (goblins-acp-test--shown "Show full text")))))

(ert-deftest goblins-acp-view-bad-row-preserves-panel ()
  (goblins-acp-test--viewer
    (insert "draft")
    (cl-letf (((symbol-function 'goblins-acp-comint--markdown)
               (lambda (&rest _) (insert "partial") (error "Broken renderer"))))
      (goblins-acp-test--change
       '(:type "block" :turnId "t2" :block (:id "b3" :kind "assistant" :text "new" :revision 2))
       '(:type "block" :turnId "t2" :block (:id "b4" :kind "tool" :revision 1 :text ""
                                            :title "Inspect" :detail (:rawOutput (:formatted_output 7)))))
      (goblins-acp-test--state :pending [(:id "p" :title "Proceed?" :options [(:id "no" :label "Deny")])])
      (should (zerop (goblins-acp-test--shown "partial")))
      (should (= 1 (goblins-acp-test--shown "Unable to display")))
      (should (= 1 (goblins-acp-test--shown "Inspect")))
      (should (equal "draft" (goblins-acp-comint--draft)))
      (goblins-acp-test--press "Deny")
      (should (equal (plist-get (car sent) :params) '(:id "p" :option "no"))))))

(ert-deftest goblins-acp-view-continue-paused-queue ()
  (goblins-acp-test--viewer
    (should-error (goblins-acp-continue) :type 'user-error)
    (goblins-acp-test--state :status "paused")
    (execute-kbd-macro (kbd "C-c C-r"))
    (should (equal (plist-get (car sent) :method) "continue"))))

(ert-deftest goblins-acp-view-group-descriptions ()
  (let ((command '(:kind "tool" :category "execute" :status "completed"))
        (read '(:kind "tool" :category "read"))
        (search '(:kind "tool" :category "search" :status "completed")))
    (should (equal (goblins-acp-view--group-label (list command read read))
                   "Ran a command, read 2 files"))
    (should (equal (goblins-acp-view--group-label
                    (append (make-list 6 command)
                            (list search '(:kind "tool" :category "execute" :status "in_progress"))))
                   "Run 7 commands, ran a search"))
    (should (equal (goblins-acp-view--group-label
                    (list command '(:kind "thought") '(:kind "tool" :category "think") read))
                   "Thought, ran a command, read a file"))))

(ert-deftest goblins-acp-view-action-groups ()
  (goblins-acp-test--viewer
    (let ((agent-shell-activity-group-expand-by-default 'latest))
      (cl-labels ((tool (id)
                    (goblins-acp-test--change
                     (list :type "block" :turnId "t2"
                           :block (list :id id :kind "tool" :title id :category "other"
                                        :text "" :truncated t :revision 1))))
                  (visible (text)
                    (save-excursion
                      (goto-char (point-min))
                      (search-forward text)
                      (not (invisible-p (1- (point))))))
                  (toggle (text)
                    (goto-char (point-min))
                    (search-forward text)
                    (backward-char)
                    (execute-kbd-macro (kbd "RET"))))
        (dotimes (n 8) (tool (format "Wait-%d" n)))
        (should (visible "Wait-7"))
        (goblins-acp-test--change
         '(:type "block" :turnId "t2" :block (:id "message" :kind "assistant" :text "Next guess" :revision 1)))
        (should (visible "Ran 8 tool calls"))
        (should-not (visible "Wait-7"))
        (should (visible "Next guess"))
        (dotimes (n 4) (tool (format "Guess-%d" n)))
        (should (visible "Guess-3"))
        (should (visible "Ran 4 tool calls"))
        (toggle "Ran 8 tool calls")
        (should (visible "Wait-0"))
        (toggle "Wait-0")
        (should (equal (plist-get (car sent) :params) '(:id "Wait-0" :follow t)))
        (goblins-acp-test--answer
         2 (list :id "Wait-0" :revision 1 :offset 0 :next nil
                 :data (json-serialize '(:id "Wait-0" :revision 1 :kind "tool" :title "Wait-0"
                                         :text "Loaded result" :truncated :false))))
        (should (visible "Loaded result"))
        (toggle "Ran 8 tool calls")
        (should-not (visible "Loaded result"))
        (should (equal (plist-get (car sent) :method) "collapse"))
        (should (visible "Guess-3"))
        (toggle "Ran 4 tool calls")
        (tool "Guess-4")
        (should-not (visible "Guess-4"))
        (should (visible "Ran 5 tool calls"))))))

(ert-deftest goblins-acp-view-member-position-survives-group-update ()
  (goblins-acp-test--viewer
    (let ((agent-shell-activity-group-expand-by-default t))
      (cl-labels ((tool (n title revision)
                    (goblins-acp-test--change
                     (list :type "block" :turnId "t2"
                           :block (list :id (format "call-%d" n) :kind "tool"
                                        :title title :text "" :revision revision)))))
        (dotimes (i 9) (tool i (format "Tool-%d" i) 1))
        (search-backward "Tool-7")
        (set-window-start nil (line-beginning-position))
        (tool 0 "A much longer command title" 2)
        (should (looking-at-p "Tool-7"))
        (should (= (window-start) (line-beginning-position)))
        (tool 9 "Tool-9" 1)
        (should (looking-at-p "Tool-7"))))))

(ert-deftest goblins-acp-view-preserves-explicit-group-fold ()
  (dolist (agent-shell-activity-group-expand-by-default '(nil t))
    (goblins-acp-test--viewer
      (goblins-acp-test--change
       '(:type "block" :turnId "t2" :block (:id "a" :kind "tool" :title "First" :text "" :revision 1))
       '(:type "block" :turnId "t2" :block (:id "b" :kind "tool" :title "Second" :text "" :revision 1)))
      (search-backward "Ran 2 tool calls")
      (execute-kbd-macro (kbd "RET"))
      (goblins-acp-test--change
       '(:type "block" :turnId "t2" :block (:id "end" :kind "assistant" :text "Done" :revision 1)))
      (goto-char (point-min))
      (search-forward "First")
      (should (eq (not (invisible-p (1- (point)))) (not agent-shell-activity-group-expand-by-default))))))

(ert-deftest goblins-acp-view-open-tool-becomes-a-group ()
  (goblins-acp-test--viewer
    (let ((agent-shell-activity-group-expand-by-default nil))
      (goblins-acp-test--change
       '(:type "block" :turnId "t2" :block (:id "a" :kind "tool" :title "First" :text "Output" :revision 1)))
      (search-backward "First")
      (execute-kbd-macro (kbd "RET"))
      (goblins-acp-test--change
       '(:type "block" :turnId "t2" :block (:id "b" :kind "tool" :title "Second" :text "" :revision 1)))
      (goto-char (point-min))
      (search-forward "Output")
      (should-not (invisible-p (1- (point)))))))

;;; HTML pages

(defmacro goblins-acp-test--pages (forwards &rest body)
  "Run BODY in a chat with a stand-in for the browser and the daemon.
FORWARDS are the session's port forwards.  RPCS and URLS collect requests to
the daemon and opened addresses, newest first."
  (declare (indent 1))
  `(let* ((source (generate-new-buffer " *source*")) (goblins-acp-embed-viewer 'webkit)
          rpcs urls scripts)
     (with-current-buffer source
       (setq-local goblins--connection t
                   goblins--snapshot (list :sessions (vector (list :id "s" :ports ,forwards)) :scopes [])))
     (unwind-protect
         (cl-letf (((symbol-function 'goblins-acp-embed-supported-p) (lambda () t))
                   ((symbol-function 'goblins-acp-embed--source) (lambda () source))
                   ((symbol-function 'goblins--rpc-async)
                    (lambda (_ method params &rest arguments)
                      (push (cons method params) rpcs)
                      (when-let* ((answer (plist-get arguments :success-fn)))
                        (funcall answer '(:mappings [(:host_address "127.0.0.1" :host_port 9 :goblin_port 7)])))))
                   ((symbol-function 'make-xwidget) (lambda (&rest _) (list 'browser)))
                   ((symbol-function 'xwidget-live-p) #'car)
                   ((symbol-function 'kill-xwidget) (lambda (widget) (setcar widget nil)))
                   ((symbol-function 'set-xwidget-query-on-exit-flag) #'ignore)
                   ((symbol-function 'xwidget-put) #'ignore)
                   ((symbol-function 'xwidget-resize) #'ignore)
                   ((symbol-function 'xwidget-webkit-goto-uri) (lambda (_ url) (push url urls)))
                   ((symbol-function 'xwidget-webkit-execute-script)
                    (lambda (_ script &optional _) (push script scripts)))
                   ((symbol-function 'browse-url) (lambda (url &rest _) (push url urls))))
           (goblins-acp-test--viewer
             (setq-local goblins--directory "/state" goblins--session-key '("/state" "i" "s"))
             (goblins-acp-test--state :embedServer "http://localhost:7")
             ,@body))
       (kill-buffer source))))

(defun goblins-acp-test--embed (id &optional text type path)
  (list :id id :kind "embed" :type (or type "html") :revision 1 :text (or text id)
        :path (or path (format "/embeds/%s/" id))))

(defun goblins-acp-test--show-pages (&rest blocks)
  (goblins-acp-test--change
   (list :type "turn" :turn (list :id "t2" :kind "human" :active :false :blocks (vconcat blocks))))
  (goto-char (point-min))
  (set-window-start nil (point-min))
  (goblins-acp-test--look))

(defun goblins-acp-test--look ()
  (goblins-acp-embed--load-visible)
  (goblins-acp-view--render))

(defun goblins-acp-test--connected (requests)
  "Answer the `connect' among REQUESTS, newest first, and say which pages asked."
  (cl-loop for request in (reverse requests)
           when (equal (plist-get request :method) "connect")
           collect (plist-get (plist-get request :params) :id)
           and do (goblins-acp-test--answer (plist-get request :id) '(:ticket "T"))))

(defun goblins-acp-test--ready (id)
  "Let page ID report that it loaded and return it."
  (let ((page (gethash id goblins-acp-embed--pages)))
    (goblins-acp-test--tell page "loaded")
    page))

(defun goblins-acp-test--tell (page event &optional key)
  (goblins-acp-embed--message
   (current-buffer) page
   (format "http://localhost:9/embeds/x/#goblins:%s:1:%s" (or key (goblins-acp-embed--page-key page)) event))
  (goblins-acp-view--render))

(ert-deftest goblins-acp-embed-without-inline-support ()
  (goblins-acp-test--pages []
    (cl-letf (((symbol-function 'goblins-acp-embed-supported-p) #'ignore))
      (setq sent nil)
      (goblins-acp-test--show-pages (goblins-acp-test--embed "b5" "Trend")
                                    (goblins-acp-test--embed "b6" "Video" "video")
                                    (goblins-acp-test--embed "b7" "Elsewhere" nil "//example.com/"))
      (goblins-acp-test--type "my draft")
      (should (= 1 (goblins-acp-test--shown "cannot be shown in the chat")))
      (should (= 1 (goblins-acp-test--shown "Elsewhere")))
      (should (= 1 (goblins-acp-test--shown "Video")))
      (goblins-acp-test--press "Tell the agent")
      (should (equal (goblins-acp-comint--draft)
                     "my draft\nThis client cannot display the HTML embed “Trend” inline."))
      (should-not (or sent rpcs))
      (goblins-acp-test--press "Open in browser")
      (should (equal rpcs '((ports.forward :session "s" :specs ["0:7"]))))
      (should (equal (goblins-acp-test--connected sent) '("b5")))
      (should (equal urls '("http://localhost:9/embeds/b5/#ticket=T"))))))

(ert-deftest goblins-acp-embed-viewer-can-change-in-an-open-chat ()
  (goblins-acp-test--pages [(:host_address "127.0.0.1" :host_port 5 :goblin_port 7)]
    (goblins-acp-test--show-pages (goblins-acp-test--embed "b5" "Trend"))
    (goblins-acp-test--connected sent)
    (let ((widget (goblins-acp-embed--page-widget (goblins-acp-test--ready "b5"))))
      (let ((goblins-acp-embed-viewer 'browser))
        (goblins-acp-test--look)
        (should-not (car widget))
        (setq sent nil urls nil)
        (goblins-acp-test--look)
        (should-not sent)
        (should (= 0 (goblins-acp-test--shown "cannot be shown in the chat")))
        (should (= 1 (goblins-acp-test--shown "Tell the agent")))
        (goblins-acp-test--press "Open in browser")
        (goblins-acp-test--connected sent)
        (should (equal urls '("http://localhost:5/embeds/b5/#ticket=T"))))
      (let ((goblins-acp-embed-viewer nil))
        (goblins-acp-test--look)
        (should (= 1 (goblins-acp-test--shown "Trend")))
        (should (= 0 (goblins-acp-test--shown "Open in browser"))))
      (goblins-acp-test--look)
      (should (gethash "b5" goblins-acp-embed--pages)))))

(ert-deftest goblins-acp-embeds-share-a-forward-and-its-refusal ()
  (goblins-acp-test--pages []
    (let ((first (goblins-acp-test--embed "b5")) (second (goblins-acp-test--embed "b6")))
      (goblins-acp-test--show-pages first)
      (goblins-acp-test--press "Deny")
      (goblins-acp-test--show-pages first second)
      (should (= 2 (goblins-acp-test--shown "was denied")))
      (should-not rpcs)
      (goblins-acp-test--press "Retry")
      (goblins-acp-test--look)
      (should (= 1 (length rpcs)))
      (should (equal (goblins-acp-test--connected sent) '("b5" "b6")))
      (let ((page (goblins-acp-test--ready "b5")))
        (goblins-acp-test--state :status "working" :embedServer "http://localhost:7")
        (goblins-acp-test--look)
        (should (eq page (gethash "b5" goblins-acp-embed--pages)))
        ;; The old forward leads nowhere once the server moved.
        (goblins-acp-test--state :embedServer "http://localhost:8")
        (should-not (car (goblins-acp-embed--page-widget page)))
        (should (equal (car rpcs)
                       '(ports.remove :session "s" :direction "forward" :selectors ["127.0.0.1:9"])))))))

(ert-deftest goblins-acp-embed-forwards-without-asking-when-told-to ()
  (goblins-acp-test--pages []
    (let ((goblins-acp-embed-auto-forward t))
      (goblins-acp-test--show-pages (goblins-acp-test--embed "b5"))
      (should (equal (mapcar #'car rpcs) '(ports.forward)))
      ;; The answer usually arrives after the page gave up waiting.
      (setq sent nil)
      (clrhash goblins-acp-embed--pages)
      (when goblins-acp--timer (cancel-timer goblins-acp--timer) (setq goblins-acp--timer nil))
      (goblins-acp-embed--resume goblins-acp-embed--link)
      (should goblins-acp--timer)
      (goblins-acp-test--look)
      (should (equal (goblins-acp-test--connected sent) '("b5"))))))

(defmacro goblins-acp-test--remote (script forwards &rest body)
  "Run BODY in a chat on the machine box, where SCRIPT stands in for ssh."
  (declare (indent 2))
  `(let ((ssh (make-temp-file "goblins-ssh" nil nil ,script)))
     (unwind-protect
         (with-environment-variables (("GOBLINS_SSH" ssh))
           (set-file-modes ssh #o700)
           (cl-letf (((symbol-function 'goblins--daemon-destination) (lambda (_) "box")))
             (goblins-acp-test--pages ,forwards ,@body)))
       (delete-file ssh))))

(defun goblins-acp-test--tunnel ()
  (goblins-acp-embed--link-tunnel goblins-acp-embed--link))

(defconst goblins-acp-test--ssh "#!/bin/sh\necho goblins-ready\nread line\n")

(ert-deftest goblins-acp-embed-reaches-a-remote-goblin-through-a-tunnel ()
  (goblins-acp-test--remote goblins-acp-test--ssh []
    (goblins-acp-test--show-pages (goblins-acp-test--embed "b5"))
    (goblins-acp-test--press "Allow on box")
    (goblins-acp-test--look)
    (should-not rpcs)
    (should (= 0 (goblins-acp-test--shown "Allow on box")))
    (goblins-acp-test--press "Allow on this computer")
    (goblins-acp-test--look)
    (goblins-acp-test--look)
    (should (equal (mapcar #'car rpcs) '(ports.forward)))
    (goblins-acp-test--look)
    (let* ((process (goblins-acp-test--tunnel))
           (idle (goblins-acp-embed--link-timer goblins-acp-embed--link))
           (origin (format "http://localhost:%d" (process-get process 'port))))
      (should (member (format "127.0.0.1:%d:127.0.0.1:9" (process-get process 'port))
                      (process-command process)))
      (goblins-acp-test--until (lambda () (process-get process 'ready)))
      ;; Signing in must not count as idle time.
      (should (and idle (not (memq idle timer-list))))
      (should (memq (goblins-acp-embed--link-timer goblins-acp-embed--link) timer-list))
      (goblins-acp-test--look)
      (should (equal (goblins-acp-test--connected sent) '("b5")))
      (should (string-prefix-p (concat origin "/embeds/b5/") (car urls)))
      (goblins-acp-view--disconnected nil)
      (should-not (process-live-p process))
      (should (equal (mapcar #'car rpcs) '(ports.remove ports.forward))))))

(ert-deftest goblins-acp-embed-only-tunnels-to-a-port-open-on-the-host ()
  (goblins-acp-test--remote goblins-acp-test--ssh
      [(:host_address "127.0.0.1" :host_port 5 :goblin_port 7)]
    (goblins-acp-test--show-pages (goblins-acp-test--embed "b5"))
    (should (= 0 (goblins-acp-test--shown "Allow on box")))
    (should (= 1 (goblins-acp-test--shown "Allow on this computer")))
    (let ((goblins-acp-embed-auto-forward t))
      (goblins-acp-test--look)
      (goblins-acp-test--look))
    (let ((process (goblins-acp-test--tunnel)))
      (goblins-acp-test--until (lambda () (process-get process 'ready)))
      (goblins-acp-view--close)
      (should-not (process-live-p process)))
    (should-not rpcs)))

(ert-deftest goblins-acp-embed-allowing-the-tunnel-does-not-allow-the-host-port ()
  (goblins-acp-test--remote goblins-acp-test--ssh
      [(:host_address "127.0.0.1" :host_port 5 :goblin_port 7)]
    (goblins-acp-test--show-pages (goblins-acp-test--embed "b5"))
    (goblins-acp-test--press "Allow on this computer")
    (goblins-acp-test--look)
    (goblins-acp-test--look)
    (let ((process (goblins-acp-test--tunnel)))
      (goblins-acp-test--until (lambda () (process-get process 'ready))))
    (with-current-buffer source
      (setq goblins--snapshot '(:sessions [(:id "s" :ports [])] :scopes [])))
    (goblins-acp-test--show-pages (goblins-acp-test--embed "b6"))
    (goblins-acp-test--look)
    (should (= 1 (goblins-acp-test--shown "Allow on box")))
    (should-not rpcs)))

(ert-deftest goblins-acp-embed-waits-for-a-slow-sign-in ()
  (let ((signed-in (make-temp-name (expand-file-name "goblins-signed-in" temporary-file-directory)))
        (goblins-acp-embed--release-delay 0.02))
    (goblins-acp-test--remote
        (format "#!/bin/sh\nwhile [ ! -e %s ]; do sleep 0.01; done\necho goblins-ready\nread line\n" signed-in) []
      (let ((goblins-acp-embed-viewer 'browser))
        (goblins-acp-test--show-pages (goblins-acp-test--embed "b5"))
        (goblins-acp-test--press "Open in browser")
        (let ((process (goblins-acp-test--tunnel)))
          (sleep-for 0.1)
          (should (eq process (goblins-acp-test--tunnel)))
          (setq sent nil)
          (unwind-protect
              (progn
                (write-region "" nil signed-in nil 'quiet)
                (goblins-acp-test--until (lambda () sent)))
            (delete-file signed-in))
          (should (equal (goblins-acp-test--connected sent) '("b5")))
          (should (= 1 (length urls))))))))

(ert-deftest goblins-acp-embed-shows-why-a-tunnel-failed ()
  (goblins-acp-test--remote "#!/bin/sh\necho 'box: Permission denied'\nexit 255\n"
      [(:host_address "127.0.0.1" :host_port 5 :goblin_port 7)]
    (let ((goblins-acp-embed-auto-forward t))
      (goblins-acp-test--show-pages (goblins-acp-test--embed "b5"))
      (goblins-acp-test--until (lambda () (not (goblins-acp-test--tunnel))))
      (goblins-acp-test--look)
      (should (= 1 (goblins-acp-test--shown "box: Permission denied")))
      (should-not (goblins-acp-test--tunnel))))
  ;; Releasing the unused host port must not start over.
  (goblins-acp-test--remote "#!/bin/sh\necho 'box: Permission denied'\nexit 255\n" []
    (let ((goblins-acp-embed-auto-forward t) (goblins-acp-embed--release-delay 0.02))
      (goblins-acp-test--show-pages (goblins-acp-test--embed "b5"))
      (goblins-acp-test--look)
      (goblins-acp-test--until (lambda () (equal (mapcar #'car rpcs) '(ports.remove ports.forward))))
      (goblins-acp-test--look)
      (should (= 1 (goblins-acp-test--shown "box: Permission denied")))
      (should (= 2 (length rpcs))))))

(ert-deftest goblins-acp-embed-growth-keeps-the-draft-in-view ()
  (goblins-acp-test--pages [(:host_address "127.0.0.1" :host_port 5 :goblin_port 7)]
    (goblins-acp-test--show-pages (goblins-acp-test--embed "b5"))
    (goblins-acp-test--connected sent)
    (let* ((page (goblins-acp-test--ready "b5")) recentered
           (height (format "height:%%d:%d" (car (goblins-acp-embed--page-size page)))))
      (cl-letf (((symbol-function 'recenter) (lambda (&rest _) (push (point) recentered))))
        (goto-char (point-min))
        (goblins-acp-test--tell page (format height 300))
        (should-not recentered)
        (goblins-acp-test--type "first\nsecond")
        (goto-char (goblins-acp-comint--input))
        (setq recentered nil)
        (goblins-acp-test--tell page (format height 600))
        (should (equal (point-max) (car (last recentered))))))))

(ert-deftest goblins-acp-embed-keeps-a-forward-it-did-not-make ()
  (goblins-acp-test--pages [(:host_address "127.0.0.1" :host_port 5 :goblin_port 7)]
    (goblins-acp-test--show-pages (goblins-acp-test--embed "b5"))
    (should (equal (goblins-acp-test--connected sent) '("b5")))
    (should (string-prefix-p "http://localhost:5/embeds/b5/#inline=" (car urls)))
    (let ((widget (goblins-acp-embed--page-widget (goblins-acp-test--ready "b5"))))
      (goblins-acp-embed-close)
      (should-not (car widget)))
    (should-not rpcs)))

(ert-deftest goblins-acp-embed-focus-and-size ()
  (goblins-acp-test--pages [(:host_address "127.0.0.1" :host_port 5 :goblin_port 7)]
    (goblins-acp-test--show-pages (goblins-acp-test--embed "b5"))
    (goblins-acp-test--connected sent)
    (goblins-acp-test--type "draft")
    (let* ((page (goblins-acp-test--ready "b5")) (goblins-acp-embed-max-height nil)
           (width (car (goblins-acp-embed--page-size page))))
      (goblins-acp-test--tell page (format "height:300:%d" width) "guess")
      (should-not (goblins-acp-embed--page-content page))
      ;; A page with half as many pixels across needs twice the height.
      (goblins-acp-test--tell page (format "height:300:%d" (/ width 2)))
      (should (= 600 (cdr (goblins-acp-embed--page-size page))))
      (let ((goblins-acp-embed-max-height '(pixels . 100)))
        (goblins-acp-embed-resize)
        (should (= 100 (cdr (goblins-acp-embed--page-size page)))))
      (goto-char (goblins-acp-embed--find 'goblins-embed "b5"))
      (call-interactively (key-binding (kbd "RET")))
      (should (string-prefix-p "goblins.focus(true" (car scripts)))
      (should (eq (key-binding (kbd "C-g")) 'goblins-acp-embed-release))
      (goto-char (point-max))
      (call-interactively (key-binding (kbd "C-g")))
      (should (string-prefix-p "goblins.focus(false" (car scripts)))
      (should (equal (get-text-property (point) 'goblins-embed) "b5"))
      (should-not (eq (key-binding (kbd "C-g")) 'goblins-acp-embed-release))
      (should (equal (goblins-acp-comint--draft) "draft")))))

(ert-deftest goblins-acp-embed-unloads-only-after-a-human-turn ()
  (goblins-acp-test--pages [(:host_address "127.0.0.1" :host_port 5 :goblin_port 7)]
    (goblins-acp-test--show-pages (goblins-acp-test--embed "b5"))
    (goblins-acp-test--connected sent)
    (let ((page (goblins-acp-test--ready "b5")) (n 0))
      (cl-flet ((turn (kind)
                  (goblins-acp-test--change
                   (list :type "turn" :turn (list :id (format "n%d" (cl-incf n)) :kind kind :active :false
                                                  :blocks (vector (list :id (format "x%d" n) :kind "assistant" :revision 1
                                                                        :text "Later"))))))
                (loaded () (eq page (gethash "b5" goblins-acp-embed--pages)))
                (pass () (set-window-start nil (save-excursion (goto-char (point-max)) (pos-bol)))))
        (turn "human")
        (pass) (turn "human")
        (should (loaded)) ; loaded just now
        (setf (goblins-acp-embed--page-time page) 0)
        (pass) (turn "background")
        (should (loaded))
        (set-window-start nil (point-min)) (turn "human")
        (should (loaded)) ; visible
        (pass) (turn "human")
        (should-not (loaded))))))

(ert-deftest goblins-acp-embed-retention-counts-from-gaining-focus ()
  (goblins-acp-test--pages [(:host_address "127.0.0.1" :host_port 5 :goblin_port 7)]
    (goblins-acp-test--show-pages (goblins-acp-test--embed "b5"))
    (goblins-acp-test--connected sent)
    (let ((page (goblins-acp-test--ready "b5")))
      (goblins-acp-embed-focus page)
      (setf (goblins-acp-embed--page-time page) 0)
      (goblins-acp-embed-release)
      (should (equal 0 (goblins-acp-embed--page-time page))))))

(ert-deftest goblins-acp-embed-offers-to-retry-a-page-that-never-loads ()
  (goblins-acp-test--pages [(:host_address "127.0.0.1" :host_port 5 :goblin_port 7)]
    (let ((goblins-acp-embed--load-timeout 0))
      (goblins-acp-test--show-pages (goblins-acp-test--embed "b5"))
      (goblins-acp-test--connected sent)
      (goblins-acp-test--until
       (lambda () (stringp (goblins-acp-embed--page-status (gethash "b5" goblins-acp-embed--pages)))))
      (goblins-acp-view--render)
      (goblins-acp-test--press "Retry")
      (should-not (gethash "b5" goblins-acp-embed--pages)))))

(ert-deftest goblins-acp-embed-leaves-a-port-that-was-given-away ()
  (pcase-dolist (`(,port . ,calls)
                 '((80 ports.forward) (7 ports.remove ports.forward)))
    (goblins-acp-test--pages []
      (goblins-acp-test--show-pages (goblins-acp-test--embed "b5"))
      (goblins-acp-test--press "Allow")
      (with-current-buffer source
        (setq goblins--snapshot
              ;; A reverse can use the same host port for something else.
              `(:sessions [(:id "s" :ports [(:direction "reverse" :host_address "127.0.0.1" :host_port 9 :goblin_port 60)
                                            (:direction "forward" :host_address "127.0.0.1" :host_port 9 :goblin_port ,port)])]
                :scopes [])))
      (goblins-acp-embed-close)
      (should (equal (mapcar #'car rpcs) calls)))))

(ert-deftest goblins-acp-labels-messages-from-mcp-apps ()
  (goblins-acp-test--viewer
    (goblins-acp-test--state :status "working"
                             :queue [(:id "q1" :text "Next" :source "dashboard") (:id "q2" :text "Mine")])
    (should (= 1 (goblins-acp-test--shown "[MCP App · dashboard] Next")))
    (goblins-acp-test--state :status "idle" :queue [])
    (goblins-acp-test--change
     '(:type "turn" :turn (:id "t2" :kind "human" :active :false
                           :blocks [(:id "b1" :kind "user" :text "From the app" :source "dashboard" :revision 1)
                                    (:id "b2" :kind "user" :text "From me" :revision 1)])))
    (goto-char (point-min))
    (search-forward "MCP App · dashboard")
    (search-forward "From the app")
    (search-forward "Me")
    (search-forward "From me")))

(provide 'goblins-acp-tests)
;;; goblins-acp-tests.el ends here
